package diri

import "core:testing"

// Native mirror of `vercel-labs/ui` (@ui-sdk/core) headless interaction behaviors:
// - Overlay_Stack + Dismiss (outside click & Esc always pop ONLY the topmost layer)
// - Focus_Scope (auto initial_focus on open, Tab trap inside modals, restore_focus on dismiss)
// - Roving_Focus (ArrowUp/Down/Home/End/Enter inside dropdowns & menus)
// - Popup_Anchor (automatic flip above trigger + viewport clamp)
// - Agent_Bridge (deterministic snapshot/act verification)

MAX_OVERLAYS :: 8

Widget_Id :: distinct u32

ID_NONE :: Widget_Id(0)

Overlay_Kind :: enum {
	Dropdown,
	Popover,
	Modal,
}

Overlay_Layer :: struct {
	id:               Widget_Id,
	kind:             Overlay_Kind,
	bounds:           Rect,
	trigger_bounds:   Rect,
	trigger_id:       Widget_Id,
	initial_focus_id: Widget_Id,
	restore_focus_id: Widget_Id,
	trap_focus:       bool,
	roving_count:     i32,
	roving_index:     i32,
	cmd_page:         Cmd_Page, // ⌘K only. It lives and dies with the open palette.
}

// What ⌘K lists. It opens on Root; Esc or an empty Backspace goes back there.
Cmd_Page :: enum u8 {
	Root,
	Folders, // folder_palette.odin
	Hosts,   // remote_ui.odin
	Agents,  // agent_palette.odin
}

Behavior_Outcome :: enum {
	None,
	Dismissed,
	Roving_Moved,
	Roving_Confirmed,
	Consumed,
}

Behavior_State :: struct {
	overlays:      [MAX_OVERLAYS]Overlay_Layer,
	overlay_count: i32,
	focused_id:    Widget_Id,
	active_id:     Widget_Id,
	hovered_id:    Widget_Id,
	focus_visible: bool, // Mirrors CSS :focus-visible (true on keyboard nav, false on pointer click)
}

behavior_top_overlay :: proc(b: ^Behavior_State) -> (^Overlay_Layer, bool) {
	if b.overlay_count <= 0 do return nil, false
	return &b.overlays[b.overlay_count - 1], true
}

behavior_is_open :: proc(b: ^Behavior_State, id: Widget_Id) -> bool {
	for i in 0 ..< b.overlay_count {
		if b.overlays[i].id == id do return true
	}
	return false
}

// The page ⌘K shows; ok is false while it is closed.
cmd_page :: proc(b: ^Behavior_State) -> (page: Cmd_Page, ok: bool) #optional_ok {
	for i in 0 ..< b.overlay_count do if b.overlays[i].id == ID_CMD_MENU do return b.overlays[i].cmd_page, true
	return .Root, false
}

// Turns the open palette to `page`, at its first row.
cmd_page_set :: proc(b: ^Behavior_State, page: Cmd_Page) {
	for i in 0 ..< b.overlay_count do if b.overlays[i].id == ID_CMD_MENU do b.overlays[i].cmd_page = page
	behavior_set_roving_index(b, ID_CMD_MENU, 0)
}

// Opens an overlay with automatic Focus_Scope handoff:
// saves current focus -> moves focus to `initial_focus_id` immediately when provided!
behavior_open_overlay :: proc(b: ^Behavior_State, layer: Overlay_Layer) -> bool {
	if behavior_is_open(b, layer.id) do return false
	if b.overlay_count >= MAX_OVERLAYS do return false

	l := layer
	if l.restore_focus_id == ID_NONE {
		l.restore_focus_id = b.focused_id != ID_NONE ? b.focused_id : l.trigger_id
	}
	b.overlays[b.overlay_count] = l
	b.overlay_count += 1

	if l.initial_focus_id != ID_NONE {
		b.focused_id = l.initial_focus_id
	}
	return true
}

// Pops ONLY the topmost overlay and restores prior focus (Focus_Recovery invariant).
behavior_dismiss_top :: proc(b: ^Behavior_State) -> (Widget_Id, bool) {
	if b.overlay_count <= 0 do return ID_NONE, false
	top := b.overlays[b.overlay_count - 1]
	b.overlay_count -= 1
	b.focused_id = top.restore_focus_id
	return top.id, true
}

behavior_toggle_overlay :: proc(b: ^Behavior_State, layer: Overlay_Layer) -> bool {
	if behavior_is_open(b, layer.id) {
		for b.overlay_count > 0 {
			closed, ok := behavior_dismiss_top(b)
			if !ok || closed == layer.id do break
		}
		return false
	}
	return behavior_open_overlay(b, layer)
}

