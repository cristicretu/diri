package onboarding

import "core:fmt"
import "core:math"
import "core:strings"
import diri "../../diri-odin/src"

// The mini Diri: one small window drawn with Diri Odin's own primitives (theme, surfaces, text,
// icons, agent logos, status indicators, segmented controls). Each scene is scripted state as a
// pure function of the scene clock `t`, so a frame at any time can be rendered headlessly and
// the loop restarts exactly. Settings chosen on the page (theme, sidebar side, density,
// language, chat or terminal) restyle it live.

Scene :: enum u8 {
	Home,
	Import,
	Start,
	Computer_Use,
	Tag,
	Many,
	Events,
	Remote,
}

// Loop length (s) for animated scenes; 0 = static. The last SCENE_HOLD seconds rest on the end.
SCENE_LEN := [Scene]f32{
	.Home = 0, .Import = 0, .Start = 0,
	.Computer_Use = 8.2, .Tag = 7.6, .Many = 8.2, .Events = 8.6, .Remote = 8.0,
}
SCENE_HOLD :: f32(2.2)

// Moments worth showing as stills (reduce motion steps through these, frame strips use them).
SCENE_KEYS := [Scene][4]f32{
	.Home = {0, 0, 0, 0}, .Import = {0, 0, 0, 0}, .Start = {0, 0, 0, 0},
	.Computer_Use = {0.4, 1.9, 3.6, 5.6},
	.Tag = {0.3, 1.9, 3.4, 5.2},
	.Many = {0.5, 1.9, 4.8, 7.0},
	.Events = {2.3, 2.9, 4.9, 8.0},
	.Remote = {1.0, 1.8, 3.1, 7.0},
}

// ── Motion helpers ───────────────────────────────────────────────────────────

ease_out :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return 1 - (1 - c) * (1 - c) * (1 - c)
}

ease_in_out :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return c < 0.5 ? 4 * c * c * c : 1 - math.pow(-2 * c + 2, 3) / 2
}

prog :: proc(t, start, dur: f32) -> f32 {
	if dur <= 0 do return t >= start ? 1 : 0
	return clamp((t - start) / dur, 0, 1)
}

// Entrance: 240 ms ease-out from 6 pt below, opacity with it.
appear :: proc(t, at: f32) -> f32 {
	return ease_out(prog(t, at, 0.24))
}

// Scene-wide alpha (crossfade between scenes) applied by every mock colour.
g_alpha: f32 = 1

ca :: #force_inline proc(c: diri.Color, a: f32 = 1) -> diri.Color {
	return diri.Color{c[0], c[1], c[2], c[3] * a * g_alpha}
}

// Prefix of `s` with `n` runes (typing).
rune_prefix :: proc(s: string, n: int) -> string {
	if n <= 0 do return ""
	k := 0
	for _, i in s {
		if k == n do return s[:i]
		k += 1
	}
	return s
}

rune_count :: proc(s: string) -> int {
	return strings.rune_count(s)
}

typed :: proc(s: string, t, start, dur: f32) -> string {
	n := rune_count(s)
	return rune_prefix(s, int(f32(n) * prog(t, start, dur) + 0.0001))
}

// ── Mock frame ───────────────────────────────────────────────────────────────

Mock :: struct {
	dl:      ^diri.Draw_List,
	th:      ^diri.Theme,
	r:       diri.Rect, // the window
	side:    diri.Rect, // sidebar column
	sheet:   diri.Rect, // the inset content sheet
	compact: bool,
	row_h:   f32,
	pt:      f32,
	elapsed: f32, // wall clock for spinners
}

mock_make :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, r: diri.Rect, elapsed: f32) -> Mock {
	m := Mock{dl = dl, th = th, r = r, elapsed = elapsed}
	m.compact = g.choices.compact
	m.row_h = m.compact ? 21 : 25
	m.pt = m.compact ? 11 : 11.5
	sw := math.round(r.w * 0.31)
	inset: f32 = 6
	if g.choices.sidebar_right {
		m.side = diri.Rect{r.x + r.w - sw, r.y, sw, r.h}
		m.sheet = diri.Rect{r.x + inset, r.y + inset, r.w - sw - inset, r.h - inset * 2}
	} else {
		m.side = diri.Rect{r.x, r.y, sw, r.h}
		m.sheet = diri.Rect{r.x + sw, r.y + inset, r.w - sw - inset, r.h - inset * 2}
	}
	return m
}

mock_frame :: proc(m: ^Mock) {
	th := m.th
	frame := diri.Color{th.surfaces[0][0], th.surfaces[0][1], th.surfaces[0][2], 1}
	diri.draw_surface(m.dl, m.r, 0, 12, th, 2)
	diri.draw_rect(m.dl, m.r, frame, 12, th.border, 1)
	// Window controls stay top-left; with the sidebar on the right they sit on the sheet.
	if !g.choices.sidebar_right do mock_dots(m)
	diri.draw_surface(m.dl, m.sheet, 1, 10, th, 0)
	if g.choices.sidebar_right do mock_dots(m)
}

mock_dots :: proc(m: ^Mock) {
	for i in 0 ..< 3 {
		cx := m.r.x + 14 + f32(i) * 13
		diri.draw_rect(m.dl, diri.Rect{cx - 3.5, m.r.y + 12, 7, 7}, ca(m.th.text_muted, 0.35), 3.5)
	}
}

// ── Sidebar ──────────────────────────────────────────────────────────────────

Row_Kind :: enum u8 {
	Group,
	Session,
	Child,
}

Row_Icon :: enum u8 {
	None,
	Claude,
	Codex,
	Terminal,
	Server,
}

Mock_Row :: struct {
	kind:     Row_Kind,
	icon:     Row_Icon,
	title:    string,
	meta:     string,
	status:   diri.Thread_Status,
	selected: bool,
	a:        f32, // appear progress
}

Rows :: struct {
	items: [24]Mock_Row,
	n:     int,
}

row_add :: proc(rs: ^Rows, r: Mock_Row) {
	if rs.n >= len(rs.items) do return
	rr := r
	if rr.a == 0 do rr.a = 1
	rs.items[rs.n] = rr
	rs.n += 1
}

// For rows that animate in: `a` may be 0 (not yet shown).
row_add_a :: proc(rs: ^Rows, r: Mock_Row, a: f32) {
	if rs.n >= len(rs.items) do return
	rs.items[rs.n] = r
	rs.items[rs.n].a = a
	rs.n += 1
}

