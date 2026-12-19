package diri

// Follow-ups waiting behind a running agent: the queue in the daemon, its list above the composer.
//
//   Waiting   sent while the agent is in a turn. Goes when every message before it has gone.
//   Next      Steer was asked for and there is no way into the turn right now. Ahead of every
//             Waiting message, in the order asked; goes into the turn as soon as it can be read
//             there (daemon_queue_pump), else first when the turn ends. Never restarts the turn.
//   Held      the person stopped the agent, or Diri closed mid-turn: nothing goes by itself. The
//             first one shows Send now. Sending anything starts it again; the rest follow after that turn.
//
//   Waiting --Steer--> sent into the turn | Next          (daemon_queue_steer)
//   any     --Edit---> composer, and back to its place    (queue_edit_*)
//   Next    --Stop---> Waiting, and the queue is Held     (daemon_queue_on_stop)
//
// Whether a message can go at all is send_choose's call (live_turns.odin).

import "core:fmt"
import "core:hash"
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
	journal_daemon_unqueued(d, th.id, &th.queued[qidx]) // thread_journal.odin
	queued_message_destroy(&th.queued[qidx])
	ordered_remove(&th.queued, qidx)
	th.updated_at = diri_now_unix()
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return true
}

// Moves queued[qidx] one slot up (delta = -1) or down (delta = +1), keeping the steered-first
// partition invariant intact so items send in the new order.
queue_reorder_slice :: proc(queued: []Queued_Message, qidx, delta: int) -> bool {
	if delta != -1 && delta != 1 do return false
	if qidx < 0 || qidx >= len(queued) do return false
	target := qidx + delta
	if target < 0 || target >= len(queued) do return false
	s_from := queued[qidx].steer
	s_to := queued[target].steer
	queued[qidx], queued[target] = queued[target], queued[qidx]
	// Preserve slot steer priority so queue_slot's steered-first prefix invariant holds.
	queued[qidx].steer = s_from
	queued[target].steer = s_to
	return true
}

