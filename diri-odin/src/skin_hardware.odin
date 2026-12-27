package diri

// Hardware skins (`"hardware"` and `"display"` in skin.json): the window as a machined object rather
// than an operating system. A sandblasted metal frame holds a black bed, the bed holds moulded tiles,
// controls are raised caps on those tiles, and what a machine shows on its screen (titles, code,
// terminals) is drawn on a black display with colors of its own.
//
// Everything is drawn by one quad kind (shader.metal and plat/quad.shader, kind 38) and reached
// through the skin_draw_* calls every screen already makes.

import "core:encoding/json"
import "core:fmt"
import "core:math"

QUAD_SKIN_HARDWARE :: f32(38.0) // 37 is left free: another skin's branch uses it

HW_GAP :: f32(2.0) // the bed showing between two tiles

@(private = "file") HW_METAL   :: f32(0)
@(private = "file") HW_CAP     :: f32(1)
@(private = "file") HW_TILE    :: f32(2)
@(private = "file") HW_ENCODER :: f32(3)
@(private = "file") HW_REEL    :: f32(4)
@(private = "file") HW_SPEAKER :: f32(5)

Skin_Hardware :: struct {
	frame_hi: Color, // the frame where the light falls on it
	frame_lo: Color, // and where it does not
	grain:    f32,   // how rough the frame's surface is, 0..0.3
	tile:     Color, // the moulded tiles
	cap:      Color, // caps standing on them
	gap:      Color, // the bed between tiles
	key:      Color, // the dark keys: a selected row, the tab that is on
	key_ink:  Color,
	speaker:  bool,  // holes in the blank tile under a short list
}

Skin_Display :: struct {
	on:             bool,
	bg:             Color,
	raised:         Color, // a panel or a selected line on the display
	line:           Color,
	text:           Color,
	text_secondary: Color,
	text_muted:     Color,
	accent:         Color,
	good:           Color, // added lines, passed checks
	tok:            [Theme_Tok]Color,
	term_ansi:      [16]u32,
}

skin_is_hardware :: #force_inline proc(th: ^Theme) -> bool {
	return theme_skin(th).chrome_material == .Machined
}

// Width of the metal round the window; 0 in any other skin.
hw_frame :: #force_inline proc() -> f32 {
	return active_skin_spec().chrome_material == .Machined ? skin_window_frame_px() : 0
}

@(private = "file")
hw_quad :: proc(dl: ^Draw_List, r: Rect, mode, param: f32, c, b: Color, radius: f32 = 0, bw: f32 = 0, reach: f32 = 0) {
	draw_push(dl, Quad{
		x = r.x, y = r.y, w = r.w, h = r.h,
		r = c[0], g = c[1], b = c[2], a = c[3],
		border_r = b[0], border_g = b[1], border_b = b[2], border_a = b[3],
		corner_radius = radius,
		border_width = bw,
		shadow_blur = reach,
		kind = QUAD_SKIN_HARDWARE,
		u0 = mode, v0 = param, u1 = mode, v1 = param,
	})
}

@(private = "file")
hw_fade :: #force_inline proc(c: Color, a: f32) -> Color { return {c[0], c[1], c[2], c[3] * a} }

// ── Frame and tiles ──────────────────────────────────────────────────────────

// The whole window: the frame, and the bed the tiles sit in.
hw_draw_window :: proc(dl: ^Draw_List, r: Rect, sp: ^Skin_Spec) {
	hw_quad(dl, r, HW_METAL, sp.hw.grain, sp.hw.frame_hi, sp.hw.frame_lo)
	fw := sp.window_frame_px
	bed := rect_inset(r, max(0, fw - HW_GAP))
	if fw > HW_GAP {
		draw_rect(dl, Rect{bed.x, bed.y + 1, bed.w, bed.h}, Color{1, 1, 1, 0.55}, 5) // the milled edge catches light below
	}
	draw_rect(dl, bed, sp.hw.gap, 5)
}

