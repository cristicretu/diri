package diri

// Everything that floats over the sheet, in one order. Painting walks it bottom to top; the
// pointer, the keys and what hides a web page's native view walk the same list top to bottom, so
// whatever is drawn on top is also what a click or a key reaches.
//
// A new floating surface is a new value here. The switches over Layer have no default, so it
// can't be painted without also saying when it is open, what it takes and who handles it.
//
// Tooltips, toasts and the window chrome draw above all of this and take no input.

Layer :: enum {
	Sheet, // the sidebar, the open session and its composer
	Side_Chat, // beside the chat, or over its right side (side_chat.odin)
	Clip_Peek, // the picture just copied in another app (clip_peek.odin)
	Mention, // the "@" and "/" picker over the composer (mention_picker.odin)
	Stash, // stashed prompts (prompt_stash.odin)
	Context, // what fills the context, from its meter (context_popover.odin)
	Account, // the accounts over the agent's logo (account_badge.odin)
	Secret_Popover, // pasted API key / secret chip review popover (composer_secrets.odin)
	Family, // the names over the waiting line (family_line.odin)
	Perm_Menu, // the permission mode menu (approvals_ui.odin)
	Player, // the bar of a file that plays out of view (audio_player.odin)
	Sidebar_Peek, // the closed sidebar's card at the window's edge
	Overlays, // menus, ⌘K, Settings: their own stack, last opened on top (ui_behavior.odin)
	History, // ⌘Y
	Mru_Switcher, // Ctrl+Tab
	Ring, // hold ⌘T
	Whats_New,
	Theme_Editor,
	Zoom, // an image filling the window
	Mcp_Palette, // /mcp
	Note_Chat, // the projects or permissions to ask an agent with, rising in a note (notes_chat_ui.odin)
	Mcp_Ask, // an agent's server change, waiting for Allow or Deny
}

Layer_Grab :: enum {
	Window, // nothing beneath it sees the pointer
	Rect, // only where it is drawn
}

Layers :: struct {
	peek_r:    Rect, // the peek card, this frame
	popup_r:   [Layer]Rect, // where the composer's popups were drawn last frame
	painted:   [len(Layer)]Layer, // what this frame drew, in order (layers_tests.odin)
	painted_n: int,
}

g_layers: Layers

LAYER_AWAY :: f32(-1e6) // where the pointer is for a layer that doesn't have it

layer_grab :: proc(l: Layer) -> Layer_Grab {
	switch l {
	case .Side_Chat, .Clip_Peek, .Mention, .Stash, .Context, .Account, .Secret_Popover, .Player, .Sidebar_Peek:
		return .Rect
	case .Sheet, .Family, .Perm_Menu, .Overlays, .History, .Mru_Switcher, .Ring, .Whats_New, .Theme_Editor, .Zoom, .Mcp_Palette, .Note_Chat, .Mcp_Ask:
		return .Window
	}
	return .Window
}

layer_is_open :: proc(app: ^App_State, l: Layer) -> bool {
	switch l {
	case .Sheet:        return true
	case .Side_Chat:      return side_chat_showing() && layers_composer_on(app)
	case .Clip_Peek:      return g_clip_peek.phase == .Up && layers_composer_on(app)
	case .Mention:        return app.mention_popup.open && app.mention_popup.candidate_count > 0 && layers_composer_on(app)
	case .Stash:          return g_stash.open && layers_composer_on(app)
	case .Context:        return g_ctx_pop.open && layers_composer_on(app)
	case .Account:        return g_acct.open && layers_composer_on(app)
	case .Secret_Popover: return composer_secrets_popover_open() && layers_composer_on(app)
	case .Family:         return g_fam.open && layers_composer_on(app)
	case .Perm_Menu:      return g_perm_ui.menu_open && layers_composer_on(app)
	case .Player:       return audio_bar_showing()
	case .Sidebar_Peek: return !app.sidebar_open && app.sidebar_peeking
	case .Overlays:     return app.beh.overlay_count > 0
	case .History:      return history_is_open()
	case .Mru_Switcher: return mru_is_open()
	case .Ring:         return ring_is_open()
	case .Whats_New:    return whats_new_is_open()
	case .Theme_Editor: return theme_editor_is_open()
	case .Zoom:         return zoom_is_open()
	case .Mcp_Palette:  return mcpx_palette_is_open()
	case .Note_Chat:    return note_pick_is_open()
	case .Mcp_Ask:      return mcpx_ask_open()
	}
	return false
}