daemon_reorder_queued :: proc(d: ^Daemon, tidx: int, queue_id: string, delta: int) -> bool {
	if tidx < 0 || tidx >= len(d.state.threads) || len(queue_id) == 0 do return false
	th := &d.state.threads[tidx]
	qidx := -1
	for &q, i in th.queued {
		if q.id == queue_id {
			qidx = i
			break
		}
	}
	if !queue_reorder_slice(th.queued[:], qidx, delta) do return false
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
	if th.closed_bg || qidx < 0 || qidx >= len(th.queued) do return false // nothing starts in a closed chat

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
@(private = "file", thread_local)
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

// ── The list above the composer ──────────────────────────────────────────────
//
// What you wrote and the agent has not read yet, joined to the box you wrote it in. No heading: at
// rest it is only the messages. The row under the pointer offers what can be done with it; a click on
// its text edits it. The newest is in view, older ones are a scroll away.

QUEUE_ROWS  :: 5
QUEUE_ROW_H :: f32(28.0)
QUEUE_PAD   :: f32(5.0)
QUEUE_INSET :: f32(14.0) // narrower than the box, so it reads as tucked behind it
QUEUE_PT    :: f32(13.0)
QUEUE_CAP   :: f32(12.0)

Composer_Queue_Row_Hit :: struct {
	queue_idx:   int,
	row_r:       Rect,
	steer_r:     Rect, // "Send now" / "Send first"
	move_up_r:   Rect,
	move_down_r: Rect,
	remove_r:    Rect,
}

Composer_Followup_Hit :: struct {
	tray_r:    Rect,
	rows:      [QUEUE_ROWS + 1]Composer_Queue_Row_Hit, // one more while scrolled between two
	row_count: int,
}

@(private = "file")
Queue_Slide :: struct {
	key: u64,
	y:   f32, // where the row belongs, up from the composer
	sp:  Spring, // how far it still is from there
}

@(private = "file", thread_local) // tests draw on several threads
g_queue_list: struct {
	tid:    [64]u8,
	tid_n:  int,
	n:      int,
	held:   bool,
	rows:   int, // what fits
	up:     f32, // scrolled up from the newest
	slides: [24]Queue_Slide,
	slid_n: int,
	clock:  f64,
}

// Each frame, before anything asks for the height. `space`: from the chat's top to the composer.
queue_tray_sync :: proc(app: ^App_State, th: ^Store_Thread, space: f32) {
	q := &g_queue_list
	tid := th != nil ? th.id : ""
	if string(q.tid[:q.tid_n]) != tid[:min(len(tid), len(q.tid))] {
		q^ = {}
		q.tid_n = copy(q.tid[:], tid)
	}
	n := th != nil ? len(th.queued) : 0
	q.held = th != nil && th.queue_held
	q.rows = clamp(int(space * 0.4 / QUEUE_ROW_H), 2, QUEUE_ROWS)
	if n > q.n { // just written: show it, and at once, it came from the keyboard
		q.up = 0
		q.slid_n = 0
	}
	q.n = n
	q.up = clamp(q.up, 0, f32(max(0, n - q.rows)) * QUEUE_ROW_H)
	// Emptied the box: what is typed next is a new message.
	if len(tid) > 0 && g_queue_edit.tid == tid && app.composer_field.len == 0 && app.composer_field.marked_len == 0 && len(app.composer_attachments) == 0 && g_paste_chips.n == 0 {
		queue_edit_clear()
	}
}

queue_tray_wheel :: proc(app: ^App_State, x, y, dy: f32) -> bool {
	q := &g_queue_list
	r := app.composer_followup_hit.tray_r
	if q.n <= queue_rows_shown(q.n) || r.w <= 0 || !rect_contains(r, x, y) do return false
	q.up = clamp(q.up + dy, 0, f32(q.n - queue_rows_shown(q.n)) * QUEUE_ROW_H)
	return true
}

@(private = "file")
queue_rows_shown :: proc(n: int) -> int {
	return min(n, g_queue_list.rows > 0 ? g_queue_list.rows : QUEUE_ROWS)
}

composer_queue_tray_height :: proc(queued_count: int) -> f32 {
	if queued_count <= 0 do return 0.0
	return QUEUE_PAD * 2 + f32(queue_rows_shown(queued_count)) * QUEUE_ROW_H
}

// What row `i` offers. Nothing when it already goes as early as it can.
@(private = "file")
queue_row_action :: proc(q: ^Queued_Message, i: int, comp: Composer_Send) -> (label: Str_Id, ok: bool) {
	if !comp.busy do return .Queue_Send_Now, true
	if q.steer do return {}, false
	if !comp.no_steer do return .Queue_Send_Now, true
	return .Queue_Send_First, i > 0
}

@(thread_local)
g_queue_motion: bool // tests draw rows at rest unless they ask for the slide

// Rows glide to a new place (one was sent, removed or put first), so the eye can follow which.
@(private = "file")
queue_slide :: proc(old: []Queue_Slide, id: string, y, dt: f32, still: bool) -> (s: Queue_Slide, moving: bool) {
	s = Queue_Slide{key = hash.fnv64a(transmute([]u8)id), y = y}
	if still do return
	for o in old do if o.key == s.key {
		s.sp = o.sp
		s.sp.value += o.y - y
		moving = spring_step(&s.sp, dt, 0.18, eps = SPRING_EPS_PX)
		return
	}
	return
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
) -> (anim: bool) {
	if out_hit != nil {
		out_hit.tray_r = {}
		out_hit.row_count = 0
	}
	n := len(queued)
	if n == 0 do return
	st := &g_queue_list
	loc := g_app.locale
	dt := f32(clamp(g_app.elapsed_sec - st.clock, 0, 0.05))
	st.clock = g_app.elapsed_sec
	still := diri_os_reduce_motion()
	when ODIN_TEST do still = !g_queue_motion

	h := composer_queue_tray_height(n)
	tray_glass := glass_enabled() && !glass_workspace_covered()
	tray_gap: f32 = tray_glass ? 8.0 : 0.0
	tray_inset: f32 = tray_glass ? 4.0 : QUEUE_INSET
	tray_r := Rect{comp_r.x + tray_inset, comp_r.y - h - tray_gap, max(120.0, comp_r.w - tray_inset * 2), h}
	if out_hit != nil do out_hit.tray_r = tray_r

	qt_tok: Glass_Token
	clip0 := dl.clip
	fill := composer_box_fill(th, true)
	if tray_glass {
		tray_rad := min(18.0, h * 0.5)
		qt_tok = glass_surface_begin(dl, GLASS_ID_QUEUE_TRAY, tray_r, tray_rad, interactive = true, merge_group = 1)
		clip0 = clip_push(dl, tray_r)
	} else {
		// Its lower end runs under the composer, which is drawn after it.
		under := Rect{tray_r.x, tray_r.y, tray_r.w, h + 18.0}
		clip0 = clip_push(dl, Rect{under.x, under.y, under.w, h + 1.0})
		draw_rect(dl, under, fill, 14.0, th.border, 1.0)
	}
	defer {
		dl.clip = clip0
		if tray_glass do glass_surface_end(dl, qt_tok)
	}

	list := Rect{tray_r.x, tray_r.y + QUEUE_PAD, tray_r.w, h - QUEUE_PAD * 2}
	text_x := tray_r.x + 14.0

	content_h := f32(n) * QUEUE_ROW_H
	max_up := content_h - list.h
	up := clamp(st.up, 0, max_up)
	clip1 := clip_push(dl, list)
	defer dl.clip = clip1
	fade0 := dl.fade
	defer dl.fade = fade0
	if max_up > 0.5 {
		top, bot := scroll_fade_strengths(max_up - up, content_h, list.h, QUEUE_ROW_H)
		dl.fade = Scroll_Fade{list.y, list.y + list.h, QUEUE_ROW_H, f32(u32(top * 255 + 0.5) * 256 + u32(bot * 255 + 0.5))}
	}

	old := st.slides
	old_n := st.slid_n
	st.slid_n = 0
	for i in 0 ..< min(n, len(st.slides)) {
		moving: bool
		st.slides[i], moving = queue_slide(old[:old_n], queued[i].id, -f32(n - i) * QUEUE_ROW_H, dt, still)
		st.slid_n += 1
		anim |= moving
	}
	over := !blocked && rect_contains(list, mx, my)
	// The one put first passes over the others, on a plate of its own, so it is drawn last.
	for pass in 0 ..< 2 do for i in 0 ..< n {
		q := &queued[i]
		rel := f32(n - i) * QUEUE_ROW_H
		shift := i < st.slid_n ? st.slides[i].sp.value : 0
		moving := shift != 0
		if (shift > 0) != (pass == 1) do continue
		rel -= shift
		row_r := Rect{text_x - 9.0, list.y + list.h - rel + up, tray_r.x + tray_r.w - 5.0 - (text_x - 9.0), QUEUE_ROW_H}
		if row_r.y + row_r.h <= list.y || row_r.y >= list.y + list.h do continue
		hov := over && !moving && rect_contains(row_r, mx, my)
		if shift > 0 do draw_rect(dl, row_r, fill, 8.0)
		if hov || shift > 0 do draw_rect(dl, row_r, th.hover_fill, 8.0)

		right := row_r.x + row_r.w - 4.0
		rem_r, up_r, down_r, up_hit, down_hit, act_r: Rect
		icons_left := right
		if hov {
			rem_r = Rect{right - 22.0, row_r.y + 3.0, 22.0, 22.0}
			xhov := rect_contains(rem_r, mx, my)
			if xhov do draw_rect(dl, rem_r, th.active_fill, 6.0)
			draw_ui_icon(dl, .X_Close, rem_r.x + 11.0, rem_r.y + 11.0, 11.0, xhov ? th.text : th.text_muted)
			icons_left = rem_r.x

			if n >= 2 {
				can_down := i + 1 < n
				down_r = Rect{rem_r.x - 24.0, row_r.y + 3.0, 22.0, 22.0}
				dhov := can_down && rect_contains(down_r, mx, my)
				if dhov do draw_rect(dl, down_r, th.active_fill, 6.0)
				dcol := dhov ? th.text : th.text_muted
				if !can_down do dcol[3] *= 0.30
				draw_ui_icon(dl, .Chevron_Down, down_r.x + 11.0, down_r.y + 11.0, 11.5, dcol)
				if can_down {
					down_hit = down_r
					tip_hov(dhov, down_r, tr(loc, .Queue_Move_Down))
				}

				can_up := i > 0
				up_r = Rect{down_r.x - 22.0, row_r.y + 3.0, 22.0, 22.0}
				uhov := can_up && rect_contains(up_r, mx, my)
				if uhov do draw_rect(dl, up_r, th.active_fill, 6.0)
				ucol := uhov ? th.text : th.text_muted
				if !can_up do ucol[3] *= 0.30
				draw_ui_icon(dl, .Chevron_Up, up_r.x + 11.0, up_r.y + 11.0, 11.5, ucol)
				if can_up {
					up_hit = up_r
					tip_hov(uhov, up_r, tr(loc, .Queue_Move_Up))
				}

				icons_left = up_r.x
			}
		}
		// Stopped: the one thing left to decide is in sight without pointing at anything.
		if act, ok := queue_row_action(q, i, comp); ok && (hov || (st.held && i == 0)) {
			s := tr(loc, act)
			w := measure_text(s, QUEUE_CAP) + 16.0
			act_right := hov ? icons_left - 4.0 : right - 26.0
			act_r = Rect{act_right - w, row_r.y + 3.0, w, 22.0}
			if hov && rect_contains(act_r, mx, my) do draw_rect(dl, act_r, th.active_fill, 6.0)
			draw_text_centered_y(dl, s, act_r.x + 8.0, act_r, QUEUE_CAP, th.text)
		}

		pv := q.prompt
		if nl := strings.index_byte(pv, '\n'); nl >= 0 do pv = strings.trim_space(pv[:nl])
		if len(q.attachments) > 0 do pv = fmt.tprintf("%s  +%d", pv, len(q.attachments))
		end := act_r.w > 0 ? act_r.x : (hov ? icons_left : row_r.x + row_r.w)
		draw_text_ellipsized(dl, pv, text_x, row_r, max(20.0, end - 8.0 - text_x), QUEUE_PT, hov ? th.text : th.text_secondary)

		// A row on the move takes no click: a double click would act on the one that slid in.
		if out_hit != nil && !moving && out_hit.row_count < len(out_hit.rows) {
			out_hit.rows[out_hit.row_count] = {
				queue_idx   = i,
				row_r       = rect_intersect(row_r, list),
				steer_r     = act_r,
				move_up_r   = up_hit,
				move_down_r = down_hit,
				remove_r    = rem_r,
			}
			out_hit.row_count += 1
		}
	}
	return
}
