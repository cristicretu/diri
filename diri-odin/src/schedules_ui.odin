package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:math/rand"
import "core:mem/virtual"
import "core:strings"

// Scheduled tasks in the app:
//
// Create  The page's New (sched_editor.odin), or type a time into the composer: "every weekday
//         at 9, check CI and fix flakes". Scheduling from the composer is opt-in: Return always
//         sends a normal message unless the user clicks the quiet schedule chip in the footer to
//         arm it (or starts from ⌘K "Schedule a task"). While armed, the chip turns active with ✕
//         to disarm and Return schedules the task. In an open chat, "repeat this every morning"
//         (or a bare time like "tonight") offers to schedule that chat's task on click, without
//         hijacking Return. Agents use the diri_schedule_agent MCP tool.
// Live    A clock button beside the sidebar's filter button, only when there are schedules
//         (sched_button.odin): the working mark while a run works, a red dot for an unread
//         failure. Runs are normal chat rows in their project; opening one marks it read.
// Page    sched_page.odin: the list, a schedule, and its editor, in the main pane like a session.
//
// Run threads are tagged "sched:<id>". Finished runs don't ring; failed ones use the Failed alert
// and its sound (alerts.odin).

Sched_C_Run :: struct {
	rid, tid, err, result: string,
	due, at, end:          i64,
	state:                 Sched_Run_State,
	why:                   Sched_Why,
	missed:                int,
	seen:                  bool,
	gate_skipped:          bool,
	gate_exit:             int,
	gate_timeout:          bool,
}

Sched_C :: struct {
	id, name, prompt, model_id, extra_args, cwd, host, label: string,
	effort:                                                   Effort_Level,
	group_idx:                                                int,
	rule:                                         Sched_Rule,
	paused, wake_mac:                             bool,
	gate_script:                                  string,
	gate_timeout_s:                               int,
	last_gate_skipped_at:                         i64,
	last_gate_exit:                               int,
	next_due:                                     i64,
	runs:                                         []Sched_C_Run, // newest first
	note:                                         string, // shown instead of "Paused"
}

Sched_Page :: enum u8 {
	None,
	List,
	Detail,
	Edit,
}

Sched_UI :: struct {
	arena:       virtual.Arena,
	arena_ok:    bool,
	list:        []Sched_C,
	wake_ok:     bool,
	wake_helper: bool,
	loaded:      bool,
	version:     u64,
	using view:  Sched_View, // sched_page.odin

	// Composer (opt-in: Return sends normally unless armed via the chip or ⌘K "Schedule a task")
	det_hash:     u64,
	det_text_gen: u64,
	det_has_gen:  bool,
	det_in_chat:  bool,
	det:          Sched_Detect,
	det_text:    [4096]u8,
	det_len:     int,
	armed:       bool,
	armed_ctx:   u64,
	chip_r:      Rect,
	chip_x_r:    Rect,
}

g_sched_ui: Sched_UI

// ── Client state ────────────────────────────────────────────────────────────

