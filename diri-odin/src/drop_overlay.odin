package diri

import "core:fmt"
import "core:strings"

// ── File drop overlay ────────────────────────────────────────────────────────
// What a Finder/browser file drag shows, and where the drop goes. Each frame of a drag lists the
// surfaces that take files (a chat, its composer, a terminal, a note; per split pane) and picks the
// one under the pointer:
//   chat      quiet veil over the pane, a hairline outline and one line: "Attach image" / "Attach 3 files"
//   composer  only the composer is outlined
//   terminal  "Paste path": the drop types escaped paths into the shell
//   note      "Insert path": the drop adds one paragraph per path
//   a row     in the sidebar: the session it names, whatever is on screen (drop_rows.odin)
// Anywhere else (browser, changes, open palettes, Diri's own drags) there is no overlay
// and AppKit is told the drop is refused, so the cursor shows no "+".
// dragExited/dragEntered pairs (child views, a fast pass over the edge) are debounced so the veil
// does not flicker; it fades in over 120 ms and out over 100 ms.
// Over a surface that takes the drop, a lens bulges under the pointer (drop_lens.odin); the veil is
// lighter then, since the pane under it is what bends.

DROP_DEBOUNCE_S :: f32(0.06)
DROP_FADE_IN_S :: f32(0.12)
DROP_FADE_OUT_S :: f32(0.10)
DROP_COMPOSER_MAX :: COMPOSER_MAX_ATTACHMENTS // composer_add_attachment's limit
DROP_PATHS_MAX :: 32 // paths typed into a terminal or note from one drop
DROP_MAX_SURFACES :: MAX_SPLIT_PANES * 2 + 2

Drop_Target_Kind :: enum u8 {
	None,
	Chat,
	Composer,
	Terminal,
	Note,
}

// Mirrors DiriDragPayload (platform.h). images/folders count readable items only.
Drop_Payload :: struct {
	items:      i32,
	images:     i32,
	folders:    i32,
	unreadable: i32,
	raw_image:  i32,
	from_chat:  i32,
}

Drop_Surface :: struct {
	kind:  Drop_Target_Kind,
	r:     Rect,
	pane:  int, // split pane index, -1 outside a split
	agent: int, // app.agents index, -1 for a new-session draft / home
	row:   bool, // its row in the sidebar
}

Drop_Overlay :: struct {
	hovering:      bool, // a file drag is over the window (after the leave debounce)
	leave_in:      f32,  // > 0: a dragExited is pending; a dragEntered/Updated before it runs cancels it
	x, y:          f32,
	payload:       Drop_Payload,
	payload_gen:   u32,
	surfaces:      [DROP_MAX_SURFACES]Drop_Surface,
	surface_count: int,
	split:         int, // split index the pane surfaces belong to, -1 = none
	target:        Drop_Surface, // under the pointer now
	shown:         Drop_Surface, // what is drawn; kept while fading out
	accept:        bool,
	shown_accept:  bool, // accept of `shown`; kept while fading out
	sheet:         Rect, // the sheet's rounded shape, clipped to a pane for the veil
	fade:          f32,  // 0..1 linear progress; drawn eased
	label:         [96]u8,
	label_len:     int,
	rows:          Drop_Rows, // drop_rows.odin
}

g_drop: Drop_Overlay

when NATIVE_PLATFORM {
	foreign import drop_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign drop_lib {
		diri_os_drag_payload    :: proc(out: ^Drop_Payload) -> u32 ---
		diri_os_set_drop_accept :: proc(accept: bool) ---
	}
}

// ── State machine (pure; tested) ─────────────────────────────────────────────

drop_on_update :: proc(s: ^Drop_Overlay, x, y: f32) {
	s.hovering = true
	s.leave_in = 0
	s.x, s.y = x, y
}

drop_on_leave :: proc(s: ^Drop_Overlay) {
	if s.hovering && s.leave_in <= 0 do s.leave_in = DROP_DEBOUNCE_S
}

// The drop landed (or was refused): hide straight away, no debounce.
drop_on_drop :: proc(s: ^Drop_Overlay) {
	s.hovering = false
	s.leave_in = 0
	s.target = {}
}

drop_resolve :: proc(surfaces: []Drop_Surface, x, y: f32) -> Drop_Surface {
	// Composers sit inside their chat pane: they win.
	for sf in surfaces do if sf.kind == .Composer && rect_contains(sf.r, x, y) do return sf
	for sf in surfaces do if sf.kind != .Composer && sf.kind != .None && rect_contains(sf.r, x, y) do return sf
	return {}
}

