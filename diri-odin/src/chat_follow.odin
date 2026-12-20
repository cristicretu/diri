package diri

import "core:time"

// Where a chat is scrolled, and who decides it.
//
// Exactly one of these is true at a time, so nothing can ask for the end while something else holds the
// position:
//
//   Chat_End     Following. Every frame pins the view to the end after layout, so growth from streaming
//                text, steps, tool output or approval cards stays in view. Nothing keeps a fling
//                that was already on its way from before a jump or a send (see `cut`).
//   Chat_Sent    Following a message that isn't in the thread yet. The daemon echoes a send a frame or
//                more after Enter; until then there is no telling where its end will be.
//   Chat_Glide   A rail or Jump to latest spring is taking it somewhere.
//   Chat_Read    The person put it there. The chat's anchor (chat_anchor.odin) keeps the text under
//                their eyes still while anything around it changes height.
//   Chat_Settle  They opened or closed a row. Read for this frame; following again only if the end is
//                still in view once the new height is known.
//
// Scrolling up reads at once, so momentum never fights a pin. Coming back to within
// MSG_FOLLOW_THRESHOLD of the end, Jump to latest and sending follow again.

CHAT_SEND_FOLLOW_SECS :: 8.0 // a send the daemon never echoes stops forcing the bottom after this

Chat_End :: struct {}
Chat_Sent :: struct {
	tid_buf: [64]u8,
	tid_len: int,
	base:    int, // messages in the thread when the person pressed send
	at:      time.Tick,
}
Chat_Glide :: struct {
	y:      f32,
	sp:     Spring,
	to_end: bool, // the end, wherever it is by then: messages may still join above
}
Chat_Read :: struct {}
Chat_Settle :: struct {}

Chat_Mode :: union #no_nil {
	Chat_End, // a chat opens at its end
	Chat_Sent,
	Chat_Glide,
	Chat_Read,
	Chat_Settle,
}

Chat_Follow :: struct {
	mode: Chat_Mode,
	// The trackpad's fling was on its way before a jump, a send or a switch of chats. It moves nothing
	// any more; the next touch does.
	cut:  bool,
	// Chat_Settle for the focused chat of a split, for one frame.
	pane_settle: bool,
}

chat_following :: proc(cf: ^Chat_Follow) -> bool {
	#partial switch _ in cf.mode {
	case Chat_End, Chat_Sent: return true
	}
	return false
}

chat_gliding :: proc(cf: ^Chat_Follow) -> bool {
	_, on := cf.mode.(Chat_Glide)
	return on
}

chat_follow_distance :: #force_inline proc(offset, content_h, vp_h: f32) -> f32 {
	return max(0.0, content_h - vp_h) - offset
}

chat_follow_near_bottom :: #force_inline proc(offset, content_h, vp_h: f32) -> bool {
	return chat_follow_distance(offset, content_h, vp_h) <= MSG_FOLLOW_THRESHOLD
}

@(private = "file")
chat_follow_decide :: proc(cf: ^Chat_Follow, offset, content_h, vp_h: f32) {
	if chat_follow_near_bottom(offset, content_h, vp_h) do cf.mode = Chat_End{}
	else do cf.mode = Chat_Read{}
}

// The person asked for a place (a jump, a send, another chat): a fling from before it is over.
chat_follow_jump :: proc(cf: ^Chat_Follow, sa: ^Scroll_Area, mode: Chat_Mode) {
	cf.mode = mode
	cf.cut = true
	if sa != nil do scroll_area_still(sa)
}

// The person sent (or steered a queued message into) thread `tid`, which had `base_count`
// messages. Follow to the end, and keep doing so until the new message has arrived.
chat_follow_on_send :: proc(app: ^App_State, tid: string, base_count: int) {
	s := Chat_Sent{base = base_count, at = time.tick_now()}
	s.tid_len = copy(s.tid_buf[:], tid)
	chat_follow_jump(&app.chat_follow, &app.chat_scroll, len(tid) > 0 ? Chat_Mode(s) : Chat_Mode(Chat_End{}))
	if si := split_active_index(app); si >= 0 { // a split follows per pane
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count do if split_pane_id(sp, pi) == tid {
			app.split_vis.pane_auto_scroll[pi] = true
			scroll_area_still(&app.split_vis.pane_scrolls[pi])
		}
	}
}

