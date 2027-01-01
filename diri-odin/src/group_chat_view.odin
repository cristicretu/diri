package diri

import "core:math"
import "core:strings"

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

// In place of the "•••": why nothing comes. "" while it works.
group_block_note :: proc(app: ^App_State, ch: ^Store_Thread) -> string {
	if ch == nil do return ""
	if pending_ask_active(&ch.pending_ask) || len(ch.tool_approvals) > 0 do return tr(app.locale, .Activity_Needs_Input)
	if limit_paused(&ch.limit) do return limit_paused_line(app.locale, &ch.limit, diri_now_unix())
	return ""
}

// Height-cache salt for what the message alone doesn't say: a pending block's streamed
// text + live step content, and the main agent's working line drawn inline under its reply.
group_height_salt :: proc(key: u64, app: ^App_State, m: ^Store_Message, inline_working: bool, child: ^Store_Thread = nil) -> u64 {
	k := key
	if inline_working do k = (k ~ 0x5bd1e995) * 0x100000001b3
	if m.mention.pending {
		ch := child != nil ? child : group_block_child(app, m)
		txt, step := group_block_live_text(ch)
		k = (k ~ u64(len(txt) + 1) * 0x9E3779B97F4A7C15) * 0x100000001b3
		if len(txt) > 0 do k = (k ~ text_hash(txt)) * 0x100000001b3
		k = (k ~ u64(len(step) + 7)) * 0x100000001b3
		if len(step) > 0 do k = (k ~ text_hash(step)) * 0x100000001b3
	}
	if m.mention.failed do k = (k ~ 0xfa11) * 0x100000001b3
	return k | 1
}

// Accurate height measurement for a pending or failed group-chat block (used by measure_chat_messages
// so scroll heights never jump while a tagged child streams long markdown).
group_block_measure_h :: proc(app: ^App_State, m: ^Store_Message, w: f32, sm: Size_Metrics, th: ^Theme) -> f32 {
	if m.mention.failed do return REPLY_THINK_H + 6.0
	if !m.mention.pending do return 0
	if app != nil {
		txt, _ := group_block_live_text(group_block_child(app, m))
		if len(txt) > 0 {
			return words_layout_or_draw_metal(nil, txt, true, 0, 0, w, sm, th, false, "", "", 0, 0, true) + 8.0
		}
	}
	return REPLY_THINK_H + 6.0
}

// Body of a block that has no final text yet: the agent's streaming text (with selection, code copy,
// wide-table support and 120Hz Soft Mask), its "•••" while nothing has arrived, or the failure line.
group_draw_block_body :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	m: ^Store_Message,
	x, y, w: f32,
	sm: Size_Metrics,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	child: ^Store_Thread = nil,
	wi: ^Words_Interact = nil,
	sel: ^Words_Selection = nil,
	table_room: Words_Wide = {},
) -> (h: f32, animating: bool) {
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
	ch := child != nil ? child : group_block_child(app, m)
	txt, step := group_block_live_text(ch)
	if len(txt) > 0 {
		sm_q0 := dl.count
		text_h := words_layout_or_draw_metal(dl, txt, true, x, y, w, sm, th, false, tr(app.locale, .Copy_Code), tr(app.locale, .Copied_Code), mx, my, blocked, wi, sel, table_room)
		return text_h + 8.0, stream_mask_apply(dl, sm_q0, m.mention.child_thread_id, -1, len(txt), true, text_bottom = y + text_h, rtl = words_doc_is_rtl(txt))
	}
	if note := group_block_note(app, ch); len(note) > 0 { // nothing is being typed
		draw_text_ellipsized(dl, note, x, Rect{x, y, w, REPLY_THINK_H}, w, pt, th.text_secondary, .Regular)
		return REPLY_THINK_H + 6.0, false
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
	if thread_working(pth) && !pth.only_commands do return true // what it left running is stopped from the line over the box
	for i := len(pth.messages) - 1; i >= 0 && i >= len(pth.messages) - 24; i -= 1 {
		if pth.messages[i].mention.pending do return true
	}
	return false
}
// Instant Frame-0 optimistic insert for `@tag` in an open chat (iMessage feel: the user's bubble
// and each tagged agent's "•••" block appear immediately on Enter before the daemon echoes state).
// Replaced cleanly when the daemon's real state arrives milliseconds later.
group_optimistic_tag :: proc(app: ^App_State, parent_tid, prompt: string, atts: []string, mentions: []Model_Spec) -> (main_too: bool) {
	if app == nil || !app.client.has_state || len(parent_tid) == 0 || len(mentions) == 0 do return false
	pi := store_find_thread(&app.client.state, parent_tid)
	if pi < 0 do return false
	pth := &app.client.state.threads[pi]
	for ms in mentions {
		if ms.id == pth.model_id { main_too = true; break }
	}
	now := diri_now_unix()
	first_cid := ""
	for ms in mentions {
		if main_too && ms.id == pth.model_id do continue
		for &et in app.client.state.threads {
			if et.parent_id == parent_tid && et.model_id == ms.id {
				first_cid = et.id
				break
			}
		}
		if len(first_cid) > 0 do break
	}
	pmsg := Store_Message{
		from_user = true,
		model_id  = strings.clone(mentions[0].id),
		text      = strings.clone(prompt),
		mention   = Message_Mention_Info{
			sender_model_id  = strings.clone("user"),
			target_model_id  = strings.clone(mentions[0].id),
			reply_to_sender  = strings.clone("You"),
			child_thread_id  = strings.clone(len(first_cid) > 0 ? first_cid : "pending"),
			parent_thread_id = strings.clone(parent_tid),
			is_cross_agent   = true,
		},
	}
	for a in atts do append(&pmsg.attachments, strings.clone(a))
	pmsg.att_refs = att_refs_for(pmsg.text, len(pmsg.attachments))
	append(&pth.messages, pmsg)
	for ms in mentions {
		if main_too && ms.id == pth.model_id do continue
		cid := "pending"
		for &et in app.client.state.threads {
			if et.parent_id == parent_tid && et.model_id == ms.id {
				cid = et.id
				break
			}
		}
		group_post_block(pth, cid, ms.id, "You", "", now)
	}
	pth.updated_at = now
	app.client.dirty_version += 1
	return main_too
}