behavior_set_overlay_bounds :: proc(b: ^Behavior_State, id: Widget_Id, bounds: Rect) {
	for i in 0 ..< b.overlay_count {
		if b.overlays[i].id == id {
			b.overlays[i].bounds = bounds
			return
		}
	}
}

// Updates a combobox/menu roving item count dynamically (e.g. as user types a filter query)
// and clamps `roving_index` safely into [0, count-1] (or -1 when empty).
behavior_set_roving_count :: proc(b: ^Behavior_State, id: Widget_Id, count: i32) {
	for i in 0 ..< b.overlay_count {
		if b.overlays[i].id == id {
			ov := &b.overlays[i]
			ov.roving_count = max(0, count)
			if ov.roving_count <= 0 {
				ov.roving_index = -1
			} else if ov.roving_index < 0 {
				ov.roving_index = 0
			} else if ov.roving_index >= ov.roving_count {
				ov.roving_index = ov.roving_count - 1
			}
			return
		}
	}
}

// Syncs pointer hover into the single authoritative roving_index so hover & arrows never double-highlight.
behavior_set_roving_index :: proc(b: ^Behavior_State, id: Widget_Id, idx: i32) {
	for i in 0 ..< b.overlay_count {
		if b.overlays[i].id == id {
			ov := &b.overlays[i]
			if ov.roving_count > 0 && idx >= 0 && idx < ov.roving_count {
				ov.roving_index = idx
			}
			return
		}
	}
}

// Click-outside dismissable layer rule (mirrors `@ui-sdk/core` createDismiss):
// - Click inside top overlay -> let overlay handle it (returns false)
// - Click on top overlay's trigger -> let trigger toggle it cleanly (returns false)
// - Click outside top overlay -> pop top overlay, restore focus, consume click (returns true!)
behavior_pointer_down :: proc(b: ^Behavior_State, px, py: f32) -> (dismissed_id: Widget_Id, consumed: bool) {
	b.focus_visible = false
	top, has_top := behavior_top_overlay(b)
	if !has_top do return ID_NONE, false

	if rect_contains(top.bounds, px, py) {
		return ID_NONE, false
	}
	// If it's a non-modal dropdown/popover and user clicked its own trigger, let the trigger toggle it.
	if top.kind != .Modal && top.trigger_bounds.w > 0 && rect_contains(top.trigger_bounds, px, py) {
		return ID_NONE, false
	}
	id, _ := behavior_dismiss_top(b)
	return id, true
}

// Keyboard router for active overlay (Esc dismiss, RovingFocus arrows/Enter, Modal Tab trap).
behavior_key_down :: proc(
	b: ^Behavior_State,
	key: Key_Code,
	mods: u32,
	modal_focus_ring: []Widget_Id = nil,
) -> (outcome: Behavior_Outcome, overlay_id: Widget_Id, confirmed_idx: i32) {
	top, has_top := behavior_top_overlay(b)
	if !has_top do return .None, ID_NONE, -1

	if key == .Escape {
		id, _ := behavior_dismiss_top(b)
		return .Dismissed, id, -1
	}

	// RovingFocus for dropdowns, menus, AND filterable combobox popovers
	if top.roving_count > 0 {
		#partial switch key {
		case .Down:
			b.focus_visible = true
			if top.roving_index < 0 {
				top.roving_index = 0
			} else {
				top.roving_index = (top.roving_index + 1) % top.roving_count
			}
			return .Roving_Moved, top.id, top.roving_index
		case .Up:
			b.focus_visible = true
			if top.roving_index < 0 {
				top.roving_index = top.roving_count - 1
			} else {
				top.roving_index = (top.roving_index - 1 + top.roving_count) % top.roving_count
			}
			return .Roving_Moved, top.id, top.roving_index
		case .Home:
			b.focus_visible = true
			top.roving_index = 0
			return .Roving_Moved, top.id, top.roving_index
		case .End:
			b.focus_visible = true
			top.roving_index = top.roving_count - 1
			return .Roving_Moved, top.id, top.roving_index
		case .Enter:
			if top.roving_index >= 0 && top.roving_index < top.roving_count {
				idx := top.roving_index
				id, _ := behavior_dismiss_top(b)
				return .Roving_Confirmed, id, idx
			}
		}
	}

	// Modal FocusScope Tab trap
	if top.trap_focus && key == .Tab && len(modal_focus_ring) > 0 {
		b.focus_visible = true
		cur := -1
		for fid, i in modal_focus_ring {
			if fid == b.focused_id {
				cur = i
				break
			}
		}
		back := (mods & MOD_SHIFT) != 0
		next := 0
		if cur < 0 {
			next = back ? len(modal_focus_ring) - 1 : 0
		} else if back {
			next = (cur - 1 + len(modal_focus_ring)) % len(modal_focus_ring)
		} else {
			next = (cur + 1) % len(modal_focus_ring)
		}
		b.focused_id = modal_focus_ring[next]
		return .Consumed, top.id, -1
	}

	return .None, top.id, -1
}

