package diri

import "core:time"

// Chat scroll position: follow the bottom only when the person is there.
//
// `follow_chat_bottom` is the one source of truth. It turns off the moment the person scrolls
// up (wheel, trackpad, scrollbar, a rail jump to an older message) and back on only when they
// return to within MSG_FOLLOW_THRESHOLD of the end, press Jump to latest, or send. While it
// is on, every frame pins the view to the end after layout, so growth from streaming text,
// steps, tool output or approval cards stays in view. While it is off the offset is left alone,
// and blocks above the viewport that change height move the offset by the same amount (in the
// chat renderer, group_anchor_adjust), so what they are reading stays put.
//
// Sending is an explicit action: it brings the new message into view even from far up. The
// daemon echoes the message a frame or more after Enter, so the send keeps following until
// that message is in the thread (or the person scrolls away), rather than picking a target
// from the thread as it was before the message existed.

CHAT_SEND_FOLLOW_SECS :: 8.0 // a send the daemon never echoes stops forcing the bottom after this

Chat_Follow :: struct {
	send_active:   bool,
	send_tid_buf:  [64]u8,
	send_tid_len:  int,
	send_base:     int, // messages in the thread when the person pressed send
	send_at:       time.Tick,
	spring_was_on: bool,
	hold:          bool, // a row was opened or closed this frame: decide about following after layout
}

chat_follow_distance :: #force_inline proc(offset, content_h, vp_h: f32) -> f32 {
	return max(0.0, content_h - vp_h) - offset
}

chat_follow_near_bottom :: #force_inline proc(offset, content_h, vp_h: f32) -> bool {
	return chat_follow_distance(offset, content_h, vp_h) <= MSG_FOLLOW_THRESHOLD
}

// The person sent (or steered a queued message into) thread `tid`, which had `base_count`
// messages. Follow to the end, and keep doing so until the new message has arrived.
chat_follow_on_send :: proc(app: ^App_State, tid: string, base_count: int) {
	cf := &app.chat_follow
	cf.send_active = len(tid) > 0
	n := min(len(tid), len(cf.send_tid_buf))
	copy(cf.send_tid_buf[:n], tid[:n])
	cf.send_tid_len = n
	cf.send_base = base_count
	cf.send_at = time.tick_now()
	app.follow_chat_bottom = true
	app.auto_scroll_chat = true
	app.anchor_last_turn = false
	app.pending_anchor_scroll = false
	app.msg_scroller.scroll_target_active = false
	if si := split_active_index(app); si >= 0 { // a split follows per pane
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count do if split_pane_id(sp, pi) == tid do app.split_vis.pane_auto_scroll[pi] = true
	}
}

chat_follow_cancel_send :: proc(app: ^App_State) {
	app.chat_follow.send_active = false
}

// Wheel or trackpad over the chat, after the offset moved. Up releases at once, so momentum
// never fights a pin; down re-engages within the threshold of the end.
chat_follow_on_wheel :: proc(app: ^App_State, dy, vp_h: f32) {
	app.chat_follow.spring_was_on = false // the wheel cancelled any rail spring; this decides
	if dy > 0 {
		app.follow_chat_bottom = false
		app.auto_scroll_chat = false
		chat_follow_cancel_send(app)
	} else if dy < 0 && chat_follow_near_bottom(app.chat_scroll.offset, app.chat_scroll.content_h, vp_h) {
		app.follow_chat_bottom = true
	}
}

// Scrollbar thumb drag: the person holds the position; decide on release.
chat_follow_on_scrollbar_drag :: proc(app: ^App_State) {
	app.chat_follow.spring_was_on = false
	app.follow_chat_bottom = false
	app.auto_scroll_chat = false
	chat_follow_cancel_send(app)
}

chat_follow_on_scrollbar_release :: proc(app: ^App_State, was_dragging: bool, vp_h: f32) {
	if !was_dragging do return
	app.follow_chat_bottom = chat_follow_near_bottom(app.chat_scroll.offset, app.chat_scroll.content_h, vp_h)
}