// `ev:"sched_state"` from the daemon. Returns true when the app should redraw.
sched_client_apply :: proc(obj: json.Object) -> bool {
	u := &g_sched_ui
	if !u.arena_ok {
		if virtual.arena_init_growing(&u.arena) != nil do return false
		u.arena_ok = true
	}
	free_all(virtual.arena_allocator(&u.arena))
	al := virtual.arena_allocator(&u.arena)
	u.wake_ok = json_obj_bool(obj, "wake_ok", false)
	u.wake_helper = json_obj_bool(obj, "wake_helper", false)
	u.list = {}
	arr, ok := obj["schedules"].(json.Array)
	if !ok do return true
	out := make([]Sched_C, len(arr), al)
	n := 0
	for it in arr {
		o, is_o := it.(json.Object)
		if !is_o do continue
		s := &out[n]
		n += 1
		s.id = strings.clone(json_obj_str(o, "id", ""), al)
		s.name = strings.clone(json_obj_str(o, "name", ""), al)
		s.prompt = strings.clone(json_obj_str(o, "prompt", ""), al)
		s.model_id = strings.clone(json_obj_str(o, "model_id", ""), al)
		s.effort, _ = effort_parse(json_obj_str(o, "effort", ""))
		s.extra_args = strings.clone(json_obj_str(o, "extra_args", ""), al)
		s.cwd = strings.clone(json_obj_str(o, "cwd", ""), al)
		s.host = strings.clone(json_obj_str(o, "host", ""), al)
		s.label = strings.clone(json_obj_str(o, "label", ""), al)
		s.group_idx = json_obj_int(o, "group_idx", -1)
		s.paused = json_obj_bool(o, "paused", false)
		s.wake_mac = json_obj_bool(o, "wake_mac", false)
		s.gate_script = strings.clone(strings.trim_space(json_obj_str(o, "gate_script", "")), al)
		s.gate_timeout_s = sched_gate_timeout_clamp(json_obj_int(o, "gate_timeout_s", 0))
		s.last_gate_skipped_at = json_obj_i64(o, "last_gate_skipped_at", 0)
		s.last_gate_exit = json_obj_int(o, "last_gate_exit", 0)
		s.next_due = json_obj_i64(o, "next_due", 0)
		s.note = strings.clone(json_obj_str(o, "note", ""), al)
		if rv, has := o["rule"]; has {
			if ro, is_ro := rv.(json.Object); is_ro do s.rule = sched_rule_from_obj(ro)
		}
		if ra, has := o["runs"].(json.Array); has {
			runs := make([]Sched_C_Run, len(ra), al)
			k := 0
			for rit in ra {
				ro, is_ro := rit.(json.Object)
				if !is_ro do continue
				runs[k] = Sched_C_Run{
					rid          = strings.clone(json_obj_str(ro, "rid", ""), al),
					tid          = strings.clone(json_obj_str(ro, "tid", ""), al),
					err          = strings.clone(json_obj_str(ro, "err", ""), al),
					result       = strings.clone(json_obj_str(ro, "result", ""), al),
					due          = json_obj_i64(ro, "due", 0),
					at           = json_obj_i64(ro, "at", 0),
					end          = json_obj_i64(ro, "end", 0),
					state        = sched_run_state_from(json_obj_str(ro, "st", "done")),
					why          = sched_why_from(json_obj_str(ro, "why", "")),
					missed       = json_obj_int(ro, "missed", 0),
					seen         = json_obj_bool(ro, "seen", false),
					gate_skipped = json_obj_bool(ro, "gate_skipped", false),
					gate_exit    = json_obj_int(ro, "gate_exit", 0),
					gate_timeout = json_obj_bool(ro, "gate_timeout", false),
				}
				k += 1
			}
			s.runs = runs[:k]
		}
	}
	u.list = out[:n]
	usage_schedules(u.list) // analytics_usage.odin
	if !u.loaded do d1_sched_auto_import() // diri1_move_ui.odin
	u.loaded = true
	u.version += 1
	g_app.sbg.dirty = true
	return true
}

sched_client_send :: proc(app: ^App_State, line: string) -> bool {
	when ODIN_TEST {
		k := min(len(line), len(g_sched_list.test_sent))
		copy(g_sched_list.test_sent[:k], line[:k])
		g_sched_list.test_sent_len = k
		g_sched_list.test_sent_count += 1
		if g_sched_list.test_accept do return true
	}
	return daemon_client_write_line(&app.client, line)
}