// PopupAnchor: places popup below trigger, flips above if overflowing viewport bottom, clamps X.
anchor_popup :: proc(trigger: Rect, w, h, vp_w, vp_h: f32, gap: f32 = 6, margin: f32 = 10) -> Rect {
	x := trigger.x
	if x + w > vp_w - margin {
		x = max(margin, vp_w - margin - w)
	}
	if x < margin do x = margin

	y := trigger.y + trigger.h + gap
	if y + h > vp_h - margin {
		above := trigger.y - gap - h
		if above >= margin {
			y = above
		} else {
			y = max(margin, vp_h - margin - h)
		}
	}
	return Rect{x, y, w, h}
}

// ── Deterministic UI-SDK behavior proofs (unit tests) ────────────────────────

@(test)
test_dropdown_click_outside_dismisses_and_restores_focus :: proc(t: ^testing.T) {
	b: Behavior_State
	TRIG :: Widget_Id(10)
	MENU :: Widget_Id(11)
	b.focused_id = TRIG

	ok := behavior_open_overlay(&b, Overlay_Layer{
		id = MENU, kind = .Dropdown,
		bounds = Rect{20, 60, 180, 110},
		trigger_bounds = Rect{20, 20, 180, 32},
		trigger_id = TRIG,
		roving_count = 3, roving_index = 1,
	})
	testing.expect(t, ok)
	testing.expect(t, behavior_is_open(&b, MENU))

	// Click inside menu does NOT dismiss
	_, consumed := behavior_pointer_down(&b, 50, 90)
	testing.expect(t, !consumed)
	testing.expect(t, behavior_is_open(&b, MENU))

	// Click outside menu MUST dismiss and restore focus to trigger
	dismissed, consumed2 := behavior_pointer_down(&b, 350, 350)
	testing.expect(t, consumed2)
	testing.expect_value(t, dismissed, MENU)
	testing.expect(t, !behavior_is_open(&b, MENU))
	testing.expect_value(t, b.focused_id, TRIG)
}

@(test)
test_popover_with_input_auto_focuses_and_esc_restores :: proc(t: ^testing.T) {
	b: Behavior_State
	TRIG  :: Widget_Id(20)
	POP   :: Widget_Id(21)
	INPUT :: Widget_Id(22)
	b.focused_id = TRIG

	behavior_open_overlay(&b, Overlay_Layer{
		id = POP, kind = .Popover,
		bounds = Rect{20, 60, 260, 140},
		trigger_id = TRIG,
		initial_focus_id = INPUT,
	})
	// Opening a popover with an input MUST immediately focus that input!
	testing.expect_value(t, b.focused_id, INPUT)

	outcome, id, _ := behavior_key_down(&b, .Escape, 0)
	testing.expect_value(t, outcome, Behavior_Outcome.Dismissed)
	testing.expect_value(t, id, POP)
	testing.expect(t, !behavior_is_open(&b, POP))
	testing.expect_value(t, b.focused_id, TRIG)
}

