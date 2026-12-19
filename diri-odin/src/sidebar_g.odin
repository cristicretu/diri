package diri

import "core:c/libc"
import "core:fmt"
import "core:slice"
import "core:time"

// ── Sidebar G: the "boring mode" thread list ─────────────────────────────────
//
// Layout, top to bottom: Search, New (with the project filter button at its right end), (no-project rows), Pinned rows, one folder per
// project with active threads (or the scoped project), then the Snoozed and Settled shelves (collapsed by
// default). Archived rows are listed as settled (sbg_absorb_archived). There is no Working shelf in this mode.
//
// Also: notes, terminals and browsers live in their project folder next to threads; child
// threads stay nested under their parent; "your latest message" is the start of the reply that followed
// it (Diri stores no user-message timestamps); pinning stays in the daemon (state.json, as before);
// snooze/settle/view facts live app-side in ~/.diri-odin/ui-state.json (status_indicator.odin).
//
// Cost: the partition and sort are cached in `app.sbg` and rebuilt only when a cheap fingerprint of the
// agent list changes, on a user action, or when the clock crosses the next snooze wake. Exactly one
// redraw is requested for that wake (diri_os_request_render_after); nothing polls.

SBG_FOLDER_PREVIEW  :: 6
SBG_SETTLED_INITIAL :: 10
SBG_SETTLED_PAGE    :: 25
SBG_INDEFINITE      :: i64(253402300799) // 9999-12-31T23:59:59Z: snoozed until woken by hand
ID_SBG_MENU         :: Widget_Id(161)

Sbg_Section :: enum u8 {
	Hidden,    // outside the project scope
	Ungrouped, // no project
	Pinned,
	Active,    // project folders
	Snoozed,
	Settled,
	Archived,
}

Sbg_Item :: struct {
	idx:     i16,
	section: Sbg_Section,
	depth:   u8,
	last:    bool, // last child under its parent (tree elbow)
}

Sbg_Preset_Kind :: enum u8 {
	After,
	At_Today,
	At_Tomorrow,
	At_Monday,
	Indefinite,
}

Sbg_Preset :: struct {
	kind:      Sbg_Preset_Kind,
	minutes:   int, // After
	until:     i64,
	label_buf: [48]u8,
	label_len: int,
	when_buf:  [32]u8,
	when_len:  int,
}

sbg_preset_label :: proc(p: ^Sbg_Preset) -> string {return string(p.label_buf[:p.label_len])}
sbg_preset_when :: proc(p: ^Sbg_Preset) -> string {return string(p.when_buf[:p.when_len])}

SBG_MAX_PRESETS :: 6

Sbg_Menu_Kind :: enum u8 {
	None,
	Snooze,
	Scope,
}

Sbg_Menu :: struct {
	kind:        Sbg_Menu_Kind,
	target:      int, // agent idx (Snooze)
	target_id:   [64]u8,
	target_len:  int,
	presets:     [SBG_MAX_PRESETS]Sbg_Preset,
	count:       int,
	rect:        Rect,
	anchor:      Rect,
	scroll:      f32,  // rows scrolled past the top when the list is taller than SBG_MENU_MAX_ROWS
	bulk:        bool, // sidebar_select.odin: snooze the selection the menu was opened for
}

Sidebar_G_State :: struct {
	// Cached partition (rebuilt on change only)
	items:         [MAX_AGENTS]Sbg_Item,
	count:         int,
	sec_start:     [Sbg_Section]i32,
	sec_len:       [Sbg_Section]i32,
	sec_top:       [Sbg_Section]i32, // top-level threads (children ride with their parent)
	grp_start:     [MAX_GROUPS]i32,
	grp_len:       [MAX_GROUPS]i32,
	section:       [MAX_AGENTS]Sbg_Section,
	parent:        [MAX_AGENTS]i16,
	sort_key:      [MAX_AGENTS]i64, // latest user message (send) time, newest first
	woke:          [MAX_AGENTS]bool,
	snoozed_until: [MAX_AGENTS]i64,
	settled_at:    [MAX_AGENTS]i64,
	fp_struct:     u64,
	fp_dyn:        u64,
	valid:         bool,
	dirty:         bool, // a user action changed triage state: rebuild now
	animate:       bool, // the pending rebuild may glide rows (never after keyboard actions)
	next_wake:     i64,  // earliest timed snooze wake, 0 = none
	rebuilds:      int,
	// View state (zero value = defaults: all projects, shelves collapsed)
	scope:         int, // 0 = all projects, g+1 = group g (resolved from scope_path on rebuild)
	scope_path:    [256]u8,
	scope_len:     int,
	shelf_open:    [2]bool, // 0 = Snoozed, 1 = Settled
	settled_limit: int,
	show_all:      [MAX_GROUPS]bool,
	// Motion: previous laid-out y per agent to glide rows that moved after a rebuild
	row_y:         [MAX_AGENTS]f32,
	row_pass:      [MAX_AGENTS]u32,
	pass:          u32,
	kick:          bool,
	kicked:        [MAX_AGENTS]bool, // sent gliding in this frame (sidebar_anchor.odin)
	menu:          Sbg_Menu,
	wake_req_at:   i64,
	win_h:         f32,
	order:         Sbo_State, // sidebar_order.odin: rows as dragged so far
	tree:          Sbg_Tree_State, // sidebar_tree.odin: collapsed parent rows
	logo:          [MAX_AGENTS]Logo_Kind, // chat rows: the thread's provider (rebuild only)
}

Sbg_Row_Meta :: struct {
	section:   Sbg_Section,
	depth:     u8,
	last:      bool,
	in_folder: bool,
	beside:    bool, // listed at this depth for the split it shares with a child, not as a child itself
}

Sbg_Dot :: enum u8 {
	None,
	Working,
	Unread,
	Failed,
	Attention,
}

// The rows of one split, listed together.
Sbg_Split :: struct {
	si, ri, n: int, // its rows are ri ..< ri + n
	r:     Rect,
	map_r: Rect, // the small map at the right of its first row
}

SBG_MAP_W :: f32(44) // what the map takes from the first row

Sbg_Geom :: struct {
	splits:         [MAX_SPLITS]Sbg_Split,
	split_n:        int,
	scope_r:        Rect, // project filter button at the right end of the New row
	folder_vis:     [MAX_GROUPS]bool,
	folder_hidden:  [MAX_GROUPS]i32,
	folder_dot:     [MAX_GROUPS]Sbg_Dot,
	more_r:         [MAX_GROUPS]Rect,
	more_n:         [MAX_GROUPS]i32, // > 0 = "Show N more", -1 = "Show less"
	shelf_r:        [2]Rect,
	shelf_n:        [2]i32,
	settled_more_r: Rect,
	settled_more_n: i32,
	meta:           [192]Sbg_Row_Meta,
	act_r:          [192][2]Rect, // hover actions: [0] snooze / wake / un-settle, [1] settle
	sched_r:        Rect, // sched_button.odin: clock left of the filter button, only with schedules
}

// ── Pure rules (unit tested) ────────────────────────────────────────────────

Sbg_Facts :: struct {
	status:      Thread_Status,
	working:     bool,
	failed_at:   i64,
	run_started: i64, // start of the latest run a user message began (0 = unknown)
	visible:     bool,
}

// Advances one thread's stored triage state to `now`. Returns true when it changed (caller persists).
//  - Settled: a new run or a new user message un-settles.
//    A thread settled mid-run stays settled through that run; only the next one un-settles it.
//  - Snoozed: a message the user sent ends the snooze (no Woke). It wakes early only when it raises
//    its hand: a pending approval, a NEW question, or a fresh failure. A finished run never wakes it.
//    Otherwise it wakes at its time. Either wake shows Woke until the thread is viewed.
sbg_step :: proc(v: ^Ui_Thread_View, f: Sbg_Facts, now: i64) -> (changed: bool) {
	if v.settled_at > 0 {
		if f.run_started > v.settled_at || (f.working && !v.settled_working) {
			v.settled_at = 0
			v.settled_working = false
			v.unsettled_at = now
			changed = true
		} else if !f.working && v.settled_working {
			v.settled_working = false
			changed = true
		}
	}
	if v.snoozed_until > 0 {
		asking := f.status == .Awaiting_Input || f.status == .Plan_Ready
		if !asking && v.snooze_q {
			v.snooze_q = false
			changed = true
		}
		if f.run_started > 0 && f.run_started > v.snoozed_at {
			v.snoozed_until = 0
			v.snoozed_at = 0
			v.snooze_q = false
			changed = true
		} else {
			fresh_fail := f.failed_at > 0 && f.failed_at > v.snoozed_at
			raised := f.status == .Pending_Approval || (asking && !v.snooze_q) || fresh_fail
			if raised {
				v.woke_at = fresh_fail ? f.failed_at : now
				v.snoozed_until = 0
				v.snooze_q = false
				changed = true
			} else if v.snoozed_until <= now {
				v.woke_at = v.snoozed_until
				v.snoozed_until = 0
				v.snooze_q = false
				changed = true
			}
		}
	}
	if f.visible && sbg_view_is_woke(v^) {
		v.viewed_at = now
		changed = true
	}
	return
}

sbg_view_is_woke :: proc(v: Ui_Thread_View) -> bool {
	return v.woke_at > 0 && v.viewed_at < v.woke_at && v.settled_at == 0
}

// A pending approval cannot be snoozed (it would wake at once).
sbg_can_snooze :: proc(status: Thread_Status) -> bool {
	return status != .Pending_Approval
}

// Folder dot over the threads a folder hides: attention > failed > unread > working.
sbg_dot_for :: proc(status: Thread_Status, woke: bool) -> Sbg_Dot {
	switch status {
	case .Pending_Approval, .Awaiting_Input, .Plan_Ready:
		return .Attention
	case .Failed:
		return .Failed
	case .Completed:
		return .Unread
	case .Working, .Connecting:
		return .Working
	case .Idle:
	}
	return woke ? .Attention : .None
}

// "Your latest message": Diri stores no user-message timestamps, so this is the start of the reply that
// followed the last user message. `run_started` is that same start (0 when unknown, for un-settle).
sbg_thread_send_times :: proc(dt: ^Store_Thread) -> (send_at, run_started: i64) {
	n := len(dt.messages)
	last_user := -1
	for k := n - 1; k >= 0; k -= 1 {
		if dt.messages[k].from_user {
			last_user = k
			break
		}
	}
	if last_user >= 0 && last_user + 1 < n && dt.messages[last_user + 1].started_at > 0 {
		s := dt.messages[last_user + 1].started_at
		return s, s
	}
	return dt.updated_at, 0
}

// ── Labels ──────────────────────────────────────────────────────────────────

// Snooze wake label: "∞", "now", "45m", "3h", "2d" (hours and days round up).
sbg_wake_label :: proc(buf: []u8, now, until: i64, loc: Locale) -> string {
	if until >= SBG_INDEFINITE do return "∞"
	if until <= now do return tr(loc, .Sbg_Now)
	minutes := max(i64(1), until / 60 - now / 60)
	if minutes < 60 do return fmt.bprintf(buf, "%dm", minutes)
	if minutes < 24 * 60 do return fmt.bprintf(buf, "%dh", (minutes + 59) / 60)
	return fmt.bprintf(buf, "%dd", (minutes + 24 * 60 - 1) / (24 * 60))
}

// Compact age: "now", "5m", "3h", "2d", "1w".
sbg_age_label :: proc(buf: []u8, now, ts: i64, loc: Locale) -> string {
	if ts <= 0 do return ""
	d := now - ts
	if d < 60 do return tr(loc, .Sbg_Now)
	if d < 3600 do return fmt.bprintf(buf, "%dm", d / 60)
	if d < 86400 do return fmt.bprintf(buf, "%dh", d / 3600)
	if d < 7 * 86400 do return fmt.bprintf(buf, "%dd", d / 86400)
	return fmt.bprintf(buf, "%dw", d / (7 * 86400))
}

// ── Snooze presets ─────────────────────────────────────────────────────────────

Sbg_Local :: struct {
	year, yday, wday, hour, minute: int,
}

sbg_local :: proc(t: i64) -> Sbg_Local {
	tt := libc.time_t(t)
	p := libc.localtime(&tt)
	if p == nil do return {}
	return {int(p.tm_year), int(p.tm_yday), int(p.tm_wday), int(p.tm_hour), int(p.tm_min)}
}

