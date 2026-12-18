package diri

import "core:fmt"
import "core:math"
import "core:strings"

// The mini Diri: one small window drawn with Diri Odin's own primitives (theme, surfaces, text,
// icons, agent logos, status indicators, segmented controls). Each scene is scripted state as a
// pure function of the scene clock `t`, so a frame at any time can be rendered headlessly and
// the loop restarts exactly. Settings chosen on the page (theme, sidebar side, density,
// language, chat or terminal) restyle it live.

Wl_Scene :: enum u8 {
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
WL_SCENE_LEN := [Wl_Scene]f32{
	.Home = 0, .Import = 0, .Start = 0,
	.Computer_Use = 8.2, .Tag = 7.6, .Many = 8.2, .Events = 8.6, .Remote = 8.0,
}
WL_SCENE_HOLD :: f32(2.2)

// Moments worth showing as stills (reduce motion steps through these, frame strips use them).
WL_SCENE_KEYS := [Wl_Scene][4]f32{
	.Home = {0, 0, 0, 0}, .Import = {0, 0, 0, 0}, .Start = {0, 0, 0, 0},
	.Computer_Use = {0.4, 1.9, 3.6, 5.6},
	.Tag = {0.3, 1.9, 3.4, 5.2},
	.Many = {0.5, 1.9, 4.8, 7.0},
	.Events = {2.3, 2.9, 4.9, 8.0},
	.Remote = {1.0, 1.8, 3.1, 7.0},
}

// When each demo lands its moment: the reply arrives, the form is sent, the event fires.
WL_SCENE_TICK := [Wl_Scene]f32{
	.Home = 0, .Import = 0, .Start = 0,
	.Computer_Use = 3.6,
	.Tag = 4.7,
	.Many = 4.8,
	.Events = 2.9,
	.Remote = 3.1,
}

// ── Motion helpers ───────────────────────────────────────────────────────────

wl_ease_out :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return 1 - (1 - c) * (1 - c) * (1 - c)
}

wl_ease_in_out :: proc(x: f32) -> f32 {
	c := clamp(x, 0, 1)
	return c < 0.5 ? 4 * c * c * c : 1 - math.pow(-2 * c + 2, 3) / 2
}

wl_prog :: proc(t, start, dur: f32) -> f32 {
	if dur <= 0 do return t >= start ? 1 : 0
	return clamp((t - start) / dur, 0, 1)
}

// Entrance: 240 ms ease-out from 6 pt below, opacity with it.
wl_appear :: proc(t, at: f32) -> f32 {
	return wl_ease_out(wl_prog(t, at, 0.24))
}

// Scene-wide alpha (crossfade between scenes) applied by every mock colour.
wl_g_alpha: f32 = 1

wl_ca :: #force_inline proc(c: Color, a: f32 = 1) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a * wl_g_alpha}
}