// Where a .Rect layer was last drawn.
@(private = "file")
layer_rect :: proc(app: ^App_State, l: Layer) -> Rect {
	#partial switch l {
	case .Side_Chat:      return g_side.pane_r
	case .Clip_Peek:      return g_clip_peek.r
	case .Mention:        return app.mention_popup.popup_rect
	case .Stash:          return g_stash.popover_r
	case .Context:        return g_ctx_pop.r
	case .Account:        return g_acct.r
	case .Secret_Popover: return g_secret_chips.popover_r
	case .Player:         return g_aud.bar_r
	case .Sidebar_Peek:   return g_layers.peek_r
	}
	return {}
}

// The composer's popups show only with the composer: not on the canvas, the schedules page, or
// over a terminal, note or web page that is now in front.
layers_composer_on :: proc(app: ^App_State) -> bool {
	if canvas_is_open() || sched_page_active(app) do return false
	ai := app.active_agent
	return ai < 0 || ai >= app.agent_count || row_kind(&app.agents[ai]) == .Chat
}

// Something above `l` has the whole window: `l` takes no pointer and no keys.
layer_blocked :: proc(app: ^App_State, l: Layer) -> bool {
	for i := len(Layer) - 1; i > int(l); i -= 1 {
		if layer_grab(Layer(i)) == .Window && layer_is_open(app, Layer(i)) do return true
	}
	return false
}

// The layer a press at (x, y) reaches.
layer_at :: proc(app: ^App_State, x, y: f32) -> Layer {
	for i := len(Layer) - 1; i > int(Layer.Sheet); i -= 1 {
		l := Layer(i)
		if !layer_is_open(app, l) do continue
		if layer_grab(l) == .Window || rect_contains(layer_rect(app, l), x, y) do return l
	}
	return .Sheet
}

// The pointer as `l` sees it: far away while it is over a layer above.
layer_mouse :: proc(app: ^App_State, l: Layer, x, y: f32) -> (mx, my: f32) {
	if int(layer_at(app, x, y)) > int(l) do return LAYER_AWAY, LAYER_AWAY
	return x, y
}

// A web page is a native view above everything the window draws, so what floats over `page` hides it.
// A popup that only takes its own rect leaves a page it doesn't touch alone: the "@" menu of a chat
// beside a page must not stop that page.
layers_hide_page :: proc(app: ^App_State, page: Rect) -> bool {
	for l in Layer {
		if l == .Sheet || l == .Side_Chat || l == .Clip_Peek || !layer_is_open(app, l) do continue // these cover a chat only
		if layer_grab(l) == .Window || l == .Sidebar_Peek do return true
		r := layer_rect(app, l)
		hit := rect_intersect(r, page)
		if hit.w > 0 && hit.h > 0 do return true
	}
	return false
}

// A popup is placed after the pages are: when it opened, grew or moved in this frame, the next one
// has to look again at the pages it is over. Call once the popups are drawn.
layers_popups_moved :: proc(app: ^App_State) -> (moved: bool) {
	for l in Layer.Mention ..= Layer.Secret_Popover {
		r := layer_is_open(app, l) ? layer_rect(app, l) : Rect{}
		moved |= r != g_layers.popup_r[l]
		g_layers.popup_r[l] = r
	}
	return
}

// ── Painting ─────────────────────────────────────────────────────────────────

layers_frame_begin :: proc() {
	g_layers.painted_n = 0
	fam_frame_begin() // family_line.odin
}

// Call before drawing `l`. Returns the pointer to hover it with, which its tooltips use too.
layer_paint :: proc(app: ^App_State, l: Layer, x, y: f32) -> (mx, my: f32) {
	if layer_is_open(app, l) && g_layers.painted_n < len(g_layers.painted) {
		g_layers.painted[g_layers.painted_n] = l
		g_layers.painted_n += 1
	}
	mx, my = layer_mouse(app, l, x, y)
	g_tip.mx, g_tip.my = mx, my
	return
}

// ── Input ────────────────────────────────────────────────────────────────────

@(private = "file")
layer_is_press :: proc(k: Event_Kind) -> bool {
	return k == .Mouse_Down || k == .Right_Mouse_Down || k == .Middle_Click
}

// What a modal keeps from reaching the app behind it, whether or not it uses it. A key let go, a
// file dragged over the window, a resize and a clicked notification are for whoever waits for them.
@(private = "file")
layer_keeps :: proc(k: Event_Kind) -> bool {
	switch k {
	case .Mouse_Move, .Mouse_Down, .Mouse_Up, .Scroll, .Key_Down, .Text, .IME_Marked, .Right_Mouse_Down, .Middle_Click, .Magnify:
		return true
	case .None, .Resize, .Drag_Update, .Drag_Leave, .Drop_Files, .Notify_Open, .Key_Up:
		return false
	}
	return false
}