// Local calendar day `days` ahead of `now` at hh:mm (calendar advance, DST-safe via mktime).
sbg_local_at :: proc(now: i64, days, hh, mm: int) -> i64 {
	tt := libc.time_t(now)
	p := libc.localtime(&tt)
	if p == nil do return 0
	tmv := p^
	tmv.tm_mday += i32(days)
	tmv.tm_hour = i32(hh)
	tmv.tm_min = i32(mm)
	tmv.tm_sec = 0
	tmv.tm_isdst = -1
	return i64(libc.mktime(&tmv))
}

sbg_time_label :: proc(buf: []u8, t: i64, loc: Locale) -> string {
	l := sbg_local(t)
	if loc == .EN {
		h := l.hour % 12
		if h == 0 do h = 12
		return fmt.bprintf(buf, "%d:%02d %s", h, l.minute, l.hour < 12 ? "AM" : "PM")
	}
	return fmt.bprintf(buf, "%d:%02d", l.hour, l.minute)
}

SBG_WEEKDAYS := [Locale][7]string {
	.EN = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"},
	.ES = {"dom", "lun", "mar", "mié", "jue", "vie", "sáb"},
	.ZH = {"周日", "周一", "周二", "周三", "周四", "周五", "周六"},
}

sbg_duration_label :: proc(buf: []u8, minutes: int, loc: Locale) -> string {
	if minutes % (24 * 60) == 0 {
		n := minutes / (24 * 60)
		return fmt.bprintf(buf, tr(loc, n == 1 ? .Sbg_In_Day : .Sbg_In_Days), n)
	}
	if minutes % 60 == 0 {
		n := minutes / 60
		return fmt.bprintf(buf, tr(loc, n == 1 ? .Sbg_In_Hour : .Sbg_In_Hours), n)
	}
	return fmt.bprintf(buf, tr(loc, minutes == 1 ? .Sbg_In_Minute : .Sbg_In_Minutes), minutes)
}

@(private = "file")
sbg_set_str :: proc(dst: []u8, n: ^int, s: string) {
	k := min(len(s), len(dst))
	copy(dst[:k], s[:k])
	n^ = k
}

// Resolves one preset at `now`; false when a set time today has passed (it is left out until tomorrow).
sbg_resolve_preset :: proc(kind: Sbg_Preset_Kind, minutes: int, now: i64, loc: Locale, out: ^Sbg_Preset) -> bool {
	out^ = Sbg_Preset{kind = kind, minutes = minutes}
	buf: [48]u8
	days := 0
	switch kind {
	case .Indefinite:
		out.until = SBG_INDEFINITE
		sbg_set_str(out.label_buf[:], &out.label_len, tr(loc, .Sbg_Indefinitely))
		return true
	case .After:
		out.until = now + i64(minutes) * 60
		sbg_set_str(out.label_buf[:], &out.label_len, sbg_duration_label(buf[:], minutes, loc))
	case .At_Today, .At_Tomorrow, .At_Monday:
		hh := kind == .At_Today ? 18 : 9
		if kind == .At_Tomorrow do days = 1
		if kind == .At_Monday {
			days = (1 - sbg_local(now).wday + 7) % 7
			if days == 0 do days = 7
		}
		out.until = sbg_local_at(now, days, hh, 0)
		if out.until <= now do return false
		// Labels follow the actual day gap, so a Monday option on a Sunday reads "Tomorrow".
		lbl: string
		if days == 0 {
			lbl = tr(loc, hh < 12 ? .Sbg_This_Morning : (hh < 17 ? .Sbg_This_Afternoon : .Sbg_This_Evening))
		} else if days == 1 {
			lbl = tr(loc, .Sbg_Tomorrow)
		} else {
			lbl = tr(loc, .Sbg_Next_Week)
		}
		sbg_set_str(out.label_buf[:], &out.label_len, lbl)
	}
	// Durations and "Next week" don't name the wake day, so a wake on another day shows it.
	names_day := kind != .After && !(days > 1 && kind == .At_Monday)
	wl, nl := sbg_local(out.until), sbg_local(now)
	tbuf: [24]u8
	tl := sbg_time_label(tbuf[:], out.until, loc)
	if names_day || (wl.year == nl.year && wl.yday == nl.yday) {
		sbg_set_str(out.when_buf[:], &out.when_len, tl)
	} else {
		wbuf: [32]u8
		sbg_set_str(out.when_buf[:], &out.when_len, fmt.bprintf(wbuf[:], "%s %s", SBG_WEEKDAYS[loc][wl.wday], tl))
	}
	return true
}

// The snooze menu: soonest first, one row per wake minute, then Indefinitely.
sbg_snooze_presets :: proc(now: i64, loc: Locale, out: ^[SBG_MAX_PRESETS]Sbg_Preset) -> int {
	Setting :: struct {
		kind:    Sbg_Preset_Kind,
		minutes: int,
	}
	settings := [5]Setting{{.After, 60}, {.After, 180}, {.At_Today, 0}, {.At_Tomorrow, 0}, {.At_Monday, 0}}
	tmp: [5]Sbg_Preset
	n := 0
	for s in settings {
		if sbg_resolve_preset(s.kind, s.minutes, now, loc, &tmp[n]) do n += 1
	}
	// Stable insertion sort by wake minute: ties keep settings order, then the first per minute wins.
	for i in 1 ..< n {
		for j := i; j > 0 && tmp[j].until / 60 < tmp[j - 1].until / 60; j -= 1 {
			tmp[j], tmp[j - 1] = tmp[j - 1], tmp[j]
		}
	}
	count := 0
	for i in 0 ..< n {
		if count > 0 && out[count - 1].until / 60 == tmp[i].until / 60 do continue
		out[count] = tmp[i]
		count += 1
	}
	_ = sbg_resolve_preset(.Indefinite, 0, now, loc, &out[count])
	return count + 1
}

// ── Cache ───────────────────────────────────────────────────────────────────

@(private = "file")
fnv :: #force_inline proc(h: u64, v: u64) -> u64 {
	return (h ~ v) * 0x100000001b3
}

// Identity, project, pin and archive state of every row (cheap: no strings beyond 16 id bytes).
sbg_fingerprint_struct :: proc(app: ^App_State) -> u64 {
	h := u64(0xcbf29ce484222325)
	h = fnv(h, u64(app.agent_count))
	h = fnv(h, u64(app.group_count))
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		h = fnv(h, u64(a.id_len) | u64(a.parent_id_len) << 16 | u64(row_kind(a)) << 32)
		for k in 0 ..< min(a.id_len, 16) do h = fnv(h, u64(a.id_buf[k]))
		for k in max(0, a.id_len - 8) ..< a.id_len do h = fnv(h, u64(a.id_buf[k]))
		for k in 0 ..< a.parent_id_len do h = fnv(h, u64(a.parent_id_buf[k]))
		h = fnv(h, u64(i64(a.group) + 1) | u64(a.pinned) << 40 | u64(a.archived) << 41)
	}
	return h
}

// Facts that move threads between sections or reorder folders.
sbg_fingerprint_dyn :: proc(app: ^App_State) -> u64 {
	h := u64(0x84222325cbf29ce4)
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		h = fnv(h, u64(resolve_agent_status(a)) | u64(row_working(a)) << 8)
		h = fnv(h, u64(a.sort_ts))
		h = fnv(h, u64(a.status_failed_at))
	}
	return h
}

sbg_mark_dirty :: proc(app: ^App_State, animate: bool) {
	app.sbg.dirty = true
	app.sbg.animate = animate
}

// Called at the top of every sidebar layout. Rebuilds only when something changed. Automatic changes
// wait while the pointer is over the list, so rows never jump out from under it (user actions don't).
sbg_ensure :: proc(app: ^App_State, list_vp: Rect) {
	sbo_check(app) // sidebar_order.odin
	c := &app.sbg
	now := diri_now_unix()
	fs := sbg_fingerprint_struct(app)
	fd := sbg_fingerprint_dyn(app)
	structural := !c.valid || fs != c.fp_struct || sbg_tree_kept(app) != c.tree.kept // sidebar_tree.odin
	auto := fd != c.fp_dyn || (c.next_wake > 0 && now >= c.next_wake)
	if structural || c.dirty {
		sbg_rebuild(app, now)
		c.kick = !structural && c.animate
	} else if auto {
		hovering := list_vp.w > 0 && rect_contains(list_vp, app.mouse_x, app.mouse_y) && diri_os_window_is_key()
		if !hovering && !sb_drag_active(&app.sb_drag) {
			sbg_rebuild(app, now)
			c.kick = true
		}
	}
	sbg_schedule_wake(app)
}

sbg_schedule_wake :: proc(app: ^App_State) {
	c := &app.sbg
	if c.next_wake <= 0 do return
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	delay := f64(c.next_wake * 1000 - now_ms) + 50.0
	if delay < 1.0 do delay = 1.0
	// The platform keeps the earliest pending wake and drops later requests, so asking again every
	// frame costs nothing and re-arms ours after an earlier wake (caret blink) fired.
	diri_os_request_render_after(delay)
	c.wake_req_at = c.next_wake
}

@(private = "file")
Sbg_Key :: struct {
	a:   i64,
	b:   i64,
	idx: i32,
}

@(private = "file")
sbg_key_less :: proc(x, y: Sbg_Key) -> bool {
	if x.a != y.a do return x.a < y.a
	if x.b != y.b do return x.b < y.b
	return x.idx < y.idx
}

sbg_rebuild :: proc(app: ^App_State, now: i64) {
	c := &app.sbg
	c.rebuilds += 1
	c.dirty = false
	c.valid = true
	c.fp_struct = sbg_fingerprint_struct(app)
	c.fp_dyn = sbg_fingerprint_dyn(app)
	c.next_wake = 0
	n := min(app.agent_count, MAX_AGENTS)

	// Resolve the scope by project path (group indices move when projects are reordered).
	if c.scope_len > 0 {
		want := string(c.scope_path[:c.scope_len])
		c.scope = 0
		for g in 0 ..< app.group_count {
			if sbg_group_key(app, g) == want {
				c.scope = g + 1
				break
			}
		}
		if c.scope == 0 do c.scope_len = 0
	} else {
		c.scope = 0
	}
	scope_grp := c.scope - 1

	st := app.client.has_state ? &app.client.state : nil
	ti := 0
	changed := false
	for i in 0 ..< n {
		a := &app.agents[i]
		c.sort_key[i] = a.sort_ts
		c.parent[i] = -1
		c.woke[i] = false
		c.snoozed_until[i] = 0
		c.settled_at[i] = 0
		run_started: i64 = 0
		c.logo[i] = .None
		id := agent_id(a)
		if row_kind(a) == .Chat && st != nil && len(id) > 0 {
			// Chat rows keep the daemon's thread order, so a moving cursor finds each in O(1).
			found := -1
			for k in 0 ..< len(st.threads) {
				j := (ti + k) % len(st.threads)
				if st.threads[j].id == id {
					found = j
					break
				}
			}
			if found >= 0 {
				ti = found + 1
				c.sort_key[i], run_started = sbg_thread_send_times(&st.threads[found])
				if mid := st.threads[found].model_id; len(mid) > 0 do c.logo[i] = model_spec_by_id(mid).logo_id
			}
		}
		if a.archived && sbg_absorb_archived(app, i, now) do changed = true
		snoozed, settled := false, false
		if v, ok := ui_view_get(&app.ui_view, id); ok {
			f := Sbg_Facts{
				status      = resolve_agent_status(a),
				working     = row_working(a),
				failed_at   = a.status_failed_at,
				run_started = run_started,
				visible     = is_agent_visible(app, i),
			}
			if sbg_step(&v, f, now) {
				_ = ui_view_put(&app.ui_view, id, v)
				changed = true
			}
			c.woke[i] = sbg_view_is_woke(v)
			snoozed = v.snoozed_until > now
			settled = v.settled_at > 0
			c.snoozed_until[i] = v.snoozed_until
			c.settled_at[i] = v.settled_at
			if snoozed && v.snoozed_until < SBG_INDEFINITE && (c.next_wake == 0 || v.snoozed_until < c.next_wake) {
				c.next_wake = v.snoozed_until
			}
		}
		if a.archived do settled, snoozed = true, false // not absorbed yet (no saved view): still listed as settled
		if settled && sbd_previewing(app, i) do settled = false // sidebar_drop_settle.odin: live landing slot
		sec := Sbg_Section.Active
		if snoozed {
			sec = .Snoozed
		} else if settled {
			sec = .Settled
		} else if a.pinned {
			sec = .Pinned
		} else if a.group < 0 || a.group >= app.group_count {
			sec = .Ungrouped
		}
		if hs, held := ad_held(i); held do sec = hs // archive_dissolve.odin: settled, still crumbling in its place
		if scope_grp >= 0 && a.group != scope_grp do sec = .Hidden
		if !remote_scope_admits(a) do sec = .Hidden // remote.odin: machine filter
		if row_dup_hidden(a) do sec = .Hidden // dup_resume.odin: another row shows this conversation
		c.section[i] = sec
	}
	if changed do ui_view_save(app)

	// Child threads ride under a listed parent.
	for i in 0 ..< n {
		a := &app.agents[i]
		if a.parent_id_len == 0 || a.archived do continue
		pid := string(a.parent_id_buf[:a.parent_id_len])
		for j in 0 ..< n {
			if j != i && !app.agents[j].archived && agent_id(&app.agents[j]) == pid {
				p := fam_app_shown_parent(app, j) // term_family_app.odin
				if p != i && sbg_rides(app, i, p) do c.parent[i] = i16(p)
				break
			}
		}
	}
	// A cycle (corrupt data) must not hide both threads: break it at the later one.
	for i in 0 ..< n {
		p := int(c.parent[i])
		for steps := 0; p >= 0 && steps < 8; steps += 1 {
			if p == i {
				c.parent[i] = -1
				break
			}
			p = int(c.parent[p])
		}
	}

	keys: [MAX_AGENTS]Sbg_Key
	c.count = 0
	for sec in Sbg_Section {
		c.sec_start[sec] = i32(c.count)
		c.sec_top[sec] = 0
		if sec == .Hidden {
			c.sec_len[sec] = 0
			continue
		}
		kn := 0
		for i in 0 ..< n {
			if c.parent[i] >= 0 || c.section[i] != sec do continue
			k := Sbg_Key{idx = i32(i)}
			#partial switch sec {
			case .Ungrouped, .Pinned, .Active:
				// New rows on top, then the ones placed by hand (sidebar_order.odin).
				k.b = sec == .Pinned ? i64(i) : -c.sort_key[i]
				ord := sbo_ord(app, agent_id(&app.agents[i]))
				if ord > 0 do k.a, k.b = 1, ord
				if sec == .Active do k.a += i64(app.agents[i].group) * 2
			case .Archived:
				k.b = i64(i)
			case .Snoozed:
				k.b = c.snoozed_until[i]
			case .Settled:
				k.b = -c.settled_at[i]
			}
			keys[kn] = k
			kn += 1
		}
		slice.sort_by(keys[:kn], sbg_key_less)
		for ki in 0 ..< kn {
			sbg_emit_tree(app, int(keys[ki].idx), sec, 0, true)
		}
		c.sec_top[sec] = i32(kn)
		c.sec_len[sec] = i32(c.count) - c.sec_start[sec]
	}
	c.tree.kept = sbg_tree_kept(app)
	for g in 0 ..< MAX_GROUPS {
		c.grp_start[g] = 0
		c.grp_len[g] = 0
	}
	s0 := int(c.sec_start[.Active])
	g := -1
	for k in s0 ..< s0 + int(c.sec_len[.Active]) {
		// A child is listed with its parent, so it counts for the parent's project, not for its own.
		if c.items[k].depth == 0 {
			g = app.agents[c.items[k].idx].group
			if g < 0 || g >= MAX_GROUPS do g = -1
			else if c.grp_len[g] == 0 do c.grp_start[g] = i32(k)
		}
		if g >= 0 do c.grp_len[g] += 1
	}
}