// Advances debounce and fade. `attached` = files already in the composer. Returns true while
// something is still moving (the caller keeps frames coming).
drop_tick :: proc(s: ^Drop_Overlay, dt: f32, attached: int) -> (anim: bool) {
	if s.leave_in > 0 {
		s.leave_in -= dt
		if s.leave_in <= 0 {
			s.leave_in = 0
			s.hovering = false
		}
		anim = true
	}
	s.target = s.hovering ? drop_resolve(s.surfaces[:s.surface_count], s.x, s.y) : Drop_Surface{}
	s.accept = false
	if s.target.kind != .None {
		label, ok := drop_copy(s.target.kind, s.payload, attached)
		s.accept = ok
		s.label_len = copy(s.label[:], label)
		s.shown = s.target // follows the surface under the pointer at once
		s.shown_accept = ok
		if s.fade < 1 {
			s.fade = min(1, s.fade + dt / DROP_FADE_IN_S)
			anim = true
		}
	} else if s.fade > 0 {
		s.fade = max(0, s.fade - dt / DROP_FADE_OUT_S)
		anim = true
	}
	return
}

drop_alpha :: proc(s: ^Drop_Overlay) -> f32 {
	p := clamp(s.fade, 0, 1)
	return 1 - (1 - p) * (1 - p) * (1 - p) // ease-out cubic
}

// One short line for the payload over this surface, and whether the surface takes it.
drop_copy :: proc(kind: Drop_Target_Kind, p: Drop_Payload, attached: int, allocator := context.temp_allocator) -> (string, bool) {
	items := int(p.items)
	switch kind {
	case .None:
		return "", false
	case .Terminal, .Note:
		verb := kind == .Terminal ? "Paste" : "Insert"
		if items <= 0 do return "", false
		if items == 1 do return fmt.aprintf("%s path", verb, allocator = allocator), true
		if items > DROP_PATHS_MAX do return fmt.aprintf("%s %d of %d paths", verb, DROP_PATHS_MAX, items, allocator = allocator), true
		return fmt.aprintf("%s %d paths", verb, items, allocator = allocator), true
	case .Chat, .Composer:
		bad := int(p.unreadable)
		readable := max(0, items - bad)
		if items <= 0 do return "", false
		if readable == 0 do return items == 1 ? "Can't read this file" : "Can't read these files", false
		free := DROP_COMPOSER_MAX - attached
		if free <= 0 do return fmt.aprintf("Can't attach more than %d files", DROP_COMPOSER_MAX, allocator = allocator), false
		n := min(readable, free)
		noun1, nounn := "file", "files"
		if int(p.images) == readable {
			noun1, nounn = "image", "images"
		} else if int(p.folders) == readable {
			noun1, nounn = "folder", "folders"
		}
		head: string
		if n < readable {
			head = fmt.aprintf("Attach %d of %d %s", n, readable, nounn, allocator = allocator)
		} else if n == 1 {
			head = fmt.aprintf("Attach %s", noun1, allocator = allocator)
		} else {
			head = fmt.aprintf("Attach %d %s", n, nounn, allocator = allocator)
		}
		// One short line: a cap says the most, so it wins over the unreadable count.
		if bad > 0 && n == readable do head = fmt.aprintf("%s, %d can't be read", head, bad, allocator = allocator)
		return head, true
	}
	return "", false
}

// ── Surfaces for this frame ──────────────────────────────────────────────────

drop_add_surface :: proc(s: ^Drop_Overlay, kind: Drop_Target_Kind, r: Rect, pane, agent: int) {
	if s.surface_count >= len(s.surfaces) || r.w <= 0 || r.h <= 0 do return
	s.surfaces[s.surface_count] = Drop_Surface{kind, r, pane, agent, false}
	s.surface_count += 1
}

// Diri's own drags (sidebar rows, tabs) and anything open over the session take no files.
drop_blocked :: proc(app: ^App_State) -> bool {
	return sb_drag_active(&app.sb_drag) || layer_blocked(app, .Sheet) || canvas_is_open() || app.onboarding.active
}