@(test)
test_nested_dropdown_inside_modal_pops_lifo :: proc(t: ^testing.T) {
	b: Behavior_State
	MAIN_BTN   :: Widget_Id(1)
	MODAL      :: Widget_Id(2)
	MODAL_TRIG :: Widget_Id(3)
	MODAL_DONE :: Widget_Id(4)
	NESTED_DD  :: Widget_Id(5)
	b.focused_id = MAIN_BTN

	behavior_open_overlay(&b, Overlay_Layer{
		id = MODAL, kind = .Modal,
		bounds = Rect{40, 100, 300, 220},
		trigger_id = MAIN_BTN,
		initial_focus_id = MODAL_TRIG,
		trap_focus = true,
	})
	testing.expect_value(t, b.focused_id, MODAL_TRIG)

	// Tab trap cycles strictly within modal controls
	ring := [?]Widget_Id{MODAL_TRIG, MODAL_DONE}
	out_tab, _, _ := behavior_key_down(&b, .Tab, 0, ring[:])
	testing.expect_value(t, out_tab, Behavior_Outcome.Consumed)
	testing.expect_value(t, b.focused_id, MODAL_DONE)
	behavior_key_down(&b, .Tab, 0, ring[:])
	testing.expect_value(t, b.focused_id, MODAL_TRIG)

	// Open nested dropdown inside modal
	behavior_open_overlay(&b, Overlay_Layer{
		id = NESTED_DD, kind = .Dropdown,
		bounds = Rect{60, 180, 180, 96},
		trigger_id = MODAL_TRIG,
		roving_count = 3, roving_index = 0,
	})
	// ArrowDown moves roving focus
	out_mv, _, idx := behavior_key_down(&b, .Down, 0)
	testing.expect_value(t, out_mv, Behavior_Outcome.Roving_Moved)
	testing.expect_value(t, idx, i32(1))

	// First Esc closes ONLY nested dropdown, modal stays open & regains focus!
	_, id1, _ := behavior_key_down(&b, .Escape, 0)
	testing.expect_value(t, id1, NESTED_DD)
	testing.expect(t, behavior_is_open(&b, MODAL))
	testing.expect_value(t, b.focused_id, MODAL_TRIG)

	// Second Esc closes modal & restores main button focus!
	_, id2, _ := behavior_key_down(&b, .Escape, 0)
	testing.expect_value(t, id2, MODAL)
	testing.expect(t, !behavior_is_open(&b, MODAL))
	testing.expect_value(t, b.focused_id, MAIN_BTN)
}

@(test)
test_popup_anchor_flips_above_bottom_edge :: proc(t: ^testing.T) {
	trig := Rect{20, 540, 160, 32}
	r := anchor_popup(trig, 180, 120, 400, 600)
	testing.expect(t, r.y < trig.y, "popup must flip above trigger near bottom edge")
	testing.expect(t, r.y >= 10, "popup must stay inside viewport")
}

@(test)
test_combobox_popover_filter_arrow_down_and_enter :: proc(t: ^testing.T) {
	b: Behavior_State
	TRIG  :: Widget_Id(30)
	POP   :: Widget_Id(31)
	INPUT :: Widget_Id(32)
	b.focused_id = TRIG

	behavior_open_overlay(&b, Overlay_Layer{
		id = POP, kind = .Popover,
		bounds = Rect{20, 60, 260, 160},
		trigger_id = TRIG,
		initial_focus_id = INPUT,
		roving_count = 4,
		roving_index = 0,
	})
	testing.expect_value(t, b.focused_id, INPUT)

	// ArrowDown must move highlight while keeping input focused!
	out1, _, idx1 := behavior_key_down(&b, .Down, 0)
	testing.expect_value(t, out1, Behavior_Outcome.Roving_Moved)
	testing.expect_value(t, idx1, i32(1))
	testing.expect_value(t, b.focused_id, INPUT)

	out2, _, idx2 := behavior_key_down(&b, .Down, 0)
	testing.expect_value(t, out2, Behavior_Outcome.Roving_Moved)
	testing.expect_value(t, idx2, i32(2))

	// Filtering narrows results to 1 -> roving_index must clamp safely to 0!
	behavior_set_roving_count(&b, POP, 1)
	top, _ := behavior_top_overlay(&b)
	testing.expect_value(t, top.roving_index, i32(0))

	// Enter confirms item 0, dismisses popover, and restores focus to trigger!
	out3, oid3, idx3 := behavior_key_down(&b, .Enter, 0)
	testing.expect_value(t, out3, Behavior_Outcome.Roving_Confirmed)
	testing.expect_value(t, oid3, POP)
	testing.expect_value(t, idx3, i32(0))
	testing.expect(t, !behavior_is_open(&b, POP))
	testing.expect_value(t, b.focused_id, TRIG)
}

@(test)
test_text_wrap_never_overflows_en_es_zh :: proc(t: ^testing.T) {
	max_w: f32 = 280.0
	for loc in Locale {
		body := tr(loc, .Modal_Body)
		lines: [16]Wrapped_Line
		n := wrap_text_lines(body, max_w, 12.5, .Regular, lines[:])
		testing.expect(t, n >= 1, "wrapped text must produce at least 1 line")
		for i in 0 ..< n {
			testing.expect(t, lines[i].width <= max_w + 0.5, "wrapped line must NEVER overflow container max_w")
		}
	}
}