draw_row_icon :: proc(m: ^Mock, icon: Row_Icon, cx, cy: f32, a: f32) {
	th := m.th
	sz: f32 = m.compact ? 11 : 12
	switch icon {
	case .None:
	case .Claude:   diri.draw_agent_logo(m.dl, 0, cx, cy, sz, ca(diri.agent_logo_tint(0, th), a))
	case .Codex:    diri.draw_agent_logo(m.dl, 1, cx, cy, sz, ca(th.text, a))
	case .Terminal: diri.draw_ui_icon(m.dl, .Terminal_Square, cx, cy, sz, ca(th.text_secondary, a))
	case .Server:   diri.draw_ui_icon(m.dl, .Server, cx, cy, sz, ca(th.text_secondary, a))
	}
}

mock_sidebar :: proc(m: ^Mock, rs: ^Rows) {
	th := m.th
	dl := m.dl
	s := m.side
	x := s.x + 10
	w := s.w - 20
	y := s.y + 34
	old := diri.clip_push(dl, diri.Rect{s.x, s.y, s.w, s.h})
	defer dl.clip = old

	// Search and New, as in the app.
	diri.draw_search_icon(dl, x + 8, y + m.row_h * 0.5, ca(th.text_muted))
	diri.draw_text_centered_y(dl, t(.M_Search), x + 20, diri.Rect{x, y, w, m.row_h}, m.pt, ca(th.text_muted))
	y += m.row_h
	diri.draw_plus_icon(dl, x + 8, y + m.row_h * 0.5, ca(th.text_muted), 3.5)
	diri.draw_text_centered_y(dl, t(.M_New), x + 20, diri.Rect{x, y, w, m.row_h}, m.pt, ca(th.text_secondary))
	y += m.row_h + 8

	for i in 0 ..< rs.n {
		r := &rs.items[i]
		e := r.a
		h := m.row_h * e
		if r.kind == .Group {
			h = (m.row_h + 4) * e
			if e <= 0.01 do continue
			gy := y + 4
			diri.draw_ui_icon(dl, .Folder, x + 8.5, gy + m.row_h * 0.5, 12, ca(th.text_muted, e))
			diri.draw_text_ellipsized(dl, r.title, x + 20, diri.Rect{x + 20, gy, w - 24, m.row_h}, w - 28, m.pt, ca(th.text, e), .Medium)
			y += h
			continue
		}
		if e <= 0.01 do continue
		ry := y + (1 - e) * 4
		rr := diri.Rect{x, ry, w, m.row_h - 1}
		if r.selected do diri.draw_rect(dl, rr, ca(th.active_fill, e), rr.h * 0.5)
		ix := x + 9
		tx := x + 20
		if r.kind == .Child {
			// Child sessions hang off their parent with a quiet rail.
			diri.draw_rect(dl, diri.Rect{x + 9, ry - 1, 1, m.row_h * 0.5 + 1}, ca(th.border_strong, e))
			diri.draw_rect(dl, diri.Rect{x + 9, ry + m.row_h * 0.5, 6, 1}, ca(th.border_strong, e))
			ix = x + 22
			tx = x + 31
		}
		draw_row_icon(m, r.icon, ix, ry + m.row_h * 0.5, e)
		right := x + w - 8
		if r.status == .Working || r.status == .Awaiting_Input || r.status == .Completed {
			_ = diri.draw_status_indicator(dl, r.status, right - 3, ry + m.row_h * 0.5, th, m.elapsed, false, 0.85)
			right -= 14
		} else if len(r.meta) > 0 {
			mw := diri.measure_text(r.meta, m.pt - 1)
			diri.draw_text_centered_y(dl, r.meta, right - mw, diri.Rect{right - mw, ry, mw, m.row_h}, m.pt - 1, ca(th.text_muted, e))
			right -= mw + 8
		}
		col := r.selected ? th.text : th.text_secondary
		diri.draw_text_ellipsized(dl, r.title, tx, diri.Rect{tx, ry, max(10, right - tx), m.row_h}, max(10, right - tx), m.pt, ca(col, e))
		y += h
	}
}

// The rows every scene starts from.
base_rows :: proc(rs: ^Rows, selected_first: bool, first_icon := Row_Icon.Claude) {
	row_add(rs, {kind = .Group, title = "diri"})
	row_add(rs, {kind = .Session, icon = first_icon, title = t(.M_Thread_Title), selected = selected_first, meta = "2m"})
	row_add(rs, {kind = .Session, icon = .Codex, title = t(.M_Row_Docs), meta = "1h"})
	row_add(rs, {kind = .Session, icon = .Terminal, title = "npm run dev", meta = "3h"})
	row_add(rs, {kind = .Group, title = "website"})
	row_add(rs, {kind = .Session, icon = .Claude, title = t(.M_Row_Pricing), meta = "1d"})
}

// ── Sheet: header, chat, composer ────────────────────────────────────────────

SHEET_HDR :: f32(30)

mock_header :: proc(m: ^Mock, project, title: string, a: f32 = 1) {
	th := m.th
	s := m.sheet
	x := s.x + 14 + (g.choices.sidebar_right ? 40 : 0)
	r := diri.Rect{x, s.y, s.x + s.w - 14 - x, SHEET_HDR}
	if len(title) == 0 do return
	pw := diri.measure_text(project, m.pt)
	diri.draw_text_centered_y(m.dl, project, x, r, m.pt, ca(th.text_muted, a))
	diri.draw_text_centered_y(m.dl, "/", x + pw + 6, r, m.pt, ca(th.text_muted, a))
	diri.draw_text_ellipsized(m.dl, title, x + pw + 16, r, r.w - pw - 20, m.pt, ca(th.text, a))
	diri.draw_rect(m.dl, diri.Rect{s.x, s.y + SHEET_HDR, s.w, 1}, ca(th.border, a))
}

Column :: struct {
	x, w:     f32,
	top, bot: f32, // visible band
}

mock_column :: proc(m: ^Mock, composer_h: f32) -> Column {
	s := m.sheet
	w := min(s.w - 32, 400)
	return Column{x = s.x + (s.w - w) * 0.5, w = w, top = s.y + SHEET_HDR + 1, bot = s.y + s.h - composer_h - 14}
}

Msg_Kind :: enum u8 {
	User,
	Reply,
	Typing,
	Steps,
	Children,
	Event,
}

