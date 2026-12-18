package diri

// Chat turn navigation (chat.previousTurn / chat.nextTurn) and Esc-to-stop precedence.
// Single-pane chats read user prompt positions from g_app.msg_scroller and glide via
// chat_follow_glide; focused split panes record user prompt y_doc positions each frame
// and glide smoothly with a spring that cancels immediately on wheel/drag.

TURN_JUMP_PAD :: f32(16.0)
TURN_JUMP_EPS :: f32(4.0)

Split_Turn_Nav :: struct {
	thread_id_buf: [64]u8,
	thread_id_len: int,
	ys:            [dynamic]f32,
	vp_h:          f32,
	gliding:       bool,
	glide_y:       f32,
	glide_to_end:  bool,
	glide_sp:      Spring,
}

g_split_turns: Split_Turn_Nav

// Pure calculation: given sorted user-turn document Ys, current scroll offset (or active
// glide target), max scroll offset, and direction (-1 = previous, +1 = next), returns the
// target turn index and clamped scroll offset.
turn_jump_target :: proc(ys: []f32, cur_off, max_off: f32, dir: int) -> (idx: int, target_y: f32, ok: bool) {
	if len(ys) == 0 || dir == 0 do return -1, 0, false
	mo := max(f32(0), max_off)
	if dir < 0 {
		for i := len(ys) - 1; i >= 0; i -= 1 {
			ty := clamp(ys[i] - TURN_JUMP_PAD, 0.0, mo)
			if ty < cur_off - TURN_JUMP_EPS {
				return i, ty, true
			}
		}
		return -1, 0, false
	}
	for i in 0 ..< len(ys) {
		ty := clamp(ys[i] - TURN_JUMP_PAD, 0.0, mo)
		if ty > cur_off + TURN_JUMP_EPS {
			return i, ty, true
		}
	}
	return -1, 0, false
}

split_turns_begin :: proc(tid: string, vp_h: f32) {
	if string(g_split_turns.thread_id_buf[:g_split_turns.thread_id_len]) != tid {
		g_split_turns.thread_id_len = copy(g_split_turns.thread_id_buf[:], tid)
		g_split_turns.gliding = false
	}
	clear(&g_split_turns.ys)
	g_split_turns.vp_h = vp_h
}

split_turns_record :: proc(y_doc: f32) {
	append(&g_split_turns.ys, y_doc)
}

split_turns_shift :: proc(delta: f32) {
	for &y in g_split_turns.ys do y += delta
}

split_turns_cancel_glide :: proc() {
	g_split_turns.gliding = false
}

split_turns_glide_step :: proc(pa: ^Agent_Thread, sa: ^Scroll_Area, vp_h, dt: f32) -> bool {
	if !g_split_turns.gliding do return false
	if sa.dragging {
		g_split_turns.gliding = false
		return false
	}
	max_off := max(f32(0), sa.content_h - vp_h)
	g_split_turns.glide_y = g_split_turns.glide_to_end ? max_off : clamp(g_split_turns.glide_y, 0.0, max_off)
	g_split_turns.glide_sp.target = g_split_turns.glide_y
	moving := spring_step(&g_split_turns.glide_sp, dt, 0.14, eps = SPRING_EPS_PX)
	sa.offset = clamp(g_split_turns.glide_sp.value, 0.0, max_off)
	pa.saved_scroll_offset = sa.offset
	pa.has_saved_scroll = true
	if moving do return true
	sa.offset = g_split_turns.glide_y
	pa.saved_scroll_offset = sa.offset
	pa.saved_follow = g_split_turns.glide_to_end || sa.offset >= max_off - 4.0
	g_split_turns.gliding = false
	return false
}

// Smoothly jumps the focused chat pane (single or split) to the previous (dir < 0) or next
// (dir > 0) user prompt turn. Returns true when a scroll jump was initiated.
chat_jump_turn :: proc(app: ^App_State, dir: int, chat_vp_h: f32) -> bool {
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return false
	if row_kind(&app.agents[app.active_agent]) != .Chat do return false

	if si, pi := find_split_for_agent(app, app.active_agent); si >= 0 {
		sp := &app.splits[si]
		if pi < 0 || pi >= sp.pane_count do return false
		sa := &app.split_vis.pane_scrolls[pi]
		vp_h := g_split_turns.vp_h > 0 ? g_split_turns.vp_h : app.split_vis.pane_vp_rects[pi].h
		max_off := max(f32(0), sa.content_h - vp_h)
		cur_off := g_split_turns.gliding ? g_split_turns.glide_y : sa.offset
		_, ty, ok := turn_jump_target(g_split_turns.ys[:], cur_off, max_off, dir)
		if !ok do return false
		pa := &app.agents[app.active_agent]
		scroll_area_still(sa)
		pa.saved_follow = false
		g_split_turns.glide_y = ty
		g_split_turns.glide_to_end = ty >= max_off - 0.5
		vel := g_split_turns.gliding ? g_split_turns.glide_sp.vel : f32(0)
		g_split_turns.glide_sp = Spring{value = sa.offset, target = ty, vel = vel}
		g_split_turns.gliding = true
		return true
	}

	ms := &app.msg_scroller
	if len(ms.items) == 0 do return false
	ys := make([]f32, len(ms.items), context.temp_allocator)
	for it, i in ms.items do ys[i] = it.y_doc
	sa := &app.chat_scroll
	max_off := max(f32(0), sa.content_h - chat_vp_h)
	cur_off := sa.offset
	if g, gliding := app.chat_follow.mode.(Chat_Glide); gliding {
		cur_off = g.y
	}
	idx, _, ok := turn_jump_target(ys, cur_off, max_off, dir)
	if !ok do return false
	msg_scroller_jump_to_item(ms, &app.chat_follow, idx, sa, chat_vp_h)
	return true
}

// ── Esc precedence in a focused chat ─────────────────────────────────────────

Chat_Escape_Action :: enum u8 {
	None,
	Close_Find,
	Clear_Composer_Selection,
	Stop_Turn,
}

// Decides what a plain Esc press in a focused chat does (after popups, modals, IME composition,
// question cards, and chat transcript text selection have already had first refusal).
chat_escape_decide :: proc(
	find_open: bool,
	has_composer_sel: bool,
	turn_running: bool,
	is_home: bool,
	ime_marked: bool,
) -> Chat_Escape_Action {
	if ime_marked do return .None
	if find_open do return .Close_Find
	if has_composer_sel do return .Clear_Composer_Selection
	if turn_running && !is_home do return .Stop_Turn
	return .None
}