// True when this event is what is left of a fling that a jump or a send ended. Fingers back on the
// trackpad, and any wheel, count again.
chat_fling_cut :: proc(cf: ^Chat_Follow, ev: Event) -> bool {
	#partial switch Scroll_Phase(ev.phase) {
	case .Momentum, .Ended, .Cancelled: return cf.cut
	}
	cf.cut = false
	return false
}

// Wheel or trackpad over the chat.
chat_follow_on_wheel :: proc(app: ^App_State, ev: Event, vp_h: f32) {
	cf, sa := &app.chat_follow, &app.chat_scroll
	if chat_fling_cut(cf, ev) do return
	// A fling towards the end that is already there bounces; one going up never reaches a chat that is
	// following, because the touch that started it stopped that.
	if ev.phase == i32(Scroll_Phase.Momentum) && ev.dy > 0 && chat_following(cf) do return
	if ev.dy != 0 && chat_gliding(cf) do cf.mode = Chat_Read{} // never fight the person
	scroll_area_wheel(sa, ev.dy, vp_h, ev.phase)
	if ev.dy > 0 {
		cf.mode = Chat_Read{}
	} else if ev.dy < 0 && !chat_following(cf) && chat_follow_near_bottom(sa.offset, sa.content_h, vp_h) {
		cf.mode = Chat_End{}
	}
}

// Scrollbar thumb drag: the person holds the position; decide on release.
chat_follow_on_scrollbar_drag :: proc(app: ^App_State) {
	app.chat_follow.mode = Chat_Read{}
	scroll_area_still(&app.chat_scroll)
}

chat_follow_on_scrollbar_release :: proc(app: ^App_State, was_dragging: bool, vp_h: f32) {
	if !was_dragging do return
	chat_follow_decide(&app.chat_follow, app.chat_scroll.offset, app.chat_scroll.content_h, vp_h)
}

// The person opened or closed a row in the chat. The row stays under the pointer and the chat grows
// below it; following resumes only if the end is still in view once the new height is known.
chat_follow_hold :: proc(app: ^App_State, y: f32 = 0) {
	if y > 0 do chat_anchor_hold(app, y) // chat_anchor.odin
	if split_active_index(app) >= 0 {
		chat_follow_pane_hold(app)
		return
	}
	if _, sent := app.chat_follow.mode.(Chat_Sent); sent do return
	app.chat_follow.mode = Chat_Settle{}
}

// The same in a split, whose chats follow by `saved_follow`: the focused one stops for a frame, and
// follows again only if its end is still in view once it is laid out.
chat_follow_pane_hold :: proc(app: ^App_State) {
	if split_active_index(app) < 0 || app.active_agent < 0 || app.active_agent >= app.agent_count do return
	if row_kind(&app.agents[app.active_agent]) != .Chat do return
	app.agents[app.active_agent].saved_follow = false
	app.chat_follow.pane_settle = true
}

// After the focused chat of a split is laid out (`sa.content_h` exact).
chat_follow_pane_settle :: proc(app: ^App_State, a: ^Agent_Thread, sa: ^Scroll_Area, vp_h: f32) {
	if !app.chat_follow.pane_settle do return
	app.chat_follow.pane_settle = false
	a.saved_follow = chat_follow_near_bottom(sa.offset, sa.content_h, vp_h)
}

// Puts the chat on screen at `off`, read from there: a search result, a match.
chat_follow_show :: proc(app: ^App_State, off: f32, at_end := false) {
	chat_follow_jump(&app.chat_follow, &app.chat_scroll, at_end ? Chat_Mode(Chat_End{}) : Chat_Mode(Chat_Read{}))
	app.chat_scroll.offset = off
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		a := &app.agents[app.active_agent]
		a.saved_scroll_offset, a.has_saved_scroll = off, true
	}
}

// Springs to `y`, or to the end. Asked again on the way, it keeps its speed.
chat_follow_glide :: proc(cf: ^Chat_Follow, sa: ^Scroll_Area, y: f32, to_end: bool) {
	sp := Spring{value = sa.offset, target = y}
	if g, on := cf.mode.(Chat_Glide); on do sp.vel = g.sp.vel
	chat_follow_jump(cf, sa, Chat_Glide{y = y, sp = sp, to_end = to_end})
}

