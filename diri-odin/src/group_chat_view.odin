package diri

import "core:math"

// ── Group chat drawing helpers (rules in group_chat.odin) ────────────────────

// The main agent's streaming reply while it runs, or -1 when its reply has not been posted
// yet (the last prompt is newer than it). Prompts that only tagged other agents don't count.
group_live_idx :: proc(t: ^Store_Thread) -> int {
	if t == nil || !t.running do return -1
	li := group_live_msg_idx(t.messages[:])
	if li < 0 do return -1
	for j in li + 1 ..< len(t.messages) {
		m := &t.messages[j]
		if m.from_user && !m.mention.is_cross_agent do return -1
	}
	return li
}

// The child thread feeding a pending block (nil when gone).
group_block_child :: proc(app: ^App_State, m: ^Store_Message) -> ^Store_Thread {
	if !app.client.has_state || len(m.mention.child_thread_id) == 0 do return nil
	ci := store_find_thread(&app.client.state, m.mention.child_thread_id)
	return ci >= 0 ? &app.client.state.threads[ci] : nil
}

// The child's in-progress reply text and latest step.
group_block_live_text :: proc(ch: ^Store_Thread) -> (text, step: string) {
	if ch == nil || len(ch.messages) == 0 do return "", ""
	lm := &ch.messages[len(ch.messages) - 1]
	if lm.from_user do return "", ""
	if len(lm.steps) > 0 do step = lm.steps[len(lm.steps) - 1]
	return lm.text, step
}

// Height-cache salt for what the message alone doesn't say: a pending block's streamed
// length, and the main agent's working line drawn inline under its reply.
group_height_salt :: proc(key: u64, app: ^App_State, m: ^Store_Message, inline_working: bool) -> u64 {
	k := key
	if inline_working do k = (k ~ 0x5bd1e995) * 0x100000001b3
	if m.mention.pending {
		txt, step := group_block_live_text(group_block_child(app, m))
		k = (k ~ u64(len(txt) + 1) * 0x9E3779B97F4A7C15) * 0x100000001b3
		k = (k ~ u64(len(step) + 7)) * 0x100000001b3
	}
	if m.mention.failed do k = (k ~ 0xfa11) * 0x100000001b3
	return k | 1
}

// Body of a block that has no final text yet: the agent's streaming text, its "•••" while
// nothing has arrived, or the failure line. Returns the height used.
group_draw_block_body :: proc(dl: ^Draw_List, app: ^App_State, m: ^Store_Message, x, y, w: f32, sm: Size_Metrics, th: ^Theme, mx, my: f32, blocked: bool) -> (h: f32, animating: bool) {
	pt := sm.cap_pt + 0.5
	if m.mention.failed {
		r := Rect{x, y, w, REPLY_THINK_H}
		draw_status_circle(dl, x + 4.0, y + REPLY_LINE_CY, true, Color{0.92, 0.34, 0.34, 1.0})
		lbl := tr(app.locale, .Group_Reply_Failed)
		lw := draw_text_centered_y(dl, lbl, x + 14.0, r, pt, th.text_secondary, .Regular)
		if len(m.mention.error_text) > 0 && w > lw + 60.0 {
			draw_text_ellipsized(dl, m.mention.error_text, x + 14.0 + lw + 8.0, r, w - lw - 22.0, pt - 0.5, th.text_muted, .Regular)
		}
		return REPLY_THINK_H + 6.0, false
	}
	if !m.mention.pending do return 0, false
	txt, step := group_block_live_text(group_block_child(app, m))
	if len(txt) > 0 {
		sm_q0 := dl.count
		text_h := words_layout_or_draw_metal(dl, txt, true, x, y, w, sm, th, false, "", "", mx, my, blocked)
		return text_h + 8.0, stream_mask_apply(dl, sm_q0, m.mention.child_thread_id, -1, len(txt), true, text_bottom = y + text_h, rtl = words_doc_is_rtl(txt))
	}
	group_draw_typing(dl, x, y, w, step, app.elapsed_sec, pt, th)
	return REPLY_THINK_H + 6.0, false // the dots run in Core Animation
}

// "•••" in the agent's own place, with its latest step beside it when there is one.
group_draw_typing :: proc(dl: ^Draw_List, x, y, w: f32, step: string, t: f64, pt: f32, th: ^Theme) {
	cy := y + REPLY_LINE_CY
	for di in 0 ..< 3 {
		dx := x + 3.0 + f32(di) * 9.0
		q0 := dl.count
		draw_rect(dl, Rect{dx - 2.5, cy - 2.5, 5.0, 5.0}, th.text_secondary, 2.5)
		ca_sprite_record(dl, q0, ca_mark_key_for("typing-dot"), TYPING_DOT_S, ca_curve_typing, f32(di) + 20) // ca_sprites.odin
	}
	if len(step) > 0 && w > 80.0 {
		draw_text_ellipsized(dl, step, x + 34.0, Rect{x, y, w, REPLY_THINK_H}, w - 34.0, pt, th.text_muted, .Regular)
	}
}

// The name row of a block opens the agent's own session.
group_register_name_hit :: proc(app: ^App_State, m: ^Store_Message, x, content_y: f32, label: string) {
	if !group_is_block(m) || app.reply_hit_count >= len(app.reply_hits) do return
	r := Rect{x, content_y - REPLY_NAME_H, measure_text(label, REPLY_NAME_PT, .Medium) + 4.0, REPLY_NAME_H}
	rh := &app.reply_hits[app.reply_hit_count]
	rh^ = Reply_Bar_Hit{r = r}
	cn := min(len(m.mention.child_thread_id), len(rh.child_tid_buf))
	copy(rh.child_tid_buf[:cn], m.mention.child_thread_id[:cn])
	rh.child_tid_len = cn
	app.reply_hit_count += 1
}

// True when `pth` has a pending reply block for `child_id` (a tagged child currently replying in `pth`).
group_has_pending :: proc(pth: ^Store_Thread, child_id: string) -> bool {
	for i := len(pth.messages) - 1; i >= 0; i -= 1 {
		m := &pth.messages[i]
		if m.mention.pending && m.mention.child_thread_id == child_id do return true
	}
	return false
}

// Any agent replying in this conversation (main or tagged): Stop is offered.
group_any_typing :: proc(app: ^App_State, pth: ^Store_Thread) -> bool {
	if pth == nil do return false
	if thread_working(pth) do return true
	for i := len(pth.messages) - 1; i >= 0 && i >= len(pth.messages) - 24; i -= 1 {
		if pth.messages[i].mention.pending do return true
	}
	return false
}

// Keeps what the person is reading still when a streaming block above the viewport grows:
// the scroll offset moves by the growth. Not while following the bottom. Returns the
// adjustment to apply to the running y.
group_anchor_adjust :: proc(c: ^Chat_Height_Cache, mi: int, new_total, block_top, vp_top: f32, scroll_off: ^f32, following: bool) -> f32 {
	if following || mi < 0 || mi >= len(c.entries) do return 0
	e := c.entries[mi]
	if e.key == 0 do return 0
	d := new_total - e.total_h
	if abs(d) < 0.5 || block_top + e.total_h > vp_top do return 0
	scroll_off^ += d
	return -d
}