// Lists the surfaces that take files this frame. Cheap: only runs while a drag is over the window.
drop_build_surfaces :: proc(app: ^App_State, s: ^Drop_Overlay, sheet: Rect, hdr_h: f32, comp_r: Rect, active_si: int) {
	s.surface_count = 0
	s.split = -1
	s.sheet = sheet
	if drop_blocked(app) do return
	if s.rows.over { // the sidebar can float over a session: only its row takes the file
		if s.rows.row.kind != .None {
			s.surfaces[0] = s.rows.row
			s.surface_count = 1
		}
		return
	}
	if sched_page_active(app) do return
	if active_si >= 0 {
		sp := &app.splits[active_si]
		s.split = active_si
		for pi in 0 ..< sp.pane_count {
			pr := app.split_vis.pane_rects[pi]
			ai := sp.panes[pi]
			drop_add_session(app, s, ai, pi, pr, app.split_vis.pane_comp_rects[pi])
		}
		return
	}
	drop_add_session(app, s, app.active_agent, -1, sheet, comp_r)
}

// What the session shown in `body` takes files on. Outside the list: the new chat (home, a ⌘D pane).
@(private = "file")
drop_add_session :: proc(app: ^App_State, s: ^Drop_Overlay, ai, pane: int, body, comp_r: Rect) {
	row := ai >= 0 && ai < app.agent_count ? ai : -1
	kind := row >= 0 ? row_kind(&app.agents[row]) : .Chat
	switch kind {
	case .Chat:
		drop_add_surface(s, .Composer, comp_r, pane, row)
		// Letting go near the picture itself cancels. Aim at a message box or a sidebar row.
		if s.payload.from_chat == 0 do drop_add_surface(s, .Chat, body, pane, row)
	case .Terminal:
		drop_add_surface(s, .Terminal, body, pane, row)
	case .Note:
		drop_add_surface(s, .Note, body, pane, row)
	case .Browser, .Phone, .Diff, .Plugin: // refused
	}
}

// ── Frame hooks (main.odin) ──────────────────────────────────────────────────

// Drag_Update event: track the pointer; pick up a new payload when a drag enters.
drop_handle_update :: proc(x, y: f32) {
	drop_on_update(&g_drop, x, y)
	when ODIN_OS == .Darwin {
		pl: Drop_Payload
		gen := diri_os_drag_payload(&pl)
		if gen != g_drop.payload_gen {
			g_drop.payload_gen = gen
			g_drop.payload = pl
		}
	}
}

// Per frame, after layout: resolve the target, tell AppKit whether it takes the drop, draw.
drop_frame :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, sheet: Rect, hdr_h: f32, comp_r: Rect, active_si: int, dt: f32) -> bool {
	if !g_drop.hovering && g_drop.fade <= 0 && g_drop.leave_in <= 0 && !drop_lens_busy() do return false
	if g_drop.hovering do drop_build_surfaces(app, &g_drop, sheet, hdr_h, comp_r, active_si)
	at := drop_resolve(g_drop.surfaces[:g_drop.surface_count], g_drop.x, g_drop.y)
	anim := drop_tick(&g_drop, dt, drop_attached(app, at.kind == .None ? -1 : at.agent))
	anim |= drop_lens_frame(&g_drop, th, dt) // drop_lens.odin
	when ODIN_OS == .Darwin do diri_os_set_drop_accept(g_drop.accept)
	drop_draw(dl, &g_drop, th)
	return anim
}