// Moves the spring, when there is one. True while it is moving.
chat_follow_glide_step :: proc(cf: ^Chat_Follow, sa: ^Scroll_Area, vp_h, dt: f32) -> bool {
	g, on := &cf.mode.(Chat_Glide)
	if !on do return false
	max_off := max(0.0, sa.content_h - vp_h)
	g.y = g.to_end ? max_off : clamp(g.y, 0.0, max_off)
	g.sp.target = g.y
	moving := spring_step(&g.sp, dt, 0.14, eps = SPRING_EPS_PX)
	sa.offset = clamp(g.sp.value, 0.0, max_off)
	if moving do return true
	sa.offset = g.y
	if g.to_end do cf.mode = Chat_End{}
	else do chat_follow_decide(cf, sa.offset, sa.content_h, vp_h)
	return false
}

// A chat in a split was scrolled (wheel `dy`, or its scrollbar with dy = 0). Each pane follows on its
// own, with the same rule as a full-size chat; its state is the chat's `saved_follow`.
chat_follow_pane_moved :: proc(app: ^App_State, si, pi: int, dy: f32) {
	split_turns_cancel_glide()
	ai := app.splits[si].panes[pi]
	if ai < 0 || ai >= app.agent_count || row_kind(&app.agents[ai]) != .Chat do return
	a := &app.agents[ai]
	sa := &app.split_vis.pane_scrolls[pi]
	app.split_vis.pane_auto_scroll[pi] = false
	a.saved_follow = dy <= 0 && chat_follow_near_bottom(sa.offset, sa.content_h, app.split_vis.pane_vp_rects[pi].h)
	a.saved_scroll_offset = sa.offset
	a.has_saved_scroll = true
}

// Wheel or trackpad over a chat in a split.
chat_follow_pane_wheel :: proc(app: ^App_State, si, pi: int, ev: Event) {
	if chat_fling_cut(&app.chat_follow, ev) do return
	ai := app.splits[si].panes[pi]
	follows := ai >= 0 && ai < app.agent_count && (app.agents[ai].saved_follow || app.split_vis.pane_auto_scroll[pi])
	if follows && ev.phase == i32(Scroll_Phase.Momentum) && ev.dy > 0 do return
	scroll_area_wheel(&app.split_vis.pane_scrolls[pi], ev.dy, app.split_vis.pane_vp_rects[pi].h, ev.phase)
	if ev.dy != 0 do chat_follow_pane_moved(app, si, pi, ev.dy)
}

// Switching to a chat: its own position, still following if it was, or the end for a new one.
chat_follow_restore :: proc(app: ^App_State, a: ^Agent_Thread) {
	app.chat_scroll.content_h = 0 // the old chat's height: measure this one before clamping
	reading := a.has_saved_scroll && !a.saved_follow
	chat_follow_jump(&app.chat_follow, &app.chat_scroll, reading ? Chat_Mode(Chat_Read{}) : Chat_Mode(Chat_End{}))
	if !reading do chat_open_reset(agent_id(a)) // chat_open.odin: its end first
	app.chat_scroll.offset = a.has_saved_scroll ? a.saved_scroll_offset : 0
}

// After the chat is laid out this frame (`sa.content_h` exact): settles the offset. `tid` and
// `msg_count` describe the thread on screen. Returns true when the offset moved (draw again).
chat_follow_frame :: proc(app: ^App_State, a: ^Agent_Thread, tid: string, msg_count: int, sa: ^Scroll_Area, vp_h: f32) -> bool {
	cf := &app.chat_follow
	max_off := max(0.0, sa.content_h - vp_h)
	was := sa.offset
	switch &m in cf.mode {
	case Chat_Sent:
		// Arrived (it is laid out in content_h), never coming, or another chat's.
		if msg_count > m.base || tid != string(m.tid_buf[:m.tid_len]) || time.duration_seconds(time.tick_since(m.at)) > CHAT_SEND_FOLLOW_SECS {
			cf.mode = Chat_End{}
		}
		sa.offset = max_off
	case Chat_End:
		if !sa.dragging do sa.offset = max_off
	case Chat_Settle:
		chat_follow_decide(cf, sa.offset, sa.content_h, vp_h)
		if chat_following(cf) do sa.offset = max_off
	case Chat_Read:
		sa.offset = a != nil ? scroll_anchor_clamp(&a.anchor.at, sa.offset, max_off) : clamp(sa.offset, 0, max_off)
	case Chat_Glide: // it owns the offset until it lands
	}
	moved := abs(sa.offset - was) > 0.25
	if a != nil {
		a.saved_scroll_offset = sa.offset
		a.has_saved_scroll = true
		a.saved_follow = chat_following(cf)
	}
	return moved
}
