package diri

import "core:strings"
import "core:testing"

// Agent alerts (Settings > Notifications), after T3 Code's ThreadNotificationCoordinator:
// a run that finishes, fails or starts waiting on the user posts a system notification
// ("<thread title>" / "Finished" | "Failed" | "Needs your input") when that thread is not on
// screen or Diri is not the active app. "Completion sound" plays a quiet system sound for
// finished/failed runs under the same condition. The dock badge counts alerted threads the
// user has not looked at yet; viewing the thread clears it.
//
// Transitions are detected once per frame in `alerts_tick` from the sidebar roster
// (`Agent_Thread.is_thinking` / `.needs_attention`), which sync_app_from_daemon and
// poll_all_terminals already keep current for chats and terminal agents alike. The steady state
// is one id compare and two bool compares per session; no allocation, no message scans.

Alert_Kind :: enum u8 {
	None,
	Finished,
	Failed,
	Needs_Input,
}

Alert_Obs :: struct {
	running:   bool,
	attention: bool,
	silent:    bool, // archived / not an agent: track state, never alert
}

ALERT_ID_CAP :: 64

Alert_Slot :: struct {
	id_buf:    [ALERT_ID_CAP]u8,
	id_len:    int,
	running:   bool,
	attention: bool,
	unread:    bool, // alerted while unseen; counts toward the dock badge
}

Alert_Tracker :: struct {
	slots:        [MAX_AGENTS]Alert_Slot, // aligned with app.agents by index
	count:        int,
	scratch:      [MAX_AGENTS]Alert_Slot,
	badge:        i32, // last value sent to the dock
	os_ready:     bool,
	auth_asked:   bool,
	unread_count: int,
}

g_alerts: Alert_Tracker

alert_slot_id :: proc(s: ^Alert_Slot) -> string {
	return string(s.id_buf[:s.id_len])
}

// Pure transition rule. Needs-input wins over completion; a stop that leaves the thread waiting
// on the user is reported once, as Needs_Input.
alert_transition :: proc(prev_running, prev_attention: bool, next: Alert_Obs) -> Alert_Kind {
	if next.silent do return .None
	if next.attention && !prev_attention do return .Needs_Input
	if prev_running && !next.running && !next.attention do return .Finished
	return .None
}

// Realigns slots with `ids` (only when the roster order changed), then records each observation
// and writes the transition into `fires`. A session seen for the first time never fires.
alert_tracker_step :: proc(tr: ^Alert_Tracker, ids: []string, obs: []Alert_Obs, fires: []Alert_Kind) -> (any_fire: bool) {
	n := min(len(ids), len(obs), len(fires), MAX_AGENTS)
	aligned := tr.count == n
	if aligned {
		for i in 0 ..< n {
			if alert_slot_id(&tr.slots[i]) != ids[i] {
				aligned = false
				break
			}
		}
	}
	if !aligned {
		for i in 0 ..< n {
			ns := &tr.scratch[i]
			ns^ = {}
			found := false
			if len(ids[i]) > 0 {
				for j in 0 ..< tr.count {
					if alert_slot_id(&tr.slots[j]) == ids[i] {
						ns^ = tr.slots[j]
						found = true
						break
					}
				}
			}
			if !found {
				ns.id_len = min(len(ids[i]), ALERT_ID_CAP)
				copy(ns.id_buf[:ns.id_len], ids[i][:ns.id_len])
				ns.running = obs[i].running
				ns.attention = obs[i].attention
			}
		}
		for i in 0 ..< n do tr.slots[i] = tr.scratch[i]
		tr.count = n
	}
	for i in 0 ..< n {
		s := &tr.slots[i]
		fires[i] = .None
		// Sessions without a stable id cannot be routed back to; never alert for them.
		if len(ids[i]) > 0 && len(ids[i]) <= ALERT_ID_CAP {
			fires[i] = alert_transition(s.running, s.attention, obs[i])
		}
		s.running = obs[i].running
		s.attention = obs[i].attention
		if fires[i] != .None do any_fire = true
	}
	return
}