// The person opened or closed a row in the chat. The row stays under the pointer and the chat grows
// below it; following resumes only if the end is still in view once the new height is known.
chat_follow_hold :: proc(app: ^App_State) {
	app.chat_follow.hold = true
	app.follow_chat_bottom = false
	app.auto_scroll_chat = false
	app.msg_scroller.scroll_target_active = false
}

// A chat in a split was scrolled (wheel `dy`, or its scrollbar with dy = 0). Each pane follows on its
// own, with the same rule as a full-size chat; its state is the chat's `saved_follow`.
chat_follow_pane_moved :: proc(app: ^App_State, si, pi: int, dy: f32) {
	ai := app.splits[si].panes[pi]
	if ai < 0 || ai >= app.agent_count || app.agents[ai].kind != .Chat do return
	a := &app.agents[ai]
	sa := &app.split_vis.pane_scrolls[pi]
	app.split_vis.pane_auto_scroll[pi] = false
	a.saved_follow = dy <= 0 && chat_follow_near_bottom(sa.offset, sa.content_h, app.split_vis.pane_vp_rects[pi].h)
	a.saved_scroll_offset = sa.offset
	a.has_saved_scroll = true
}

// Switching to a chat: its own position, still following if it was, or the end for a new one.
chat_follow_restore :: proc(app: ^App_State, a: ^Agent_Thread) {
	chat_follow_cancel_send(app)
	app.chat_follow.spring_was_on = false
	app.chat_scroll.content_h = 0 // the old chat's height: measure this one before clamping
	if a.has_saved_scroll && !a.saved_follow {
		app.chat_scroll.offset = a.saved_scroll_offset
		app.auto_scroll_chat = false
		app.follow_chat_bottom = false
	} else {
		chat_open_reset(agent_id(a)) // chat_open.odin: its end first
		app.chat_scroll.offset = a.has_saved_scroll ? a.saved_scroll_offset : 0
		app.auto_scroll_chat = true
		app.follow_chat_bottom = true
	}
}

// After the chat is laid out this frame (`sa.content_h` exact): settles the offset. `tid` and
// `msg_count` describe the thread on screen. Returns true when the offset moved (draw again).
chat_follow_frame :: proc(app: ^App_State, a: ^Agent_Thread, tid: string, msg_count: int, sa: ^Scroll_Area, vp_h: f32) -> bool {
	cf := &app.chat_follow
	max_off := max(0.0, sa.content_h - vp_h)
	if cf.send_active {
		if tid != string(cf.send_tid_buf[:cf.send_tid_len]) || time.duration_seconds(time.tick_since(cf.send_at)) > CHAT_SEND_FOLLOW_SECS {
			cf.send_active = false
		} else {
			app.follow_chat_bottom = true
			app.msg_scroller.scroll_target_active = false
			if msg_count > cf.send_base do cf.send_active = false // the new message is laid out in content_h
		}
	}
	if cf.hold {
		cf.hold = false
		if !cf.send_active do app.follow_chat_bottom = chat_follow_near_bottom(sa.offset, sa.content_h, vp_h)
	}
	moved := false
	if app.msg_scroller.scroll_target_active {
		// A rail or Jump to latest spring is running: it owns the offset until it lands.
		cf.spring_was_on = true
		app.auto_scroll_chat = false
		app.follow_chat_bottom = false
	} else if sa.dragging {
		app.auto_scroll_chat = false
	} else {
		if cf.spring_was_on {
			cf.spring_was_on = false
			app.follow_chat_bottom = chat_follow_near_bottom(sa.offset, sa.content_h, vp_h)
		}
		if app.auto_scroll_chat {
			app.auto_scroll_chat = false
			app.follow_chat_bottom = true
		}
		target := app.follow_chat_bottom ? max_off : clamp(sa.offset, 0.0, max_off)
		if abs(sa.offset - target) > 0.25 {
			sa.offset = target
			moved = true
		}
	}
	if a != nil {
		a.saved_scroll_offset = sa.offset
		a.has_saved_scroll = true
		a.saved_follow = app.follow_chat_bottom
	}
	return moved
}