// Whether thread `i` is listed under `p`. A settled or snoozed parent keeps a child that has been
// quiet since: putting a finished job away puts its helpers away too. A child that works, asks
// something or finished something later, and one brought back by hand, stands in its own section,
// and so does one whose own child does. A child put away on its own leaves a parent that was not.
@(private = "file")
sbg_rides :: proc(app: ^App_State, i, p: int) -> bool {
	c := &app.sbg
	if row_dup_hidden(&app.agents[i]) do return false
	ps := c.section[p]
	if ps == .Hidden do return false
	if c.section[i] == ps do return true
	if c.section[i] == .Settled do return false
	if ps != .Settled && ps != .Snoozed do return c.section[i] != .Snoozed
	v, _ := ui_view_get(&app.ui_view, agent_id(&app.agents[p]))
	return sbg_quiet_since(app, i, ps == .Settled ? v.settled_at : v.snoozed_at, 0)
}

@(private = "file")
sbg_quiet_since :: proc(app: ^App_State, i: int, at: i64, depth: int) -> bool {
	c := &app.sbg
	a := &app.agents[i]
	if a.pinned || row_working(a) || a.needs_attention do return false
	#partial switch resolve_agent_status(a) {
	case .Awaiting_Input, .Plan_Ready: return false
	}
	if max(c.sort_key[i], a.status_completed_at, a.status_failed_at) > at do return false
	if v, ok := ui_view_get(&app.ui_view, agent_id(a)); ok && (v.unsettled_at > at || v.woke_at > at) do return false
	if depth >= 8 do return true
	id := agent_id(a)
	for j in 0 ..< app.agent_count {
		b := &app.agents[j]
		if j == i || b.archived || b.parent_id_len == 0 || string(b.parent_id_buf[:b.parent_id_len]) != id do continue
		if c.section[j] != .Settled && c.section[j] != .Snoozed && c.section[j] != .Hidden && !sbg_quiet_since(app, j, at, depth + 1) do return false
	}
	return true
}

@(private = "file")
sbg_emit_tree :: proc(app: ^App_State, idx: int, sec: Sbg_Section, depth: int, last: bool, folded := false) {
	c := &app.sbg
	if c.count >= MAX_AGENTS do return
	c.items[c.count] = Sbg_Item{idx = i16(idx), section = sec, depth = u8(min(depth, 2)), last = last}
	c.count += 1
	if depth >= 6 do return
	kids: [MAX_AGENTS]Sbg_Key
	kn := 0
	for i in 0 ..< min(app.agent_count, MAX_AGENTS) {
		if int(c.parent[i]) == idx {
			kids[kn] = Sbg_Key{b = -c.sort_key[i], idx = i32(i)}
			if ord := sbo_ord(app, agent_id(&app.agents[i])); ord > 0 do kids[kn].a, kids[kn].b = 1, ord
			kn += 1
		}
	}
	if kn == 0 do return
	if sbg_tree_folds(app, idx, depth) || folded { // sidebar_tree.odin: only the way to the open session
		if k := sbg_tree_kept_child(app, idx); k >= 0 {
			c.section[k] = sec
			sbg_emit_tree(app, k, sec, depth + 1, true, true)
		}
		return
	}
	slice.sort_by(kids[:kn], sbg_key_less)
	for k in 0 ..< kn {
		c.section[kids[k].idx] = sec
		sbg_emit_tree(app, int(kids[k].idx), sec, depth + 1, k == kn - 1)
	}
}

sbg_group_key :: proc(app: ^App_State, g: int) -> string {
	if g < 0 || g >= app.group_count do return ""
	gr := &app.groups[g]
	if gr.path_len > 0 do return string(gr.path_buf[:gr.path_len])
	return group_label(gr, app.locale)
}

sbg_set_scope :: proc(app: ^App_State, g: int) {
	c := &app.sbg
	c.scope_len = 0
	if g >= 0 && g < app.group_count {
		k := sbg_group_key(app, g)
		n := min(len(k), len(c.scope_path))
		copy(c.scope_path[:n], k[:n])
		c.scope_len = n
	}
	app.sidebar_scroll.offset = 0
	sbg_mark_dirty(app, false)
}

// ── Actions ─────────────────────────────────────────────────────────────────

@(private = "file")
sbg_view_for :: proc(app: ^App_State, idx: int) -> (v: Ui_Thread_View, id: string, ok: bool) {
	if idx < 0 || idx >= app.agent_count do return
	id = agent_id(&app.agents[idx])
	if len(id) == 0 do return
	v, _ = ui_view_get(&app.ui_view, id)
	ok = true
	return
}

@(private = "file")
sbg_commit :: proc(app: ^App_State, id: string, v: Ui_Thread_View, animate: bool) {
	if ui_view_put(&app.ui_view, id, v) do ui_view_save(app)
	sbg_mark_dirty(app, animate)
}

sbg_snooze :: proc(app: ^App_State, idx: int, until: i64, animate := false) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok do return
	a := &app.agents[idx]
	if !sbg_can_snooze(resolve_agent_status(a)) do return
	now := diri_now_unix()
	st := resolve_agent_status(a)
	v.snoozed_until = until
	v.snoozed_at = now
	v.snooze_q = st == .Awaiting_Input || st == .Plan_Ready // snoozing a question means "ask me later"
	v.woke_at = 0
	v.settled_at = 0
	v.settled_working = false
	sbg_commit(app, id, v, animate)
}

sbg_wake :: proc(app: ^App_State, idx: int, animate := false) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok do return
	v.snoozed_until = 0
	v.snoozed_at = 0
	v.snooze_q = false
	v.woke_at = 0 // woken by hand: no Woke label
	sbg_commit(app, id, v, animate)
}

sbg_settle :: proc(app: ^App_State, idx: int, animate := false) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok do return
	a := &app.agents[idx]
	_ = ad_begin(app, idx) // archive_dissolve.odin: the row crumbles in its place first
	v.settled_at = diri_now_unix()
	v.settled_working = row_working(a)
	v.unsettled_at = 0
	v.snoozed_until = 0
	v.snoozed_at = 0
	v.snooze_q = false
	v.woke_at = 0
	// Settling clears the pin too.
	if a.pinned do toggle_pin_session(app, idx)
	sbg_commit(app, id, v, animate)
}

sbg_unsettle :: proc(app: ^App_State, idx: int, animate := false) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok do return
	if app.agents[idx].archived do sbg_clear_archived(app, idx) // an archived row listed as settled comes back too
	v.settled_at = 0
	v.settled_working = false
	v.unsettled_at = diri_now_unix()
	sbg_commit(app, id, v, animate)
}

// Settled by its saved view (or still archived), without waiting for the next rebuild.
sbg_settled_now :: proc(app: ^App_State, idx: int) -> bool {
	if idx < 0 || idx >= app.agent_count do return false
	if app.agents[idx].archived do return true
	v, _, ok := sbg_view_for(app, idx)
	return ok && v.settled_at > 0
}

// Archived is folded into Settled. An archived row becomes settled in its saved view, then the flag is
// cleared; nothing stops and nothing is deleted. Without a saved view file the flag stays, and the row
// is listed as settled anyway. Returns true when the view changed.
@(private = "file")
sbg_absorb_archived :: proc(app: ^App_State, idx: int, now: i64) -> (changed: bool) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok || len(app.ui_view.path) == 0 do return false
	if v.settled_at == 0 {
		v.settled_at = now
		v.settled_working = row_working(&app.agents[idx])
		v.unsettled_at = 0
		v.snoozed_until = 0
		v.snoozed_at = 0
		v.snooze_q = false
		v.woke_at = 0
		changed = ui_view_put(&app.ui_view, id, v)
	}
	sbg_clear_archived(app, idx)
	return
}

@(private = "file")
sbg_clear_archived :: proc(app: ^App_State, idx: int) {
	a := &app.agents[idx]
	a.archived = false
	if tid := agent_id(a); daemon_client_connected(&app.client) && row_kind(a) == .Chat && len(tid) > 0 {
		daemon_client_set_thread_flags(&app.client, tid, a.pinned, false)
	}
}

sbg_is_snoozed :: proc(app: ^App_State, idx: int) -> bool {
	return idx >= 0 && idx < app.agent_count && app.sbg.valid && app.sbg.section[idx] == .Snoozed
}

sbg_is_settled :: proc(app: ^App_State, idx: int) -> bool {
	return idx >= 0 && idx < app.agent_count && app.sbg.valid && app.sbg.section[idx] == .Settled
}

// mark_agent_seen hook: visiting a woke thread clears its Woke label.
sbg_on_viewed :: proc(app: ^App_State, idx: int) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok || !sbg_view_is_woke(v) do return
	v.viewed_at = diri_now_unix()
	sbg_commit(app, id, v, false)
}