// Prefix of `s` with `n` runes (typing).
wl_rune_prefix :: proc(s: string, n: int) -> string {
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

wl_typed :: proc(s: string, t, start, dur: f32) -> string {
	n := rune_count(s)
	return wl_rune_prefix(s, int(f32(n) * wl_prog(t, start, dur) + 0.0001))
}

// ── Mock frame ───────────────────────────────────────────────────────────────

Wl_Mock :: struct {
	dl:      ^Draw_List,
	th:      ^Theme,
	r:       Rect, // the window
	side:    Rect, // sidebar column
	sheet:   Rect, // the inset content sheet
	compact: bool,
	row_h:   f32,
	pt:      f32,
	elapsed: f32, // wall clock for spinners
}

wl_mock_make :: proc(dl: ^Draw_List, th: ^Theme, r: Rect, elapsed: f32) -> Wl_Mock {
	m := Wl_Mock{dl = dl, th = th, r = r, elapsed = elapsed}
	m.compact = wl.choices.compact
	m.row_h = m.compact ? 21 : 25
	m.pt = m.compact ? 11 : 11.5
	sw := math.round(r.w * 0.31)
	inset: f32 = 6
	if wl.choices.sidebar_right {
		m.side = Rect{r.x + r.w - sw, r.y, sw, r.h}
		m.sheet = Rect{r.x + inset, r.y + inset, r.w - sw - inset, r.h - inset * 2}
	} else {
		m.side = Rect{r.x, r.y, sw, r.h}
		m.sheet = Rect{r.x + sw, r.y + inset, r.w - sw - inset, r.h - inset * 2}
	}
	return m
}

wl_mock_frame :: proc(m: ^Wl_Mock) {
	th := m.th
	wl_frame := Color{th.surfaces[0][0], th.surfaces[0][1], th.surfaces[0][2], 1}
	draw_surface(m.dl, m.r, 0, 12, th, 2)
	draw_rect(m.dl, m.r, wl_frame, 12, th.border, 1)
	// Window controls stay top-left; with the sidebar on the right they sit on the sheet.
	if !wl.choices.sidebar_right do wl_mock_dots(m)
	draw_surface(m.dl, m.sheet, 1, 10, th, 0)
	if wl.choices.sidebar_right do wl_mock_dots(m)
}

wl_mock_dots :: proc(m: ^Wl_Mock) {
	for i in 0 ..< 3 {
		cx := m.r.x + 14 + f32(i) * 13
		draw_rect(m.dl, Rect{cx - 3.5, m.r.y + 12, 7, 7}, wl_ca(m.th.text_muted, 0.35), 3.5)
	}
}

// ── Sidebar ──────────────────────────────────────────────────────────────────

Wl_Row_Kind :: enum u8 {
	Group,
	Session,
	Child,
}

Wl_Row_Icon :: enum u8 {
	None,
	Claude,
	Codex,
	Terminal,
	Server,
}

Wl_Mock_Row :: struct {
	kind:     Wl_Row_Kind,
	icon:     Wl_Row_Icon,
	title:    string,
	meta:     string,
	status:   Thread_Status,
	selected: bool,
	a:        f32, // appear progress
}

Wl_Rows :: struct {
	items: [24]Wl_Mock_Row,
	n:     int,
}

wl_row_add :: proc(rs: ^Wl_Rows, r: Wl_Mock_Row) {
	if rs.n >= len(rs.items) do return
	rr := r
	if rr.a == 0 do rr.a = 1
	rs.items[rs.n] = rr
	rs.n += 1
}

// For rows that animate in: `a` may be 0 (not yet shown).
wl_row_add_a :: proc(rs: ^Wl_Rows, r: Wl_Mock_Row, a: f32) {
	if rs.n >= len(rs.items) do return
	rs.items[rs.n] = r
	rs.items[rs.n].a = a
	rs.n += 1
}

wl_draw_row_icon :: proc(m: ^Wl_Mock, icon: Wl_Row_Icon, cx, cy: f32, a: f32) {
	th := m.th
	sz: f32 = m.compact ? 11 : 12
	switch icon {
	case .None:
	case .Claude:   draw_agent_logo(m.dl, .Claude, cx, cy, sz, wl_ca(agent_logo_tint(.Claude, th), a))
	case .Codex:    draw_agent_logo(m.dl, .Codex, cx, cy, sz, wl_ca(th.text, a))
	case .Terminal: draw_ui_icon(m.dl, .Terminal_Square, cx, cy, sz, wl_ca(th.text_secondary, a))
	case .Server:   draw_ui_icon(m.dl, .Server, cx, cy, sz, wl_ca(th.text_secondary, a))
	}
}

wl_mock_sidebar :: proc(m: ^Wl_Mock, rs: ^Wl_Rows) {
	th := m.th
	dl := m.dl
	s := m.side
	x := s.x + 10
	w := s.w - 20
	y := s.y + 34
	old := clip_push(dl, Rect{s.x, s.y, s.w, s.h})
	defer dl.clip = old

	// Search and New, as in the app.
	draw_search_icon(dl, x + 8, y + m.row_h * 0.5, wl_ca(th.text_muted))
	draw_text_centered_y(dl, wl_t(.M_Search), x + 20, Rect{x, y, w, m.row_h}, m.pt, wl_ca(th.text_muted))
	y += m.row_h
	draw_plus_icon(dl, x + 8, y + m.row_h * 0.5, wl_ca(th.text_muted), 3.5)
	draw_text_centered_y(dl, wl_t(.M_New), x + 20, Rect{x, y, w, m.row_h}, m.pt, wl_ca(th.text_secondary))
	y += m.row_h + 8

	for i in 0 ..< rs.n {
		r := &rs.items[i]
		e := r.a
		h := m.row_h * e
		if r.kind == .Group {
			h = (m.row_h + 4) * e
			if e <= 0.01 do continue
			gy := y + 4
			// A project with no session open (the new-session view) is the selected row itself.
			if r.selected do draw_rect(dl, Rect{x, gy, w, m.row_h - 1}, wl_ca(th.active_fill, e), (m.row_h - 1) * 0.5)
			draw_ui_icon(dl, .Folder, x + 8.5, gy + m.row_h * 0.5, 12, wl_ca(r.selected ? th.text_secondary : th.text_muted, e))
			draw_text_ellipsized(dl, r.title, x + 20, Rect{x + 20, gy, w - 24, m.row_h}, w - 28, m.pt, wl_ca(th.text, e), .Medium)
			y += h
			continue
		}
		if e <= 0.01 do continue
		ry := y + (1 - e) * 4
		rr := Rect{x, ry, w, m.row_h - 1}
		if r.selected do draw_rect(dl, rr, wl_ca(th.active_fill, e), rr.h * 0.5)
		ix := x + 9
		tx := x + 20
		if r.kind == .Child {
			// Child sessions hang off their parent with a quiet rail.
			draw_rect(dl, Rect{x + 9, ry - 1, 1, m.row_h * 0.5 + 1}, wl_ca(th.border_strong, e))
			draw_rect(dl, Rect{x + 9, ry + m.row_h * 0.5, 6, 1}, wl_ca(th.border_strong, e))
			ix = x + 22
			tx = x + 31
		}
		wl_draw_row_icon(m, r.icon, ix, ry + m.row_h * 0.5, e)
		right := x + w - 8
		if r.status == .Working || r.status == .Awaiting_Input || r.status == .Completed {
			_ = draw_status_indicator(dl, r.status, right - 3, ry + m.row_h * 0.5, th, f64(m.elapsed), false, 0.85)
			right -= 14
		} else if len(r.meta) > 0 {
			mw := measure_text(r.meta, m.pt - 1)
			draw_text_centered_y(dl, r.meta, right - mw, Rect{right - mw, ry, mw, m.row_h}, m.pt - 1, wl_ca(th.text_muted, e))
			right -= mw + 8
		}
		col := r.selected ? th.text : th.text_secondary
		draw_text_ellipsized(dl, r.title, tx, Rect{tx, ry, max(10, right - tx), m.row_h}, max(10, right - tx), m.pt, wl_ca(col, e))
		y += h
	}
}

// The rows every scene starts from.
wl_base_rows :: proc(rs: ^Wl_Rows, selected_first: bool, first_icon := Wl_Row_Icon.Claude) {
	// Demo projects only: the preview never shows anything from this Mac.
	wl_row_add(rs, {kind = .Group, title = WL_DEMO_PROJECT})
	wl_row_add(rs, {kind = .Session, icon = first_icon, title = wl_t(.M_Thread_Title), selected = selected_first, meta = "2m"})
	wl_row_add(rs, {kind = .Session, icon = .Terminal, title = "npm run dev", meta = "3h"})
	wl_row_add(rs, {kind = .Session, icon = .Claude, title = wl_t(.M_Row_Pricing), meta = "1d"})
	wl_row_add(rs, {kind = .Group, title = "api"})
	wl_row_add(rs, {kind = .Session, icon = .Codex, title = wl_t(.M_Row_Docs), meta = "1h"})
	wl_row_add(rs, {kind = .Group, title = "mobile"})
	wl_row_add(rs, {kind = .Session, icon = .Claude, title = wl_t(.M_Row_Mobile), meta = "2d"})
}

WL_DEMO_PROJECT :: "website"

// ── Sheet: header, chat, composer ────────────────────────────────────────────

WL_SHEET_HDR :: f32(30)

wl_mock_header :: proc(m: ^Wl_Mock, project, title: string, a: f32 = 1) {
	th := m.th
	s := m.sheet
	x := s.x + 14 + (wl.choices.sidebar_right ? 40 : 0)
	r := Rect{x, s.y, s.x + s.w - 14 - x, WL_SHEET_HDR}
	if len(title) == 0 do return
	pw := measure_text(project, m.pt)
	draw_text_centered_y(m.dl, project, x, r, m.pt, wl_ca(th.text_muted, a))
	draw_text_centered_y(m.dl, "/", x + pw + 6, r, m.pt, wl_ca(th.text_muted, a))
	draw_text_ellipsized(m.dl, title, x + pw + 16, r, r.w - pw - 20, m.pt, wl_ca(th.text, a))
	draw_rect(m.dl, Rect{s.x, s.y + WL_SHEET_HDR, s.w, 1}, wl_ca(th.border, a))
}

Wl_Column :: struct {
	x, w:     f32,
	top, bot: f32, // visible band
}

wl_mock_column :: proc(m: ^Wl_Mock, composer_h: f32) -> Wl_Column {
	s := m.sheet
	w := min(s.w - 32, 400)
	return Wl_Column{x = s.x + (s.w - w) * 0.5, w = w, top = s.y + WL_SHEET_HDR + 1, bot = s.y + s.h - composer_h - 14}
}

Wl_Msg_Kind :: enum u8 {
	User,
	Reply,
	Typing,
	Steps,
	Children,
	Event,
}

Wl_Msg :: struct {
	kind:    Wl_Msg_Kind,
	logo:    Logo_Kind, // .Claude, .Codex
	text:    string,
	mention: string, // User: a leading @name drawn as a token
	m_logo:  Logo_Kind,
	lines:   [4]string,
	icons:   [4]UI_Icon,
	status:  [4]Thread_Status,
	n:       int,
	a:       f32,
}

Chat :: struct {
	items: [10]Wl_Msg,
	n:     int,
}

wl_chat_add :: proc(c: ^Chat, msg: Wl_Msg) {
	if c.n >= len(c.items) do return
	mm := msg
	c.items[c.n] = mm
	c.n += 1
}

WL_LINE_H :: f32(16)
WL_GAP :: f32(12)

wl_agent_name :: proc(logo: Logo_Kind) -> string {
	return logo == .Codex ? "Codex" : "Claude"
}

wl_msg_height :: proc(m: ^Wl_Mock, msg: ^Wl_Msg, col: Wl_Column) -> f32 {
	switch msg.kind {
	case .User:
		bw := col.w * 0.8 - 20
		text := msg.text
		if len(msg.mention) > 0 do text = fmt.tprintf("%s %s", msg.mention, msg.text)
		_, h := measure_text_wrapped(text, bw, m.pt, WL_LINE_H)
		return h + 14
	case .Reply:
		_, h := measure_text_wrapped(msg.text, col.w, m.pt, WL_LINE_H)
		return 18 + h
	case .Typing:
		return 18 + WL_LINE_H
	case .Steps, .Children:
		return f32(msg.n) * 20
	case .Event:
		return 18 + f32(msg.n) * 15 + 12
	}
	return 0
}

wl_msg_draw :: proc(m: ^Wl_Mock, msg: ^Wl_Msg, col: Wl_Column, y: f32) {
	th := m.th
	dl := m.dl
	a := msg.a
	yy := y + (1 - a) * 6
	switch msg.kind {
	case .User:
		maxw := col.w * 0.8 - 20
		mention_w: f32 = 0
		if len(msg.mention) > 0 do mention_w = measure_text(msg.mention, m.pt) + 16
		text := msg.text
		full := len(msg.mention) > 0 ? fmt.tprintf("%s %s", msg.mention, msg.text) : text
		nl, th_h := measure_text_wrapped(full, maxw, m.pt, WL_LINE_H)
		tw := nl == 1 ? (mention_w > 0 ? mention_w + 2 + measure_text(text, m.pt) : measure_text(full, m.pt)) : maxw
		br := Rect{col.x + col.w - tw - 20, yy, tw + 20, th_h + 14}
		draw_rect(dl, br, wl_ca(th.hover_fill, a), 11, wl_ca(th.border, a), 1)
		tx := br.x + 10
		if mention_w > 0 {
			wl_draw_mention_token(m, msg.mention, msg.m_logo, tx, yy + 7, a)
			tx += mention_w + 2
			rest := Rect{tx, yy + 7, br.x + br.w - 10 - tx, WL_LINE_H}
			draw_text_centered_y(dl, text, tx, rest, m.pt, wl_ca(th.text, a))
		} else {
			draw_text_wrapped(dl, text, tx, yy + 7, maxw, m.pt, WL_LINE_H, wl_ca(th.text, a))
		}
	case .Reply, .Typing:
		lid := msg.logo
		tint := lid == .Codex ? th.text : agent_logo_tint(.Claude, th)
		draw_agent_logo(dl, lid, col.x + 6, yy + 7, 11.5, wl_ca(tint, a))
		draw_text_centered_y(dl, wl_agent_name(lid), col.x + 17, Rect{col.x, yy, col.w, 14}, m.pt - 1, wl_ca(th.text_muted, a))
		if msg.kind == .Reply {
			draw_text_wrapped(dl, msg.text, col.x, yy + 18, col.w, m.pt, WL_LINE_H, wl_ca(th.text, a))
		} else {
			// Three dots taking turns: the agent is writing.
			for k in 0 ..< 3 {
				ph := math.sin(m.elapsed * 6.0 - f32(k) * 0.9) * 0.5 + 0.5
				draw_rect(dl, Rect{col.x + 2 + f32(k) * 9, yy + 18 + 6, 5, 5}, wl_ca(th.text_muted, a * (0.35 + 0.65 * ph)), 2.5)
			}
		}
	case .Steps:
		for i in 0 ..< msg.n {
			ly := yy + f32(i) * 20
			draw_ui_icon(dl, msg.icons[i], col.x + 6, ly + 9, 11, wl_ca(th.text_muted, a))
			draw_text_centered_y(dl, msg.lines[i], col.x + 18, Rect{col.x, ly, col.w, 18}, m.pt - 0.5, wl_ca(th.text_secondary, a))
		}
	case .Children:
		for i in 0 ..< msg.n {
			ly := yy + f32(i) * 20
			_ = draw_status_indicator(dl, msg.status[i], col.x + 6, ly + 9, th, f64(m.elapsed), false, 0.8)
			draw_text_centered_y(dl, msg.lines[i], col.x + 18, Rect{col.x, ly, col.w, 18}, m.pt - 0.5, wl_ca(th.text_secondary, a))
		}
	case .Event:
		h := wl_msg_height(m, msg, col)
		br := Rect{col.x + col.w * 0.2, yy, col.w * 0.8, h}
		draw_rect(dl, br, wl_ca(th.hover_fill, a), 11, wl_ca(th.border, a), 1)
		draw_ui_icon(dl, .Terminal_Square, br.x + 16, yy + 13, 11, wl_ca(th.text_muted, a))
		draw_text_centered_y(dl, msg.text, br.x + 27, Rect{br.x, yy + 5, br.w, 16}, m.pt - 0.5, wl_ca(th.text_secondary, a), .Medium)
		for i in 0 ..< msg.n {
			ly := yy + 24 + f32(i) * 15
			draw_text_ellipsized(dl, msg.lines[i], br.x + 10, Rect{br.x + 10, ly, br.w - 20, 14}, br.w - 20, m.pt - 1.5, wl_ca(i == 0 ? th.text : th.text_secondary, a), .Mono)
		}
	}
}

wl_draw_mention_token :: proc(m: ^Wl_Mock, name: string, logo: Logo_Kind, x, y: f32, a: f32) {
	th := m.th
	w := measure_text(name, m.pt) + 14
	r := Rect{x, y, w, WL_LINE_H}
	tint := logo == .Codex ? th.text : agent_logo_tint(.Claude, th)
	draw_rect(m.dl, r, wl_ca(th.active_fill, a), 5)
	draw_agent_logo(m.dl, logo, x + 7, y + WL_LINE_H * 0.5, 9.5, wl_ca(tint, a))
	draw_text_centered_y(m.dl, name[1:], x + 13, r, m.pt, wl_ca(th.text, a))
}

// Lays out messages bottom-anchored: when they outgrow the column, older ones scroll off the top.
// Heights grow with each message's entrance, so the column scrolls as smoothly as items arrive.
wl_mock_chat :: proc(m: ^Wl_Mock, c: ^Chat, col: Wl_Column) {
	total: f32 = 0
	for i in 0 ..< c.n {
		msg := &c.items[i]
		if msg.a <= 0.001 do continue
		total += (wl_msg_height(m, msg, col) + WL_GAP) * wl_ease_out(msg.a)
	}
	y := col.top + 14
	avail := col.bot - col.top - 14
	if total > avail do y -= total - avail
	old := clip_push(m.dl, Rect{m.sheet.x, col.top, m.sheet.w, col.bot - col.top})
	defer m.dl.clip = old
	for i in 0 ..< c.n {
		msg := &c.items[i]
		if msg.a <= 0.001 do continue
		h := wl_msg_height(m, msg, col)
		wl_msg_draw(m, msg, col, y)
		y += (h + WL_GAP) * wl_ease_out(msg.a)
	}
}

WL_COMPOSER_H :: f32(54)

wl_mock_composer :: proc(m: ^Wl_Mock, col: Wl_Column, text: string, sending: f32 = 0, logo: Logo_Kind = .Claude) {
	th := m.th
	dl := m.dl
	r := Rect{col.x - 6, m.sheet.y + m.sheet.h - WL_COMPOSER_H - 10, col.w + 12, WL_COMPOSER_H}
	draw_rect(dl, r, wl_ca(th.surfaces[2]), 13, wl_ca(th.border_strong), 1)
	tr := Rect{r.x + 12, r.y + 6, r.w - 24, 18}
	if len(text) == 0 {
		draw_text_centered_y(dl, wl_t(.M_Ask), tr.x, tr, m.pt, wl_ca(th.text_muted))
	} else {
		// "@Name" at the start draws as a token once the name is complete.
		x := tr.x
		rest := text
		if strings.has_prefix(text, "@") {
			sp := strings.index_byte(text, ' ')
			if sp > 0 {
				name := text[:sp]
				wl_draw_mention_token(m, name, name == "@Codex" ? .Codex : .Claude, x, tr.y + 1, 1)
				x += measure_text(name, m.pt) + 18
				rest = text[sp + 1:]
			}
		}
		w := draw_text_centered_y(dl, rest, x, tr, m.pt, wl_ca(th.text))
		// Caret
		if math.mod(m.elapsed, 1.06) < 0.53 do draw_rect(dl, Rect{x + w + 1, tr.y + 3, 1.2, 12}, wl_ca(th.text))
	}
	by := r.y + r.h - 16
	draw_plus_icon(dl, r.x + 16, by, wl_ca(th.text_muted), 3.5)
	tint := logo == .Codex ? th.text : agent_logo_tint(.Claude, th)
	draw_agent_logo(dl, logo, r.x + 34, by, 10.5, wl_ca(tint))
	draw_text_centered_y(dl, wl_agent_name(logo), r.x + 43, Rect{r.x, by - 8, r.w, 16}, m.pt - 1, wl_ca(th.text_secondary))
	send := Rect{r.x + r.w - 30, by - 11, 22, 22}
	has := len(text) > 0
	draw_rect(dl, wl_rect_scale(send, 1 - 0.06 * sending), wl_ca(has ? th.primary_bg : th.hover_fill), 11)
	draw_arrow_up_icon(dl, send.x + 11, send.y + 11, wl_ca(has ? th.primary_fg : th.text_muted))
}

wl_rect_scale :: proc(r: Rect, s: f32) -> Rect {
	return rect_scale_center(r, s)
}

// ── Scenes ───────────────────────────────────────────────────────────────────

wl_draw_scene :: proc(m: ^Wl_Mock, sc: Wl_Scene, tt: f32) {
	wl_mock_frame(m)
	switch sc {
	case .Home:         wl_scene_home(m)
	case .Import:       wl_scene_import(m, tt)
	case .Start:
		if wl.choices.start_in == .Terminal {
			wl_scene_terminal(m)
		} else {
			wl_scene_home(m)
		}
	case .Computer_Use: wl_scene_cu(m, tt)
	case .Tag:          wl_scene_tag(m, tt)
	case .Many:         wl_scene_many(m, tt)
	case .Events:       wl_scene_events(m, tt)
	case .Remote:       wl_scene_remote(m, tt)
	}
}

wl_base_thread :: proc(c: ^Chat) {
	wl_chat_add(c, {kind = .User, text = wl_t(.M_User_1), a = 1})
	wl_chat_add(c, {kind = .Reply, logo = .Claude, text = wl_t(.M_Claude_1), a = 1})
}

wl_scene_home :: proc(m: ^Wl_Mock) {
	rs: Wl_Rows
	wl_base_rows(&rs, true)
	wl_mock_sidebar(m, &rs)
	wl_mock_header(m, WL_DEMO_PROJECT, wl_t(.M_Thread_Title))
	col := wl_mock_column(m, WL_COMPOSER_H)
	c: Chat
	wl_base_thread(&c)
	wl_mock_chat(m, &c, col)
	wl_mock_composer(m, col, "")
}

// What importing adds, acted out with demo projects: each checked source brings a project in.
// The counts on the page are this Mac's; the preview never shows its names.
wl_scene_import :: proc(m: ^Wl_Mock, tt: f32) {
	rs: Wl_Rows
	wl_row_add(&rs, {kind = .Group, title = WL_DEMO_PROJECT, selected = true})
	wl_row_add(&rs, {kind = .Session, icon = .Claude, title = wl_t(.M_Thread_Title), meta = "2m"})
	wl_row_add(&rs, {kind = .Session, icon = .Terminal, title = "npm run dev", meta = "3h"})
	found := wl.plan_ready && wl_plan_any(&wl.plan)
	on := wl.choices.import_on
	k := 0
	add :: proc(rs: ^Wl_Rows, src_on: bool, k: ^int, tt: f32, group: string, icon: Wl_Row_Icon, title: string, meta: string) {
		a := src_on ? wl_appear(tt, 0.25 + f32(k^) * 0.12) : f32(0)
		wl_row_add_a(rs, {kind = .Group, title = group}, a)
		wl_row_add_a(rs, {kind = .Session, icon = icon, title = title, meta = meta}, a)
		if src_on do k^ += 1
	}
	if found {
		add(&rs, on[.Diri1] && wl_plan_found(&wl.plan, .Diri1), &k, tt, "api", .Codex, wl_t(.M_Row_Docs), "1h")
		add(&rs, on[.History] && wl_plan_found(&wl.plan, .History), &k, tt, "mobile", .Claude, wl_t(.M_Row_Mobile), "2d")
		add(&rs, on[.Herdr] && wl_plan_found(&wl.plan, .Herdr), &k, tt, "docs", .Terminal, "npm run docs", "4d")
		add(&rs, on[.Rex] && wl_plan_found(&wl.plan, .Rex), &k, tt, "worker", .Claude, wl_t(.M_Row_Rex), "5m")
	}
	wl_mock_sidebar(m, &rs)
	wl_home_view(m, "", 0, false)
}

// The ⌘T view: a question, the project and machine chips, the composer.
wl_home_view :: proc(m: ^Wl_Mock, text: string, sending: f32, remote_chip: bool, chip_host := "", chip_pressed: f32 = 0) -> Rect {
	th := m.th
	s := m.sheet
	col := wl_mock_column(m, WL_COMPOSER_H)
	cy := s.y + s.h * 0.42
	q := wl_t(.M_Help)
	draw_text_center(m.dl, q, Rect{s.x, cy - 12, s.w, 24}, 15, wl_ca(th.text), .Semibold)
	cr := Rect{col.x - 6, cy + 22, col.w + 12, WL_COMPOSER_H}
	// Reuse the bottom composer drawing at this height.
	saved := m.sheet
	m.sheet.h = cr.y + WL_COMPOSER_H + 10 - m.sheet.y
	wl_mock_composer(m, col, text, sending)
	m.sheet = saved
	// Chips above the question.
	chip_y := cy - 46
	proj := WL_DEMO_PROJECT
	pw := measure_text(proj, m.pt - 1) + 36
	host := len(chip_host) > 0 ? chip_host : wl_t(.M_This_Mac)
	hw := measure_text(host, m.pt - 1) + 38
	total := pw + 8 + hw
	x0 := s.x + (s.w - total) * 0.5
	pr := Rect{x0, chip_y, pw, 22}
	hr := Rect{x0 + pw + 8, chip_y, hw, 22}
	draw_rect(m.dl, pr, wl_ca(Color{0, 0, 0, 0}), 11, wl_ca(th.border), 1)
	draw_ui_icon(m.dl, .Folder, pr.x + 12, pr.y + 11, 10.5, wl_ca(th.text_muted))
	draw_text_centered_y(m.dl, proj, pr.x + 21, pr, m.pt - 1, wl_ca(th.text_secondary))
	draw_chevron_down(m.dl, pr.x + pr.w - 9, pr.y + 11, wl_ca(th.text_muted))
	if remote_chip {
		hrr := wl_rect_scale(hr, 1 - 0.03 * chip_pressed)
		draw_rect(m.dl, hrr, wl_ca(chip_pressed > 0 ? th.hover_fill : Color{0, 0, 0, 0}), 11, wl_ca(th.border), 1)
		draw_ui_icon(m.dl, len(chip_host) > 0 ? .Server : .Laptop, hr.x + 12, hr.y + 11, 10.5, wl_ca(th.text_muted))
		draw_text_centered_y(m.dl, host, hr.x + 22, hr, m.pt - 1, wl_ca(th.text_secondary))
		draw_chevron_down(m.dl, hr.x + hr.w - 9, hr.y + 11, wl_ca(th.text_muted))
	}
	return hr
}

wl_scene_terminal :: proc(m: ^Wl_Mock) {
	th := m.th
	rs: Wl_Rows
	wl_base_rows(&rs, true, .Terminal)
	rs.items[1].title = "claude"
	wl_mock_sidebar(m, &rs)
	wl_mock_header(m, WL_DEMO_PROJECT, "claude")
	s := m.sheet
	x := s.x + 16
	y := s.y + WL_SHEET_HDR + 16
	pt := m.pt - 0.5
	lh: f32 = 17
	coral := agent_logo_tint(.Claude, th)
	lines := [?]struct{ mark: string, text: string, mark_col: Color, col: Color }{
		{">", wl_t(.M_User_1), th.text_muted, th.text},
		{"", "", th.text, th.text},
		{"⏺", "Read(auth/callback.ts)", coral, th.text_secondary},
		{"⏺", "Update(auth/callback.ts)", coral, th.text_secondary},
		{"", "  +3 -1", th.status_active, th.status_active},
		{"⏺", wl_t(.M_Claude_1), coral, th.text},
	}
	old := clip_push(m.dl, Rect{s.x, s.y + WL_SHEET_HDR, s.w, s.h - WL_SHEET_HDR})
	defer m.dl.clip = old
	for ln in lines {
		if len(ln.mark) > 0 do draw_text(m.dl, ln.mark, x, y + lh * 0.5 + pt * 0.35, pt, wl_ca(ln.mark_col), .Mono)
		h := draw_text_wrapped(m.dl, ln.text, x + 16, y, s.w - 48, pt, lh, wl_ca(ln.col), .Mono)
		y += max(lh, h)
	}
	// Prompt box at the bottom, as the CLI draws it.
	pr := Rect{x, s.y + s.h - 44, s.w - 32, 28}
	draw_rect(m.dl, pr, wl_ca(Color{0, 0, 0, 0}), 4, wl_ca(th.border_strong), 1)
	draw_text_centered_y(m.dl, ">", pr.x + 10, pr, pt, wl_ca(th.text_muted), .Mono)
	if math.mod(m.elapsed, 1.06) < 0.53 do draw_rect(m.dl, Rect{pr.x + 24, pr.y + 7, 7, 14}, wl_ca(th.text_secondary))
}

// ── Tag another agent ────────────────────────────────────────────────────────

wl_scene_tag :: proc(m: ^Wl_Mock, tt: f32) {
	send_at :: f32(2.5)
	rs: Wl_Rows
	wl_base_rows(&rs, true)
	// The tagged agent's session nests under this one.
	child := Wl_Mock_Row{kind = .Child, icon = .Codex, title = fmt.tprintf("@Codex · %s", wl_t(.M_Tag_Prompt)), a = wl_appear(tt, send_at + 0.25)}
	child.status = tt < 4.7 ? .Working : .Idle
	if tt >= 4.7 do child.meta = "now"
	wl_insert_row(&rs, 2, child)
	wl_mock_sidebar(m, &rs)
	wl_mock_header(m, WL_DEMO_PROJECT, wl_t(.M_Thread_Title))
	col := wl_mock_column(m, WL_COMPOSER_H)
	c: Chat
	wl_base_thread(&c)
	wl_chat_add(&c, {kind = .User, mention = "@Codex", m_logo = .Codex, text = wl_t(.M_Tag_Prompt), a = wl_appear(tt, send_at)})
	if tt >= send_at + 0.35 && tt < 4.7 do wl_chat_add(&c, {kind = .Typing, logo = .Codex, a = wl_appear(tt, send_at + 0.35)})
	wl_chat_add(&c, {kind = .Reply, logo = .Codex, text = wl_t(.M_Codex_Reply), a = wl_appear(tt, 4.7)})
	wl_mock_chat(m, &c, col)
	draft := ""
	if tt < send_at do draft = wl_typed(fmt.tprintf("@Codex %s", wl_t(.M_Tag_Prompt)), tt, 0.5, 1.6)
	wl_mock_composer(m, col, draft, tt >= send_at - 0.12 && tt < send_at ? 1 : 0)
}

wl_insert_row :: proc(rs: ^Wl_Rows, at: int, r: Wl_Mock_Row) {
	if rs.n >= len(rs.items) do return
	for i := rs.n; i > at; i -= 1 do rs.items[i] = rs.items[i - 1]
	rs.items[at] = r
	rs.n += 1
}

// ── One agent, many sessions ─────────────────────────────────────────────────

wl_scene_many :: proc(m: ^Wl_Mock, tt: f32) {
	rs: Wl_Rows
	wl_row_add(&rs, {kind = .Group, title = WL_DEMO_PROJECT})
	wl_row_add(&rs, {kind = .Session, icon = .Claude, title = wl_t(.M_Row_Dark), selected = true, status = tt < 6.4 ? .Working : .Idle, meta = "now"})
	kids := [3]WL_S{.M_Many_Child_1, .M_Many_Child_2, .M_Many_Child_3}
	done_at := [3]f32{3.7, 4.5, 5.4}
	for k in 0 ..< 3 {
		st := tt < done_at[k] ? Thread_Status.Working : Thread_Status.Completed
		if k == 2 && tt >= done_at[k] do st = .Awaiting_Input
		wl_row_add_a(&rs, {kind = .Child, icon = .Claude, title = wl_t(kids[k]), status = st}, wl_appear(tt, 1.4 + f32(k) * 0.07))
	}
	wl_row_add(&rs, {kind = .Session, icon = .Terminal, title = "npm run dev", meta = "3h"})
	wl_row_add(&rs, {kind = .Group, title = "api"})
	wl_row_add(&rs, {kind = .Session, icon = .Codex, title = wl_t(.M_Row_Docs), meta = "1h"})
	wl_row_add(&rs, {kind = .Group, title = "mobile"})
	wl_row_add(&rs, {kind = .Session, icon = .Claude, title = wl_t(.M_Row_Mobile), meta = "2d"})
	wl_mock_sidebar(m, &rs)
	wl_mock_header(m, WL_DEMO_PROJECT, wl_t(.M_Row_Dark))
	col := wl_mock_column(m, WL_COMPOSER_H)
	c: Chat
	wl_chat_add(&c, {kind = .User, text = wl_t(.M_Many_Prompt), a = wl_appear(tt, 0.2)})
	wl_chat_add(&c, {kind = .Reply, logo = .Claude, text = wl_t(.M_Many_Reply_1), a = wl_appear(tt, 0.9)})
	ch := Wl_Msg{kind = .Children, n = 3, a = wl_appear(tt, 1.4)}
	for k in 0 ..< 3 {
		ch.lines[k] = wl_t(kids[k])
		ch.status[k] = tt < done_at[k] ? .Working : .Completed
		if k == 2 && tt >= done_at[k] do ch.status[k] = .Awaiting_Input
	}
	wl_chat_add(&c, ch)
	wl_chat_add(&c, {kind = .Reply, logo = .Claude, text = wl_t(.M_Many_Reply_2), a = wl_appear(tt, 6.4)})
	wl_mock_chat(m, &c, col)
	wl_mock_composer(m, col, "")
}

// ── Events ───────────────────────────────────────────────────────────────────

wl_scene_events :: proc(m: ^Wl_Mock, tt: f32) {
	th := m.th
	dl := m.dl
	fire_at :: f32(4.2)
	rs: Wl_Rows
	wl_base_rows(&rs, false)
	fired := Wl_Mock_Row{kind = .Session, icon = .Claude, title = wl_t(.M_Ev_Fired), status = tt < 6.6 ? .Working : .Idle, meta = "now", a = wl_appear(tt, fire_at), selected = tt >= fire_at + 0.3}
	wl_insert_row(&rs, 1, fired)
	wl_mock_sidebar(m, &rs)

	if tt < fire_at + 0.3 {
		// Settings › Events, adding a Command source.
		wl_mock_header(m, wl_t(.M_Settings), wl_t(.M_Events))
		s := m.sheet
		col := wl_mock_column(m, 0)
		y := col.top + 18
		x := col.x
		lw: f32 = 70
		fw := col.w - lw
		added := tt >= 2.6
		form_a := 1 - wl_ease_out(wl_prog(tt, 2.5, 0.2))
		if form_a > 0.01 {
			fields := [3]WL_S{.M_Ev_Command, .M_Ev_Every, .M_Ev_Starts}
			for f, i in fields {
				fy := y + f32(i) * 34
				draw_text_centered_y(dl, wl_t(f), x, Rect{x, fy, lw, 26}, m.pt, wl_ca(th.text_secondary, form_a))
				fr := Rect{x + lw, fy, fw, 26}
				draw_rect(dl, fr, wl_ca(th.hover_fill, form_a), 7, wl_ca(th.border, form_a), 1)
				switch i {
				case 0:
					cmd := wl_typed("npm test", tt, 0.4, 0.8)
					w := draw_text_centered_y(dl, cmd, fr.x + 9, fr, m.pt, wl_ca(th.text, form_a), .Mono)
					if tt < 1.3 && math.mod(m.elapsed, 1.06) < 0.53 do draw_rect(dl, Rect{fr.x + 10 + w, fr.y + 6, 1.2, 14}, wl_ca(th.text, form_a))
				case 1:
					va := form_a * wl_ease_out(wl_prog(tt, 1.4, 0.2))
					draw_text_centered_y(dl, wl_t(.M_Ev_30m), fr.x + 9, fr, m.pt, wl_ca(th.text, va))
					draw_chevron_down(dl, fr.x + fr.w - 12, fr.y + 13, wl_ca(th.text_muted, form_a))
				case 2:
					va := form_a * wl_ease_out(wl_prog(tt, 1.8, 0.2))
					draw_agent_logo(dl, .Claude, fr.x + 14, fr.y + 13, 10.5, wl_ca(agent_logo_tint(.Claude, th), va))
					draw_text_centered_y(dl, fmt.tprintf("Claude  %s  diri", wl_t(.M_Ev_In)), fr.x + 24, fr, m.pt, wl_ca(th.text, va))
					draw_chevron_down(dl, fr.x + fr.w - 12, fr.y + 13, wl_ca(th.text_muted, form_a))
				}
			}
			ab := Rect{x + col.w - 62, y + 3 * 34 + 6, 62, 26}
			pressed := tt >= 2.25 && tt < 2.45
			ab = wl_rect_scale(ab, pressed ? 0.97 : 1)
			draw_rect(dl, ab, wl_ca(th.primary_bg, form_a), 13)
			draw_text_center(dl, wl_t(.M_Ev_Add), ab, m.pt, wl_ca(th.primary_fg, form_a))
		}
		if added {
			ra := wl_appear(tt, 2.65)
			ry := y + (1 - ra) * 6
			rr := Rect{x, ry, col.w, 34}
			draw_ui_icon(dl, .Terminal_Square, x + 10, ry + 17, 12, wl_ca(th.text_secondary, ra))
			draw_text_centered_y(dl, wl_t(.M_Ev_Row), x + 24, Rect{x, ry, col.w, 34}, m.pt, wl_ca(th.text, ra))
			rw := measure_text("Claude · diri", m.pt - 1)
			draw_agent_logo(dl, .Claude, x + col.w - rw - 14, ry + 17, 10, wl_ca(agent_logo_tint(.Claude, th), ra))
			draw_text_centered_y(dl, "Claude · diri", x + col.w - rw - 4, rr, m.pt - 1, wl_ca(th.text_muted, ra))
			draw_rect(dl, Rect{x, ry + 34, col.w, 1}, wl_ca(th.border, ra))
		}
		_ = s
	} else {
		// The session the event started.
		ia := wl_appear(tt, fire_at + 0.3)
		saved := wl_g_alpha
		wl_g_alpha *= ia
		wl_mock_header(m, WL_DEMO_PROJECT, wl_t(.M_Ev_Fired))
		col := wl_mock_column(m, WL_COMPOSER_H)
		c: Chat
		ev := Wl_Msg{kind = .Event, text = "npm test (exit 1)", n = 2, a = 1}
		ev.lines[0] = "FAIL auth/callback.test.ts"
		ev.lines[1] = "2 failed, 41 passed"
		wl_chat_add(&c, ev)
		if tt < 6.6 {
			wl_chat_add(&c, {kind = .Typing, logo = .Claude, a = wl_appear(tt, fire_at + 0.7)})
		}
		wl_chat_add(&c, {kind = .Reply, logo = .Claude, text = wl_t(.M_Ev_Reply), a = wl_appear(tt, 6.6)})
		wl_mock_chat(m, &c, col)
		wl_mock_composer(m, col, "")
		wl_g_alpha = saved
	}
}

// ── Computer use ─────────────────────────────────────────────────────────────

wl_scene_cu :: proc(m: ^Wl_Mock, tt: f32) {
	th := m.th
	dl := m.dl
	rs: Wl_Rows
	wl_base_rows(&rs, false)
	wl_insert_row(&rs, 1, {kind = .Session, icon = .Claude, title = wl_t(.M_Row_Signup), selected = true, status = tt < 5.6 ? .Working : .Idle, meta = "now"})
	wl_mock_sidebar(m, &rs)
	wl_mock_header(m, WL_DEMO_PROJECT, wl_t(.M_Row_Signup))
	col := wl_mock_column(m, WL_COMPOSER_H)
	c: Chat
	wl_chat_add(&c, {kind = .User, text = wl_t(.M_Cu_Prompt), a = wl_appear(tt, 0.2)})
	steps := Wl_Msg{kind = .Steps, a = wl_appear(tt, 1.0)}
	step_t := [3]f32{1.0, 2.2, 3.5}
	step_s := [3]WL_S{.M_Cu_Step_1, .M_Cu_Step_2, .M_Cu_Step_3}
	step_i := [3]UI_Icon{.Globe_02, .Arrow_Right, .Edit_03}
	for k in 0 ..< 3 {
		if tt >= step_t[k] {
			steps.lines[steps.n] = wl_t(step_s[k])
			steps.icons[steps.n] = step_i[k]
			steps.n += 1
		}
	}
	if steps.n > 0 do wl_chat_add(&c, steps)
	wl_chat_add(&c, {kind = .Reply, logo = .Claude, text = wl_t(.M_Cu_Reply), a = wl_appear(tt, 5.6)})
	wl_mock_chat(m, &c, col)
	wl_mock_composer(m, col, "")

	// Safari, a separate window on the desktop that the agent is driving.
	wa := wl_ease_out(wl_prog(tt, 0.8, 0.24)) * (1 - wl_ease_out(wl_prog(tt, 5.2, 0.24)))
	if wa <= 0.01 do return
	bw := min(m.r.w * 0.42, 250)
	bh := bw * 0.72
	br := Rect{m.r.x + m.r.w - bw - 18, m.r.y + m.r.h - bh - 18 + (1 - wa) * 8, bw, bh}
	if wl.choices.sidebar_right do br.x = m.sheet.x + 18
	saved := wl_g_alpha
	wl_g_alpha *= wa
	defer wl_g_alpha = saved
	draw_shadow(dl, br, 9, 18, 6, wl_ca(Color{0, 0, 0, th.dark ? 0.5 : 0.16}))
	draw_rect(dl, br, wl_ca(Color{1, 1, 1, 1}), 9, wl_ca(Color{0, 0, 0, 0.15}), 1)
	bar := Rect{br.x, br.y, br.w, 24}
	draw_rect(dl, bar, wl_ca(Color{0.94, 0.94, 0.95, 1}), 9)
	draw_rect(dl, Rect{br.x, br.y + 15, br.w, 9}, wl_ca(Color{0.94, 0.94, 0.95, 1}))
	url := Rect{br.x + 50, br.y + 5, br.w - 70, 14}
	draw_rect(dl, url, wl_ca(Color{1, 1, 1, 1}), 4)
	draw_text_center(dl, "localhost:3000/signup", url, 8.5, wl_ca(Color{0.35, 0.35, 0.38, 1}))
	ink := Color{0.1, 0.1, 0.12, 1}
	fx := br.x + 22
	fwid := br.w - 44
	draw_text(dl, wl_t(.M_Signup), fx, br.y + 50, 12, wl_ca(ink), .Semibold)
	draw_text(dl, wl_t(.M_Email), fx, br.y + 70, 9, wl_ca(Color{0.4, 0.4, 0.43, 1}))
	field := Rect{fx, br.y + 76, fwid, 22}
	focus := tt >= 2.3
	draw_rect(dl, field, wl_ca(Color{1, 1, 1, 1}), 5, wl_ca(focus ? Color{0.23, 0.51, 0.96, 1} : Color{0, 0, 0, 0.2}), focus ? 1.5 : 1)
	email := wl_typed("ana@example.com", tt, 3.0, 0.6)
	draw_text_centered_y(dl, email, field.x + 7, field, 9.5, wl_ca(ink))
	btn := Rect{fx, br.y + 108, fwid, 22}
	click := tt >= 4.15 && tt < 4.3
	draw_rect(dl, wl_rect_scale(btn, click ? 0.97 : 1), wl_ca(Color{0.1, 0.1, 0.12, 1}), 5)
	draw_text_center(dl, wl_t(.M_Signup), btn, 9.5, wl_ca(Color{1, 1, 1, 1}))

	// The agent's pointer: travels to the field, then the button (ease-in-out, on-screen motion).
	p0 := [2]f32{br.x + br.w * 0.8, br.y + br.h * 0.25}
	p1 := [2]f32{field.x + 40, field.y + 11}
	p2 := [2]f32{btn.x + btn.w * 0.5, btn.y + 11}
	pos := p0
	if tt >= 1.6 {
		k := wl_ease_in_out(wl_prog(tt, 1.6, 0.6))
		pos = p0 + (p1 - p0) * k
	}
	if tt >= 3.55 {
		k := wl_ease_in_out(wl_prog(tt, 3.55, 0.55))
		pos = p1 + (p2 - p1) * k
	}
	wl_draw_pointer(dl, pos.x, pos.y)
	// A click shows as one ring that widens and fades.
	for at in ([2]f32{2.25, 4.15}) {
		k := wl_prog(tt, at, 0.35)
		if k > 0 && k < 1 {
			rad := 6 + 10 * wl_ease_out(k)
			draw_rect(dl, Rect{pos.x - rad, pos.y - rad, rad * 2, rad * 2}, wl_ca(Color{0, 0, 0, 0}), rad, wl_ca(Color{0.23, 0.51, 0.96, 1 - k}), 1.5)
		}
	}
}

// Arrow pointer from rectangles: a dark wedge with a light edge, readable on white.
wl_draw_pointer :: proc(dl: ^Draw_List, x, y: f32) {
	for i in 0 ..< 12 {
		fi := f32(i)
		w := fi * 0.62 + 1
		draw_rect(dl, Rect{x - 0.8, y + fi - 0.5, w + 1.6, 2}, wl_ca(Color{1, 1, 1, 1}))
	}
	for i in 0 ..< 11 {
		fi := f32(i)
		w := fi * 0.62
		draw_rect(dl, Rect{x, y + fi, max(0.8, w), 1.2}, wl_ca(Color{0.05, 0.05, 0.06, 1}))
	}
}

// ── Remote host ──────────────────────────────────────────────────────────────

wl_scene_remote :: proc(m: ^Wl_Mock, tt: f32) {
	th := m.th
	dl := m.dl
	host :: "devbox"
	send_at :: f32(3.6)
	rs: Wl_Rows
	wl_base_rows(&rs, false)
	run := Wl_Mock_Row{kind = .Session, icon = .Server, title = wl_t(.M_Remote_Title), status = .Working, a = wl_appear(tt, send_at + 0.1), selected = tt >= send_at + 0.1}
	wl_insert_row(&rs, 1, run)
	wl_mock_sidebar(m, &rs)
	if tt < send_at + 0.1 {
		chip_host := tt >= 2.0 ? host : ""
		draft := wl_typed(wl_t(.M_Remote_Prompt), tt, 2.3, 1.0)
		pressed: f32 = (tt >= 0.75 && tt < 0.9) ? 1 : 0
		hr := wl_home_view(m, draft, tt >= send_at - 0.12 ? 1 : 0, true, chip_host, pressed)
		// The machine menu opens from its chip.
		oa := wl_ease_out(wl_prog(tt, 0.9, 0.18)) * (1 - wl_ease_out(wl_prog(tt, 2.0, 0.15)))
		if oa > 0.01 {
			mw: f32 = 150
			mr := Rect{hr.x, hr.y + hr.h + 6, mw, 4 + 22 * 4 + 4}
			sc := 0.97 + 0.03 * oa
			mr2 := Rect{mr.x, mr.y, mr.w * sc, mr.h * sc}
			saved := wl_g_alpha
			wl_g_alpha *= oa
			draw_surface(dl, mr2, 3, 9, th, 2)
			ix := mr2.x + 6
			iy := mr2.y + 4
			draw_text_centered_y(dl, wl_t(.M_Run_On), ix + 6, Rect{ix, iy, mw, 22}, m.pt - 1.5, wl_ca(th.text_muted))
			items := [3]struct{ icon: UI_Icon, label: string }{{.Laptop, wl_t(.M_This_Mac)}, {.Server, host}, {.Plus, wl_t(.M_Connect_Host)}}
			for it, i in items {
				ry := iy + 22 * f32(i + 1)
				rr := Rect{ix, ry, mr2.w - 12, 22}
				if i == 1 && tt >= 1.5 do draw_rect(dl, rr, wl_ca(th.hover_fill), 6)
				draw_ui_icon(dl, it.icon, rr.x + 12, ry + 11, 10.5, wl_ca(th.text_secondary))
				draw_text_centered_y(dl, it.label, rr.x + 24, rr, m.pt - 1, wl_ca(th.text))
				if i == 0 do draw_check_icon(dl, rr.x + rr.w - 12, ry + 11, wl_ca(th.text_muted))
			}
			wl_g_alpha = saved
		}
		return
	}
	ia := wl_appear(tt, send_at + 0.1)
	saved := wl_g_alpha
	wl_g_alpha *= ia
	wl_mock_header(m, WL_DEMO_PROJECT, wl_t(.M_Remote_Title))
	// Where it runs, on the header's right.
	hw := measure_text(host, m.pt - 1)
	hx := m.sheet.x + m.sheet.w - hw - 18
	draw_ui_icon(dl, .Server, hx - 9, m.sheet.y + WL_SHEET_HDR * 0.5, 10.5, wl_ca(th.text_muted))
	draw_text_centered_y(dl, host, hx, Rect{hx, m.sheet.y, hw, WL_SHEET_HDR}, m.pt - 1, wl_ca(th.text_muted))
	col := wl_mock_column(m, WL_COMPOSER_H)
	c: Chat
	wl_chat_add(&c, {kind = .User, text = wl_t(.M_Remote_Prompt), a = 1})
	steps := Wl_Msg{kind = .Steps, a = wl_appear(tt, send_at + 0.7), n = 1}
	steps.lines[0] = "npm test"
	steps.icons[0] = .Terminal_Square
	wl_chat_add(&c, steps)
	wl_chat_add(&c, {kind = .Typing, logo = .Claude, a = wl_appear(tt, send_at + 1.0)})
	wl_mock_chat(m, &c, col)
	wl_mock_composer(m, col, "")
	wl_g_alpha = saved
}