Msg :: struct {
	kind:    Msg_Kind,
	logo:    i32, // 0 Claude, 1 Codex
	text:    string,
	mention: string, // User: a leading @name drawn as a token
	m_logo:  i32,
	lines:   [4]string,
	icons:   [4]diri.UI_Icon,
	status:  [4]diri.Thread_Status,
	n:       int,
	a:       f32,
}

Chat :: struct {
	items: [10]Msg,
	n:     int,
}

chat_add :: proc(c: ^Chat, msg: Msg) {
	if c.n >= len(c.items) do return
	mm := msg
	c.items[c.n] = mm
	c.n += 1
}

LINE_H :: f32(16)
GAP :: f32(12)

agent_name :: proc(logo: i32) -> string {
	return logo == 1 ? "Codex" : "Claude"
}

msg_height :: proc(m: ^Mock, msg: ^Msg, col: Column) -> f32 {
	switch msg.kind {
	case .User:
		bw := col.w * 0.8 - 20
		text := msg.text
		if len(msg.mention) > 0 do text = fmt.tprintf("%s %s", msg.mention, msg.text)
		_, h := diri.measure_text_wrapped(text, bw, m.pt, LINE_H)
		return h + 14
	case .Reply:
		_, h := diri.measure_text_wrapped(msg.text, col.w, m.pt, LINE_H)
		return 18 + h
	case .Typing:
		return 18 + LINE_H
	case .Steps, .Children:
		return f32(msg.n) * 20
	case .Event:
		return 18 + f32(msg.n) * 15 + 12
	}
	return 0
}

msg_draw :: proc(m: ^Mock, msg: ^Msg, col: Column, y: f32) {
	th := m.th
	dl := m.dl
	a := msg.a
	yy := y + (1 - a) * 6
	switch msg.kind {
	case .User:
		maxw := col.w * 0.8 - 20
		mention_w: f32 = 0
		if len(msg.mention) > 0 do mention_w = diri.measure_text(msg.mention, m.pt) + 16
		text := msg.text
		full := len(msg.mention) > 0 ? fmt.tprintf("%s %s", msg.mention, msg.text) : text
		nl, th_h := diri.measure_text_wrapped(full, maxw, m.pt, LINE_H)
		tw := nl == 1 ? (mention_w > 0 ? mention_w + 2 + diri.measure_text(text, m.pt) : diri.measure_text(full, m.pt)) : maxw
		br := diri.Rect{col.x + col.w - tw - 20, yy, tw + 20, th_h + 14}
		diri.draw_rect(dl, br, ca(th.hover_fill, a), 11, ca(th.border, a), 1)
		tx := br.x + 10
		if mention_w > 0 {
			draw_mention_token(m, msg.mention, msg.m_logo, tx, yy + 7, a)
			tx += mention_w + 2
			rest := diri.Rect{tx, yy + 7, br.x + br.w - 10 - tx, LINE_H}
			diri.draw_text_centered_y(dl, text, tx, rest, m.pt, ca(th.text, a))
		} else {
			diri.draw_text_wrapped(dl, text, tx, yy + 7, maxw, m.pt, LINE_H, ca(th.text, a))
		}
	case .Reply, .Typing:
		lid := msg.logo
		tint := lid == 1 ? th.text : diri.agent_logo_tint(0, th)
		diri.draw_agent_logo(dl, lid, col.x + 6, yy + 7, 11.5, ca(tint, a))
		diri.draw_text_centered_y(dl, agent_name(lid), col.x + 17, diri.Rect{col.x, yy, col.w, 14}, m.pt - 1, ca(th.text_muted, a))
		if msg.kind == .Reply {
			diri.draw_text_wrapped(dl, msg.text, col.x, yy + 18, col.w, m.pt, LINE_H, ca(th.text, a))
		} else {
			// Three dots taking turns: the agent is writing.
			for k in 0 ..< 3 {
				ph := math.sin(m.elapsed * 6.0 - f32(k) * 0.9) * 0.5 + 0.5
				diri.draw_rect(dl, diri.Rect{col.x + 2 + f32(k) * 9, yy + 18 + 6, 5, 5}, ca(th.text_muted, a * (0.35 + 0.65 * ph)), 2.5)
			}
		}
	case .Steps:
		for i in 0 ..< msg.n {
			ly := yy + f32(i) * 20
			diri.draw_ui_icon(dl, msg.icons[i], col.x + 6, ly + 9, 11, ca(th.text_muted, a))
			diri.draw_text_centered_y(dl, msg.lines[i], col.x + 18, diri.Rect{col.x, ly, col.w, 18}, m.pt - 0.5, ca(th.text_secondary, a))
		}
	case .Children:
		for i in 0 ..< msg.n {
			ly := yy + f32(i) * 20
			_ = diri.draw_status_indicator(dl, msg.status[i], col.x + 6, ly + 9, th, m.elapsed, false, 0.8)
			diri.draw_text_centered_y(dl, msg.lines[i], col.x + 18, diri.Rect{col.x, ly, col.w, 18}, m.pt - 0.5, ca(th.text_secondary, a))
		}
	case .Event:
		h := msg_height(m, msg, col)
		br := diri.Rect{col.x + col.w * 0.2, yy, col.w * 0.8, h}
		diri.draw_rect(dl, br, ca(th.hover_fill, a), 11, ca(th.border, a), 1)
		diri.draw_ui_icon(dl, .Terminal_Square, br.x + 16, yy + 13, 11, ca(th.text_muted, a))
		diri.draw_text_centered_y(dl, msg.text, br.x + 27, diri.Rect{br.x, yy + 5, br.w, 16}, m.pt - 0.5, ca(th.text_secondary, a), .Medium)
		for i in 0 ..< msg.n {
			ly := yy + 24 + f32(i) * 15
			diri.draw_text_ellipsized(dl, msg.lines[i], br.x + 10, diri.Rect{br.x + 10, ly, br.w - 20, 14}, br.w - 20, m.pt - 1.5, ca(i == 0 ? th.text : th.text_secondary, a), .Mono)
		}
	}
}

draw_mention_token :: proc(m: ^Mock, name: string, logo: i32, x, y: f32, a: f32) {
	th := m.th
	w := diri.measure_text(name, m.pt) + 14
	r := diri.Rect{x, y, w, LINE_H}
	tint := logo == 1 ? th.text : diri.agent_logo_tint(0, th)
	diri.draw_rect(m.dl, r, ca(th.active_fill, a), 5)
	diri.draw_agent_logo(m.dl, logo, x + 7, y + LINE_H * 0.5, 9.5, ca(tint, a))
	diri.draw_text_centered_y(m.dl, name[1:], x + 13, r, m.pt, ca(th.text, a))
}