sched_send_simple :: proc(app: ^App_State, op, id: string, extra := "") {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"%s","id":`, op)
	json_write_str(&sb, id)
	strings.write_string(&sb, extra)
	strings.write_byte(&sb, '}')
	_ = sched_client_send(app, strings.to_string(sb))
}

// ── Which threads are runs ──────────────────────────────────────────────────

sched_thread_is_run :: proc(th: ^Store_Thread) -> bool {
	return th != nil && strings.has_prefix(th.event_route_id, SCHED_ROUTE_PREFIX)
}

sched_agent_is_run :: proc(app: ^App_State, i: int) -> bool {
	return sched_thread_is_run(app_store_thread_for_agent(app, i))
}

// The schedule and run index a thread id belongs to.
sched_find_run_by_tid :: proc(tid: string) -> (si: int, ri: int) {
	if len(tid) == 0 do return -1, -1
	for &s, i in g_sched_ui.list {
		for &r, j in s.runs do if r.tid == tid do return i, j
	}
	return -1, -1
}

// Open a run's session (reopening it from history if it was closed) and mark it read.
sched_open_run :: proc(app: ^App_State, si, ri: int) {
	if si < 0 || si >= len(g_sched_ui.list) do return
	s := &g_sched_ui.list[si]
	if ri < 0 || ri >= len(s.runs) do return
	r := &s.runs[ri]
	if len(r.tid) == 0 do return
	if !r.seen && r.state != .Running {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `,"rid":`)
		json_write_str(&sb, r.rid)
		sched_send_simple(app, "sched_seen", s.id, strings.to_string(sb))
	}
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == r.tid {
			select_agent(app, i)
			return
		}
	}
	journal_gui_reopen(app, r.tid) // selects it once it is back, which leaves the page
}

// ── Composer ────────────────────────────────────────────────────────────────

sched_composer_text :: proc(app: ^App_State) -> string {
	f := &app.composer_field
	return string(f.buf[:f.len])
}

// Which composer surface is active, so arming one draft never leaks into another chat or draft.
@(private = "file")
sched_composer_ctx :: proc(app: ^App_State) -> u64 {
	if app.active_agent >= 0 && app.active_agent < app.agent_count {
		return hash.fnv64a(transmute([]u8)agent_id(&app.agents[app.active_agent])) | 1
	}
	if app.split_home_draft != 0 do return (u64(app.split_home_draft) << 2) | 2
	if hd := hd_current(app); hd >= 0 do return (u64(hd + 1) << 2) | 3
	return 4
}

@(private = "file")
sched_composer_sync_armed :: proc(app: ^App_State) {
	u := &g_sched_ui
	if !u.armed do return
	if len(strings.trim_left_space(sched_composer_text(app))) == 0 || sched_composer_ctx(app) != u.armed_ctx {
		u.armed = false
	}
}

sched_composer_arm :: proc(app: ^App_State) {
	u := &g_sched_ui
	u.armed = true
	u.armed_ctx = sched_composer_ctx(app)
}

sched_composer_disarm :: proc() {
	g_sched_ui.armed = false
}

// Re-parse only when the text (or whether a chat is open) changed.
sched_composer_detect :: proc(app: ^App_State) -> ^Sched_Detect {
	u := &g_sched_ui
	sched_composer_sync_armed(app)
	text := sched_composer_text(app)
	in_chat := app.active_agent >= 0 && app_active_store_thread(app) != nil
	if ca := composer_text_analysis_for_field(&app.composer_field, text); ca != nil {
		if u.det_has_gen && u.det_text_gen == ca.text_gen && u.det_in_chat == in_chat {
			return u.det.ok ? &u.det : nil
		}
		u.det_has_gen = true
		u.det_text_gen = ca.text_gen
		u.det_in_chat = in_chat
		u.det = sched_detect(text, diri_now_unix(), SCHED_LOCAL_ZONE, in_chat)
		// The task points into the text: keep a copy that survives this frame.
		u.det_len = set_buf(u.det_text[:], u.det.task)
		u.det.task = ""
		return u.det.ok ? &u.det : nil
	}
	u.det_has_gen = false
	h := hash.fnv64a(transmute([]u8)text) ~ (in_chat ? 0x9e3779b97f4a7c15 : 0)
	if h != u.det_hash {
		u.det_hash = h
		u.det = sched_detect(text, diri_now_unix(), SCHED_LOCAL_ZONE, in_chat)
		// The task points into the text: keep a copy that survives this frame.
		u.det_len = set_buf(u.det_text[:], u.det.task)
		u.det.task = ""
	}
	if !u.det.ok do return nil
	return &u.det
}

// True only when the user explicitly opted in to scheduling this draft and the words parse.
sched_composer_is_armed :: proc(app: ^App_State) -> bool {
	if !g_sched_ui.armed || g_sched_ui.page != .None do return false
	return sched_composer_detect(app) != nil && g_sched_ui.armed
}

sched_det_task :: proc() -> string {return string(g_sched_ui.det_text[:g_sched_ui.det_len])}

// The chip in the composer's bottom row. Unarmed (default): a quiet opt-in offer ("Schedule · …")
// while Return still sends normally. Armed (after click or ⌘K "Schedule a task"): shows what
// Return will schedule ("Every weekday at 9:00 · next tomorrow 9:00") with ✕ to disarm.
sched_chip_texts :: proc(app: ^App_State) -> (full, short: string, armed, ok: bool) {
	if g_sched_ui.page != .None do return
	det := sched_composer_detect(app)
	if det == nil do return
	armed = g_sched_ui.armed
	now := diri_now_unix()
	nb: [48]u8
	label := sched_rule_label(det.rule, SCHED_LOCAL_ZONE)
	if !armed {
		if det.repeat_this {
			verb := det.rule.kind == .Once ? "Schedule this chat" : "Repeat this chat"
			short = verb
			full = fmt.tprintf("%s · %s", verb, label)
		} else {
			short = "Schedule"
			full = fmt.tprintf("Schedule · %s", label)
		}
		return full, short, false, true
	}
	next := sched_when_label(nb[:], sched_next_after(det.rule, now, SCHED_LOCAL_ZONE), now, SCHED_LOCAL_ZONE)
	next_s := len(next) > 0 && det.rule.kind != .Once ? fmt.tprintf("%s · next %s", label, next) : label
	if det.repeat_this {
		verb := det.rule.kind == .Once ? "Schedule this chat" : "Repeat this chat"
		short = fmt.tprintf("%s · %s", verb, label)
		full = fmt.tprintf("%s · %s", verb, next_s)
	} else {
		short = label
		full = next_s
	}
	return full, short, true, true
}

SCHED_CHIP_PAD_OFF     :: f32(36) // clock on the left, clean right padding (no ✕)
SCHED_CHIP_PAD_ON      :: f32(56) // clock on the left, ✕ on the right
SCHED_CHIP_COMPACT_OFF :: f32(28) // clock icon only when unarmed and narrow

sched_chip_w :: proc(text: string, armed: bool = true) -> f32 {
	pad := armed ? SCHED_CHIP_PAD_ON : SCHED_CHIP_PAD_OFF
	return pad + measure_text(text, 12.5, .Regular) + 2
}

// Draws the chip in the slot the composer footer gave it (composer_footer.odin). The text
// ellipsizes when the slot is narrower than it.
sched_draw_chip :: proc(dl: ^Draw_List, r: Rect, text, full_text: string, mode: Footer_Chip, armed: bool, th: ^Theme, mx, my: f32, blocked: bool) {
	u := &g_sched_ui
	u.chip_r = {}
	u.chip_x_r = {}
	if r.w <= 0 || mode == .Hidden do return
	pt: f32 = 12.5
	h := r.h
	mid := r.y + h * 0.5
	u.chip_r = r
	ch := !blocked && rect_contains(r, mx, my)
	if !armed {
		fill := ch ? th.hover_fill : Color{0, 0, 0, 0}
		border := ch ? th.border_strong : th.border
		draw_rect(dl, r, fill, h * 0.5, border, 1.0)
		if mode == .Compact {
			draw_ui_icon(dl, .Clock, r.x + r.w * 0.5, mid, 12.5, ch ? th.text : th.text_secondary)
		} else {
			draw_ui_icon(dl, .Clock, r.x + 14, mid, 12.0, ch ? th.text : th.text_muted)
			draw_text_ellipsized(dl, text, r.x + 25, r, max(0, r.w - 36), pt, ch ? th.text : th.text_secondary, .Regular)
		}
		what := mode == .Full ? "Schedule instead of sending" : full_text
		tip_hov(ch, r, what, "", 90)
		return
	}
	xr := Rect{r.x + r.w - 22, r.y + (h - 18) * 0.5, 18, 18}
	u.chip_x_r = xr
	xh := !blocked && rect_contains(xr, mx, my)
	bg := (ch && !xh) ? ff_alpha(th.primary_bg, 0.92) : th.primary_bg
	draw_rect(dl, r, bg, h * 0.5)
	draw_ui_icon(dl, .Clock, r.x + 15, mid, 12.5, th.primary_fg)
	if mode != .Compact do draw_text_ellipsized(dl, text, r.x + 28, r, max(0, r.w - 28 - 28), pt, th.primary_fg, .Regular)
	if xh do draw_rect(dl, xr, ff_alpha(th.primary_fg, 0.16), 9)
	draw_ui_icon(dl, .X_Close, xr.x + 9, xr.y + 9, 10.0, xh ? th.primary_fg : ff_alpha(th.primary_fg, 0.72))
	what := mode == .Full ? "Return schedules this" : fmt.tprintf("Return schedules this · %s", full_text)
	tip_hov(ch && !xh, r, what, "", 90)
	tip_hov(xh, xr, "Send now instead", "", 91)
}

// submit_prompt calls this first: Enter schedules ONLY when the user explicitly opted in (armed
// the chip or came from ⌘K "Schedule a task"). It never changes an existing schedule; that is
// only the editor's (sched_editor.odin).
sched_intercept_submit :: proc(app: ^App_State, prompt_in: string) -> bool {
	u := &g_sched_ui
	if !daemon_client_connected(&app.client) do return false
	if !sched_composer_is_armed(app) do return false
	det := sched_composer_detect(app)
	if det == nil || sched_composer_text(app) != prompt_in do return false
	th := app_active_store_thread(app)
	task := inline_runes_to_text(sched_det_task()) // attachments by their path (inline_images.odin)
	name := ""
	model := model_current(app).id
	gidx := app.new_chat_group
	if app.active_agent >= 0 && app.active_agent < app.agent_count do gidx = app.agents[app.active_agent].group
	cwd := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 do cwd = string(app.groups[gidx].path_buf[:app.groups[gidx].path_len])
	host := ""
	remote_cwd := ""
	origin := ""
	if det.repeat_this {
		if th == nil do return false
		for &m in th.messages[min(th.blank, len(th.messages)):] {
			if m.from_user && len(strings.trim_space(m.text)) > 0 {
				task = inline_refs_to_paths(m.text, m.attachments[:], m.att_refs) // as a new task's
				break
			}
		}
		name = th.title
		model = th.model_id
		gidx = th.group_idx
		if len(th.cwd) > 0 do cwd = th.cwd
		host, remote_cwd, origin = th.host, th.remote_cwd, th.origin
	} else if th == nil {
		rt := remote_chat_target_new(app)
		host, remote_cwd, origin = rt.host, rt.remote_cwd, rt.origin
	} else {
		if len(th.cwd) > 0 do cwd = th.cwd
		host, remote_cwd, origin = th.host, th.remote_cwd, th.origin
	}
	if len(strings.trim_space(task)) == 0 do return false

	id := sched_new_id()
	eff := chat_effort(th, model_spec_by_id(model))
	if !sched_client_send(app, sched_create_line(id, name, task, det.rule, model, cwd, gidx, host, remote_cwd, origin, eff)) do return true // the words stay
	field_clear(&app.composer_field)
	sched_composer_disarm()
	sched_page_open(app, .Detail, id)
	u.wait_until = app.elapsed_sec + 10 // the list doesn't have it yet
	return true
}

sched_new_id :: proc() -> string {return fmt.tprintf("s%d-c%d", diri_now_unix(), rand.uint32() % 1_000_000)}

sched_create_line :: proc(id, name, prompt: string, rule: Sched_Rule, model, cwd: string, group: int, host := "", remote_cwd := "", origin := "", effort: Effort_Level = .Default, extra_args := "", gate_script := "", gate_timeout_s := 0) -> string {
	sb := strings.builder_make(context.temp_allocator)
	str :: proc(sb: ^strings.Builder, key, v: string) {
		fmt.sbprintf(sb, `,"%s":`, key)
		json_write_str(sb, v)
	}
	strings.write_string(&sb, `{"op":"sched_upsert","schedule":{"new_id":`)
	json_write_str(&sb, id)
	str(&sb, "prompt", prompt)
	strings.write_string(&sb, `,"rule":`)
	sched_write_rule(&sb, rule)
	if len(strings.trim_space(name)) > 0 do str(&sb, "name", name)
	str(&sb, "model_id", model)
	if effort != .Default do str(&sb, "effort", effort_wire(effort))
	if len(strings.trim_space(extra_args)) > 0 do str(&sb, "extra_args", strings.trim_space(extra_args))
	if gs := strings.trim_space(gate_script); len(gs) > 0 {
		str(&sb, "gate_script", gs)
		fmt.sbprintf(&sb, `,"gate_timeout_s":%d`, sched_gate_timeout_clamp(gate_timeout_s))
	}
	str(&sb, "cwd", cwd)
	fmt.sbprintf(&sb, `,"group_idx":%d`, group)
	if len(host) > 0 {
		str(&sb, "host", host)
		str(&sb, "remote_cwd", remote_cwd)
		str(&sb, "origin", origin)
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

sched_composer_set :: proc(app: ^App_State, text: string) {
	f := &app.composer_field
	n := min(len(text), len(f.buf))
	for n > 0 && n < len(text) && (text[n] & 0xC0) == 0x80 do n -= 1
	copy(f.buf[:n], text[:n])
	f.len = n
	f.cursor = n
	f.sel_anchor = -1
	app.beh.focused_id = ID_COMPOSER_INPUT
	sched_composer_disarm()
}

// ── ⌘K ──────────────────────────────────────────────────────────────────────

sched_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	n := n_in
	if lbl := "Schedule a task"; n < len(out) && contains_ci(lbl, query) {
		out[n] = Cmd_Entry{kind = .Schedule, agent_idx = -1, label = lbl, search_idx = 0}
		n += 1
	}
	if lbl := "Scheduled tasks"; n < len(out) && contains_ci(lbl, query) {
		out[n] = Cmd_Entry{kind = .Schedule, agent_idx = -1, label = lbl, search_idx = 1}
		n += 1
	}
	return n
}

sched_cmd_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	if entry.search_idx == 1 {
		sched_page_open(app, .List, "")
		return
	}
	sched_page_close()
	start_new_chat_home(app)
	sched_composer_set(app, "every weekday at 9:00, ")
	sched_composer_arm(app)
}