// Context menu entries for a row (appended where Move up/down were: a time-sorted list has no manual order).
sbg_ctx_items :: proc(app: ^App_State, idx: int, out: ^[CTX_MENU_MAX]Ctx_Menu_Item, n: ^int) {
	if idx < 0 || idx >= app.agent_count do return
	a := &app.agents[idx]
	if len(agent_id(a)) == 0 do return
	if n^ < len(out) {
		if sbg_is_snoozed(app, idx) {
			out[n^] = Ctx_Menu_Item{.Snooze_Session, tr(app.locale, .Sbg_Ctx_Wake), false, 0}
			n^ += 1
		} else if !sbg_is_settled(app, idx) && sbg_can_snooze(resolve_agent_status(a)) {
			out[n^] = Ctx_Menu_Item{.Snooze_Session, tr(app.locale, .Sbg_Ctx_Snooze), false, 0}
			n^ += 1
		}
	}
	if n^ < len(out) {
		out[n^] = Ctx_Menu_Item{.Settle_Session, tr(app.locale, sbg_is_settled(app, idx) ? .Sbg_Ctx_Unsettle : .Sbg_Ctx_Settle), false, 0}
		n^ += 1
	}
}

sbg_ctx_snooze :: proc(app: ^App_State, idx: int) {
	if sbg_is_snoozed(app, idx) {
		sbg_wake(app, idx)
		return
	}
	x, y := app.ctx_menu.pos_x, app.ctx_menu.pos_y
	sbg_open_snooze_menu(app, idx, Rect{x, y - 2, 1, 1}, false)
}

sbg_ctx_settle :: proc(app: ^App_State, idx: int) {
	if sbg_is_settled(app, idx) {
		sbg_unsettle(app, idx)
	} else {
		sbg_settle(app, idx)
	}
}

// ── Menus (snooze presets, project scope) ────────────────────────────────────

SBG_MENU_ROW :: f32(30)
SBG_MENU_MAX_ROWS :: 12 // a long project list scrolls instead of running off the window

sbg_menu_item_rect :: proc(m: ^Sbg_Menu, i: int) -> Rect {
	return Rect{m.rect.x + 5, m.rect.y + 5 + f32(i) * SBG_MENU_ROW - m.scroll, m.rect.w - 10, SBG_MENU_ROW - 2}
}

@(private = "file")
sbg_menu_list_rect :: proc(m: ^Sbg_Menu) -> Rect {
	return Rect{m.rect.x, m.rect.y + 5, m.rect.w, max(0, m.rect.h - 10)}
}

@(private = "file")
sbg_menu_scroll_max :: proc(m: ^Sbg_Menu) -> f32 {
	return max(0, f32(m.count) * SBG_MENU_ROW - sbg_menu_list_rect(m).h)
}

sbg_menu_wheel :: proc(app: ^App_State, x, y, dy: f32) {
	m := &app.sbg.menu
	m.scroll = clamp(m.scroll - dy, 0, sbg_menu_scroll_max(m))
	sbg_menu_hover(app, x, y)
}

// Scrolls the keyboard-highlighted row into view.
sbg_menu_follow :: proc(app: ^App_State, i: int) {
	m := &app.sbg.menu
	if i >= 0 && i < m.count {
		h := sbg_menu_list_rect(m).h
		y := f32(i) * SBG_MENU_ROW
		if y < m.scroll do m.scroll = y
		if y + SBG_MENU_ROW > m.scroll + h do m.scroll = y + SBG_MENU_ROW - h
	}
	m.scroll = clamp(m.scroll, 0, sbg_menu_scroll_max(m))
}

@(private = "file")
sbg_open_menu :: proc(app: ^App_State, anchor: Rect, w: f32, count: int, align_right: bool, animate := true) {
	m := &app.sbg.menu
	h := f32(min(count, SBG_MENU_MAX_ROWS)) * SBG_MENU_ROW + 10
	m.scroll = 0
	x := align_right ? anchor.x + anchor.w - w : anchor.x
	x = max(8, x)
	y := anchor.y + anchor.h + 4
	// Keep it on screen: open on whichever side of the anchor has room, shrinking to the roomier one
	// when neither fits it whole (the rest scrolls).
	if win_h := app.sbg.win_h; win_h > 0 && y + h > win_h - 8 {
		below := win_h - 8 - y
		above := anchor.y - 4 - 8
		if above >= h {
			y = anchor.y - h - 4
		} else if above > below {
			h = max(SBG_MENU_ROW + 10, above)
			y = anchor.y - h - 4
		} else {
			h = max(SBG_MENU_ROW + 10, below)
		}
	}
	m.rect = Rect{x, y, w, h}
	m.anchor = anchor
	m.count = count
	if behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_SBG_MENU, kind = .Dropdown,
		bounds = m.rect, trigger_bounds = anchor,
		roving_count = i32(count), roving_index = 0,
	}) && animate {
		trigger_overlay_entrance(app)
	}
}

sbg_open_snooze_menu :: proc(app: ^App_State, idx: int, anchor: Rect, align_right: bool) {
	if idx < 0 || idx >= app.agent_count do return
	m := &app.sbg.menu
	m^ = Sbg_Menu{kind = .Snooze, target = idx}
	id := agent_id(&app.agents[idx])
	m.target_len = min(len(id), len(m.target_id))
	copy(m.target_id[:m.target_len], id[:m.target_len])
	m.count = sbg_snooze_presets(diri_now_unix(), app.locale, &m.presets)
	sbg_open_menu(app, anchor, 222, m.count, align_right)
}

sbg_open_scope_menu :: proc(app: ^App_State, anchor: Rect, animate := true) {
	m := &app.sbg.menu
	m^ = Sbg_Menu{kind = .Scope, target = -1}
	w: f32 = 200
	for g in 0 ..< app.group_count {
		w = max(w, min(300, measure_text(group_label(&app.groups[g], app.locale), 12.5, .Regular) + 74))
	}
	sbg_open_menu(app, anchor, w, 1 + app.group_count + remote_scope_menu_extra(), true, animate)
}

sbg_menu_target :: proc(app: ^App_State) -> int {
	m := &app.sbg.menu
	idx := m.target
	if idx >= 0 && idx < app.agent_count && agent_id(&app.agents[idx]) == string(m.target_id[:m.target_len]) do return idx
	return find_agent_idx_by_id(app, string(m.target_id[:m.target_len]))
}

sbg_menu_confirm :: proc(app: ^App_State, i: int, animate: bool) {
	m := &app.sbg.menu
	if i < 0 || i >= m.count do return
	switch m.kind {
	case .None:
	case .Snooze:
		if m.bulk {
			sbsel_menu_snooze(app, &m.presets[i], animate) // sidebar_select.odin
			break
		}
		idx := sbg_menu_target(app)
		if idx < 0 do break
		p := &m.presets[i]
		until := p.until
		now := diri_now_unix()
		// Picking a snooze preset: a duration starts at selection; a set time keeps the shown wake.
		if p.kind == .After do until = now + i64(p.minutes) * 60
		if until > now do sbg_snooze(app, idx, until, animate)
	case .Scope:
		if i - 1 >= app.group_count {
			remote_scope_menu_confirm(app, i - 1 - app.group_count) // remote_ui.odin: machines
		} else {
			sbg_set_scope(app, i - 1)
		}
	}
	m.kind = .None
}

sbg_menu_hover :: proc(app: ^App_State, x, y: f32) {
	m := &app.sbg.menu
	if !rect_contains(sbg_menu_list_rect(m), x, y) do return
	for i in 0 ..< m.count {
		if rect_contains(sbg_menu_item_rect(m, i), x, y) {
			behavior_set_roving_index(&app.beh, ID_SBG_MENU, i32(i))
			return
		}
	}
}

sbg_menu_click :: proc(app: ^App_State, x, y: f32) {
	m := &app.sbg.menu
	if !rect_contains(sbg_menu_list_rect(m), x, y) do return
	for i in 0 ..< m.count {
		if rect_contains(sbg_menu_item_rect(m, i), x, y) {
			behavior_dismiss_top(&app.beh)
			sbg_menu_confirm(app, i, true)
			return
		}
	}
}

sbg_menu_open_for :: proc(app: ^App_State, idx: int) -> bool {
	return app.sbg.menu.kind == .Snooze && app.sbg.menu.target == idx && behavior_is_open(&app.beh, ID_SBG_MENU)
}

sbg_menu_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, roving: i32, sc: f32) {
	m := &app.sbg.menu
	if m.kind == .None do return
	pr := rect_scale_center(m.rect, sc)
	sbg_glass := glass_enabled()
	sbg_tok: Glass_Token
	if sbg_glass {
		sbg_tok = glass_surface_begin(dl, GLASS_ID_CONTEXT_MENU, pr, 12.0)
	} else {
		draw_surface(dl, pr, 4, 12.0, th, 2)
	}
	defer if sbg_glass do glass_surface_end(dl, sbg_tok)
	old := clip_push(dl, pr)
	defer dl.clip = old
	lr := sbg_menu_list_rect(m)
	list_old := clip_push(dl, lr)
	defer dl.clip = list_old
	fade := scroll_fade_push(dl, lr, m.scroll, f32(m.count) * SBG_MENU_ROW)
	defer dl.fade = fade
	for i in 0 ..< m.count {
		ir := sbg_menu_item_rect(m, i)
		if ir.y + ir.h < lr.y || ir.y > lr.y + lr.h do continue
		rov := roving == i32(i)
		if rov do draw_rect(dl, ir, th.hover_fill, 8.0)
		tcol := rov ? th.text : th.text_secondary
		switch m.kind {
		case .None:
		case .Snooze:
			p := &m.presets[i]
			w := sbg_preset_when(p)
			ww := len(w) > 0 ? measure_text(w, 11.5, .Regular) + 10 : 0
			draw_text_ellipsized(dl, sbg_preset_label(p), ir.x + 10, ir, max(0, ir.w - 20 - ww), 12.5, tcol, .Regular)
			if len(w) > 0 do draw_text_right(dl, w, ir, 10, 11.5, th.text_muted, .Regular)
		case .Scope:
			if i - 1 >= app.group_count {
				remote_scope_menu_draw_item(dl, app, i - 1 - app.group_count, ir, rov, th) // remote_ui.odin
				continue
			}
			on := (i == 0 && app.sbg.scope == 0) || (i > 0 && app.sbg.scope == i)
			tx := ir.x + 32
			lbl := tr(app.locale, .Sbg_All_Projects)
			if i > 0 {
				sbg_draw_tile(dl, app, i - 1, ir.x + 17, ir.y + ir.h * 0.5, th, 1.0)
				lbl = group_label(&app.groups[i - 1], app.locale)
			} else {
				draw_ui_icon(dl, .Filter_Lines, ir.x + 17, ir.y + ir.h * 0.5, 13.0, th.text_muted)
			}
			draw_text_ellipsized(dl, lbl, tx, ir, max(0, ir.x + ir.w - 28 - tx), 12.5, (on || rov) ? th.text : th.text_secondary, .Regular)
			if on do draw_ui_icon(dl, .Check, ir.x + ir.w - 14, ir.y + ir.h * 0.5, 11.5, th.text_secondary)
		}
	}
}

// ── Layout ──────────────────────────────────────────────────────────────────

SBG_FOLDER_H :: f32(32)
SBG_SHELF_H  :: f32(32)
SBG_MORE_H   :: f32(30)
SBG_SCOPE_BTN :: f32(24)
SBG_FOLDER_GAP_IN :: f32(2)  // project header to its first row: same as between rows, so a header reads with the rows below
SBG_PROJECT_GAP   :: f32(16) // one project's last row (or Show more) to the next project's header

