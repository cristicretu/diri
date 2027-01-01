package diri

import "core:fmt"
import "core:strings"

// What a pane without the focus shows in its title and over its message box (the box itself is
// composer_rest.odin's): its own branch and changes, and the card of a question it waits on. All of it is
// where the focused pane has it, so the focus moving changes how bright a pane is and nothing else.

// ── Its branch ───────────────────────────────────────────────────────────────

// app.ws_inspect is the focused session's. This is the same for a resting pane, from the same scans.
@(private = "file")
Rest_Ws :: struct {
	id_buf:     [64]u8, // the session it is of
	id_len:     int,
	msgs:       int,
	running:    bool,
	prt_gen:    int,
	key_buf:    [640]u8, // folder + PR + thread (ws_inspect_key)
	key_len:    int,
	want, late: bool, // to be scanned; `late`: even if it was just scanned (a run ended)
	at:         f64,  // the scan `state` is from
	state:      Workspace_Inspect_State,
}

@(private = "file")
g_rest_ws: [MAX_SPLIT_PANES]Rest_Ws

@(private = "file")
Rest_Was :: struct {
	agent:  int,
	id_buf: type_of(App_State{}.active_thread_id_buf),
	id_len: int,
}

// Session `ai` of pane `pi` in the focused one's place, for what is only ever asked about the session with
// the focus. Reading and drawing only, and until rest_lend_end.
@(private = "file")
rest_lend :: proc(app: ^App_State, pi, ai: int) -> (was: Rest_Was) {
	was = {app.active_agent, app.active_thread_id_buf, app.active_thread_id_len}
	app.active_agent = ai
	app_set_active_thread_id(app, agent_id(&app.agents[ai]))
	swap_big(&app.ws_inspect, &g_rest_ws[pi].state)
	return
}

@(private = "file")
rest_lend_end :: proc(app: ^App_State, pi: int, was: Rest_Was) {
	app.active_agent, app.active_thread_id_buf, app.active_thread_id_len = was.agent, was.id_buf, was.id_len
	swap_big(&app.ws_inspect, &g_rest_ws[pi].state)
}

// Keeps what the resting panes on screen show about their folders up to date: a scan when a session is first
// seen, when a message lands and when a run ends, one at a time and after the focused one's.
split_rest_ws_tick :: proc(app: ^App_State) {
	si := split_active_index(app)
	if si < 0 do return
	sp, vis := &app.splits[si], &app.split_vis
	for pi in 0 ..< sp.pane_count {
		ai := sp.panes[pi]
		if pi == sp.focused || ai < 0 || ai >= app.agent_count || !vis.pane_on[pi] || vis.pane_folded[pi] do continue
		a, w := &app.agents[ai], &g_rest_ws[pi]
		id := agent_id(a)
		same := id == string(w.id_buf[:w.id_len])
		if !same {
			w^ = {}
			ws_set(w.id_buf[:], &w.id_len, id)
		}
		if row_kind(a) != .Chat && row_kind(a) != .Terminal do continue
		msgs, running := len(row_offline_msgs(a)), false
		if st := app_store_thread_for_agent(app, ai); st != nil do msgs, running = len(st.messages), st.running
		if !same || msgs != w.msgs || running != w.running || g_prt_gen != w.prt_gen {
			was := rest_lend(app, pi, ai)
			cwd, pr := prt_thread_location(app) // pr_tracking.odin
			key := ws_inspect_key(cwd, pr)
			rest_lend_end(app, pi, was)
			w.want ||= !same || (!running && (msgs != w.msgs || w.running)) || key != string(w.key_buf[:w.key_len])
			w.late ||= same && w.running && !running
			ws_set(w.key_buf[:], &w.key_len, len(key) <= len(w.key_buf) ? key : "")
			w.msgs, w.running, w.prt_gen = msgs, running, g_prt_gen
		}
		key := string(w.key_buf[:w.key_len])
		if c := ws_cache_find(key); c != nil && c.state.scanned_at_sec != w.at {
			w.state = c.state // a line of its own: it is large (scripts/big_copies.py)
			w.at = c.state.scanned_at_sec
		}
		if key == "" || !w.want || g_bg_ws_in_flight do continue
		if w.late || w.at <= 0 || app.elapsed_sec - w.at >= 15 do ws_inspect_start(key, ai)
		w.want, w.late = false, false
	}
}