hw_draw_tile :: proc(dl: ^Draw_List, r: Rect, sp: ^Skin_Spec, alpha: f32 = 1, gap: f32 = HW_GAP) {
	if r.w <= 0 || r.h <= 0 do return
	hw_quad(dl, r, HW_TILE, 0, hw_fade(sp.hw.tile, alpha), sp.hw.gap, 1.5, 0, gap)
}

// Holes in what is left of the sidebar below its last row, when there is room for them.
skin_draw_sidebar_speaker :: proc(dl: ^Draw_List, area: Rect, th: ^Theme) {
	sp := theme_skin(th)
	if sp.chrome_material != .Machined || !sp.hw.speaker do return
	size := min(area.w - 72, area.h - 48, 168)
	if size < 96 do return
	pitch := f32(9)
	hs := math.floor(size * 0.5 / pitch) * pitch + 3.5 // whole holes at the rim
	r := Rect{area.x + area.w * 0.5 - hs, area.y + (area.h - hs * 2) * 0.5, hs * 2, hs * 2}
	hw_quad(dl, r, HW_SPEAKER, 0, sp.hw.gap, {}, 0, pitch)
}

// ── Caps ─────────────────────────────────────────────────────────────────────

hw_draw_cap :: proc(dl: ^Draw_List, r: Rect, radius: f32, face: Color, reach: f32, sheen: f32 = 0.9) {
	if r.w <= 1 || r.h <= 1 do return
	hw_quad(dl, r, HW_CAP, sheen, face, {}, min(radius, r.w * 0.5, r.h * 0.5), clamp(r.h * 0.10, 1.2, 3.0), reach)
}

@(private = "file")
hw_reach :: #force_inline proc(h: f32) -> f32 { return clamp(h * 0.24, 2.0, 8.0) }

// A dark key: a black top in a pale rim, like the sharps of the keyboard.
hw_draw_dark_key :: proc(dl: ^Draw_List, r: Rect, radius: f32, sp: ^Skin_Spec, alpha: f32 = 1) {
	rim := r.h > 20 ? f32(2) : f32(1)
	hw_draw_cap(dl, r, radius, hw_fade(sp.hw.cap, alpha), hw_reach(r.h) * alpha)
	draw_rect(dl, rect_inset(r, rim), hw_fade(sp.hw.key, alpha), max(0, min(radius, r.h * 0.5) - rim))
}

// `kind` .Label is printed on the tile and only stands up under the pointer.
hw_draw_button :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, kind: Skin_Button_Kind, hovered, pressed: bool) {
	sp := theme_skin(th)
	if kind == .Label && !hovered && !pressed do return
	near_round := abs(r.w - r.h) <= (kind == .Toolbar_Icon ? f32(8) : f32(3))
	b := r
	if near_round {
		d := min(r.w, r.h)
		b = {r.x + (r.w - d) * 0.5, r.y + (r.h - d) * 0.5, d, d}
	}
	if kind == .Primary && near_round && radius < b.h * 0.4 { // a small square one is a toggle that is on
		hw_draw_dark_key(dl, b, b.h * 0.5, &sp)
		return
	}
	if kind == .Primary && near_round && b.h >= 22 { // an encoder: its circle is engraved round the button
		e := rect_inset(b, -b.h * 0.10)
		cap := th.primary_bg
		if hovered && !pressed do cap = mix_rgb(cap, Color{1, 1, 1, 1}, 0.10, 1)
		hw_quad(dl, e, HW_ENCODER, pressed ? 1 : 0, cap, sp.hw.cap)
		return
	}
	face := kind == .Primary ? th.primary_bg : sp.hw.cap
	if hovered && !pressed do face = mix_rgb(face, Color{1, 1, 1, 1}, kind == .Primary ? 0.10 : 0.55, face[3])
	if pressed do face = mix_rgb(face, sp.hw.gap, 0.08, face[3])
	hw_draw_cap(dl, b, b.h > 40 ? 12 : b.h * 0.5, face, pressed ? 0.8 : hw_reach(b.h), kind == .Primary ? 0.35 : 0.9)
}

