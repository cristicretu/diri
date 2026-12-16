package diri

// Follow-ups waiting behind a running agent: the queue in the daemon, its tray above the composer.
//
//   Waiting   sent while the agent is in a turn. Goes when every message before it has gone.
//   Next      Steer was asked for and there is no way into the turn right now. Ahead of every
//             Waiting message, in the order asked; goes into the turn as soon as it can be read
//             there (daemon_queue_pump), else first when the turn ends. Never restarts the turn.
//   Held      the person stopped the agent, or Diri closed mid-turn: nothing goes by itself. The
//             tray says Paused. Sending anything starts it again; the rest follow after that turn.
//
//   Waiting --Steer--> sent into the turn | Next          (daemon_queue_steer)
//   any     --Edit---> composer, and back to its place    (queue_edit_*)
//   Next    --Stop---> Waiting, and the queue is Held     (daemon_queue_on_stop)
//
// Whether a message can go at all is send_choose's call (live_turns.odin).

import "core:fmt"
import "core:strings"

// ── Daemon ───────────────────────────────────────────────────────────────────

// Where a message goes: after the other Next ones when steered, else in front of `before` (its old
// neighbour, "" = none). A neighbour already sent means this one's turn has come too.
queue_slot :: proc(th: ^Store_Thread, steer: bool, before: string) -> int {
	next := 0
	for next < len(th.queued) && th.queued[next].steer do next += 1
	if steer do return next
	if len(before) == 0 do return len(th.queued)
	for &q, i in th.queued do if q.id == before do return i
	return next
}

daemon_enqueue_message :: proc(
	d: ^Daemon,
	tidx: int,
	spec: Model_Spec,
	prompt: string,
	req_cwd: string,
	attachments: []string,
	by: string = "",
	steer: bool = false,
	before: string = "",
) -> string {
	if tidx < 0 || tidx >= len(d.state.threads) do return ""
	th := &d.state.threads[tidx]
	d.next_seq += 1
	qm := Queued_Message{
		id         = fmt.aprintf("q-%d-%d", diri_now_unix(), d.next_seq),
		prompt     = strings.clone(prompt),
		model_id   = strings.clone(spec.id),
		cwd        = strings.clone(req_cwd),
		queued_at  = diri_now_unix(),
		effort     = spec.effort,
		extra_args = strings.clone(th.extra_args),
		by         = strings.clone(by),
		steer      = steer,
	}
	for att in attachments {
		if len(att) > 0 do append(&qm.attachments, strings.clone(att))
	}
	at := queue_slot(th, steer, before)
	inject_at(&th.queued, at, qm)
	journal_daemon_queued(d, th, &th.queued[at]) // thread_journal.odin
	th.updated_at = diri_now_unix()
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return qm.id
}

daemon_remove_queued_at :: proc(d: ^Daemon, tidx: int, qidx: int) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) do return false
	th := &d.state.threads[tidx]
	if qidx < 0 || qidx >= len(th.queued) do return false
	queued_message_destroy(&th.queued[qidx])
	ordered_remove(&th.queued, qidx)
	th.updated_at = diri_now_unix()
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return true
}