// Gives the event to the layers that are open, top to bottom. False: nothing floating took it, or
// it belongs to the overlay stack or the peeking sidebar, which main.odin handles.
layers_event :: proc(app: ^App_State, ev: Event, width, height, drawn_y: f32) -> bool {
	if media_press_event(app, ev, drawn_y) do return true
	for i := len(Layer) - 1; i > int(Layer.Sheet); i -= 1 {
		l := Layer(i)
		if !layer_is_open(app, l) do continue
		if l > .Overlays && (ev.kind == .Mouse_Move || ev.kind == .Mouse_Down) do app.mouse_x, app.mouse_y = ev.x, ev.y
		used := false
		switch l {
		case .Sheet:
		case .Side_Chat:
			if side_chat_event(app, ev) do return true
			continue
		case .Clip_Peek:
			if layer_clip_peek_press(app, ev) do return true
			continue
		case .Mention:
			if layer_mention_press(app, ev) do return true
			continue
		case .Stash:
			if layer_stash_press(app, ev) do return true
			continue
		case .Context:
			if layer_context_press(app, ev) do return true
			continue
		case .Account:
			if layer_account_press(app, ev) do return true
			continue
		case .Secret_Popover:
			if layer_secret_press(app, ev) do return true
			continue
		case .Family:
			if fam_lines_event(app, ev) do return true
			continue
		case .Perm_Menu:
			if layer_perm_press(app, ev) do return true
			continue
		case .Player:
			if layer_player_press(app, ev) do return true
			continue
		case .Sidebar_Peek:
			if layer_is_press(ev.kind) && layer_at(app, ev.x, ev.y) == l {
				g_perm_ui.menu_open = false
				prompt_stash_close()
				ctx_pop_close()
				acct_shut()
				composer_secrets_close_popover()
				return false
			}
			continue
		case .Overlays:
			return false
		case .History:      used = ring_event(app, ev) || history_event(app, ev) // ⌘T still works over it
		case .Mru_Switcher: used = mru_event(app, ev)
		case .Ring:         used = ring_event(app, ev)
		case .Whats_New:    used = zoom_thumb_event(app, ev, ev.y) || whats_new_event(app, ev) // its pictures open too
		case .Theme_Editor: used = theme_editor_event(app, ev, width, height)
		case .Zoom:         used = zoom_event(app, ev)
		case .Mcp_Palette:  used = mcpx_palette_event(app, ev, width, height)
		case .Note_Chat:    used = layer_keeps(ev.kind) && note_chat_event(app, ev)
		case .Mcp_Ask:      used = mcpx_ask_event(app, ev)
		}
		if !used {
			if !layer_is_open(app, l) do continue // it stepped aside for this event: the ring, on another shortcut
			if !layer_keeps(ev.kind) do return false
		}
		return !(ev.kind == .Mouse_Up && app.mouse_down) // pressed before this opened: the release ends that press
	}
	return false
}

// A press or a scroll on the peeking sidebar's card.
layer_on_peek :: proc(app: ^App_State, ev: Event) -> bool {
	return (layer_is_press(ev.kind) || ev.kind == .Scroll) && layer_at(app, ev.x, ev.y) == .Sidebar_Peek
}

// What opens a layer, once nothing above it is open: a thumbnail, ⌘T, ⌘Y. `drawn_y` is where the
// pointer was over the chat as it was last drawn (drawn_hits.odin), `chat_vp` where the open chat is.
layers_open_event :: proc(app: ^App_State, ev: Event, drawn_y: f32, chat_vp: Rect) -> bool {
	if ev.kind != .Mouse_Down || !chat_controls_at(app, chat_vp, ev.x, ev.y) { // media_drag.odin
		if zoom_thumb_event(app, ev, drawn_y) do return true // where layer_at allows it
		if ivid_event(app, ev, drawn_y) do return true // inline_video.odin
		if audio_event(app, ev, drawn_y) do return true // audio_player.odin
	}
	if !layer_blocked(app, .Overlays) && acct_key(app, ev) do return true // ⌘⇧A, over the model names too
	if !layer_blocked(app, .Ring) && !ring_is_open() && ring_event(app, ev) do return true
	if !layer_blocked(app, .Mru_Switcher) && !mru_is_open() && mru_event(app, ev) do return true
	return !layer_blocked(app, .History) && !history_is_open() && history_event(app, ev)
}