// Lays out messages bottom-anchored: when they outgrow the column, older ones scroll off the top.
// Heights grow with each message's entrance, so the column scrolls as smoothly as items arrive.
mock_chat :: proc(m: ^Mock, c: ^Chat, col: Column) {
	total: f32 = 0
	for i in 0 ..< c.n {
		msg := &c.items[i]
		if msg.a <= 0.001 do continue
		total += (msg_height(m, msg, col) + GAP) * ease_out(msg.a)
	}
	y := col.top + 14
	avail := col.bot - col.top - 14
	if total > avail do y -= total - avail
	old := diri.clip_push(m.dl, diri.Rect{m.sheet.x, col.top, m.sheet.w, col.bot - col.top})
	defer m.dl.clip = old
	for i in 0 ..< c.n {
		msg := &c.items[i]
		if msg.a <= 0.001 do continue
		h := msg_height(m, msg, col)
		msg_draw(m, msg, col, y)
		y += (h + GAP) * ease_out(msg.a)
	}
}

COMPOSER_H :: f32(54)

mock_composer :: proc(m: ^Mock, col: Column, text: string, sending: f32 = 0, logo: i32 = 0) {
	th := m.th
	dl := m.dl
	r := diri.Rect{col.x - 6, m.sheet.y + m.sheet.h - COMPOSER_H - 10, col.w + 12, COMPOSER_H}
	diri.draw_rect(dl, r, ca(th.surfaces[2]), 13, ca(th.border_strong), 1)
	tr := diri.Rect{r.x + 12, r.y + 6, r.w - 24, 18}
	if len(text) == 0 {
		diri.draw_text_centered_y(dl, t(.M_Ask), tr.x, tr, m.pt, ca(th.text_muted))
	} else {
		// "@Name" at the start draws as a token once the name is complete.
		x := tr.x
		rest := text
		if strings.has_prefix(text, "@") {
			sp := strings.index_byte(text, ' ')
			if sp > 0 {
				name := text[:sp]
				draw_mention_token(m, name, name == "@Codex" ? 1 : 0, x, tr.y + 1, 1)
				x += diri.measure_text(name, m.pt) + 18
				rest = text[sp + 1:]
			}
		}
		w := diri.draw_text_centered_y(dl, rest, x, tr, m.pt, ca(th.text))
		// Caret
		if math.mod(m.elapsed, 1.06) < 0.53 do diri.draw_rect(dl, diri.Rect{x + w + 1, tr.y + 3, 1.2, 12}, ca(th.text))
	}
	by := r.y + r.h - 16
	diri.draw_plus_icon(dl, r.x + 16, by, ca(th.text_muted), 3.5)
	tint := logo == 1 ? th.text : diri.agent_logo_tint(0, th)
	diri.draw_agent_logo(dl, logo, r.x + 34, by, 10.5, ca(tint))
	diri.draw_text_centered_y(dl, agent_name(logo), r.x + 43, diri.Rect{r.x, by - 8, r.w, 16}, m.pt - 1, ca(th.text_secondary))
	send := diri.Rect{r.x + r.w - 30, by - 11, 22, 22}
	has := len(text) > 0
	diri.draw_rect(dl, rect_scale(send, 1 - 0.06 * sending), ca(has ? th.primary_bg : th.hover_fill), 11)
	diri.draw_arrow_up_icon(dl, send.x + 11, send.y + 11, ca(has ? th.primary_fg : th.text_muted))
}

rect_scale :: proc(r: diri.Rect, s: f32) -> diri.Rect {
	return diri.rect_scale_center(r, s)
}

// ── Scenes ───────────────────────────────────────────────────────────────────

draw_scene :: proc(m: ^Mock, sc: Scene, tt: f32) {
	mock_frame(m)
	switch sc {
	case .Home:         scene_home(m)
	case .Import:       scene_import(m)
	case .Start:
		if g.choices.start_in == .Terminal {
			scene_terminal(m)
		} else {
			scene_home(m)
		}
	case .Computer_Use: scene_cu(m, tt)
	case .Tag:          scene_tag(m, tt)
	case .Many:         scene_many(m, tt)
	case .Events:       scene_events(m, tt)
	case .Remote:       scene_remote(m, tt)
	}
}

base_thread :: proc(c: ^Chat) {
	chat_add(c, {kind = .User, text = t(.M_User_1), a = 1})
	chat_add(c, {kind = .Reply, logo = 0, text = t(.M_Claude_1), a = 1})
}

scene_home :: proc(m: ^Mock) {
	rs: Rows
	base_rows(&rs, true)
	mock_sidebar(m, &rs)
	mock_header(m, "diri", t(.M_Thread_Title))
	col := mock_column(m, COMPOSER_H)
	c: Chat
	base_thread(&c)
	mock_chat(m, &c, col)
	mock_composer(m, col, "")
}

// What the import would add: real names from this Mac's scan, a few sessions under each.
scene_import :: proc(m: ^Mock) {
	rs: Rows
	p := &g.plan
	// One group per folder, whichever source found it first.
	seen: [16]string
	ns := 0
	is_new :: proc(seen: ^[16]string, ns: ^int, path: string) -> bool {
		for i in 0 ..< ns^ do if seen[i] == path do return false
		if ns^ < len(seen) {
			seen[ns^] = path
			ns^ += 1
		}
		return true
	}
	added := 0
	if g.plan_ready {
		if g.choices.import_on[.Diri1] {
			for pr in p.diri1.projects {
				if added >= 4 do break
				if !is_new(&seen, &ns, pr.path) do continue
				row_add(&rs, {kind = .Group, title = pr.name})
				k := 0
				for s in p.diri1.sessions {
					if k >= 2 do break
					if s.project_source_id != pr.source_id || s.archived do continue
					icon := Row_Icon.Terminal
					#partial switch s.agent {
					case .Claude: icon = .Claude
					case .Codex:  icon = .Codex
					}
					row_add(&rs, {kind = .Session, icon = icon, title = len(s.title) > 0 ? s.title : s.cwd})
					k += 1
				}
				added += 1
			}
		}
		if g.choices.import_on[.Herdr] {
			cur := ""
			for h in p.herdr {
				if added >= 6 do break
				if h.cwd != cur {
					cur = h.cwd
					_ = is_new(&seen, &ns, h.cwd) // herdr panes keep their own group
					row_add(&rs, {kind = .Group, title = len(h.workspace) > 0 ? h.workspace : h.cwd[strings.last_index_byte(h.cwd, '/') + 1:]})
					added += 1
				}
				icon := Row_Icon.Terminal
				title := h.label
				switch h.agent {
				case "claude":
					icon = .Claude
					if len(title) == 0 do title = "Claude"
				case "codex":
					icon = .Codex
					if len(title) == 0 do title = "Codex"
				}
				if len(title) == 0 do title = h.cwd[strings.last_index_byte(h.cwd, '/') + 1:]
				row_add(&rs, {kind = .Session, icon = icon, title = title})
			}
		}
		if g.choices.import_on[.History] && p.history != nil {
			for i in 0 ..< p.history.project_count {
				if added >= 7 do break
				pr := &p.history.projects[i]
				if !is_new(&seen, &ns, diri.project_path(pr)) do continue
				row_add(&rs, {kind = .Group, title = diri.project_name(pr)})
				added += 1
			}
		}
	}
	if rs.n == 0 do base_rows(&rs, false)
	mock_sidebar(m, &rs)
	home_view(m, "", 0, false)
}