// Sends one queued message. False = it stays in the tray: the agent is in a turn, or ending that turn
// would end its subagents (send_choose, live_turns.odin). `live_only`: not if it means a new process.
daemon_pop_and_launch_queued :: proc(d: ^Daemon, tidx: int, qidx: int, is_steer: bool, live_only := false) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) do return false
	th := &d.state.threads[tidx]
	if qidx < 0 || qidx >= len(th.queued) do return false

	spec := model_spec_by_id(len(th.queued[qidx].model_id) > 0 ? th.queued[qidx].model_id : (len(th.model_id) > 0 ? th.model_id : DEFAULT_MODEL_ID))
	spec.effort = effort_clamp(spec, th.queued[qidx].effort)
	// The message's arguments count for the choice, and stay the chat's only if it goes.
	chat_args := th.extra_args
	if len(th.queued[qidx].extra_args) > 0 do th.extra_args = th.queued[qidx].extra_args
	cwd_tmp := strings.clone(len(th.queued[qidx].cwd) > 0 ? th.queued[qidx].cwd : th.cwd, context.temp_allocator)
	choice := live_choose(d, th, spec, cwd_tmp, is_steer)
	th.extra_args = chat_args
	if choice == .Queue || (live_only && choice != .Live) do return false

	if len(th.queued[qidx].extra_args) > 0 && th.extra_args != th.queued[qidx].extra_args {
		delete(th.extra_args)
		th.extra_args = strings.clone(th.queued[qidx].extra_args)
	}
	before := qidx + 1 < len(th.queued) ? strings.clone(th.queued[qidx + 1].id, context.temp_allocator) : ""
	q := th.queued[qidx]
	ordered_remove(&th.queued, qidx)
	defer queued_message_destroy(&q)

	prompt_tmp := strings.clone(q.prompt, context.temp_allocator)
	atts_tmp := make([]string, len(q.attachments), context.temp_allocator)
	for a, i in q.attachments {
		atts_tmp[i] = strings.clone(a, context.temp_allocator)
	}
	delete(d.journal.pending_jid)
	d.journal.pending_jid = strings.clone(q.jid) // same journal id as when it was queued
	// `before`: the process may close its input at this very moment, and the message keeps its place.
	_ = daemon_submit(d, tidx, spec, prompt_tmp, cwd_tmp, atts_tmp, is_steer, by = strings.clone(q.by, context.temp_allocator), before = before)
	return true
}

daemon_maybe_drain_next_queued :: proc(d: ^Daemon, thread_id: string) -> bool {
	tidx := store_find_thread(&d.state, thread_id)
	if tidx < 0 || len(d.state.threads[tidx].queued) == 0 do return false
	return daemon_pop_and_launch_queued(d, tidx, 0, false)
}

// Steer (or Send) on a queued message, "" = the first one not asked for yet. What can't go now is Next.
daemon_queue_steer :: proc(d: ^Daemon, tidx: int, queue_id: string) {
	th := &d.state.threads[tidx]
	qidx := -1
	for &q, i in th.queued {
		if len(queue_id) > 0 ? q.id == queue_id : !q.steer {
			qidx = i
			break
		}
	}
	if qidx < 0 || daemon_pop_and_launch_queued(d, tidx, qidx, true) do return
	th = &d.state.threads[tidx]
	if th.queued[qidx].steer do return
	q := th.queued[qidx]
	ordered_remove(&th.queued, qidx)
	q.steer = true
	inject_at(&th.queued, queue_slot(th, true, ""), q)
	th.updated_at = diri_now_unix()
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

daemon_queue_on_stop :: proc(th: ^Store_Thread) {
	for &q in th.queued do q.steer = false
}

// Daemon loop: a Next message goes into the turn once the agent can read it there.
daemon_queue_pump :: proc(d: ^Daemon) {
	now := live_now_ms()
	if now - d.queue_pump_ms < 250 do return
	d.queue_pump_ms = now
	for ji := 0; ji < len(d.jobs); ji += 1 {
		job := &d.jobs[ji]
		if job.exited || job.stopped_by_user || !live_main_busy(job) do continue
		tidx := store_find_thread(&d.state, job.thread_id)
		if tidx < 0 do continue
		th := &d.state.threads[tidx]
		if len(th.queued) == 0 || !th.queued[0].steer || th.limit.resume_at != 0 do continue
		_ = daemon_pop_and_launch_queued(d, tidx, 0, true, live_only = true)
	}
}

// For the apps (live_sync_thread): messages wait and nothing is going to send them.
daemon_queue_held :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	if len(th.queued) == 0 || th.running || th.limit.resume_at != 0 || th.auto.at != 0 do return false
	ji := daemon_find_job(d, th.id)
	return ji < 0 || d.jobs[ji].stopped_by_user
}