drop_draw :: proc(dl: ^Draw_List, s: ^Drop_Overlay, th: ^Theme) {
	a := drop_alpha(s)
	if a <= 0.001 || s.shown.kind == .None || s.shown.row do return // a row is drawn with the list (drop_rows.odin)
	p_th := blades_panel_theme(th) // skin_blades.odin
	th := &p_th
	label := string(s.label[:s.label_len])
	ring := th.focus_ring
	ring[3] = min(1, ring[3] * 1.6) * a
	if s.shown.kind == .Composer {
		// Just the composer: its own outline, a touch of tint. The line only when something is off.
		r := s.shown.r
		tint := th.focus_ring
		tint[3] = 0.05 * a
		ov_tok := glass_overlay_begin(dl, 0)
		draw_rect(dl, r, tint, 22.0, s.shown_accept ? ring : Color{}, 1.5) // the composer's own radius
		if !s.shown_accept || strings.contains(label, " of ") || strings.contains(label, "can't") {
			col := th.text_secondary
			col[3] *= a
			draw_text_center(dl, label, Rect{r.x, r.y - 26, r.w, 20}, 12.5, col, .Regular)
		}
		glass_overlay_end(dl, ov_tok)
		return
	}
	veil := surface_color(th, 1)
	veil[3] = (th.dark ? 0.84 : 0.86) * a
	// With the lens the pane must show through: it is what bends.
	if !drop_lens_plain() do veil[3] = (th.dark ? 0.5 : 0.55) * a
	// The sheet's rounded shape clipped to the pane: outer corners stay round, split seams square.
	r := s.shown.r
	old := clip_push(dl, r)
	draw_rect(dl, s.sheet, veil, 14.0)
	dl.clip = old
	if s.shown_accept do draw_rect(dl, rect_inset(r, 8), Color{}, 10.0, ring, 1.0)

	icon: UI_Icon = .Plus // the composer's attach button
	if s.shown.kind == .Terminal do icon = .Terminal_Square
	if s.shown.kind == .Note do icon = .File_06
	if !s.shown_accept do icon = .Alert_Circle
	fs: f32 = 13.5
	tw := measure_text(label, fs, .Medium)
	gap: f32 = 8
	isz: f32 = 15
	total := min(r.w - 40, isz + gap + tw)
	x0 := r.x + (r.w - total) * 0.5
	cy := r.y + r.h * 0.5
	tc := s.shown_accept ? th.text : th.text_secondary
	ic := th.text_secondary
	tc[3] *= a
	ic[3] *= a
	draw_ui_icon(dl, icon, x0 + isz * 0.5, cy, isz, ic)
	tx := x0 + isz + gap
	draw_text_ellipsized(dl, label, tx, Rect{tx, cy - 12, total - isz - gap + 4, 24}, total - isz - gap + 4, fs, tc, .Medium)
}

// ── Drop ─────────────────────────────────────────────────────────────────────

// Routes dropped paths to the surface under (x, y). Returns false when nothing took them.
drop_deliver :: proc(app: ^App_State, x, y: f32, paths: []string) -> bool {
	ok := drop_deliver_paths(app, x, y, paths)
	if ok do drop_lens_on_drop(&g_drop_lens, x, y) // the ripple; otherwise the lens relaxes
	return ok
}

@(private = "file")
drop_deliver_paths :: proc(app: ^App_State, x, y: f32, paths: []string) -> bool {
	tgt := drop_resolve(g_drop.surfaces[:g_drop.surface_count], x, y)
	split := g_drop.split
	drop_on_drop(&g_drop)
	if len(paths) == 0 || tgt.kind == .None do return false
	if tgt.row {
		if tgt.agent < 0 || tgt.agent >= app.agent_count do return false
		if tgt.agent != app.active_agent do select_agent(app, tgt.agent)
		haptic(.Generic) // no lens over a row, so its tap comes from here
	}
	defer drop_rows_landed(app, &g_drop.rows)
	if tgt.pane >= 0 && split >= 0 && split < MAX_SPLITS && app.splits[split].active && app.splits[split].focused != tgt.pane {
		focus_split_pane(app, split, tgt.pane)
	}
	switch tgt.kind {
	case .None:
		return false
	case .Terminal:
		if tgt.agent < 0 do return false
		return term_inject_dropped_paths(app_term_for_agent(app, tgt.agent), paths[:min(len(paths), DROP_PATHS_MAX)])
	case .Note:
		if tgt.agent < 0 do return false
		return drop_insert_into_note(app, app_note_for_agent(app, tgt.agent), paths[:min(len(paths), DROP_PATHS_MAX)])
	case .Chat, .Composer:
		added := 0
		for p in paths {
			if composer_add_attachment(app, p) {
				added += 1
				// Already decoding since the drag entered; this is a no-op lookup then.
				when ODIN_OS == .Darwin do if attachment_is_image(p) || attachment_is_video(p) {
					cp := strings.clone_to_cstring(p, context.temp_allocator)
					_ = diri_os_image_slot(cp, nil, nil, nil, nil, nil, nil)
				}
			}
		}
		app.beh.focused_id = ID_COMPOSER_INPUT
		return added > 0
	}
	return false
}

// One paragraph per path after the block being edited (or at the end).
drop_insert_into_note :: proc(app: ^App_State, ed: ^Note_Editor_State, paths: []string) -> bool {
	if ed == nil || len(paths) == 0 do return false
	at := ed.active_block_idx >= 0 ? ed.active_block_idx + 1 : len(ed.doc.blocks)
	for p, i in paths do _ = note_insert_block(&ed.doc, at + i, .Paragraph, p)
	ed.dirty = true
	ed.last_edit_sec = app.elapsed_sec
	if ed.doc.last_editor != "user" {
		delete(ed.doc.last_editor)
		ed.doc.last_editor = strings.clone("user")
	}
	return true
}