// Lays out everything below the New row. Returns the y after the last row (scrolled coordinates).
sbg_layout :: proc(app: ^App_State, sg: ^Sidebar_Geom, inner_x, inner_w, y_in, top_y, row_h, row_step: f32) -> f32 {
	sbg_ensure(app, sg.list_vp_r)
	c := &app.sbg
	g := &sg.sbg
	c.pass += 1
	c.win_h = sg.bounds.y + sg.bounds.h
	y := y_in - 8

	// Project filter: an icon button at the right end of the New row, centred on the folder chevrons.
	g.scope_r = {}
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind != .New_Chat do continue
		nr := sg.rows[ri].r
		g.scope_r = Rect{inner_x + inner_w - 15 - SBG_SCOPE_BTN * 0.5, nr.y + (nr.h - SBG_SCOPE_BTN) * 0.5, SBG_SCOPE_BTN, SBG_SCOPE_BTN}
		break
	}
	g.sched_r = sched_button_rect(g.scope_r) // sched_button.odin

	emitted_split: [MAX_SPLITS]bool
	scroll := scroll_shown(&app.sidebar_scroll)
	emit :: proc(app: ^App_State, sg: ^Sidebar_Geom, emitted: ^[MAX_SPLITS]bool, it: Sbg_Item, in_folder: bool, x, w: f32, y: ^f32, row_h, row_step, top_y, scroll: f32) {
		idx := int(it.idx)
		rr := Rect{x, y^, w, row_h}
		if si := split_row_of(app, idx); si >= 0 { // split_hold.odin
			if emitted[si] || !sbg_split_here(app, si, idx) do return
			emitted[si] = true
			sbg_emit_split(app, sg, si, it, in_folder, x, w, y, row_h, row_step, top_y, scroll)
			return
		}
		// A very long list: the first rows and the ones near the viewport are laid out, the rest only
		// take their space.
		near := rr.y + rr.h > sg.list_vp_r.y - 200 && rr.y < sg.list_vp_r.y + sg.list_vp_r.h + 200
		if sg.row_count >= (near ? len(sg.rows) : len(sg.rows) - 80) {
			sbg_note_row_y(app, idx, rr.y - top_y + scroll)
			y^ += row_step
			return
		}
		ri := sg.row_count
		sg.rows[ri] = Sidebar_Hit_Row{.Agent, idx, -1, rr}
		sg.row_close_r[ri] = {}
		sg.sbg.meta[ri] = Sbg_Row_Meta{section = it.section, depth = it.depth, last = it.last, in_folder = in_folder}
		sg.sbg.act_r[ri] = {}
		sbg_row_actions(app, idx, it.section, rr, &sg.sbg.act_r[ri])
		sbg_note_row_y(app, idx, rr.y - top_y + scroll)
		sg.row_count += 1
		y^ += row_step
	}

	// No-project rows (after the no-project draft, home_drafts.odin), then pinned rows.
	if ny := home_draft_emit_row(app, sg, -1, false, inner_x, inner_w, y, row_h, row_step); ny != y {
		y = c.sec_len[.Ungrouped] > 0 ? ny : ny + 6
	}
	top_secs := [2]Sbg_Section{.Ungrouped, .Pinned}
	for sec in top_secs {
		s0, sl := int(c.sec_start[sec]), int(c.sec_len[sec])
		rows0, splits0 := sg.row_count, g.split_n
		for k in s0 ..< s0 + sl {
			emit(app, sg, &emitted_split, c.items[k], false, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
		}
		if g.split_n > splits0 do sbg_relast(sg, rows0)
		if sl > 0 do y += 6
	}

	// Project folders: active threads by your latest message, first 6 shown.
	sg.group_count = min(app.group_count, MAX_GROUPS)
	prev_folder := false
	for grp in 0 ..< sg.group_count {
		g.folder_vis[grp] = false
		g.folder_hidden[grp] = 0
		g.folder_dot[grp] = .None
		g.more_r[grp] = {}
		g.more_n[grp] = 0
		sg.group_hdr_r[grp] = {}
		sg.group_plus_r[grp] = {}
		sg.group_lbl_y[grp] = y
		sg.group_end_y[grp] = y
		gl := int(c.grp_len[grp])
		if gl == 0 && c.scope != grp + 1 && !home_draft_shows_folder(app, grp) do continue
		// The first project keeps its spacing under New; later ones open with a clear gap, so a header
		// reads with the rows below it. The gap is outside both projects' [lbl_y, end_y] spans.
		y += prev_folder ? SBG_PROJECT_GAP - SBG_FOLDER_GAP_IN : 6
		prev_folder = true
		g.folder_vis[grp] = true
		sg.group_lbl_y[grp] = y
		sg.group_hdr_r[grp] = Rect{inner_x, y, inner_w, SBG_FOLDER_H}
		sg.group_plus_r[grp] = Rect{inner_x + inner_w - 50, y + (SBG_FOLDER_H - 24) * 0.5, 24, 24}
		y += SBG_FOLDER_H + SBG_FOLDER_GAP_IN
		collapsed := app.groups[grp].collapsed
		y = home_draft_emit_row(app, sg, grp, collapsed, inner_x, inner_w, y, row_h, row_step) // draft first
		show_all := !collapsed && c.show_all[grp]
		preview := collapsed ? 0 : SBG_FOLDER_PREVIEW
		top := 0
		hidden := 0
		dot := Sbg_Dot.None
		parent_shown := false
		g0 := int(c.grp_start[grp])
		rows0, splits0 := sg.row_count, g.split_n
		for k in g0 ..< g0 + gl {
			it := c.items[k]
			idx := int(it.idx)
			if it.depth == 0 {
				// A closed folder previews nothing; either way the open thread stays listed.
				in_preview := top < preview
				selected := idx == app.active_agent || is_agent_visible(app, idx)
				top += 1
				if !in_preview && !selected {
					hidden += 1
					d := sbg_dot_for(resolve_agent_status(&app.agents[idx]), c.woke[idx])
					if d > dot do dot = d
				}
				parent_shown = show_all || in_preview || selected
			}
			if parent_shown {
				emit(app, sg, &emitted_split, it, true, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
			}
		}
		if g.split_n > splits0 do sbg_relast(sg, rows0)
		lists_all := show_all || hidden == 0
		g.folder_hidden[grp] = lists_all ? 0 : i32(hidden)
		g.folder_dot[grp] = lists_all ? .None : dot
		if !collapsed && (hidden > 0) {
			g.more_r[grp] = Rect{inner_x, y, inner_w, SBG_MORE_H}
			g.more_n[grp] = show_all ? -1 : i32(hidden)
			y += SBG_MORE_H + 2
		}
		sg.group_end_y[grp] = y
	}

	// Shelves sit at the bottom of the list when it is short (a spacer), else after the folders.
	sel := app.active_agent
	shelf_rows :: proc(c: ^Sidebar_G_State, sec: Sbg_Section, open: bool, limit: int, sel: int) -> (rows: int, hidden: int) {
		s0, sl := int(c.sec_start[sec]), int(c.sec_len[sec])
		top := 0
		shown_parent := false
		for k in s0 ..< s0 + sl {
			it := c.items[k]
			if it.depth == 0 {
				in_limit := limit <= 0 || top < limit
				top += 1
				shown_parent = (open && in_limit) || int(it.idx) == sel
				if open && !in_limit && int(it.idx) != sel do hidden += 1
			}
			if shown_parent do rows += 1
		}
		return
	}
	limit := c.settled_limit > 0 ? c.settled_limit : SBG_SETTLED_INITIAL
	sn_rows, _ := shelf_rows(c, .Snoozed, c.shelf_open[0], 0, sel)
	st_rows, st_hidden := shelf_rows(c, .Settled, c.shelf_open[1], limit, sel)
	shelves_h: f32 = 0
	if c.sec_top[.Snoozed] > 0 do shelves_h += SBG_SHELF_H + 2 + f32(sn_rows) * row_step
	shelves_h += SBG_SHELF_H + 2 + f32(st_rows) * row_step
	if st_hidden > 0 do shelves_h += SBG_MORE_H + 2
	bottom := sg.list_vp_r.y + sg.list_vp_r.h - 6 - scroll
	y = max(y + 14, bottom - shelves_h)

	for si in 0 ..< 2 {
		sec := si == 0 ? Sbg_Section.Snoozed : Sbg_Section.Settled
		g.shelf_r[si] = {}
		g.shelf_n[si] = c.sec_top[sec]
		if sec == .Snoozed && c.sec_top[sec] == 0 do continue
		g.shelf_r[si] = Rect{inner_x, y, inner_w, SBG_SHELF_H}
		y += SBG_SHELF_H + 2
		open := c.shelf_open[si]
		s0, sl := int(c.sec_start[sec]), int(c.sec_len[sec])
		top := 0
		shown_parent := false
		hidden := 0
		lim := sec == .Settled ? limit : 0
		for k in s0 ..< s0 + sl {
			it := c.items[k]
			if it.depth == 0 {
				in_limit := lim <= 0 || top < lim
				top += 1
				shown_parent = (open && in_limit) || int(it.idx) == sel
				if open && !in_limit && int(it.idx) != sel do hidden += 1
			}
			if shown_parent do emit(app, sg, &emitted_split, it, false, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
		}
		if sec == .Settled {
			g.settled_more_r = {}
			g.settled_more_n = 0
			if hidden > 0 {
				g.settled_more_r = Rect{inner_x, y, inner_w, SBG_MORE_H}
				g.settled_more_n = i32(min(hidden, SBG_SETTLED_PAGE))
				y += SBG_MORE_H + 2
			}
		}
	}

	c.kick = false
	return y + 8
}

// A split is listed where its leading session is; when that one isn't listed, where the first of the others is.
@(private = "file")
sbg_split_here :: proc(app: ^App_State, si, idx: int) -> bool {
	lead := split_lead(app, si) // split_hold.odin
	if lead == idx || lead < 0 || split_row_of(app, lead) != si do return true
	c := &app.sbg
	#partial switch c.section[lead] {
	case .Ungrouped, .Pinned:
		return false
	case .Active:
		g := app.agents[lead].group
		if g < 0 || g >= MAX_GROUPS || c.parent[lead] >= 0 do return true
		if is_agent_visible(app, lead) do return false
		if app.groups[g].collapsed do return true
		if c.show_all[g] do return false
		top := 0
		for k in int(c.grp_start[g]) ..< int(c.grp_start[g] + c.grp_len[g]) do if c.items[k].depth == 0 {
			if int(c.items[k].idx) == lead do return top >= SBG_FOLDER_PREVIEW
			top += 1
		}
	}
	return true
}

// Where each row of a split goes in its tree. The split stands where `it` is, as deep; a pane whose parent is
// right above it goes under that, and one that only shares the split is no child of anybody's.
@(private = "file")
sbg_split_depths :: proc(app: ^App_State, it: Sbg_Item, panes: []int, out: ^[SX_PANES]Sbg_Row_Meta) {
	c := &app.sbg
	for p, k in panes {
		out[k].depth, out[k].beside = it.depth, it.depth > 0 && p != int(it.idx)
		if p < 0 || p >= MAX_AGENTS do continue
		par := int(c.parent[p])
		if par < 0 do continue
		if it.depth > 0 && par == int(c.parent[it.idx]) do out[k].beside = false
		for j := k - 1; j >= 0; j -= 1 {
			if panes[j] == par {
				out[k].depth, out[k].beside = out[j].depth + 1, false
				break
			}
			if panes[j] < 0 || out[j].beside || int(c.parent[panes[j]]) < 0 || out[j].depth == it.depth do break // another tree in between
		}
	}
}

// The line beside children ends at the last one listed: rows of a split can be in another order than their tree.
@(private = "file")
sbg_relast :: proc(sg: ^Sidebar_Geom, from: int) {
	for ri in from ..< sg.row_count {
		m := &sg.sbg.meta[ri]
		if m.depth == 0 do continue
		m.last = true
		for j in ri + 1 ..< sg.row_count {
			o := sg.sbg.meta[j]
			if o.depth < m.depth do break
			if o.depth == m.depth && !o.beside {
				m.last = false
				break
			}
		}
	}
}

// The rows of a split, one a pane, in the order they are read on screen.
@(private = "file")
sbg_emit_split :: proc(app: ^App_State, sg: ^Sidebar_Geom, si: int, it: Sbg_Item, in_folder: bool, x, w: f32, y: ^f32, row_h, row_step, top_y, scroll: f32) {
	panes: [SX_PANES]int
	n := split_rows(app, si, &panes)
	y0 := y^
	room := sg.row_count + n <= len(sg.rows) - 40
	first := sg.row_count
	tree: [SX_PANES]Sbg_Row_Meta
	sbg_split_depths(app, it, panes[:n], &tree)
	for p, k in panes[:n] {
		rr := Rect{x, y^, k == 0 ? w - SBG_MAP_W : w, row_h}
		y^ += row_step
		if p >= 0 do sbg_note_row_y(app, p, rr.y - top_y + scroll)
		if !room do continue
		ri := sg.row_count
		sg.rows[ri] = Sidebar_Hit_Row{p >= 0 ? .Agent : .Split, p, si, rr}
		sg.row_close_r[ri] = {}
		sg.sbg.meta[ri] = Sbg_Row_Meta{section = it.section, in_folder = in_folder, depth = tree[k].depth, beside = tree[k].beside}
		sg.sbg.act_r[ri] = {}
		if p >= 0 do sbg_row_actions(app, p, it.section, rr, &sg.sbg.act_r[ri])
		sg.row_count += 1
	}
	if !room || sg.sbg.split_n >= MAX_SPLITS do return
	sg.sbg.splits[sg.sbg.split_n] = {si = si, ri = first, n = n, r = {x, y0, w, f32(n) * row_step - 2}, map_r = {x + w - 5 - 34, y0 + (row_h - 26) * 0.5, 34, 26}}
	sg.sbg.split_n += 1
}

// The split whose map is at a point.
sbg_map_at :: proc(sg: ^Sidebar_Geom, x, y: f32) -> (g: Sbg_Split, ok: bool) {
	for s in sg.sbg.splits[:sg.sbg.split_n] do if rect_contains(s.map_r, x, y) do return s, true
	return {}, false
}

// The ground the rows of a split share, and its map: the panes to scale, the one with the focus bright.
sbg_draw_split :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, g: Sbg_Split, app: ^App_State, th: ^Theme, mx, my, vp_top, vp_bot: f32) {
	if split_drag_floating(&app.sb_drag) && app.sb_drag.split_idx == g.si do return // in hand (split_hold.odin)
	if split_drag_floating(&app.sb_settle) && app.sb_settle.split_idx == g.si do return
	// It goes with its rows while they glide.
	y_of :: proc(sg: ^Sidebar_Geom, app: ^App_State, ri: int) -> f32 {
		row, m := sg.rows[ri], sg.sbg.meta[ri]
		if row.kind != .Agent do return row.r.y
		a := &app.agents[row.agent_idx]
		return row.r.y + a.y_off_sp.value + ((m.in_folder && a.group >= 0 && a.group < app.group_count) ? app.groups[a.group].y_off_sp.value : 0)
	}
	if g.n == 0 do return
	top, last := y_of(sg, app, g.ri), y_of(sg, app, g.ri + g.n - 1)
	r := Rect{g.r.x, min(top, last), g.r.w, abs(last - top) + sg.rows[g.ri].r.h}
	if r.y + r.h < vp_top || r.y > vp_bot do return
	fill := th.hover_fill
	fill[3] *= 0.6
	draw_rect(dl, r, fill, 16)
	m := g.map_r
	m.y += r.y - g.r.y
	if rect_contains(m, mx, my) do draw_rect(dl, m, th.hover_fill, 7)
	split_draw_map(dl, app, g.si, Rect{m.x + 4, m.y + 4, m.w - 8, m.h - 8}, th, -1e6, -1e6)
}