// ── Editing ──────────────────────────────────────────────────────────────────

// A queued message taken back into the composer: the next send from that chat takes its place.
@(private = "file")
g_queue_edit: struct {
	tid:    string,
	before: string, // the message that was behind it
}

queue_edit_clear :: proc() {
	delete(g_queue_edit.tid)
	delete(g_queue_edit.before)
	g_queue_edit = {}
}

queue_edit_begin :: proc(tid: string, queued: []Queued_Message, qidx: int) {
	queue_edit_clear()
	if qidx + 1 >= len(queued) do return // the last one goes back to the end anyway
	g_queue_edit.tid = strings.clone(tid)
	g_queue_edit.before = strings.clone(queued[qidx + 1].id)
}

// At send. "" = not an edited message.
queue_edit_take :: proc(tid: string) -> string {
	if len(g_queue_edit.tid) == 0 || g_queue_edit.tid != tid do return ""
	before := strings.clone(g_queue_edit.before, context.temp_allocator)
	queue_edit_clear()
	return before
}

// ── Tray ─────────────────────────────────────────────────────────────────────

QUEUE_ROWS_CLOSED :: 4
QUEUE_ROWS_OPEN   :: 10 // more than this scroll
QUEUE_ROW_H       :: 30.0
QUEUE_FOOT_H      :: 24.0

Composer_Queue_Row_Hit :: struct {
	queue_idx: int,
	row_r:     Rect,
	steer_r:   Rect,
	edit_r:    Rect,
	remove_r:  Rect,
	steer_tip: Str_Id,
}

Composer_Followup_Hit :: struct {
	tray_r:    Rect, // Queued messages tray docked directly above composer
	more_r:    Rect, // "Show 2 more" / "Show fewer"
	rows:      [QUEUE_ROWS_OPEN]Composer_Queue_Row_Hit,
	row_count: int,
}

@(private = "file")
g_queue_tray: struct {
	tid:   [64]u8,
	tid_n: int,
	open:  bool,
	held:  bool,
	rows:  int, // what fits when open
	first: int, // first row shown
	wheel: f32,
}

// Each frame, before anything asks for the tray's height. `space`: from the chat's top to the composer.
queue_tray_sync :: proc(app: ^App_State, th: ^Store_Thread, space: f32) {
	q := &g_queue_tray
	tid := th != nil ? th.id : ""
	if string(q.tid[:q.tid_n]) != tid[:min(len(tid), len(q.tid))] {
		q^ = {}
		q.tid_n = copy(q.tid[:], tid)
	}
	n := th != nil ? len(th.queued) : 0
	q.held = th != nil && th.queue_held
	q.rows = clamp(int(space * 0.6 / QUEUE_ROW_H), QUEUE_ROWS_CLOSED, QUEUE_ROWS_OPEN)
	if n <= QUEUE_ROWS_CLOSED do q.open = false
	q.first = q.open ? clamp(q.first, 0, max(0, n - q.rows)) : 0
	// Emptied the box: what is typed next is a new message.
	if len(tid) > 0 && g_queue_edit.tid == tid && app.composer_field.len == 0 && app.composer_field.marked_len == 0 && len(app.composer_attachments) == 0 && g_paste_chips.n == 0 {
		queue_edit_clear()
	}
}

queue_tray_toggle :: proc() {
	g_queue_tray.open = !g_queue_tray.open
	g_queue_tray.first, g_queue_tray.wheel = 0, 0
}

queue_tray_wheel :: proc(app: ^App_State, x, y, dy: f32) -> bool {
	q := &g_queue_tray
	r := app.composer_followup_hit.tray_r
	if !q.open || r.w <= 0 || !rect_contains(r, x, y) do return false
	q.wheel -= dy
	step := int(q.wheel / QUEUE_ROW_H)
	q.wheel -= f32(step) * QUEUE_ROW_H
	q.first = max(0, q.first + step) // queue_tray_sync keeps it within the list
	return true
}