// The ⌘T view: a question, the project and machine chips, the composer.
home_view :: proc(m: ^Mock, text: string, sending: f32, remote_chip: bool, chip_host := "", chip_pressed: f32 = 0) -> diri.Rect {
	th := m.th
	s := m.sheet
	col := mock_column(m, COMPOSER_H)
	cy := s.y + s.h * 0.42
	q := t(.M_Help)
	diri.draw_text_center(m.dl, q, diri.Rect{s.x, cy - 12, s.w, 24}, 15, ca(th.text), .Semibold)
	cr := diri.Rect{col.x - 6, cy + 22, col.w + 12, COMPOSER_H}
	// Reuse the bottom composer drawing at this height.
	saved := m.sheet
	m.sheet.h = cr.y + COMPOSER_H + 10 - m.sheet.y
	mock_composer(m, col, text, sending)
	m.sheet = saved
	// Chips above the question.
	chip_y := cy - 46
	proj := "diri"
	pw := diri.measure_text(proj, m.pt - 1) + 36
	host := len(chip_host) > 0 ? chip_host : t(.M_This_Mac)
	hw := diri.measure_text(host, m.pt - 1) + 38
	total := pw + 8 + hw
	x0 := s.x + (s.w - total) * 0.5
	pr := diri.Rect{x0, chip_y, pw, 22}
	hr := diri.Rect{x0 + pw + 8, chip_y, hw, 22}
	diri.draw_rect(m.dl, pr, ca(diri.Color{0, 0, 0, 0}), 11, ca(th.border), 1)
	diri.draw_ui_icon(m.dl, .Folder, pr.x + 12, pr.y + 11, 10.5, ca(th.text_muted))
	diri.draw_text_centered_y(m.dl, proj, pr.x + 21, pr, m.pt - 1, ca(th.text_secondary))
	diri.draw_chevron_down(m.dl, pr.x + pr.w - 9, pr.y + 11, ca(th.text_muted))
	if remote_chip {
		hrr := rect_scale(hr, 1 - 0.03 * chip_pressed)
		diri.draw_rect(m.dl, hrr, ca(chip_pressed > 0 ? th.hover_fill : diri.Color{0, 0, 0, 0}), 11, ca(th.border), 1)
		diri.draw_ui_icon(m.dl, len(chip_host) > 0 ? .Server : .Laptop, hr.x + 12, hr.y + 11, 10.5, ca(th.text_muted))
		diri.draw_text_centered_y(m.dl, host, hr.x + 22, hr, m.pt - 1, ca(th.text_secondary))
		diri.draw_chevron_down(m.dl, hr.x + hr.w - 9, hr.y + 11, ca(th.text_muted))
	}
	return hr
}

scene_terminal :: proc(m: ^Mock) {
	th := m.th
	rs: Rows
	base_rows(&rs, true, .Terminal)
	rs.items[1].title = "claude"
	mock_sidebar(m, &rs)
	mock_header(m, "diri", "claude")
	s := m.sheet
	x := s.x + 16
	y := s.y + SHEET_HDR + 16
	pt := m.pt - 0.5
	lh: f32 = 17
	coral := diri.agent_logo_tint(0, th)
	lines := [?]struct{ mark: string, text: string, mark_col: diri.Color, col: diri.Color }{
		{">", t(.M_User_1), th.text_muted, th.text},
		{"", "", th.text, th.text},
		{"⏺", "Read(auth/callback.ts)", coral, th.text_secondary},
		{"⏺", "Update(auth/callback.ts)", coral, th.text_secondary},
		{"", "  +3 -1", th.status_active, th.status_active},
		{"⏺", t(.M_Claude_1), coral, th.text},
	}
	old := diri.clip_push(m.dl, diri.Rect{s.x, s.y + SHEET_HDR, s.w, s.h - SHEET_HDR})
	defer m.dl.clip = old
	for ln in lines {
		if len(ln.mark) > 0 do diri.draw_text(m.dl, ln.mark, x, y + lh * 0.5 + pt * 0.35, pt, ca(ln.mark_col), .Mono)
		h := diri.draw_text_wrapped(m.dl, ln.text, x + 16, y, s.w - 48, pt, lh, ca(ln.col), .Mono)
		y += max(lh, h)
	}
	// Prompt box at the bottom, as the CLI draws it.
	pr := diri.Rect{x, s.y + s.h - 44, s.w - 32, 28}
	diri.draw_rect(m.dl, pr, ca(diri.Color{0, 0, 0, 0}), 4, ca(th.border_strong), 1)
	diri.draw_text_centered_y(m.dl, ">", pr.x + 10, pr, pt, ca(th.text_muted), .Mono)
	if math.mod(m.elapsed, 1.06) < 0.53 do diri.draw_rect(m.dl, diri.Rect{pr.x + 24, pr.y + 7, 7, 14}, ca(th.text_secondary))
}

// ── Tag another agent ────────────────────────────────────────────────────────