// The row of a pane that has no session yet.
sbg_draw_draft_pane_row :: proc(dl: ^Draw_List, row: Sidebar_Hit_Row, m: Sbg_Row_Meta, app: ^App_State, th: ^Theme, sm: Size_Metrics) -> bool {
	sp := &app.splits[row.split_idx]
	r := row.r
	sel := app.active_agent < 0 && sp.focused == -1 - row.agent_idx && split_active_index(app) == row.split_idx
	if sel do draw_rect(dl, r, th.active_fill, r.h * 0.5)
	tx := r.x + 32
	if m.depth > 0 do tx = sbg_draw_elbow(dl, r, m, sel, th) // as deep as the child it is beside, which has no icon either
	else do draw_plus_icon(dl, r.x + 16, r.y + r.h * 0.5, sel ? th.text : th.text_muted, 4.5)
	draw_text_ellipsized(dl, tr(app.locale, .Split_New_Session), tx, r, max(0, r.x + r.w - 12 - tx), sm.body_pt - 0.5, sel ? th.text : th.text_secondary, .Regular)
	return false
}

// A split in small. In a title bar (split_motion.odin) its parts can be pressed; the one under the pointer lights.
split_draw_map :: proc(dl: ^Draw_List, app: ^App_State, si: int, r: Rect, th: ^Theme, mx, my: f32) -> (hit: int) {
	hit = -1
	t := split_shown_tree(app, si)
	lay := sx_solve(&t, r.w, r.h, {}, true)
	sp := &app.splits[si]
	shown := split_active_index(app) == si
	for p in 0 ..< SX_PANES {
		if !lay.has[p] do continue
		q := lay.r[p]
		c := Rect{r.x + q.x + 0.5, r.y + q.y + 0.5, max(2, q.w - 1), max(2, q.h - 1)}
		col := dl != nil ? th.text : Color{}
		col[3] = (p == sp.focused && p != SX_HELD) ? (shown ? f32(0.72) : 0.46) : 0.2
		ai := p == SX_HELD ? app.sb_drag.src_idx : p < sp.pane_count ? sp.panes[p] : -1
		if dl != nil && ai >= 0 && ai < app.agent_count {
			#partial switch resolve_agent_status(&app.agents[ai]) {
			case .Pending_Approval, .Awaiting_Input, .Plan_Ready: col = th.status_waiting
			case .Failed: col = sbg_failed_color(th)
			}
		}
		if rect_contains(Rect{r.x + q.x, r.y + q.y, q.w, q.h}, mx, my) {
			hit = p
			col[3] = min(1, col[3] + 0.2)
		}
		if dl != nil do draw_rect(dl, c, col, 1.5)
	}
	return
}

// Hover action buttons, right-aligned in the row (they take the time slot's place).
sbg_row_actions :: proc(app: ^App_State, idx: int, sec: Sbg_Section, r: Rect, out: ^[2]Rect) {
	if len(agent_id(&app.agents[idx])) == 0 do return
	bw: f32 = 24
	by := r.y + (r.h - 22) * 0.5
	r1 := Rect{r.x + r.w - 8 - bw, by, bw, 22}
	r0 := Rect{r1.x - bw, by, bw, 22}
	#partial switch sec {
	case .Snoozed, .Settled:
		out[0] = r1
	case .Ungrouped, .Pinned, .Active:
		if sbg_can_snooze(resolve_agent_status(&app.agents[idx])) do out[0] = r0
		out[1] = r1
	}
}

@(private = "file")
sbg_note_row_y :: proc(app: ^App_State, idx: int, rel_y: f32) {
	c := &app.sbg
	if idx < 0 || idx >= MAX_AGENTS do return
	if c.kick && c.row_pass[idx] == c.pass - 1 {
		d := c.row_y[idx] - rel_y
		if abs(d) > 0.5 {
			app.agents[idx].y_off_sp.value += d
			app.agents[idx].y_off_sp.target = 0
			c.kicked[idx] = true
		}
	}
	c.row_y[idx] = rel_y
	c.row_pass[idx] = c.pass
}

// The lifted row stays inside the list; sidebar_order.odin moves the others out of its way.
sbg_drag_follow :: proc(app: ^App_State, sg: ^Sidebar_Geom, raw_y: f32) {
	lo := sg.list_vp_r.y
	hi := max(lo, sg.list_vp_r.y + sg.list_vp_r.h - app.sb_drag.block_h)
	hi = sbd_follow_limit(app, sg, hi) // sidebar_drop_settle.odin: stops above the Settled row
	app.sb_drag.cur_y = rubber_band_axis(raw_y, lo, hi, 0.22)
}

sbg_row_in_folder :: proc(sg: ^Sidebar_Geom, ri: int) -> bool {
	return ri >= 0 && ri < sg.row_count && sg.sbg.meta[ri].in_folder
}

// ── Clicks ──────────────────────────────────────────────────────────────────

// Sidebar list clicks owned by this layout. Returns true when handled.
sbg_handle_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	g := &sg.sbg
	c := &app.sbg
	if rect_contains(g.scope_r, x, y) {
		sbg_open_scope_menu(app, g.scope_r, true)
		return true
	}
	if sched_button_click(app, g.sched_r, x, y) do return true // sched_button.odin
	if project_style_header_click(app, sg, x, y) do return true // project_style.odin: tile -> icon picker
	sb_anchor_click(app, sg, x, y) // sidebar_anchor.odin
	if sbg_tree_handle_click(app, sg, x, y) do return true // sidebar_tree.odin
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || !rect_contains(row.r, x, y) do continue
		for k in 0 ..< 2 {
			ar := g.act_r[ri][k]
			if ar.w <= 0 || !rect_contains(ar, x, y) do continue
			if ad_dissolving(row.agent_idx) do return true // archive_dissolve.odin: already going
			if sbsel_row_action(app, sg, ri, k, ar) do return true // sidebar_select.odin: acts on the selection
			idx := row.agent_idx
			#partial switch g.meta[ri].section {
			case .Snoozed:
				sbg_wake(app, idx, true)
			case .Settled:
				sbg_unsettle(app, idx, true)
			case:
				if k == 0 {
					sbg_open_snooze_menu(app, idx, ar, true)
				} else {
					sbg_settle(app, idx, true)
				}
			}
			return true
		}
		break
	}
	for grp in 0 ..< sg.group_count {
		if g.more_r[grp].w > 0 && rect_contains(g.more_r[grp], x, y) {
			c.show_all[grp] = g.more_n[grp] > 0
			return true
		}
	}
	for si in 0 ..< 2 {
		if g.shelf_r[si].w > 0 && rect_contains(g.shelf_r[si], x, y) {
			c.shelf_open[si] = !c.shelf_open[si]
			if si == 1 && !c.shelf_open[si] do c.settled_limit = 0
			return true
		}
	}
	if g.settled_more_r.w > 0 && rect_contains(g.settled_more_r, x, y) {
		c.settled_limit = (c.settled_limit > 0 ? c.settled_limit : SBG_SETTLED_INITIAL) + SBG_SETTLED_PAGE
		return true
	}
	return false
}

// ── Drawing ─────────────────────────────────────────────────────────────────

// Project icon (project_icons.odin), or its letter tile until one is found.
sbg_draw_tile :: proc(dl: ^Draw_List, app: ^App_State, grp: int, cx, cy: f32, th: ^Theme, alpha: f32) {
	if grp < 0 || grp >= app.group_count do return
	if pg := &app.groups[grp]; draw_project_icon(dl, string(pg.path_buf[:pg.path_len]), cx, cy, 14, th, alpha, label = group_label(pg, app.locale)) do return
	r := Rect{cx - 7, cy - 7, 14, 14}
	fill := th.text
	fill[3] = (th.dark ? 0.10 : 0.08) * alpha
	draw_rect(dl, r, fill, 4.0)
	lbl := group_label(&app.groups[grp], app.locale)
	letter: [8]u8
	ln := 0
	if len(lbl) > 0 {
		b := lbl[0]
		if b < 0x80 {
			letter[0] = (b >= 'a' && b <= 'z') ? b - 32 : b
			ln = 1
		} else {
			ln = 1
			for ln < len(lbl) && ln < 4 && (lbl[ln] & 0xC0) == 0x80 do ln += 1
			copy(letter[:ln], lbl[:ln])
		}
	}
	col := th.text_secondary
	col[3] *= alpha
	lw := measure_text(string(letter[:ln]), 8.5, .Semibold)
	draw_text_centered_y(dl, string(letter[:ln]), cx - lw * 0.5, r, 8.5, col, .Semibold)
}

@(private = "file")
dim :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}

sbg_failed_color :: proc(th: ^Theme) -> Color {
	return th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626)
}