alert_tracker_unread :: proc(tr: ^Alert_Tracker) -> int {
	c := 0
	for i in 0 ..< tr.count do if tr.slots[i].unread do c += 1
	return c
}

alert_body :: proc(loc: Locale, kind: Alert_Kind) -> string {
	switch kind {
	case .None:
	case .Finished:
		switch loc {
		case .EN: return "Finished"
		case .ES: return "Terminado"
		case .ZH: return "已完成"
		}
	case .Failed:
		switch loc {
		case .EN: return "Failed"
		case .ES: return "Falló"
		case .ZH: return "失败"
		}
	case .Needs_Input:
		switch loc {
		case .EN: return "Needs your input"
		case .ES: return "Necesita tu respuesta"
		case .ZH: return "需要你的输入"
		}
	}
	return ""
}

// Once per frame, after the daemon sync and terminal poll.
alerts_tick :: proc(app: ^App_State) {
	tr := &g_alerts
	if !tr.os_ready && app.prefs_synced_once {
		tr.os_ready = true
		_ = diri_os_notify_setup(false)
	}
	if app.alerts_on && app.prefs_synced_once && !tr.auth_asked {
		tr.auth_asked = true
		_ = diri_os_notify_setup(true)
	}

	n := min(app.agent_count, MAX_AGENTS)
	ids: [MAX_AGENTS]string
	obs: [MAX_AGENTS]Alert_Obs
	fires: [MAX_AGENTS]Alert_Kind
	for i in 0 ..< n {
		a := &app.agents[i]
		ids[i] = agent_id(a)
		is_agent := a.kind == .Chat || a.kind == .Terminal
		obs[i] = Alert_Obs{
			running   = a.is_thinking,
			attention = a.needs_attention,
			silent    = !is_agent || a.archived,
		}
	}
	any_fire := alert_tracker_step(tr, ids[:n], obs[:n], fires[:n])
	if !any_fire && tr.unread_count == 0 && tr.badge == 0 do return

	app_active := diri_os_app_is_active()
	idbuf: [ALERT_ID_CAP + 1]u8
	if any_fire {
		played := false
		for i in 0 ..< n {
			kind := fires[i]
			if kind == .None do continue
			if app_active && is_agent_visible(app, i) do continue
			a := &app.agents[i]
			if kind == .Finished && a.kind == .Chat {
				if dt := app_store_thread_for_agent(app, i); dt != nil && len(dt.last_error) > 0 {
					kind = .Failed
				}
			}
			tr.slots[i].unread = true
			if app.alerts_on {
				copy(idbuf[:], ids[i])
				idbuf[len(ids[i])] = 0
				title := strings.clone_to_cstring(agent_title(a, app.locale), context.temp_allocator)
				body := strings.clone_to_cstring(alert_body(app.locale, kind), context.temp_allocator)
				diri_os_notify_post(cstring(raw_data(idbuf[:])), title, body)
			}
			if app.sounds_on && !played && (kind == .Finished || kind == .Failed) {
				played = true
				diri_os_play_alert_sound()
			}
		}
	}

	// Viewing an alerted thread (in the foreground) marks it seen and withdraws its notification.
	if app_active {
		for i in 0 ..< tr.count {
			s := &tr.slots[i]
			if !s.unread || !is_agent_visible(app, i) do continue
			s.unread = false
			copy(idbuf[:], alert_slot_id(s))
			idbuf[s.id_len] = 0
			diri_os_notify_remove(cstring(raw_data(idbuf[:])))
		}
	}
	tr.unread_count = alert_tracker_unread(tr)
	want := app.alerts_on ? i32(tr.unread_count) : 0
	if want != tr.badge {
		tr.badge = want
		diri_os_set_dock_badge(want)
	}
}