@(private = "file")
queue_rows_shown :: proc(n: int) -> int {
	return min(n, g_queue_tray.open ? max(g_queue_tray.rows, QUEUE_ROWS_CLOSED) : QUEUE_ROWS_CLOSED)
}

composer_queue_tray_height :: proc(queued_count: int) -> f32 {
	if queued_count <= 0 do return 0.0
	foot: f32 = queued_count > QUEUE_ROWS_CLOSED || g_queue_tray.held ? QUEUE_FOOT_H : 0.0
	return 8.0 + f32(queue_rows_shown(queued_count)) * QUEUE_ROW_H + foot
}

// The button of row `i`. No label = none: it is already as far ahead as it can be.
@(private = "file")
queue_row_action :: proc(q: ^Queued_Message, i: int, comp: Composer_Send) -> (label, tip: Str_Id, ok: bool) {
	if !comp.busy do return .Queue_Send, .Tip_Send, true
	if q.steer do return {}, {}, false
	if !comp.no_steer do return .Followup_Steer, .Tip_Steer, true
	return .Queue_Send_Next, .Tip_Queue_Next, i > 0
}

draw_composer_queue_tray :: proc(
	dl: ^Draw_List,
	comp_r: Rect,
	queued: []Queued_Message,
	comp: Composer_Send,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	out_hit: ^Composer_Followup_Hit,
) {
	if out_hit != nil {
		out_hit.tray_r, out_hit.more_r = {}, {}
		out_hit.row_count = 0
	}
	if len(queued) == 0 do return
	loc := g_app.locale

	tray_h := composer_queue_tray_height(len(queued))
	tray_r := Rect{comp_r.x + 8.0, comp_r.y - tray_h - 6.0, max(120.0, comp_r.w - 16.0), tray_h}
	if out_hit != nil do out_hit.tray_r = tray_r

	// Solid opaque elevated surface so underlying chat text can never bleed through!
	s_base := th.surfaces[2]
	bg := Color{s_base[0], s_base[1], s_base[2], 0.99}
	draw_rect(dl, tray_r, bg, 12.0, th.border, 1.0)

	vis := queue_rows_shown(len(queued))
	first := clamp(g_queue_tray.first, 0, len(queued) - vis)
	ry := tray_r.y + 4.0
	for i in first ..< first + vis {
		q := &queued[i]
		row_r := Rect{tray_r.x + 4.0, ry, max(40.0, tray_r.w - 8.0), QUEUE_ROW_H}
		rhov := !blocked && rect_contains(row_r, mx, my)
		if rhov {
			draw_rect(dl, row_r, th.hover_fill, 8.0)
		}

		// Right-side quiet controls: [Steer] [Edit (hover)] [×]. Edit's slot is kept when it is hidden:
		// were Steer to move left as the pointer enters the row, the click would land on Edit.
		rem_r := Rect{row_r.x + row_r.w - 24.0, row_r.y + 4.0, 22.0, 22.0}
		edit_r := Rect{rem_r.x - 24.0, row_r.y + 4.0, 22.0, 22.0}
		label_id, tip_id, has_action := queue_row_action(q, i, comp)
		label := has_action ? tr(loc, label_id) : (comp.busy && q.steer ? tr(loc, .Queue_Next) : "")
		label_w := len(label) > 0 ? measure_text(label, 11.5, .Regular) + 14.0 : 0
		label_r := Rect{edit_r.x - 4.0 - label_w, row_r.y + 4.0, label_w, 22.0}

		shov := !blocked && has_action && rect_contains(label_r, mx, my)
		ehov := rhov && rect_contains(edit_r, mx, my)
		xhov := !blocked && rect_contains(rem_r, mx, my)

		// Subtle leading indicator (clean muted dot or quiet index when multiple items)
		txt_x := row_r.x + 24.0
		if len(queued) > 1 {
			idx_s := fmt.tprintf("%d", i + 1)
			iw := measure_text(idx_s, 11.0, .Regular)
			draw_text_centered_y(dl, idx_s, row_r.x + 12.0 - iw * 0.5, row_r, 11.0, th.text_muted, .Regular)
		} else {
			draw_rect(dl, Rect{row_r.x + 10.0, row_r.y + (row_r.h - 5.0) * 0.5, 5.0, 5.0}, th.text_muted, 2.5)
		}

		// 1-line clean prompt preview
		pv := q.prompt
		if nl := strings.index_byte(pv, '\n'); nl >= 0 {
			pv = strings.trim_space(pv[:nl])
		}
		if len(q.attachments) > 0 {
			pv = fmt.tprintf("%s  +%d", pv, len(q.attachments))
		}
		txt_max := max(20.0, label_r.x - 10.0 - txt_x)
		draw_text_ellipsized(dl, pv, txt_x, row_r, txt_max, 12.5, rhov ? th.text : th.text_secondary, .Regular)

		if len(label) > 0 {
			if shov {
				draw_rect(dl, label_r, th.primary_bg, 6.0)
			} else if rhov && has_action {
				draw_rect(dl, label_r, th.active_fill, 6.0)
			}
			s_fg := shov ? th.primary_fg : (rhov && has_action ? th.text : th.text_muted)
			draw_text_centered_y(dl, label, label_r.x + 7.0, label_r, 11.5, s_fg, .Regular)
		}

		// Edit icon (shown cleanly on row hover; clicking row text also edits)
		if rhov {
			if ehov do draw_rect(dl, edit_r, th.active_fill, 6.0)
			draw_ui_icon(dl, .Edit_03, edit_r.x + edit_r.w * 0.5, edit_r.y + edit_r.h * 0.5, 11.5, ehov ? th.text : th.text_muted)
		}

		// Remove '×' button
		if xhov do draw_rect(dl, rem_r, th.active_fill, 6.0)
		draw_ui_icon(dl, .X_Close, rem_r.x + rem_r.w * 0.5, rem_r.y + rem_r.h * 0.5, 11.0, xhov ? th.text : th.text_muted)

		if out_hit != nil && out_hit.row_count < len(out_hit.rows) {
			out_hit.rows[out_hit.row_count] = Composer_Queue_Row_Hit{
				queue_idx = i,
				row_r     = row_r,
				steer_r   = has_action ? label_r : Rect{},
				edit_r    = rhov ? edit_r : Rect{},
				remove_r  = rem_r,
				steer_tip = tip_id,
			}
			out_hit.row_count += 1
		}
		ry += QUEUE_ROW_H
	}

	foot_r := Rect{tray_r.x + 4.0, ry, tray_r.w - 8.0, QUEUE_FOOT_H - 2.0}
	if len(queued) > QUEUE_ROWS_CLOSED {
		more := g_queue_tray.open ? tr(loc, .Queue_Show_Fewer) : fmt.tprintf(tr(loc, .Queue_Show_More), len(queued) - vis)
		more_r := Rect{foot_r.x + 17.0, foot_r.y, measure_text(more, 11.5, .Regular) + 14.0, foot_r.h}
		hov := !blocked && rect_contains(more_r, mx, my)
		if hov do draw_rect(dl, more_r, th.hover_fill, 6.0)
		draw_text_centered_y(dl, more, more_r.x + 7.0, more_r, 11.5, hov ? th.text : th.text_secondary, .Regular)
		if out_hit != nil do out_hit.more_r = more_r
	}
	if g_queue_tray.held {
		s := tr(loc, .Queue_Paused)
		draw_text_centered_y(dl, s, foot_r.x + foot_r.w - 9.0 - measure_text(s, 11.5, .Regular), foot_r, 11.5, th.text_muted, .Regular)
	}
}