scene_tag :: proc(m: ^Mock, tt: f32) {
	send_at :: f32(2.5)
	rs: Rows
	base_rows(&rs, true)
	// The tagged agent's session nests under this one.
	child := Mock_Row{kind = .Child, icon = .Codex, title = fmt.tprintf("@Codex · %s", t(.M_Tag_Prompt)), a = appear(tt, send_at + 0.25)}
	child.status = tt < 4.7 ? .Working : .Idle
	if tt >= 4.7 do child.meta = "now"
	insert_row(&rs, 2, child)
	mock_sidebar(m, &rs)
	mock_header(m, "diri", t(.M_Thread_Title))
	col := mock_column(m, COMPOSER_H)
	c: Chat
	base_thread(&c)
	chat_add(&c, {kind = .User, mention = "@Codex", m_logo = 1, text = t(.M_Tag_Prompt), a = appear(tt, send_at)})
	if tt >= send_at + 0.35 && tt < 4.7 do chat_add(&c, {kind = .Typing, logo = 1, a = appear(tt, send_at + 0.35)})
	chat_add(&c, {kind = .Reply, logo = 1, text = t(.M_Codex_Reply), a = appear(tt, 4.7)})
	mock_chat(m, &c, col)
	draft := ""
	if tt < send_at do draft = typed(fmt.tprintf("@Codex %s", t(.M_Tag_Prompt)), tt, 0.5, 1.6)
	mock_composer(m, col, draft, tt >= send_at - 0.12 && tt < send_at ? 1 : 0)
}

insert_row :: proc(rs: ^Rows, at: int, r: Mock_Row) {
	if rs.n >= len(rs.items) do return
	for i := rs.n; i > at; i -= 1 do rs.items[i] = rs.items[i - 1]
	rs.items[at] = r
	rs.n += 1
}

// ── One agent, many sessions ─────────────────────────────────────────────────

scene_many :: proc(m: ^Mock, tt: f32) {
	rs: Rows
	row_add(&rs, {kind = .Group, title = "diri"})
	row_add(&rs, {kind = .Session, icon = .Claude, title = t(.M_Row_Dark), selected = true, status = tt < 6.4 ? .Working : .Idle, meta = "now"})
	kids := [3]S{.M_Many_Child_1, .M_Many_Child_2, .M_Many_Child_3}
	done_at := [3]f32{3.7, 4.5, 5.4}
	for k in 0 ..< 3 {
		st := tt < done_at[k] ? diri.Thread_Status.Working : diri.Thread_Status.Completed
		if k == 2 && tt >= done_at[k] do st = .Awaiting_Input
		row_add_a(&rs, {kind = .Child, icon = .Claude, title = t(kids[k]), status = st}, appear(tt, 1.4 + f32(k) * 0.07))
	}
	row_add(&rs, {kind = .Session, icon = .Codex, title = t(.M_Row_Docs), meta = "1h"})
	row_add(&rs, {kind = .Group, title = "website"})
	row_add(&rs, {kind = .Session, icon = .Claude, title = t(.M_Row_Pricing), meta = "1d"})
	mock_sidebar(m, &rs)
	mock_header(m, "diri", t(.M_Row_Dark))
	col := mock_column(m, COMPOSER_H)
	c: Chat
	chat_add(&c, {kind = .User, text = t(.M_Many_Prompt), a = appear(tt, 0.2)})
	chat_add(&c, {kind = .Reply, logo = 0, text = t(.M_Many_Reply_1), a = appear(tt, 0.9)})
	ch := Msg{kind = .Children, n = 3, a = appear(tt, 1.4)}
	for k in 0 ..< 3 {
		ch.lines[k] = t(kids[k])
		ch.status[k] = tt < done_at[k] ? .Working : .Completed
		if k == 2 && tt >= done_at[k] do ch.status[k] = .Awaiting_Input
	}
	chat_add(&c, ch)
	chat_add(&c, {kind = .Reply, logo = 0, text = t(.M_Many_Reply_2), a = appear(tt, 6.4)})
	mock_chat(m, &c, col)
	mock_composer(m, col, "")
}

// ── Events ───────────────────────────────────────────────────────────────────

scene_events :: proc(m: ^Mock, tt: f32) {
	th := m.th
	dl := m.dl
	fire_at :: f32(4.2)
	rs: Rows
	base_rows(&rs, false)
	fired := Mock_Row{kind = .Session, icon = .Claude, title = t(.M_Ev_Fired), status = tt < 6.6 ? .Working : .Idle, meta = "now", a = appear(tt, fire_at), selected = tt >= fire_at + 0.3}
	insert_row(&rs, 1, fired)
	mock_sidebar(m, &rs)

	if tt < fire_at + 0.3 {
		// Settings › Events, adding a Command source.
		mock_header(m, t(.M_Settings), t(.M_Events))
		s := m.sheet
		col := mock_column(m, 0)
		y := col.top + 18
		x := col.x
		lw: f32 = 70
		fw := col.w - lw
		added := tt >= 2.6
		form_a := 1 - ease_out(prog(tt, 2.5, 0.2))
		if form_a > 0.01 {
			fields := [3]S{.M_Ev_Command, .M_Ev_Every, .M_Ev_Starts}
			for f, i in fields {
				fy := y + f32(i) * 34
				diri.draw_text_centered_y(dl, t(f), x, diri.Rect{x, fy, lw, 26}, m.pt, ca(th.text_secondary, form_a))
				fr := diri.Rect{x + lw, fy, fw, 26}
				diri.draw_rect(dl, fr, ca(th.hover_fill, form_a), 7, ca(th.border, form_a), 1)
				switch i {
				case 0:
					cmd := typed("npm test", tt, 0.4, 0.8)
					w := diri.draw_text_centered_y(dl, cmd, fr.x + 9, fr, m.pt, ca(th.text, form_a), .Mono)
					if tt < 1.3 && math.mod(m.elapsed, 1.06) < 0.53 do diri.draw_rect(dl, diri.Rect{fr.x + 10 + w, fr.y + 6, 1.2, 14}, ca(th.text, form_a))
				case 1:
					va := form_a * ease_out(prog(tt, 1.4, 0.2))
					diri.draw_text_centered_y(dl, t(.M_Ev_30m), fr.x + 9, fr, m.pt, ca(th.text, va))
					diri.draw_chevron_down(dl, fr.x + fr.w - 12, fr.y + 13, ca(th.text_muted, form_a))
				case 2:
					va := form_a * ease_out(prog(tt, 1.8, 0.2))
					diri.draw_agent_logo(dl, 0, fr.x + 14, fr.y + 13, 10.5, ca(diri.agent_logo_tint(0, th), va))
					diri.draw_text_centered_y(dl, fmt.tprintf("Claude  %s  diri", t(.M_Ev_In)), fr.x + 24, fr, m.pt, ca(th.text, va))
					diri.draw_chevron_down(dl, fr.x + fr.w - 12, fr.y + 13, ca(th.text_muted, form_a))
				}
			}
			ab := diri.Rect{x + col.w - 62, y + 3 * 34 + 6, 62, 26}
			pressed := tt >= 2.25 && tt < 2.45
			ab = rect_scale(ab, pressed ? 0.97 : 1)
			diri.draw_rect(dl, ab, ca(th.primary_bg, form_a), 13)
			diri.draw_text_center(dl, t(.M_Ev_Add), ab, m.pt, ca(th.primary_fg, form_a))
		}
		if added {
			ra := appear(tt, 2.65)
			ry := y + (1 - ra) * 6
			rr := diri.Rect{x, ry, col.w, 34}
			diri.draw_ui_icon(dl, .Terminal_Square, x + 10, ry + 17, 12, ca(th.text_secondary, ra))
			diri.draw_text_centered_y(dl, t(.M_Ev_Row), x + 24, diri.Rect{x, ry, col.w, 34}, m.pt, ca(th.text, ra))
			rw := diri.measure_text("Claude · diri", m.pt - 1)
			diri.draw_agent_logo(dl, 0, x + col.w - rw - 14, ry + 17, 10, ca(diri.agent_logo_tint(0, th), ra))
			diri.draw_text_centered_y(dl, "Claude · diri", x + col.w - rw - 4, rr, m.pt - 1, ca(th.text_muted, ra))
			diri.draw_rect(dl, diri.Rect{x, ry + 34, col.w, 1}, ca(th.border, ra))
		}
		_ = s
	} else {
		// The session the event started.
		ia := appear(tt, fire_at + 0.3)
		saved := g_alpha
		g_alpha *= ia
		mock_header(m, "diri", t(.M_Ev_Fired))
		col := mock_column(m, COMPOSER_H)
		c: Chat
		ev := Msg{kind = .Event, text = "npm test (exit 1)", n = 2, a = 1}
		ev.lines[0] = "FAIL auth/callback.test.ts"
		ev.lines[1] = "2 failed, 41 passed"
		chat_add(&c, ev)
		if tt < 6.6 {
			chat_add(&c, {kind = .Typing, logo = 0, a = appear(tt, fire_at + 0.7)})
		}
		chat_add(&c, {kind = .Reply, logo = 0, text = t(.M_Ev_Reply), a = appear(tt, 6.6)})
		mock_chat(m, &c, col)
		mock_composer(m, col, "")
		g_alpha = saved
	}
}