hw_draw_switch :: proc(dl: ^Draw_List, r: Rect, on, hov: bool, th: ^Theme) {
	sp := theme_skin(th)
	draw_rect(dl, r, on ? th.primary_bg : mix_rgb(sp.hw.tile, sp.hw.gap, 0.24, 1), r.h * 0.5, on ? Color{} : mix_rgb(sp.hw.tile, sp.hw.gap, 0.40, 1), on ? 0 : 0.5)
	d := r.h - 4
	hw_draw_cap(dl, {on ? r.x + r.w - 2 - d : r.x + 2, r.y + 2, d, d}, d * 0.5, hov ? Color{1, 1, 1, 1} : sp.hw.cap, 1.8)
}

hw_edge :: #force_inline proc(gap: Color) -> Color { return {gap[0], gap[1], gap[2], 0.30} }

// ── Rows ─────────────────────────────────────────────────────────────────────

// A sidebar row as a tile of its own, as wide as the list. The row under the pointer stands up as a
// cap, the one that is open is a dark key. False in any other skin.
skin_draw_row_tile :: proc(dl: ^Draw_List, r: Rect, selected, hovered: bool, th: ^Theme, heading: bool = false) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material != .Machined do return false
	wide := r
	if dl.clip.w > r.w do wide.x, wide.w = dl.clip.x, dl.clip.w
	if heading do sp.hw.tile = mix_rgb(sp.hw.tile, sp.hw.gap, 0.055, 1)
	hw_draw_tile(dl, wide, &sp)
	k := Rect{r.x - 5, r.y + 3, r.w + 10, r.h - 6}
	if selected {
		hw_draw_dark_key(dl, k, k.h * 0.5, &sp)
	} else if hovered {
		hw_draw_cap(dl, k, k.h * 0.5, sp.hw.cap, hw_reach(k.h))
	}
	return true
}

// A tray or footer the full width of `r`, one gap below what is above it.
skin_draw_tray_tile :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) -> bool {
	sp := theme_skin(th)
	if sp.chrome_material != .Machined do return false
	hw_draw_tile(dl, {r.x, r.y + HW_GAP, r.w, r.h - HW_GAP}, &sp)
	return true
}

// ── The person's own message ─────────────────────────────────────────────────

skin_bubble_radius :: proc(sp: Skin_Spec) -> f32 {
	return sp.chrome_material == .Machined ? 18 : min(f32(8), sp.card_radius)
}

// ── Display ──────────────────────────────────────────────────────────────────

// `th` for something drawn on the skin's display. The same theme when the skin has none, so callers
// need no branch.
skin_display_theme :: proc(th: ^Theme) -> Theme {
	out := th^
	sp := theme_skin(th)
	d := &sp.display
	if !d.on || th.on_display do return out
	alpha :: proc(c: Color, a: f32) -> Color { return {c[0], c[1], c[2], a} }
	out.on_display = true
	out.dark = true
	out.custom = true
	out.grain = 0
	out.surfaces = {0 = d.bg, 1 = d.bg, 2 = d.bg, 3 = d.raised, 4 = d.raised, 5 = d.raised, 6 = d.raised, 7 = d.raised}
	out.border, out.border_strong = d.line, mix_rgb(d.line, d.text, 0.25, 1)
	out.hover_fill, out.active_fill, out.pressed_fill = alpha(d.text, 0.13), d.raised, alpha(d.text, 0.20)
	out.text, out.text_secondary, out.text_muted = d.text, d.text_secondary, d.text_muted
	out.primary_bg, out.primary_fg = d.accent, d.bg
	out.focus_ring = d.accent
	out.status_active = d.good
	out.tok = d.tok
	out.term_ansi = d.term_ansi
	return out
}

