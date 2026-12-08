package onboarding

import "core:fmt"
import "core:math"
import "core:strings"
import diri "../../diri-odin/src"

// The page: one column of sections you scroll through. Setup choices sit inline and apply at
// once; the mini Diri beside the column shows whichever section is at the reading line, so
// scrolling is the only navigation. Done stays in the top corner the whole way down.

Section :: enum u8 {
	Welcome,
	Import,
	Look,
	Start,
	Computer_Use,
	Tag,
	Many,
	Events,
	Remote,
	More,
}

SECTION_NAME := [Section]string{
	.Welcome = "welcome", .Import = "import", .Look = "look", .Start = "start",
	.Computer_Use = "computer-use", .Tag = "tag", .Many = "many", .Events = "events",
	.Remote = "remote", .More = "more",
}

scene_for :: proc(s: Section) -> Scene {
	switch s {
	case .Welcome:      return .Home
	case .Import:       return .Import
	case .Look:         return .Home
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
ID_DONE_BOTTOM :: 2
ID_SRC :: 10 // + Source
ID_SWATCH :: 20 // + preset 0..5
ID_SWATCH_CUSTOM :: 26
ID_SWATCH_PLUS :: 27
ID_SEG :: 40 // + seg*4 + option
ID_CU_SET_UP :: 70
ID_CU_NOT_NOW :: 71
ID_REPLAY :: 80 // + Section

activate :: proc(id: int) {
	c := &g.choices
	switch {
	case id == ID_DONE || id == ID_DONE_BOTTOM:
		done()
	case id >= ID_SRC && id < ID_SRC + len(Source):
		s := Source(id - ID_SRC)
		c.import_on[s] = !c.import_on[s]
	case id >= ID_SWATCH && id < ID_SWATCH + 6:
		c.preset = diri.Theme_Preset(id - ID_SWATCH)
		if c.custom {
			c.custom = false
			c.mode = .Auto
		}
	case id == ID_SWATCH_CUSTOM:
		if c.custom {
			open_theme_editor()
		} else {
			c.custom = true
			c.mode = c.custom_theme.seed.mode
		}
	case id == ID_SWATCH_PLUS:
		open_theme_editor()
	case id >= ID_SEG && id < ID_SEG + len(Seg) * 4:
		s := Seg((id - ID_SEG) / 4)
		v := (id - ID_SEG) % 4
		switch s {
		case .Mode:
			c.mode = diri.Theme_Mode(v)
			if c.custom do c.custom_theme.seed.mode = c.mode
		case .Side:    c.sidebar_right = v == 1
		case .Density: c.compact = v == 1
		case .Lang:    c.locale = diri.Locale(v)
		case .Start:   c.start_in = Start_In(v)
		}
	case id == ID_CU_SET_UP:
		c.computer_use = c.computer_use == .Set_Up ? .Unset : .Set_Up
	case id == ID_CU_NOT_NOW:
		c.computer_use = .Not_Now
	case id >= ID_REPLAY && id < ID_REPLAY + len(Section):
		s := Section(id - ID_REPLAY)
		if s != g.section do jump_to(section_scroll_for(s))
		set_section(s)
		restart_scene()
	}
}

// ── Geometry ─────────────────────────────────────────────────────────────────

COL_X :: f32(56)
SECTION_GAP :: f32(72)

col_w :: proc(w: f32) -> f32 {
	return clamp(w * 0.34, 320, 392)
}

stage_rect :: proc(w, h: f32) -> (diri.Rect, bool) {
	x0 := COL_X + col_w(w) + 56
	region := w - x0 - 36
	if region < 340 do return {}, false
	mw := min(region, 680)
	mh := math.round(mw * 0.66)
	if mh > h - 120 {
		mh = h - 120
		mw = math.round(mh / 0.66)
	}
	x := x0 + (region - mw) * 0.5
	y := max(64, (h - mh) * 0.5 + 8)
	return diri.Rect{math.round(x), math.round(y), mw, mh}, true
}

// Odin's editor places its panel at (win_w - TE_W - 20). Handing it the stage's left edge as the
// window width puts the panel over the setup column, so the whole mini Diri stays in view while
// it recolours.
editor_w :: proc(w: f32) -> f32 {
	if sr, ok := stage_rect(w, g.view_h); ok && sr.x - diri.TE_W - 20 >= 12 do return sr.x
	return w
}

// ── Drawing ──────────────────────────────────────────────────────────────────

TITLE_PT :: f32(16)
BODY_PT :: f32(13)
BODY_LH :: f32(19.5)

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
	diri.draw_text_wrapped(c.dl, text, c.x, y, c.w, TITLE_PT, 22, c.th.text, .Semibold)
	_, h := diri.measure_text_wrapped(text, c.w, TITLE_PT, 22, .Semibold)
	return h
}

pressed_scale :: proc(id: int) -> f32 {
	return (g.pressed == id && g.hover_id == id) ? 0.97 : 1
}

draw_page :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, w, h: f32) -> bool {
	anim := false
	g.hover_id = -1
	cw := col_w(w)
	c := Ctx{dl = dl, th = th, x = COL_X, w = cw}

	// Left column, scrolled. Content fades out under the top edge instead of being cut.
	vp := diri.Rect{0, 40, COL_X + cw + 28, h - 40}
	old_clip := diri.clip_push(dl, vp)
	old_fade := diri.scroll_fade_push(dl, vp, g.scroll, g.content_h)
	y := f32(92) - g.scroll
	for s in Section {
		g.section_top[s] = y + g.scroll
		y += draw_section(&c, s, y)
		if s != .More do y += SECTION_GAP
	}
	dl.fade = old_fade
	dl.clip = old_clip
	g.content_h = y + g.scroll + h * 0.45

	// Which section is at the reading line drives the stage.
	line := g.scroll + h * 0.42
	active := Section.Welcome
	for s in Section do if g.section_top[s] <= line do active = s
	if g.scroll >= max_scroll() - 1 && max_scroll() > 0 do active = .More
	set_section(active)

	if sr, ok := stage_rect(w, h); ok {
		draw_stage(dl, th, sr)
	}

	// Done, always in reach.
	dw := diri.measure_text(t(.Done), 13) + 36
	dr := diri.Rect{w - 24 - dw, 14, dw, 30}
	hit_add(ID_DONE, dr)
	diri.draw_ff_button(dl, dr, t(.Done), .Primary, th, .Default, g.hover_id == ID_DONE, g.pressed == ID_DONE, false, pressed_scale(ID_DONE))
	return anim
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

draw_section :: proc(c: ^Ctx, s: Section, y0: f32) -> f32 {
	th := c.th
	dl := c.dl
	y := y0
	switch s {
	case .Welcome:
		diri.draw_text_wrapped(dl, t(.Welcome_Title), c.x, y, c.w, 24, 30, th.text, .Semibold)
		_, hh := diri.measure_text_wrapped(t(.Welcome_Title), c.w, 24, 30, .Semibold)
		y += hh + 10
		y += para(c, t(.Welcome_Body), y, th.text_secondary)

	case .Import:
		y += heading(c, t(.Import_Title), y) + 6
		if !g.plan_ready {
			y += para(c, t(.Import_Checking), y, th.text_muted)
			break
		}
		if !plan_any(&g.plan) {
			y += para(c, t(.Import_None), y, th.text_secondary)
			break
		}
		y += para(c, t(.Import_Body), y, th.text_secondary) + 12
		for src in Source {
			if !plan_found(&g.plan, src) do continue
			y += import_row(c, src, y)
		}

	case .Look:
		y += heading(c, t(.Look_Title), y) + 10
		y += swatch_row(c, y)
		y += seg_row(c, .Mode, t(.Row_Mode), {t(.Mode_Auto), t(.Mode_Light), t(.Mode_Dark)}, y)
		y += seg_row(c, .Side, t(.Row_Sidebar), {t(.Side_Left), t(.Side_Right)}, y)
		y += seg_row(c, .Density, t(.Row_Density), {t(.Density_Comfortable), t(.Density_Compact)}, y)
		y += seg_row(c, .Lang, t(.Row_Language), {"English", "Español", "中文"}, y)

	case .Start:
		y += heading(c, t(.Start_Title), y) + 6
		y += para(c, t(.Start_Body), y, th.text_secondary) + 14
		y += seg_control(c, .Start, {t(.Start_Chat), t(.Start_Terminal)}, diri.Rect{c.x, y, 200, 32})

	case .Computer_Use:
		y += heading(c, t(.Cu_Title), y) + 6
		y += para(c, t(.Cu_Body), y, th.text_secondary) + 14
		set_up := g.choices.computer_use == .Set_Up
		bw := diri.measure_text(t(.Cu_Set_Up), 13) + (set_up ? 52 : 36)
		br := diri.Rect{c.x, y, bw, 32}
		hit_add(ID_CU_SET_UP, br)
		if set_up {
			sr := diri.rect_scale_center(br, pressed_scale(ID_CU_SET_UP))
			diri.draw_rect(dl, sr, th.active_fill, sr.h * 0.5, th.border, 1)
			diri.draw_check_icon(dl, sr.x + 18, sr.y + sr.h * 0.5, th.text)
			diri.draw_text_centered_y(dl, t(.Cu_Set_Up), sr.x + 30, sr, 12.5, th.text)
		} else {
			diri.draw_ff_button(dl, br, t(.Cu_Set_Up), .Outline, th, .Default, g.hover_id == ID_CU_SET_UP, g.pressed == ID_CU_SET_UP, false, pressed_scale(ID_CU_SET_UP))
		}
		if !set_up {
			nw := diri.measure_text(t(.Cu_Not_Now), 13) + 32
			nr := diri.Rect{br.x + br.w + 8, y, nw, 32}
			hit_add(ID_CU_NOT_NOW, nr)
			if g.choices.computer_use == .Not_Now {
				diri.draw_rect(dl, nr, th.hover_fill, nr.h * 0.5)
				diri.draw_text_center(dl, t(.Cu_Not_Now), nr, 12.5, th.text)
			} else {
				diri.draw_ff_button(dl, nr, t(.Cu_Not_Now), .Ghost, th, .Default, g.hover_id == ID_CU_NOT_NOW, g.pressed == ID_CU_NOT_NOW, false, pressed_scale(ID_CU_NOT_NOW))
			}
		}
		y += 32
		if set_up {
			y += 10
			y += para(c, t(.Cu_Will_Set_Up), y, th.text_muted, 12, 17)
		}

	case .Tag, .Many, .Events, .Remote:
		ts := [4]S{.Tag_Title, .Many_Title, .Events_Title, .Remote_Title}
		bs := [4]S{.Tag_Body, .Many_Body, .Events_Body, .Remote_Body}
		k := int(s) - int(Section.Tag)
		y += heading(c, t(ts[k]), y) + 6
		y += para(c, t(bs[k]), y, th.text_secondary) + 10
		y += replay_button(c, s, y)

	case .More:
		y += heading(c, t(.More_Title), y) + 12
		keys := [8]struct{ k: string, s: S }{
			{"⌘K", .K_Palette}, {"⌘T", .K_New}, {"⌘J", .K_Terminal}, {"⌘D", .K_Split},
			{"⌘P", .K_Folder}, {"⌘Y", .K_History}, {"⌘B", .K_Sidebar}, {"⌘/", .K_Shortcuts},
		}
		for it in keys {
			kr := diri.Rect{c.x, y + 3, 34, 20}
			diri.draw_rect(dl, kr, diri.Color{0, 0, 0, 0}, 5, th.border_strong, 1)
			diri.draw_text_center(dl, it.k, kr, 11.5, th.text_secondary)
			diri.draw_text_centered_y(dl, t(it.s), c.x + 46, diri.Rect{c.x, y, c.w, 26}, BODY_PT, th.text)
			y += 28
		}
		y += 16
		for f in ([3]S{.Fact_Survive, .Fact_Panes, .Fact_Usage}) {
			y += para(c, t(f), y, th.text_secondary) + 6
		}
		y += 8
		y += para(c, t(.Replay_Later), y, th.text_muted, 12, 17) + 22
		dw := diri.measure_text(t(.Done), 13) + 48
		dr := diri.Rect{c.x, y, dw, 34}
		hit_add(ID_DONE_BOTTOM, dr)
		diri.draw_ff_button(dl, dr, t(.Done), .Primary, th, .Default, g.hover_id == ID_DONE_BOTTOM, g.pressed == ID_DONE_BOTTOM, false, pressed_scale(ID_DONE_BOTTOM))
		y += 34
	}
	return y - y0
}

replay_button :: proc(c: ^Ctx, s: Section, y: f32) -> f32 {
	th := c.th
	label := t(.Replay)
	bw := diri.measure_text(label, 12.5) + 40
	r := diri.Rect{c.x - 10, y, bw, 28}
	id := ID_REPLAY + int(s)
	hit_add(id, r)
	sr := diri.rect_scale_center(r, pressed_scale(id))
	hov := g.hover_id == id
	if hov do diri.draw_rect(c.dl, sr, th.hover_fill, sr.h * 0.5)
	col := hov ? th.text : th.text_secondary
	diri.draw_ui_icon(c.dl, .Refresh_Cw_01, sr.x + 18, sr.y + sr.h * 0.5, 12, col)
	diri.draw_text_centered_y(c.dl, label, sr.x + 30, sr, 12.5, col)
	return 28
}

import_row :: proc(c: ^Ctx, src: Source, y: f32) -> f32 {
	th := c.th
	dl := c.dl
	p := &g.plan
	title: string
	detail: string
	note := ""
	buf: [160]u8
	switch src {
	case .Diri1:
		title = t(.Src_Diri1)
		live := 0
		for s in p.diri1.sessions do if !s.archived do live += 1
		parts: [3]string
		n := 0
		if len(p.diri1.sessions) > 0 || len(p.diri1.projects) > 0 {
			parts[n] = counts_swapped(.Diri1_Detail) ? fmt.tprintf(t(.Diri1_Detail), len(p.diri1.projects), live) : fmt.tprintf(t(.Diri1_Detail), live, len(p.diri1.projects))
			n += 1
		}
		if len(p.diri1_hosts) > 0 { parts[n] = fmt.tprintf(t(.Diri1_Hosts), len(p.diri1_hosts)); n += 1 }
		if len(p.diri1_notes) > 0 { parts[n] = fmt.tprintf(t(.Diri1_Notes), len(p.diri1_notes)); n += 1 }
		sep := g.choices.locale == .ZH ? "，" : ", "
		detail = n == 0 ? "" : parts[0]
		for i in 1 ..< n do detail = fmt.tprintf("%s%s%s", detail, sep, parts[i])
	case .History:
		title = t(.Src_History)
		pc := p.history.project_count
		detail = counts_swapped(.History_Detail) ? fmt.tprintf(t(.History_Detail), p.history_convs, pc) : fmt.tprintf(t(.History_Detail), pc, p.history_convs)
		note = t(.History_Note)
	case .Herdr:
		title = t(.Src_Herdr)
		detail = counts_swapped(.Herdr_Detail) ? fmt.tprintf(t(.Herdr_Detail), p.herdr_spaces, len(p.herdr)) : fmt.tprintf(t(.Herdr_Detail), len(p.herdr), p.herdr_spaces)
	}
	_ = buf
	detail = singular_ones(detail)
	on := g.choices.import_on[src]
	h: f32 = 22 + 18 + (len(note) > 0 ? 17 : 0) + 12
	id := ID_SRC + int(src)
	rr := diri.Rect{c.x - 10, y - 6, c.w + 20, h}
	hit_add(id, rr)
	if g.hover_id == id do diri.draw_rect(dl, rr, th.hover_fill, 10)
	diri.draw_ff_checkbox(dl, diri.Rect{c.x, y + 3, 16, 16}, on, th)
	tx := c.x + 28
	diri.draw_text_centered_y(dl, title, tx, diri.Rect{tx, y, c.w, 22}, 13.5, on ? th.text : th.text_secondary, .Medium)
	diri.draw_text_ellipsized(dl, detail, tx, diri.Rect{tx, y + 20, c.w - 28, 18}, c.w - 28, 12.5, th.text_secondary)
	if len(note) > 0 do diri.draw_text_ellipsized(dl, note, tx, diri.Rect{tx, y + 37, c.w - 28, 17}, c.w - 28, 12, th.text_muted)
	return h
}

swatch_row :: proc(c: ^Ctx, y: f32) -> f32 {
	th := c.th
	dl := c.dl
	row_h: f32 = 40
	dark := th.dark
	n := 6 + (g.choices.custom_count > 0 ? 1 : 0) + 1
	sw: f32 = 22
	gap: f32 = 10
	total := f32(n) * sw + f32(n - 1) * gap
	x := c.x + c.w - total
	label := t(.Row_Theme)
	preset_names := [6]diri.Str_Id{.Preset_Neutral, .Preset_Rose_Pine, .Preset_Catppuccin, .Preset_Tokyo_Night, .Preset_Nord, .Preset_Gruvbox}
	for i in 0 ..< n {
		r := diri.Rect{x + f32(i) * (sw + gap), y + (row_h - sw) * 0.5, sw, sw}
		hr := diri.rect_inset(r, -4)
		if i < 6 {
			id := ID_SWATCH + i
			hit_add(id, hr)
			bt := diri.theme_build(diri.Theme_Preset(i), dark, true)
			sel := !g.choices.custom && int(g.choices.preset) == i
			diri.theme_swatch_paint(dl, r, diri.opaque_color(bt.surfaces[1]), bt.primary_bg, sel, g.hover_id == id, th)
			if g.hover_id == id do label = diri.tr(g.choices.locale, preset_names[i])
		} else if i == 6 && g.choices.custom_count > 0 {
			id := ID_SWATCH_CUSTOM
			hit_add(id, hr)
			seed := g.choices.custom_theme.seed
			dt := diri.theme_derive(seed, resolved_dark(seed.mode))
			diri.theme_swatch_paint(dl, r, diri.opaque_color(dt.surfaces[0]), dt.primary_bg, g.choices.custom, g.hover_id == id, th)
			if g.hover_id == id do label = g.choices.custom ? t(.Edit_Theme) : diri.custom_theme_name(&g.choices.custom_theme)
		} else {
			id := ID_SWATCH_PLUS
			hit_add(id, hr)
			hov := g.hover_id == id
			diri.draw_rect(dl, r, hov ? th.hover_fill : diri.Color{0, 0, 0, 0}, r.w * 0.5, hov ? th.border_strong : th.border, 1)
			diri.draw_plus_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, hov ? th.text : th.text_muted, 4.0)
			if hov do label = t(.New_Theme)
		}
	}
	diri.draw_text_centered_y(dl, label, c.x, diri.Rect{c.x, y, x - c.x - 8, row_h}, BODY_PT, th.text_secondary)
	return row_h + 4
}

seg_row :: proc(c: ^Ctx, s: Seg, label: string, opts: []string, y: f32) -> f32 {
	row_h: f32 = 44
	n := f32(len(opts))
	widest: f32 = 0
	for o in opts do widest = max(widest, diri.measure_text(o, 12.5))
	sw := min(c.w * 0.66, max(n * 64, n * (widest + 22)) + 6)
	r := diri.Rect{c.x + c.w - sw, y + 6, sw, 32}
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