// ── Computer use ─────────────────────────────────────────────────────────────

scene_cu :: proc(m: ^Mock, tt: f32) {
	th := m.th
	dl := m.dl
	rs: Rows
	base_rows(&rs, false)
	insert_row(&rs, 1, {kind = .Session, icon = .Claude, title = t(.M_Row_Signup), selected = true, status = tt < 5.6 ? .Working : .Idle, meta = "now"})
	mock_sidebar(m, &rs)
	mock_header(m, "website", t(.M_Row_Signup))
	col := mock_column(m, COMPOSER_H)
	c: Chat
	chat_add(&c, {kind = .User, text = t(.M_Cu_Prompt), a = appear(tt, 0.2)})
	steps := Msg{kind = .Steps, a = appear(tt, 1.0)}
	step_t := [3]f32{1.0, 2.2, 3.5}
	step_s := [3]S{.M_Cu_Step_1, .M_Cu_Step_2, .M_Cu_Step_3}
	step_i := [3]diri.UI_Icon{.Globe_02, .Arrow_Right, .Edit_03}
	for k in 0 ..< 3 {
		if tt >= step_t[k] {
			steps.lines[steps.n] = t(step_s[k])
			steps.icons[steps.n] = step_i[k]
			steps.n += 1
		}
	}
	if steps.n > 0 do chat_add(&c, steps)
	chat_add(&c, {kind = .Reply, logo = 0, text = t(.M_Cu_Reply), a = appear(tt, 5.6)})
	mock_chat(m, &c, col)
	mock_composer(m, col, "")

	// Safari, a separate window on the desktop that the agent is driving.
	wa := ease_out(prog(tt, 0.8, 0.24)) * (1 - ease_out(prog(tt, 5.2, 0.24)))
	if wa <= 0.01 do return
	bw := min(m.r.w * 0.42, 250)
	bh := bw * 0.72
	br := diri.Rect{m.r.x + m.r.w - bw - 18, m.r.y + m.r.h - bh - 18 + (1 - wa) * 8, bw, bh}
	if g.choices.sidebar_right do br.x = m.sheet.x + 18
	saved := g_alpha
	g_alpha *= wa
	defer g_alpha = saved
	diri.draw_shadow(dl, br, 9, 18, 6, ca(diri.Color{0, 0, 0, th.dark ? 0.5 : 0.16}))
	diri.draw_rect(dl, br, ca(diri.Color{1, 1, 1, 1}), 9, ca(diri.Color{0, 0, 0, 0.15}), 1)
	bar := diri.Rect{br.x, br.y, br.w, 24}
	diri.draw_rect(dl, bar, ca(diri.Color{0.94, 0.94, 0.95, 1}), 9)
	diri.draw_rect(dl, diri.Rect{br.x, br.y + 15, br.w, 9}, ca(diri.Color{0.94, 0.94, 0.95, 1}))
	url := diri.Rect{br.x + 50, br.y + 5, br.w - 70, 14}
	diri.draw_rect(dl, url, ca(diri.Color{1, 1, 1, 1}), 4)
	diri.draw_text_center(dl, "localhost:3000/signup", url, 8.5, ca(diri.Color{0.35, 0.35, 0.38, 1}))
	ink := diri.Color{0.1, 0.1, 0.12, 1}
	fx := br.x + 22
	fwid := br.w - 44
	diri.draw_text(dl, t(.M_Signup), fx, br.y + 50, 12, ca(ink), .Semibold)
	diri.draw_text(dl, t(.M_Email), fx, br.y + 70, 9, ca(diri.Color{0.4, 0.4, 0.43, 1}))
	field := diri.Rect{fx, br.y + 76, fwid, 22}
	focus := tt >= 2.3
	diri.draw_rect(dl, field, ca(diri.Color{1, 1, 1, 1}), 5, ca(focus ? diri.Color{0.23, 0.51, 0.96, 1} : diri.Color{0, 0, 0, 0.2}), focus ? 1.5 : 1)
	email := typed("ana@example.com", tt, 3.0, 0.6)
	diri.draw_text_centered_y(dl, email, field.x + 7, field, 9.5, ca(ink))
	btn := diri.Rect{fx, br.y + 108, fwid, 22}
	click := tt >= 4.15 && tt < 4.3
	diri.draw_rect(dl, rect_scale(btn, click ? 0.97 : 1), ca(diri.Color{0.1, 0.1, 0.12, 1}), 5)
	diri.draw_text_center(dl, t(.M_Signup), btn, 9.5, ca(diri.Color{1, 1, 1, 1}))

	// The agent's pointer: travels to the field, then the button (ease-in-out, on-screen motion).
	p0 := [2]f32{br.x + br.w * 0.8, br.y + br.h * 0.25}
	p1 := [2]f32{field.x + 40, field.y + 11}
	p2 := [2]f32{btn.x + btn.w * 0.5, btn.y + 11}
	pos := p0
	if tt >= 1.6 {
		k := ease_in_out(prog(tt, 1.6, 0.6))
		pos = p0 + (p1 - p0) * k
	}
	if tt >= 3.55 {
		k := ease_in_out(prog(tt, 3.55, 0.55))
		pos = p1 + (p2 - p1) * k
	}
	draw_pointer(dl, pos.x, pos.y)
	// A click shows as one ring that widens and fades.
	for at in ([2]f32{2.25, 4.15}) {
		k := prog(tt, at, 0.35)
		if k > 0 && k < 1 {
			rad := 6 + 10 * ease_out(k)
			diri.draw_rect(dl, diri.Rect{pos.x - rad, pos.y - rad, rad * 2, rad * 2}, ca(diri.Color{0, 0, 0, 0}), rad, ca(diri.Color{0.23, 0.51, 0.96, 1 - k}), 1.5)
		}
	}
}