// The black of the display behind a pane whose whole body is on it.
skin_fill_display :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	if sp := theme_skin(th); sp.display.on do draw_rect(dl, Rect{r.x, r.y - 1, r.w, r.h + 1}, sp.display.bg)
}

// What theme_skin answers for a theme made by skin_display_theme: flat controls, since nothing on a
// display is raised.
hw_display_spec :: proc(sp: Skin_Spec) -> Skin_Spec {
	out := sp
	out.chrome_material = .Flat
	out.button_style = .Flat
	out.input_style = .Flat
	out.selection_style = .Pill
	out.titlebar_fg = {}
	out.card_radius = min(sp.card_radius, 3)
	out.pane_radius = min(sp.pane_radius, 3)
	return out
}

// Two reels with the tape running under a playhead: something is recording.
hw_draw_tape :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, elapsed_sec: f64) {
	sp := theme_skin(th)
	d := &sp.display
	ink := d.on ? d.text : th.text
	dim := d.on ? d.line : th.border_strong
	if d.on && !th.on_display do draw_rect(dl, Rect{r.x - 5, r.y - 4, r.w + 10, r.h + 8}, d.bg, 3) // a small display of its own
	turn := f32(math.mod(elapsed_sec * 0.45, 1.0))
	dia := r.h
	hw_quad(dl, {r.x, r.y, dia, dia}, HW_REEL, turn, ink, dim, 0, 0.75)
	hw_quad(dl, {r.x + r.w - dia, r.y, dia, dia}, HW_REEL, turn, ink, dim, 0, 0.25)
	track := Rect{r.x + dia + 4, r.y + r.h * 0.5 - 1.5, max(0, r.w - dia * 2 - 8), 3}
	if track.w < 8 do return
	draw_rect(dl, track, dim)
	old := clip_push(dl, track)
	PERIOD :: f32(34)
	x := track.x - f32(math.mod(elapsed_sec * 14.0, f64(PERIOD)))
	for x < track.x + track.w {
		draw_rect(dl, {x, track.y, 19, track.h}, sp.progress_fill)
		draw_rect(dl, {x + 21, track.y, 11, track.h}, d.on ? d.tok[.Fn] : th.text_muted)
		x += PERIOD
	}
	dl.clip = old
	draw_rect(dl, {track.x + track.w * 0.5 - 0.5, r.y, 1, r.h}, ink)
}