// Project filter button, folder headers, "Show more" rows and shelf headers.
sbg_draw_chrome :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked, is_floating: bool, vp_top, vp_bot: f32) {
	g := &sg.sbg
	c := &app.sbg
	hov_ok := !blocked && !is_floating
	visible :: proc(r: Rect, vp_top, vp_bot: f32) -> bool {return r.w > 0 && r.y + r.h >= vp_top && r.y <= vp_bot}
	lbl_pt := sm.cap_pt + 0.5

	// Project filter button (New row): the funnel, or the scoped project's icon so the scope stays visible.
	// Hover is the sidebar's fluid pill (main.odin targets this rect); an open menu keeps it lit.
	if visible(g.scope_r, vp_top, vp_bot) {
		r := g.scope_r
		menu_open := c.menu.kind == .Scope && behavior_is_open(&app.beh, ID_SBG_MENU)
		if menu_open do draw_rect(dl, r, th.hover_fill, 8.0)
		cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
		if c.scope > 0 && c.scope - 1 < app.group_count {
			sbg_draw_tile(dl, app, c.scope - 1, cx, cy, th, 1.0)
		} else {
			h := menu_open || (hov_ok && rect_contains(r, mx, my))
			draw_ui_icon(dl, .Filter_Lines, cx, cy, 13.0, h ? th.text_secondary : th.text_muted)
		}
		tip(r, tr(app.locale, .Sbg_Tip_Filter_Project), "", 0, !hov_ok || menu_open)
	}
	if visible(g.sched_r, vp_top, vp_bot) do sched_button_draw(dl, app, g.sched_r, th, mx, my, hov_ok) // sched_button.odin

	// Folder headers
	for grp in 0 ..< sg.group_count {
		if !g.folder_vis[grp] do continue
		if (is_floating && app.sb_drag.kind == .Group && app.sb_drag.src_idx == grp) || sb_settling(app, .Group, grp) do continue
		hr := sg.group_hdr_r[grp]
		hr.y += app.groups[grp].y_off_sp.value
		// The header and the "Show more" row scroll out of view separately.
		if visible(hr, vp_top, vp_bot) do sbg_draw_folder_header(dl, sg, app, grp, hr, th, sm, mx, my, hov_ok && rect_contains(hr, mx, my), 0)
		mr := g.more_r[grp]
		if mr.w > 0 {
			mr.y += app.groups[grp].y_off_sp.value
			if visible(mr, vp_top, vp_bot) {
				mh := hov_ok && rect_contains(mr, mx, my)
				if mh do draw_rect(dl, mr, th.hover_fill, 8.0)
				buf: [48]u8
				txt := g.more_n[grp] > 0 ? fmt.bprintf(buf[:], tr(app.locale, .Sbg_Show_More), g.more_n[grp]) : tr(app.locale, .Sbg_Show_Less)
				col := mh ? th.text_secondary : th.text_muted
				draw_ui_icon(dl, g.more_n[grp] > 0 ? .Chevron_Down : .Chevron_Up, mr.x + 16, mr.y + mr.h * 0.5, 11.0, col)
				draw_text_ellipsized(dl, txt, mr.x + 32, mr, max(0, mr.w - 40), lbl_pt - 0.5, col, .Regular)
			}
		}
	}

	// Shelf headers: label, count, chevron (collapsed by default)
	for si in 0 ..< 2 {
		r := g.shelf_r[si]
		if !visible(r, vp_top, vp_bot) do continue
		h := hov_ok && rect_contains(r, mx, my)
		if h do draw_rect(dl, r, th.hover_fill, 8.0)
		col := h ? th.text_secondary : th.text_muted
		if glow := si == 1 ? sbd_glow(app) : 0; glow > 0.01 { // sidebar_drop_settle.odin: a row held over it
			fill := th.active_fill
			fill[3] *= glow
			draw_rect(dl, r, fill, 8.0)
			for k in 0 ..< 4 do col[k] += (th.text[k] - col[k]) * glow
		}
		draw_text_ellipsized(dl, tr(app.locale, si == 0 ? .Sbg_Snoozed : .Sbg_Settled), r.x + 12, r, max(0, r.w - 70), lbl_pt, col, .Regular)
		cbuf: [12]u8
		cs := fmt.bprintf(cbuf[:], "%d", g.shelf_n[si])
		cr := r
		ccol := col
		if si == 1 { // archive_dissolve.odin: counted when the grains land, with one tick
			cs = ad_count_text(cbuf[:], g.shelf_n[si])
			dy, lift := ad_tick()
			cr.y += dy
			for k in 0 ..< 4 do ccol[k] += (th.text[k] - ccol[k]) * lift
		}
		draw_text_right(dl, cs, cr, 32, lbl_pt - 0.5, ccol, .Regular)
		draw_ui_icon(dl, c.shelf_open[si] ? .Chevron_Down : .Chevron_Right, r.x + r.w - 15, r.y + r.h * 0.5, 11.0, col)
		tip_hov(h, r, tr(app.locale, c.shelf_open[si] ? .Tip_Collapse : .Tip_Expand), "", 20 + si)
	}
	if r := g.settled_more_r; visible(r, vp_top, vp_bot) {
		h := hov_ok && rect_contains(r, mx, my)
		if h do draw_rect(dl, r, th.hover_fill, 8.0)
		buf: [48]u8
		col := h ? th.text_secondary : th.text_muted
		draw_ui_icon(dl, .Chevron_Down, r.x + 16, r.y + r.h * 0.5, 11.0, col)
		draw_text_ellipsized(dl, fmt.bprintf(buf[:], tr(app.locale, .Sbg_Show_More), g.settled_more_n), r.x + 32, r, max(0, r.w - 40), lbl_pt - 0.5, col, .Regular)
	}
}

// Folder header: tile, project name, folder dot, hidden count when collapsed, '+' on hover, chevron.
sbg_draw_folder_header :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, grp: int, hr: Rect, th: ^Theme, sm: Size_Metrics, mx, my: f32, hov: bool, dx: f32) -> bool {
	g := &sg.sbg
	if hov do draw_rect(dl, hr, th.hover_fill, 8.0)
	if glow := sbd_folder_glow(app, grp); glow > 0.01 { // sidebar_drop_settle.odin: collapsed folder receiving row
		fill := th.active_fill
		fill[3] *= glow
		draw_rect(dl, hr, fill, 8.0)
	}
	mid := hr.y + hr.h * 0.5
	project_style_draw_trigger(dl, app, grp, hr, mx, my, hov, th) // project_style.odin
	sbg_draw_tile(dl, app, grp, hr.x + 16, mid, th, 1.0)
	collapsed := app.groups[grp].collapsed
	right_w: f32 = 28
	if collapsed && g.folder_hidden[grp] > 0 do right_w += 22
	if g.folder_dot[grp] != .None do right_w += 14
	if hov do right_w += 26
	name := group_label(&app.groups[grp], app.locale)
	name_col := th.text
	name_col[3] *= 0.92
	nw := draw_text_ellipsized(dl, name, hr.x + 32, hr, max(0, hr.w - 32 - right_w), sm.body_pt - 0.5, name_col, .Medium)
	x := hr.x + 32 + nw + 9
	if d := g.folder_dot[grp]; d != .None {
		col := th.text_muted
		switch d {
		case .None:
		case .Attention:
			col = th.status_waiting
		case .Failed:
			col = sbg_failed_color(th)
		case .Unread:
			col = th.status_active
		case .Working:
			col = th.text_muted
		}
		draw_rect(dl, Rect{x - 3, mid - 3, 6, 6}, col, 3)
		dr := Rect{x - 8, hr.y, 16, hr.h}
		tip_hov(hov && rect_contains(dr, mx, my), dr, tr(app.locale, sbg_folder_dot_tip(d)), "", grp)
		x += 12
	}
	if collapsed && g.folder_hidden[grp] > 0 {
		cbuf: [12]u8
		cs := fmt.bprintf(cbuf[:], "%d", g.folder_hidden[grp])
		draw_text_centered_y(dl, cs, x - 3, hr, sm.cap_pt - 0.5, th.text_muted, .Regular)
	}
	if hov {
		pr := sg.group_plus_r[grp]
		pr.x += dx
		pr.y = hr.y + (hr.h - pr.h) * 0.5
		p_hov := rect_contains(pr, mx, my)
		if p_hov do draw_rect(dl, pr, th.hover_fill, 12.0)
		draw_plus_icon(dl, pr.x + 12, pr.y + 12, p_hov ? th.text : th.text_muted, 4.0)
		tip_hov(p_hov, pr, tr(app.locale, .Tip_New_In_Group), "", grp)
		chev_r := Rect{hr.x + hr.w - 26, hr.y, 26, hr.h}
		tip_hov(rect_contains(chev_r, mx, my), chev_r, tr(app.locale, collapsed ? .Tip_Expand : .Tip_Collapse), "", 40 + grp)
	}
	draw_ui_icon(dl, collapsed ? .Chevron_Right : .Chevron_Down, hr.x + hr.w - 15, mid, 11.0, th.text_muted)
	return false
}

// One .Agent row from the cached layout (replaces the old per-row renderer in draw_sidebar_contents).
sbg_draw_agent_row_slot :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, ri: int, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked, is_floating: bool, vp_top, vp_bot: f32) -> bool {
	row := sg.rows[ri]
	idx := row.agent_idx
	if idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	m := sg.sbg.meta[ri]
	g_off := (m.in_folder && a.group >= 0 && a.group < app.group_count) ? app.groups[a.group].y_off_sp.value : f32(0)
	dy := g_off + a.y_off_sp.value
	rr := row.r
	rr.y += dy
	if row.split_idx >= 0 && split_drag_floating(&app.sb_drag) && app.sb_drag.split_idx == row.split_idx do return false // the whole split is in hand
	if row.split_idx >= 0 && split_drag_floating(&app.sb_settle) && app.sb_settle.split_idx == row.split_idx do return false
	here := row.split_idx >= 0 && split_hold_is_card(app) // its pane is in hand: the row says where it would be
	if is_floating && !here && app.sb_drag.kind != .Group && (app.sb_drag.src_idx == idx || sbd_previewing(app, idx)) {
		if rr.y + rr.h >= vp_top && rr.y <= vp_bot do sbd_draw_slot(dl, rr, idx, app, th)
		return false
	}
	if is_floating && app.sb_drag.kind == .Group && m.in_folder && a.group == app.sb_drag.src_idx do return false
	if sb_settling(app, .Agent, idx) || (m.in_folder && sb_settling(app, .Group, a.group)) do return false // sidebar_drag_settle.odin
	if rr.y + rr.h < vp_top || rr.y > vp_bot do return false
	sel := idx == app.active_agent
	menu_open := sbg_menu_open_for(app, idx)
	row_hov := (!blocked && !is_floating && rect_contains(rr, mx, my)) || menu_open
	acts := sg.sbg.act_r[ri]
	for k in 0 ..< 2 {
		if acts[k].w > 0 do acts[k].y += dy
	}
	if sw := sb_swipe_offset(app, idx); sw != 0 { // sidebar_swipe.odin: the row follows the fingers
		sb_swipe_draw_gap(dl, app, rr, sw, th, sm)
		old := clip_push(dl, rr)
		defer dl.clip = old
		rr.x += sw // the hover buttons stay hidden: the row being swiped reads as itself
		return sbg_draw_row(dl, rr, idx, m, {}, sel, false, 0, app, th, sm, mx, my)
	}
	marked := sbsel_row_marked(app, idx)
	q0, crumbling := ad_row_begin(dl, idx, rr, sel || marked, th) // archive_dissolve.odin
	anim := sbg_draw_row(dl, rr, idx, m, acts, sel, row_hov, 0, app, th, sm, mx, my)
	if crumbling do ad_row_end(dl, idx, q0, rr, scroll_shown(&app.sidebar_scroll), (sel || marked) ? th.text : th.text_secondary)
	return anim
}

Sbg_Slot_Kind :: enum u8 {
	None,
	Working,
	Setting_Up,
	Approval,
	Input,
	Failed,
	Woke,
	Done,
}

// Row status in the time slot: Working > Approval/Input > Failed > Woke > Done (unread).
sbg_slot_kind :: proc(status: Thread_Status, woke: bool) -> Sbg_Slot_Kind {
	switch status {
	case .Working:
		return .Working
	case .Connecting:
		return .Setting_Up
	case .Pending_Approval:
		return .Approval
	case .Awaiting_Input, .Plan_Ready:
		return .Input
	case .Failed:
		return .Failed
	case .Completed:
		return woke ? .Woke : .Done
	case .Idle:
	}
	return woke ? .Woke : .None
}

sbg_folder_dot_tip :: proc(d: Sbg_Dot) -> Str_Id {
	switch d {
	case .Attention, .None:
		return .Tip_Fold_Attention
	case .Failed:
		return .Tip_Fold_Failed
	case .Unread:
		return .Tip_Fold_Unread
	case .Working:
		return .Tip_Fold_Working
	}
	return .Tip_Fold_Attention
}

SBG_SLOT_DOT_INSET :: f32(18) // indicator centre from the row's right edge: under the age's last digit

Sbg_Slot_Show :: enum u8 {
	Age,
	Indicator,
}

// What the right slot shows at rest: a status row shows only its indicator (no word, no elapsed time),
// every other row its age.
sbg_slot_shows :: proc(kind: Sbg_Slot_Kind) -> Sbg_Slot_Show {
	return kind == .None ? .Age : .Indicator
}

// The status name, for the indicator's tooltip.
sbg_slot_tip :: proc(kind: Sbg_Slot_Kind) -> Str_Id {
	switch kind {
	case .None, .Done:
		return .Tip_St_Done
	case .Working:
		return .Tip_St_Working
	case .Setting_Up:
		return .Tip_St_Setting_Up
	case .Approval:
		return .Tip_St_Approval
	case .Input:
		return .Tip_St_Input
	case .Failed:
		return .Tip_St_Failed
	case .Woke:
		return .Tip_St_Woke
	}
	return .Tip_St_Done
}

// Colour of a static dot; working / setting up animate in the text colour instead.
sbg_slot_color :: proc(kind: Sbg_Slot_Kind, th: ^Theme) -> Color {
	#partial switch kind {
	case .Approval, .Input, .Woke:
		return th.status_waiting
	case .Failed:
		return sbg_failed_color(th)
	case .Done:
		return th.status_active
	}
	return th.text_muted
}