// Whether a resting pane shows what the scan `key` found.
split_rest_ws_shows :: proc(key: string) -> bool {
	for &w in g_rest_ws do if w.key_len > 0 && string(w.key_buf[:w.key_len]) == key do return true
	return false
}

// The branch in the title of resting pane `pi`. Returns where the title must stop.
split_rest_branch :: proc(dl: ^Draw_List, app: ^App_State, sp: ^Split_Tab, pi: int, sheet: Rect, cy, right: f32, th: ^Theme) -> f32 {
	was := rest_lend(app, pi, sp.panes[pi])
	defer rest_lend_end(app, pi, was)
	prt_apply_active(app) // the PR the thread is known to have
	r := toolbar_pane_branch(app, sp, pi, sheet, app.split_vis.corner_r, cy) // toolbar.odin
	if r.w <= 0 do return right
	toolbar_draw_branch(dl, app, r, false, false, 0, th)
	return r.x - 10
}

// ── The cards over its message box ───────────────────────────────────────────

@(private = "file")
Rest_Card :: struct {
	key:  u64,
	anim: FF_Ask_Anim,
}

@(private = "file")
g_rest_cards: [MAX_SPLIT_PANES][3]Rest_Card

// The approvals and the question chat `ai` waits on, as the focused chat docks them (composer_cards_draw): seen,
// not answered, since a press here gives the pane the focus. Returns the room they take, and only that without
// a `dl`. `room` is the chat's height with nothing docked.
split_rest_cards :: proc(dl: ^Draw_List, app: ^App_State, pi, ai: int, live: ^Store_Thread, comp: Rect, room: f32, th: ^Theme, dt: f32) -> (pad: f32, anim: bool) {
	if live == nil do return
	card :: proc(dl: ^Draw_List, slot: ^Rest_Card, id: string, spec: ^FF_Ask_Spec, comp: Rect, pad: ^f32, th: ^Theme, dt: f32) -> (anim: bool) {
		w := max(160.0, comp.w)
		h := ff_ask_card_height(spec, w)
		if dl != nil {
			if k := text_hash(id); slot.key != k {
				slot.key = k
				ff_ask_anim_reset(&slot.anim)
			}
			_, anim = draw_ff_ask_card(dl, {comp.x, comp.y - pad^ - 8 - h, w, h}, spec, &slot.anim, th, -1e6, -1e6, true, dt)
		}
		pad^ += h + 8
		return
	}
	d := thread_draft_at(app, td_key_agent(app, ai)) // thread_drafts.odin
	keys := d == nil || (len(strings.trim_space(d.body.text)) == 0 && len(d.body.atts) == 0) // as ask_keys_owner has it
	compact := app.size_tier == .Compact
	slots := &g_rest_cards[pi]

	ap := approval_ui_next(live) // approvals_ui.odin
	u, q := ask_rest(live) // ask_ui.odin
	pending := app.client.state.pending_approvals[:]
	if idx, cnt := events_find_active_approval_for_thread(pending, live.id); idx >= 0 && cnt > 0 {
		opts: [3]FF_Ask_Option
		spec := events_approval_build_spec(&pending[idx], cnt, compact, &opts)
		spec.hide_keys = !keys || ap != nil || q != nil
		anim |= card(dl, &slots[0], pending[idx].id, &spec, comp, &pad, th, dt)
	}
	over := pad
	if ap != nil {
		opts: [3]FF_Ask_Option
		spec := approval_ui_build_spec(live, ap, compact, &opts)
		spec.preview_expanded &&= string(g_perm_ui.bound_buf[:g_perm_ui.bound_len]) == ap.id
		spec.hide_keys = !keys
		anim |= card(dl, &slots[1], ap.id, &spec, comp, &pad, th, dt)
	}
	if q != nil {
		opts: [FF_ASK_MAX_OPTS]FF_Ask_Option
		spec := ask_ui_build_spec(&u, q, app.locale, compact, &opts)
		spec.hide_keys = !keys || ap != nil
		u.room = max(1, room - over)
		spec.max_h = ask_ui_max_h(&u, pad - over)
		anim |= card(dl, &slots[2], fmt.tprintf("%s|%d", q.id, u.q_index), &spec, comp, &pad, th, dt)
	}
	return
}