// Arrow pointer from rectangles: a dark wedge with a light edge, readable on white.
draw_pointer :: proc(dl: ^diri.Draw_List, x, y: f32) {
	for i in 0 ..< 12 {
		fi := f32(i)
		w := fi * 0.62 + 1
		diri.draw_rect(dl, diri.Rect{x - 0.8, y + fi - 0.5, w + 1.6, 2}, ca(diri.Color{1, 1, 1, 1}))
	}
	for i in 0 ..< 11 {
		fi := f32(i)
		w := fi * 0.62
		diri.draw_rect(dl, diri.Rect{x, y + fi, max(0.8, w), 1.2}, ca(diri.Color{0.05, 0.05, 0.06, 1}))
	}
}

// ── Remote host ──────────────────────────────────────────────────────────────

scene_remote :: proc(m: ^Mock, tt: f32) {
	th := m.th
	dl := m.dl
	host :: "devbox"
	send_at :: f32(3.6)
	rs: Rows
	base_rows(&rs, false)
	run := Mock_Row{kind = .Session, icon = .Server, title = t(.M_Remote_Title), status = .Working, a = appear(tt, send_at + 0.1), selected = tt >= send_at + 0.1}
	insert_row(&rs, 1, run)
	mock_sidebar(m, &rs)
	if tt < send_at + 0.1 {
		chip_host := tt >= 2.0 ? host : ""
		draft := typed(t(.M_Remote_Prompt), tt, 2.3, 1.0)
		pressed: f32 = (tt >= 0.75 && tt < 0.9) ? 1 : 0
		hr := home_view(m, draft, tt >= send_at - 0.12 ? 1 : 0, true, chip_host, pressed)
		// The machine menu opens from its chip.
		oa := ease_out(prog(tt, 0.9, 0.18)) * (1 - ease_out(prog(tt, 2.0, 0.15)))
		if oa > 0.01 {
			mw: f32 = 150
			mr := diri.Rect{hr.x, hr.y + hr.h + 6, mw, 4 + 22 * 4 + 4}
			sc := 0.97 + 0.03 * oa
			mr2 := diri.Rect{mr.x, mr.y, mr.w * sc, mr.h * sc}
			saved := g_alpha
			g_alpha *= oa
			diri.draw_surface(dl, mr2, 3, 9, th, 2)
			ix := mr2.x + 6
			iy := mr2.y + 4
			diri.draw_text_centered_y(dl, t(.M_Run_On), ix + 6, diri.Rect{ix, iy, mw, 22}, m.pt - 1.5, ca(th.text_muted))
			items := [3]struct{ icon: diri.UI_Icon, label: string }{{.Laptop, t(.M_This_Mac)}, {.Server, host}, {.Plus, t(.M_Connect_Host)}}
			for it, i in items {
				ry := iy + 22 * f32(i + 1)
				rr := diri.Rect{ix, ry, mr2.w - 12, 22}
				if i == 1 && tt >= 1.5 do diri.draw_rect(dl, rr, ca(th.hover_fill), 6)
				diri.draw_ui_icon(dl, it.icon, rr.x + 12, ry + 11, 10.5, ca(th.text_secondary))
				diri.draw_text_centered_y(dl, it.label, rr.x + 24, rr, m.pt - 1, ca(th.text))
				if i == 0 do diri.draw_check_icon(dl, rr.x + rr.w - 12, ry + 11, ca(th.text_muted))
			}
			g_alpha = saved
		}
		return
	}
	ia := appear(tt, send_at + 0.1)
	saved := g_alpha
	g_alpha *= ia
	mock_header(m, "diri", t(.M_Remote_Title))
	// Where it runs, on the header's right.
	hw := diri.measure_text(host, m.pt - 1)
	hx := m.sheet.x + m.sheet.w - hw - 18
	diri.draw_ui_icon(dl, .Server, hx - 9, m.sheet.y + SHEET_HDR * 0.5, 10.5, ca(th.text_muted))
	diri.draw_text_centered_y(dl, host, hx, diri.Rect{hx, m.sheet.y, hw, SHEET_HDR}, m.pt - 1, ca(th.text_muted))
	col := mock_column(m, COMPOSER_H)
	c: Chat
	chat_add(&c, {kind = .User, text = t(.M_Remote_Prompt), a = 1})
	steps := Msg{kind = .Steps, a = appear(tt, send_at + 0.7), n = 1}
	steps.lines[0] = "npm test"
	steps.icons[0] = .Terminal_Square
	chat_add(&c, steps)
	chat_add(&c, {kind = .Typing, logo = 0, a = appear(tt, send_at + 1.0)})
	mock_chat(m, &c, col)
	mock_composer(m, col, "")
	g_alpha = saved
}