sbg_action_tip :: proc(sec: Sbg_Section, k: int) -> Str_Id {
	#partial switch sec {
	case .Snoozed:
		return .Sbg_Tip_Wake
	case .Settled:
		return .Sbg_Tip_Unsettle
	}
	return k == 0 ? .Sbg_Tip_Snooze : .Sbg_Tip_Settle
}

sbg_draw_slot_indicator :: proc(dl: ^Draw_List, kind: Sbg_Slot_Kind, status: Thread_Status, cx, cy: f32, th: ^Theme, elapsed: f64, emph: bool, row_a: f32) -> bool {
	#partial switch kind {
	case .Working, .Setting_Up:
		return draw_status_indicator(dl, status, cx, cy, th, elapsed, emph, 0.86)
	case .Woke:
		draw_ui_icon(dl, .Alarm_Clock, cx, cy, 11.0, th.status_waiting)
	case:
		d: f32 = 6.5
		draw_rect(dl, Rect{cx - d * 0.5, cy - d * 0.5, d, d}, dim(sbg_slot_color(kind, th), row_a), d * 0.5)
	}
	return false
}

// Draws one thread row: optional tree elbow, left identity slot, title, and the right slot (status, age,
// wake label) which hover swaps for the row's actions. One status indicator per row.
// The line from a row's parent to it. Returns where its text starts.
sbg_draw_elbow :: proc(dl: ^Draw_List, r: Rect, m: Sbg_Row_Meta, emph: bool, th: ^Theme) -> f32 {
	ex := r.x + 32 + 5 + f32(m.depth - 1) * 14
	lc := emph ? th.border_strong : th.border
	lc[3] = clamp(lc[3] * 1.3, 0.14, 0.55)
	if !m.beside || !m.last do draw_rect(dl, Rect{ex, r.y - 1, 1, m.last ? (r.h * 0.5 + 1) : (r.h + 2)}, lc, 0.5)
	if !m.beside do draw_rect(dl, Rect{ex, r.y + r.h * 0.5, 7, 1}, lc, 0.5)
	return ex + 12
}

sbg_draw_row :: proc(dl: ^Draw_List, r: Rect, idx: int, m: Sbg_Row_Meta, acts: [2]Rect, sel, hov: bool, lifted: f32, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> (anim: bool) {
	a := &app.agents[idx]
	c := &app.sbg
	rad := r.h * 0.5
	g_ca_mark_key = ca_mark_key_for(string(a.id_buf[:a.id_len])) // ca_marks.odin: the row's spinner layer follows the thread
	defer g_ca_mark_key = 0
	if lifted > 0.01 {
		sh_a := (th.dark ? f32(0.42) : f32(0.14)) * lifted
		draw_shadow(dl, r, rad, 14.0 * lifted, 5.0 * lifted, Color{0, 0, 0, sh_a})
		draw_rect(dl, r, surface_color(th, 3), rad, dim(th.border_strong, lifted), 1.0)
	} else if marked := sbsel_row_marked(app, idx); marked {
		draw_rect(dl, r, sbsel_tint(th, sel), rad) // sidebar_select.odin: in the selection
	} else if sel {
		draw_rect(dl, r, th.active_fill, rad)
	}
	emph := sel || lifted > 0.01 || sbsel_row_marked(app, idx)
	mid := r.y + r.h * 0.5
	status := resolve_agent_status(a)
	woke := idx < MAX_AGENTS && c.woke[idx]
	kind := sbg_slot_kind(status, woke)
	if m.section == .Settled || m.section == .Snoozed || m.section == .Archived do kind = kind == .Working ? Sbg_Slot_Kind.Working : Sbg_Slot_Kind.None
	working := kind == .Working || kind == .Setting_Up
	row_a: f32 = (working && !emph) ? 0.72 : 1.0
	// approval_breath.odin: a row whose agent waits on the person breathes, gathered at "Needs you";
	// once answered its light settles out.
	if lifted < 0.01 {
		bkey := ca_mark_key_for(string(a.id_buf[:a.id_len]))
		if kind == .Approval {
			lw := measure_text(tr(app.locale, .Sbg_Needs_You), sm.cap_pt - 0.5, .Regular)
			breath_row(dl, r, {r.x + r.w - 12 - lw * 0.5, mid}, bkey, th)
		} else {
			breath_row_settle(dl, r, bkey, th)
			// state_edge.odin: a finished turn nobody has looked at runs a light along the row once,
			// then keeps a still ring until it is opened.
			if kind == .Done do state_edge_done(dl, r, rad, idx, th, 0.375, halo_margin = 3)
		}
	}

	// Left slot: project tile outside folders, the session kind icon for non-chat rows inside them.
	tx := r.x + 32
	if m.depth > 0 {
		// Child thread: tree elbow under the parent's title.
		tx = sbg_draw_elbow(dl, r, m, emph, th)
	}
	icon_col := emph ? th.text : th.text_muted
	if sbg_tree_draw_toggle(dl, app, idx, r, m.depth, hov, emph, th) {
		// sidebar_tree.odin: collapse chevron in the icon slot
	} else if !m.in_folder && m.depth == 0 && row_kind(a) == .Chat && a.group >= 0 && a.group < app.group_count && m.section != .Ungrouped {
		sbg_draw_tile(dl, app, a.group, r.x + 16, mid, th, (hov || emph) ? 1.0 : 0.45)
	} else if m.depth == 0 {
		icx := r.x + 16
		switch row_kind(a) {
		case .Chat:
			// Same glyph column as TUI agent rows: the thread's provider logo, else a quiet chat glyph.
			if lid := c.logo[idx]; lid != .None {
				draw_agent_logo(dl, lid, icx, mid, 12.5, dim(agent_logo_tint(lid, th), row_a))
			} else {
				draw_ui_icon(dl, .Message_Chat_Circle, icx, mid, 13.0, dim(icon_col, row_a))
			}
		case .Browser:
			draw_browser_agent_icon(dl, app, a, icx, mid, emph ? th.text : th.status_active, 13.0)
		case .Phone:
			draw_phone_pane_icon(dl, icx, mid, icon_col, 13.0)
		case .Note:
			draw_notes_icon(dl, icx, mid, icon_col, 13.0)
		case .Diff:
			draw_ui_icon(dl, .Git_Branch_02, icx, mid, 13.0, icon_col)
		case .Terminal:
			term_row_draw_icon(dl, app, idx, icx, mid, icon_col, row_a, th)
		}
	}

	if lifted < 0.01 && rename_is(a) { // session_rename.odin
		rename_draw(dl, app, r, tx, th)
		return
	}

	// Right slot.
	now := diri_now_unix()
	right := r.x + r.w - 12
	show_acts := hov && lifted < 0.01 && (acts[0].w > 0 || acts[1].w > 0)
	slot_w: f32 = 0
	slot_pt := sm.cap_pt - 0.5
	buf: [32]u8
	if show_acts {
		left := r.x + r.w
		for k in 0 ..< 2 {
			ar := acts[k]
			if ar.w <= 0 do continue
			left = min(left, ar.x)
			ah := rect_contains(ar, mx, my)
			if ah do draw_rect(dl, ar, th.hover_fill, 6.0)
			ic := ah ? th.text : th.text_secondary
			icon: UI_Icon = .Check
			#partial switch m.section {
			case .Snoozed:
				icon = .Alarm_Clock_Off
			case .Settled:
				icon = .Undo_2
			case:
				icon = k == 0 ? .Clock : .Check
			}
			draw_ui_icon(dl, icon, ar.x + ar.w * 0.5, ar.y + ar.h * 0.5, 12.5, ic)
		}
		slot_w = r.x + r.w - left
		// The status indicator stays beside the buttons, so they never slide under the pointer.
		if kind != .None {
			cx := left - 10
			anim |= sbg_draw_slot_indicator(dl, kind, status, cx, mid, th, app.elapsed_sec, emph, row_a)
			slot_w += 20
		}
		for k in 0 ..< 2 {
			if acts[k].w <= 0 do continue
			tip_hov(rect_contains(acts[k], mx, my), acts[k], tr(app.locale, sbg_action_tip(m.section, k)), "", idx * 2 + k)
		}
	} else if m.section == .Snoozed {
		lbl := sbg_wake_label(buf[:], now, c.snoozed_until[idx], app.locale)
		lw := measure_text(lbl, slot_pt, .Regular)
		col := dim(th.text_secondary, 0.9)
		draw_text_centered_y(dl, lbl, right - lw, r, slot_pt, col, .Regular)
		draw_ui_icon(dl, .Alarm_Clock, right - lw - 10, mid, 11.0, col)
		slot_w = lw + 30
	} else if lw := limit_draw_row_slot(dl, app, a, r, th, sm, hov, mx, my); lw > 0 {
		slot_w = lw // usage_limit.odin: the time it resumes
	} else if sbg_slot_shows(kind) == .Indicator {
		// Owner: no status words in the sidebar, only the indicator, in the age column. The status name
		// lives in the row hover card (row_card.odin).
		if kind == .Approval {
			// The one status word: an agent is blocked on the person (approvals.odin, ask_user.odin).
			lbl := tr(app.locale, .Sbg_Needs_You)
			lw := measure_text(lbl, slot_pt, .Regular)
			draw_text_centered_y(dl, lbl, right - lw, r, slot_pt, dim(th.status_waiting, row_a), .Regular)
			slot_w = lw + 20
		} else {
			cx := r.x + r.w - SBG_SLOT_DOT_INSET
			anim |= sbg_draw_slot_indicator(dl, kind, status, cx, mid, th, app.elapsed_sec, emph, row_a)
			slot_w = SBG_SLOT_DOT_INSET + 14
		}
	} else {
		ts := m.section == .Settled ? c.settled_at[idx] : a.sort_ts
		age := sbg_age_label(buf[:], now, ts, app.locale)
		if len(age) > 0 {
			idle_label_changes_at(sbg_age_next_change(now, ts)) // idle_ticks.odin
			col := th.text_muted
			col[3] *= 0.8
			draw_text_right(dl, age, r, 14, sm.cap_pt - 1.0, col, .Regular)
			slot_w = 14 + (sm.cap_pt - 1.0) * 2.4 + 8
		}
	}

	slot_w += remote_row_badge(dl, app, idx, r, r.x + r.w - 12 - slot_w, th, sm, hov) // remote.odin: server glyph + link trouble
	// Title: bright when it has news (unread, woke, failed, a question), receded otherwise.
	unread := kind == .Done || kind == .Woke || kind == .Failed || kind == .Input || kind == .Approval
	tcol := th.text
	if !emph {
		if m.section == .Settled || a.archived || term_end_row_ended(app, idx) { // term_end.odin
			tcol = th.text_muted
		} else if !unread {
			tcol = th.text_secondary
		}
	}
	tcol = dim(tcol, row_a)
	tmax := max(0, (r.x + r.w - 12 - slot_w) - tx)
	title := agent_title(a, app.locale)
	if split_row_of(app, idx) >= 0 do title = split_short_name(app, idx, title, tmax, sm.body_pt - 0.5, .Regular) // split_motion.odin
	draw_text_ellipsized(dl, title, tx, r, tmax, sm.body_pt - 0.5, tcol, .Regular)
	return
}

// Dragged folder: header and its rows ride with the floating card.
sbg_draw_floating_folder :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, grp: int, dx, dy: f32, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> (anim: bool) {
	if grp < 0 || grp >= sg.group_count do return
	hr := sg.group_hdr_r[grp]
	hr.x += dx
	hr.y += dy
	_ = sbg_draw_folder_header(dl, sg, app, grp, hr, th, sm, mx, my, false, dx)
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || !sg.sbg.meta[ri].in_folder do continue
		a := &app.agents[row.agent_idx]
		if a.group != grp do continue
		rr := Rect{row.r.x + dx, row.r.y + dy, row.r.w, row.r.h}
		anim |= sbg_draw_row(dl, rr, row.agent_idx, sg.sbg.meta[ri], {}, row.agent_idx == app.active_agent, false, 0, app, th, sm, mx, my)
	}
	return
}

// Lifted row while dragging an agent out into a split.
sbg_draw_lifted_row :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, idx: int, r: Rect, lift: f32, stack: bool, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> bool {
	m := Sbg_Row_Meta{section = .Active, in_folder = true}
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind == .Agent && sg.rows[ri].agent_idx == idx {
			m = sg.sbg.meta[ri]
			break
		}
	}
	if stack do sbsel_draw_drag_stack(dl, app, r, lift, th) // sidebar_select.odin: more than one row is moving
	return sbg_draw_row(dl, r, idx, m, {}, idx == app.active_agent, false, lift, app, th, sm, mx, my)
}