// The composer's popups: their keys come before anything else in the sheet, and only while
// nothing is open over them.
layers_popup_key :: proc(app: ^App_State, ev: Event) -> bool {
	if layer_is_open(app, .Perm_Menu) && !layer_blocked(app, .Perm_Menu) && perm_menu_handle_key(app, ev) do return true
	if layer_is_open(app, .Family) && !layer_blocked(app, .Family) && fam_lines_key(app, ev) do return true
	if layer_is_open(app, .Secret_Popover) && !layer_blocked(app, .Secret_Popover) && composer_secrets_popover_key(app, ev) do return true
	if layer_is_open(app, .Context) && !layer_blocked(app, .Context) && ctx_pop_key(app, ev) do return true
	if layer_is_open(app, .Stash) && !layer_blocked(app, .Stash) && prompt_stash_popover_key(app, ev) do return true
	if !layer_is_open(app, .Mention) || layer_blocked(app, .Mention) do return false
	if app.events_view.editing_appr_n > 0 do return false // typing in another field
	if keys_resolve(&g_keys, ev, keys_app_ctx(app), .Late) != .None do return false
	return mention_popup_handle_key(&app.mention_popup, &app.composer_field, ev.key)
}

@(private = "file")
layer_popup_pressed :: proc(app: ^App_State, ev: Event) {
	if rename_active() do rename_end(app, true) // a press anywhere else saves the name
	app.mouse_x, app.mouse_y, app.mouse_down = ev.x, ev.y, true
}

@(private = "file")
layer_clip_peek_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) || layer_at(app, ev.x, ev.y) != .Clip_Peek do return false
	if ev.kind != .Mouse_Down do return true
	layer_popup_pressed(app, ev)
	clip_peek_press(app)
	return true
}

@(private = "file")
layer_player_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) || layer_at(app, ev.x, ev.y) != .Player do return false
	if ev.kind != .Mouse_Down do return true
	layer_popup_pressed(app, ev)
	app.mouse_down = false // nothing of the sheet is held
	audio_bar_press(ev.x, ev.y)
	return true
}

@(private = "file")
layer_mention_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) && ev.kind != .Scroll do return false
	if layer_at(app, ev.x, ev.y) != .Mention do return false
	if ev.kind != .Mouse_Down do return true
	layer_popup_pressed(app, ev)
	st := &app.mention_popup
	for i in 0 ..< st.candidate_count {
		if !rect_contains(st.item_rects[i], ev.x, ev.y) do continue
		mention_apply_completion(&app.composer_field, st, i)
		app.beh.focused_id = ID_COMPOSER_INPUT
		break
	}
	return true
}

@(private = "file")
layer_stash_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) && ev.kind != .Scroll do return false
	inside := layer_at(app, ev.x, ev.y) == .Stash
	if ev.kind != .Mouse_Down do return inside
	if prompt_stash_popover_press(app, ev.x, ev.y) {
		layer_popup_pressed(app, ev)
		return true
	}
	return false // closed by a press elsewhere, which still does what it was for
}

@(private = "file")
layer_context_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) && ev.kind != .Scroll do return false
	inside := layer_at(app, ev.x, ev.y) == .Context
	if ev.kind != .Mouse_Down do return inside
	if layer_at(app, ev.x, ev.y) > .Context do return false
	if ctx_pop_press(app, ev.x, ev.y) {
		layer_popup_pressed(app, ev)
		return true
	}
	return false
}

@(private = "file")
layer_account_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) && ev.kind != .Scroll do return false
	if layer_at(app, ev.x, ev.y) > .Account || !acct_list_event(app, ev) do return false
	if ev.kind == .Mouse_Down do layer_popup_pressed(app, ev)
	return true
}

@(private = "file")
layer_secret_press :: proc(app: ^App_State, ev: Event) -> bool {
	if !layer_is_press(ev.kind) && ev.kind != .Scroll do return false
	inside := layer_at(app, ev.x, ev.y) == .Secret_Popover
	if ev.kind != .Mouse_Down do return inside
	if composer_secrets_popover_press(app, ev.x, ev.y) {
		layer_popup_pressed(app, ev)
		return true
	}
	return false
}

@(private = "file")
layer_perm_press :: proc(app: ^App_State, ev: Event) -> bool {
	if ev.kind == .Scroll || ev.kind == .Magnify do return true
	if ev.kind == .Mouse_Up do perm_menu_release(app, ev.x, ev.y)
	if !layer_is_press(ev.kind) do return false
	inside := rect_contains(g_perm_ui.menu_r, ev.x, ev.y)
	if ev.kind == .Mouse_Down && inside do perm_menu_press(app, ev.x, ev.y)
	else if !inside do g_perm_ui.menu_open = false
	if ev.kind == .Mouse_Down do layer_popup_pressed(app, ev)
	return true
}