// The conversation as a tape, at the right of a pane's title: a stretch for every message (the
// person's in the accent, the agent's in blue), a tick where each prompt starts, the playhead where the
// chat is scrolled to. The reels fill and empty with it and turn while the agent works. Returns where
// the title has to stop. `ai` -1 is the new-session page: a full reel and nothing recorded.
hw_draw_tape_map :: proc(dl: ^Draw_List, app: ^App_State, ai, slot: int, x, right, cy: f32, working: bool, th: ^Theme) -> f32 {
	sp := theme_skin(th)
	if !th.on_display || sp.progress_style != .Tape_Reels || ai >= 0 && row_kind(&app.agents[ai]) != .Chat do return right
	W :: f32(248)
	if right - x < W + 220 do return right
	msgs: []Store_Message
	if ai >= 0 {
		ti := store_find_thread(&app.client.state, agent_id(&app.agents[ai]))
		if ti < 0 do return right
		msgs = app.client.state.threads[ti].messages[:]
	}
	cache := slot < MAX_SPLIT_PANES ? &g_split_h_cache[slot] : &app.chat_h_cache
	scroll := slot < MAX_SPLIT_PANES ? &app.split_vis.pane_scrolls[slot] : &app.chat_scroll
	height :: proc(c: ^Chat_Height_Cache, i: int) -> f32 {
		h := i < len(c.entries) ? c.entries[i].total_h : 0
		return h > 0 ? h : 60
	}

	d := &sp.display
	r := Rect{right - W, cy - 11, W, 22}
	track := Rect{r.x + 30, cy + 3, r.w - 60, 3}
	total: f32
	for i in 0 ..< len(msgs) do total += height(cache, i)
	view := app.split_vis.pane_vp_rects[clamp(slot, 0, MAX_SPLIT_PANES - 1)].h
	if slot >= MAX_SPLIT_PANES do view = app.last_chat_vp_h
	room := scroll.content_h - view
	at := len(msgs) == 0 ? 0 : room > 1 ? clamp(scroll.offset / room, 0, 1) : 1

	turn := working ? f32(math.mod(app.elapsed_sec * 0.45, 1.0)) : at * 0.33
	hw_quad(dl, {r.x, r.y, 22, 22}, HW_REEL, turn, d.text, d.line, 0, 1 - at)
	hw_quad(dl, {r.x + r.w - 22, r.y, 22, 22}, HW_REEL, turn, d.text, d.line, 0, at)

	draw_rect(dl, track, d.line)
	y, drawn: f32 = 0, track.x
	for i in 0 ..< len(msgs) {
		x0 := track.x + track.w * y / total
		y += height(cache, i)
		x1 := track.x + track.w * y / total
		if x1 - drawn < 1 && i + 1 < len(msgs) do continue // shorter than a point: the next one covers it
		from := max(x0, drawn)
		draw_rect(dl, {from, track.y, max(1, x1 - from - 0.5), track.h}, msgs[i].from_user ? sp.progress_fill : d.tok[.Fn])
		if msgs[i].from_user do draw_rect(dl, {from, track.y - 8, 1, 4}, d.text_muted)
		drawn = x1
	}
	px := track.x + track.w * at
	draw_rect(dl, {px - 0.5, r.y + 1, 1, r.h - 2}, d.text)
	draw_rect(dl, {px - 2.5, r.y + 1, 5, 4}, d.text)
	return r.x - 14
}

// ── skin.json ────────────────────────────────────────────────────────────────