// A clicked notification: focus that thread.
alerts_open_thread :: proc(app: ^App_State, thread_id: string) {
	if len(thread_id) == 0 do return
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == thread_id {
			select_agent(app, i)
			return
		}
	}
}

@(test)
test_alert_transition_rules :: proc(t: ^testing.T) {
	testing.expect_value(t, alert_transition(true, false, {running = false}), Alert_Kind.Finished)
	testing.expect_value(t, alert_transition(true, false, {running = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(false, false, {running = false}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(false, false, {running = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(true, false, {running = true, attention = true}), Alert_Kind.Needs_Input)
	testing.expect_value(t, alert_transition(true, false, {running = false, attention = true}), Alert_Kind.Needs_Input)
	testing.expect_value(t, alert_transition(false, true, {attention = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(true, true, {running = false, attention = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(true, false, {running = false, silent = true}), Alert_Kind.None)
}

@(test)
test_alert_tracker_step_detects_once :: proc(t: ^testing.T) {
	tr := new(Alert_Tracker)
	defer free(tr)
	fires: [3]Alert_Kind

	ids := []string{"t-1", "t-2", "t-3"}
	// First sighting never fires, even for a thread that is already done or waiting.
	any := alert_tracker_step(tr, ids, []Alert_Obs{{running = true}, {}, {attention = true}}, fires[:])
	testing.expect(t, !any, "first sighting is silent")

	// t-1 finishes: fires exactly once.
	any = alert_tracker_step(tr, ids, []Alert_Obs{{}, {}, {attention = true}}, fires[:])
	testing.expect(t, any)
	testing.expect_value(t, fires[0], Alert_Kind.Finished)
	testing.expect_value(t, fires[2], Alert_Kind.None)
	any = alert_tracker_step(tr, ids, []Alert_Obs{{}, {}, {attention = true}}, fires[:])
	testing.expect(t, !any, "steady state never re-fires")

	// t-2 starts and needs approval.
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {running = true}, {}}, fires[:])
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {running = true, attention = true}, {}}, fires[:])
	testing.expect_value(t, fires[1], Alert_Kind.Needs_Input)
	// Approved, keeps running, then finishes: a completion follows.
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {running = true}, {}}, fires[:])
	testing.expect_value(t, fires[1], Alert_Kind.None)
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {}, {}}, fires[:])
	testing.expect_value(t, fires[1], Alert_Kind.Finished)
}

@(test)
test_alert_tracker_survives_reorder :: proc(t: ^testing.T) {
	tr := new(Alert_Tracker)
	defer free(tr)
	fires: [3]Alert_Kind

	_ = alert_tracker_step(tr, []string{"a", "b"}, []Alert_Obs{{running = true}, {running = true}}, fires[:2])
	tr.slots[1].unread = true
	// Roster re-sorted, a new session appears, and "b" finishes in the same sync.
	any := alert_tracker_step(tr, []string{"c", "b", "a"}, []Alert_Obs{{}, {}, {running = true}}, fires[:])
	testing.expect(t, any)
	testing.expect_value(t, fires[0], Alert_Kind.None) // new: silent
	testing.expect_value(t, fires[1], Alert_Kind.Finished)
	testing.expect_value(t, fires[2], Alert_Kind.None)
	testing.expect(t, tr.slots[1].unread, "unread follows its id across a reorder")
	testing.expect_value(t, alert_tracker_unread(tr), 1)

	// A removed session drops out; its unread mark goes with it.
	_ = alert_tracker_step(tr, []string{"c", "a"}, []Alert_Obs{{}, {running = true}}, fires[:2])
	testing.expect_value(t, tr.count, 2)
	testing.expect_value(t, alert_tracker_unread(tr), 0)

	// Sessions with no id never alert.
	_ = alert_tracker_step(tr, []string{"", "a"}, []Alert_Obs{{running = true}, {running = true}}, fires[:2])
	any = alert_tracker_step(tr, []string{"", "a"}, []Alert_Obs{{}, {running = true}}, fires[:2])
	testing.expect(t, !any)
}