// Reads `"hardware"` and `"display"`. Builds of Diri from before they existed skip both and use the
// file's `materials`, so one skin.json can serve old and new.
skin_hardware_parse :: proc(obj: json.Object, spec: ^Skin_Spec, pal: ^Skin_Plugin_Palette) -> (err: string) {
	col :: proc(o: json.Object, section, key: string, dst: ^Color) -> string {
		v, has := o[key]
		if !has do return ""
		s, is_s := v.(json.String)
		if is_s do if c, ok := skin_parse_hex_color(s); ok {
			dst^ = c
			return ""
		}
		return fmt.tprintf("skin.json: invalid hex color for \"%s.%s\"", section, key)
	}

	if hv, has := obj["hardware"]; has {
		ho, is_ho := hv.(json.Object)
		if !is_ho do return "skin.json: \"hardware\" must be an object"
		hw := Skin_Hardware{
			frame_hi = rgba_hex(0xD8D8D8),
			frame_lo = rgba_hex(0xB0B0B0),
			tile     = spec.chrome_bg,
			cap      = pal.surfaces[1],
			gap      = spec.bevel_lo,
			key      = spec.selection_top,
			key_ink  = spec.selection_fg,
			grain    = clamp(json_obj_f32(ho, "grain", 0.12), 0, 0.3),
			speaker  = json_obj_bool(ho, "speaker", false),
		}
		canvas := pal.surfaces[1]
		if err = col(ho, "hardware", "frame_hi", &hw.frame_hi); len(err) > 0 do return
		if err = col(ho, "hardware", "frame_lo", &hw.frame_lo); len(err) > 0 do return
		if err = col(ho, "hardware", "tile", &hw.tile); len(err) > 0 do return
		if err = col(ho, "hardware", "cap", &hw.cap); len(err) > 0 do return
		if err = col(ho, "hardware", "gap", &hw.gap); len(err) > 0 do return
		if err = col(ho, "hardware", "key", &hw.key); len(err) > 0 do return
		if err = col(ho, "hardware", "key_ink", &hw.key_ink); len(err) > 0 do return
		if err = col(ho, "hardware", "canvas", &canvas); len(err) > 0 do return
		spec.hw = hw
		spec.window_frame_px = clamp(json_obj_f32(ho, "frame", 10), 0, 24)
		spec.caption_bar_h = 0
		spec.flush_sheet = true // the bed is what separates the panes
		spec.opaque_window = true
		spec.chrome_material = .Machined
		spec.button_style = .Raised_Cap
		spec.input_style = .Long_Cap
		spec.selection_style = .Dark_Key
		spec.scrollbar_style = .Overlay
		spec.progress_style = .Tape_Reels
		spec.chrome_bg = hw.tile
		spec.selection_top, spec.selection_fg = hw.key, hw.key_ink
		spec.divider = hw.gap
		spec.sheet_radius, spec.row_radius = 0, -1
		spec.input_radius, spec.card_radius, spec.control_radius = 24, 10, 14
		spec.titlebar_fg = {}
		pal.surfaces[0], pal.surfaces[5] = hw.tile, hw.tile
		pal.surfaces[1] = canvas
		pal.surfaces[2] = mix_rgb(hw.tile, hw.gap, 0.04, 1)
		pal.surfaces[3], pal.surfaces[4], pal.surfaces[6], pal.surfaces[7] = hw.cap, hw.cap, hw.cap, hw.cap
		pal.border_strong = hw.gap
	}

	if dv, has := obj["display"]; has {
		do_, is_do := dv.(json.Object)
		if !is_do do return "skin.json: \"display\" must be an object"
		d := Skin_Display{
			on             = true,
			bg             = rgba_hex(0x000000),
			raised         = rgba_hex(0x26282A),
			line           = rgba_hex(0x3A3A3A),
			text           = rgba_hex(0xE6E5DA),
			text_secondary = rgba_hex(0xCDD0C3),
			text_muted     = rgba_hex(0x8E8D92),
			accent         = pal.primary_bg,
			good           = rgba_hex(0x7FB069),
			tok            = pal.tok,
			term_ansi      = {
				0x000000, 0xEF5350, 0x7FB069, 0xD9A441, 0x5C8FD6, 0xB07CC6, 0x4FB0AE, 0xD0D0D0,
				0x6E6E6E, 0xFF7A70, 0x9BCB84, 0xF0C264, 0x82AEEB, 0xCB9BDD, 0x76CBC9, 0xF5F5F5,
			},
		}
		colors := [?]struct{key: string, dst: ^Color}{
			{"bg", &d.bg}, {"raised", &d.raised}, {"line", &d.line}, {"text", &d.text},
			{"text_secondary", &d.text_secondary}, {"text_muted", &d.text_muted}, {"accent", &d.accent}, {"good", &d.good},
			{"selection", &d.tok[.Selection]}, {"link", &d.tok[.Link]}, {"kw", &d.tok[.Kw]}, {"str", &d.tok[.Str]},
			{"num", &d.tok[.Num]}, {"typ", &d.tok[.Typ]}, {"fn", &d.tok[.Fn]}, {"tag", &d.tok[.Tag]},
		}
		for c in colors do if err = col(do_, "display", c.key, c.dst); len(err) > 0 do return
		d.tok[.Term_Selection] = d.tok[.Selection]
		if av, has_ansi := do_["term_ansi"]; has_ansi {
			arr, is_arr := av.(json.Array)
			if !is_arr || len(arr) != 16 do return "skin.json: \"display.term_ansi\" must be an array of 16 hex colors"
			for item, i in arr {
				s, is_s := item.(json.String)
				c, ok := skin_parse_hex_color(is_s ? string(s) : "")
				if !ok do return fmt.tprintf("skin.json: invalid display.term_ansi[%d] color", i)
				d.term_ansi[i] = (u32(c[0] * 255 + 0.5) << 16) | (u32(c[1] * 255 + 0.5) << 8) | u32(c[2] * 255 + 0.5)
			}
		}
		spec.display = d
	}
	return ""
}
