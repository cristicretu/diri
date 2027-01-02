package diri

import "core:c/libc"
import "core:fmt"
import "core:slice"
import "core:time"

// ── Sidebar G: the "boring mode" thread list ─────────────────────────────────
//
// Layout, top to bottom: Search, New (with the project filter button at its right end), (no-project rows),
// Pinned rows, one folder per project with something open (or the scoped project), the projects with
// nothing open as grey names, and Closed. Shut, Closed is one line under the list, outside what scrolls;
// open, it is the end of the list, and its name stays in view at whichever edge it was scrolled past. Archived rows of older
// builds are listed as closed (sbg_absorb_archived). In the code a closed session is "settled", the name
// its saved fact has had since before (ui-state.json, the phone).
//
// Also: notes, terminals and browsers live in their project folder next to threads; child
// threads stay nested under their parent; "your latest message" is the start of the reply that followed
// it (Diri stores no user-message timestamps); pinning stays in the daemon (state.json, as before);
// settle/view facts (and the phone's snooze) live app-side in ~/.diri-odin/ui-state.json (status_indicator.odin).
//
// Cost: the partition and sort are cached in `app.sbg` and rebuilt only when a cheap fingerprint of the
// agent list changes, on a user action, or when the clock crosses the next snooze wake. Exactly one
// redraw is requested for that wake (diri_os_request_render_after); nothing polls.

SBG_FOLDER_PREVIEW  :: 6 // open chats listed per project before "Show N more"
SBG_CLOSED_FIRST    :: 20 // Closed, open: this many, then "N more"
SBG_QUIET_FIRST     :: 6 // projects with nothing open: this many, then "N more projects"
SBG_AUTO_CLOSE_S    :: i64(3 * 86400) // a chat nobody touched for this long closes by itself
SBG_INDEFINITE      :: i64(253402300799) // 9999-12-31T23:59:59Z: snoozed until woken by hand
ID_SBG_MENU         :: Widget_Id(161)

Sbg_Section :: enum u8 {
	Hidden,    // outside the project scope
	Ungrouped, // no project
	Pinned,
	Space_Chat, // the fixed Space Agent and its helpers
	Active,    // project folders
	Settled,   // Closed, on screen: put away, kept, one click from open
	Archived,
}

Sbg_Item :: struct {
	idx:     i16,
	section: Sbg_Section,
	depth:   u8,
	last:    bool, // last child under its parent (tree elbow)
}

Sbg_Menu_Kind :: enum u8 {
	None,
	Scope,
	Chat_Project,
}

Sbg_Menu :: struct {
	kind:        Sbg_Menu_Kind,
	count:       int,
	rect:        Rect,
	anchor:      Rect,
	scroll:      f32,  // rows scrolled past the top when the list is taller than SBG_MENU_MAX_ROWS
	grps:        [MAX_GROUPS]i16, // Scope: the projects it lists, those of the space shown (spaces.odin)
	grp_n:       int,
	chat:        Sbsel_Id, // Chat_Project: follow the chat by id, and reject a replaced project
	paths:       [MAX_GROUPS]u64,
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
	top_key:       [MAX_AGENTS]i64, // where it lists: that, or when it was opened again
	play:          [MAX_AGENTS]bool, // at work or with news: a folded project still lists it
	kids_n:        [MAX_AGENTS]i16, // helpers a folded row puts away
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
	closed_open:   bool, // Closed shows its chats, in the list, after the projects
	closed_all:    bool, // all of them, past the first SBG_CLOSED_FIRST
	quiet_all:     bool, // every project with nothing open
	show_all:      [MAX_GROUPS]bool, // project expanded past SBG_FOLDER_PREVIEW
	closed_move:   bool, // Closed is on its way up or down, its chats with it
	closed_flip:   bool, // it was just opened or shut: where it goes is not worked out yet
	closed_out:    bool, // on its way down: its chats are listed until it is there
	closed_at:     Spring, // its name's y on the way, from the top of the list
	closed_in:     f32, // how far its chats were scrolled under its name when it was shut
	closed_keep:   f32, // how far the list was scrolled before Closed opened
	jump_sp:       Spring, // the scroll that brings Closed into view
	jump:          bool,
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
	up:            Sbu_State, // sidebar_gather.odin: active chats on top
	shown_vp:      Rect, // where the list is on screen
}

Sbg_Row_Meta :: struct {
	section:   Sbg_Section,
	depth:     u8,
	last:      bool,
	in_folder: bool,
	beside:    bool, // listed at this depth for the split it shares with a child, not as a child itself
	up:        bool, // sidebar_gather.odin: listed with the active ones, above the projects
	fade:      f32,  // on the way there or back: how much of it is gone
	map_w:     f32,  // what the split's map takes from it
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
	more_r:         [MAX_GROUPS]Rect,
	more_n:         [MAX_GROUPS]i32, // > 0 = "Show N more", -1 = "Show less"
	quiet_r:        [MAX_GROUPS]Rect, // projects with nothing open, grey, below the others
	quiet_more_r:   Rect,
	quiet_more_n:   i32,
	closed_r:       Rect, // the Closed line
	closed_n:       i32,
	closed_bar:     bool, // shut: it stands under the list, which never moves it
	closed_stuck:   bool, // open and scrolled past: its name stays at the top
	closed_low:     bool, // open and not scrolled to yet: its name stays at the bottom, where it was
	closed_moving:  bool, // on its way: it and its chats are over the list
	closed_y:       f32, // its own place in the list, when open
	closed_more_r:  Rect,
	closed_more_n:  i32,
	meta:           [192]Sbg_Row_Meta,
	act_r:          [192]Rect, // the close button, on hover
	sched_r:        Rect, // sched_button.odin: clock left of the filter button, only with schedules
	up:             Sbu_Geom, // sidebar_gather.odin: the grip, and the names over the active chats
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
//  - Settled (Closed, on screen): a new run or a new user message opens it again. Closed while its
//    agent works, it carries on and is back in the list when the run ends or it asks something new.
//  - Snoozed: a message the user sent ends the snooze (no Woke). It wakes early only when it raises
//    its hand: a pending approval, a NEW question, or a fresh failure. A finished run never wakes it.
//    Otherwise it wakes at its time. Either wake shows Woke until the thread is viewed.
sbg_step :: proc(v: ^Ui_Thread_View, f: Sbg_Facts, now: i64) -> (changed: bool) {
	if v.settled_at > 0 {
		asks := sbg_asks(f.status)
		if !asks && v.snooze_q {
			v.snooze_q = false
			changed = true
		}
		// A question it already had when it was closed doesn't bring it back; a new one does.
		if f.run_started > v.settled_at || f.working != v.settled_working || (asks && !v.snooze_q) {
			v.settled_at = 0
			v.settled_working = false
			v.snooze_q = false
			v.unsettled_at = now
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

// Waiting for the person: an approval, a question, a plan.
sbg_asks :: proc(status: Thread_Status) -> bool {
	return status == .Pending_Approval || status == .Awaiting_Input || status == .Plan_Ready
}

// A pending approval cannot be snoozed (it would wake at once). Only the phone still snoozes.
sbg_can_snooze :: proc(status: Thread_Status) -> bool {
	return status != .Pending_Approval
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

// ── Cache ───────────────────────────────────────────────────────────────────

@(private = "file")
fnv :: #force_inline proc(h: u64, v: u64) -> u64 {
	return (h ~ v) * 0x100000001b3
}

// Identity, project, pin and archive state of every row (cheap: every frame, for every row).
sbg_fingerprint_struct :: proc(app: ^App_State) -> u64 {
	h := u64(0xcbf29ce484222325)
	h = fnv(h, u64(app.agent_count))
	h = fnv(h, u64(app.group_count))
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		h = fnv(h, u64(a.id_len) | u64(a.parent_id_len) << 16 | u64(row_kind(a)) << 32)
		h = fnv(h, text_hash(string(a.id_buf[:a.id_len])))
		if a.parent_id_len > 0 do h = fnv(h, text_hash(string(a.parent_id_buf[:a.parent_id_len])))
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
	if app.sbg.up.on do h = fnv(h, u64(app.active_agent + 1)) // the session just left may go where it belongs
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
		// The floating sidebar is laid out every frame as well, out of sight: it asks about the one in view.
		over := list_vp.w > 0 && rect_contains(list_vp, app.mouse_x, app.mouse_y) || c.shown_vp.w > 0 && rect_contains(c.shown_vp, app.mouse_x, app.mouse_y)
		hovering := over && diri_os_window_is_key() || drop_over(c.shown_vp) // drop_rows.odin: a file from another app's window
		if !hovering && !sb_drag_active(&app.sb_drag) && !sbu_moving(app) && !rename_active() {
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
	current_chat := -1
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
		c.play[i] = row_working(a) || resolve_agent_status(a) != .Idle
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
			// Finishing an older turn must not reclaim a space's current chat.
			// New questions and approvals still wake the row as usual.
			if a.space_id[0] != 0 && v.settled_at > 0 && !f.working do f.working = v.settled_working
			if sbg_step(&v, f, now) {
				_ = ui_view_put(&app.ui_view, id, v)
				changed = true
			}
			c.woke[i] = sbg_view_is_woke(v)
			snoozed = v.snoozed_until > now
			settled = v.settled_at > 0
			c.snoozed_until[i] = v.snoozed_until
			c.settled_at[i] = v.settled_at > 0 ? v.settled_at : v.snoozed_at
			if snoozed && v.snoozed_until < SBG_INDEFINITE && (c.next_wake == 0 || v.snoozed_until < c.next_wake) {
				c.next_wake = v.snoozed_until
			}
		}
		if a.archived do settled, snoozed = true, false // not absorbed yet (no saved view): still listed as settled
		if settled && sbd_previewing(app, i) do settled = false // sidebar_drop_settle.odin: live landing slot
		c.top_key[i] = c.sort_key[i]
		if v, ok := ui_view_get(&app.ui_view, id); ok do c.top_key[i] = max(c.top_key[i], v.unsettled_at)
		sec := Sbg_Section.Active
		if settled || snoozed { // the phone's Snooze waits in Closed until its time
			sec = .Settled
		} else if a.pinned {
			sec = .Pinned
		} else if a.group < 0 || a.group >= app.group_count {
			sec = .Ungrouped
		}
		if hs, held := ad_held(i); held do sec = hs // archive_dissolve.odin: settled, still crumbling in its place
		if scope_grp >= 0 && a.group != scope_grp do sec = .Hidden
		if !remote_scope_admits(a) do sec = .Hidden // remote.odin: machine filter
		if spaces_on() && spaces_of_agent(app, i) != g_spaces.shown do sec = .Hidden
		if id := space_row_id(a); len(id) > 0 && space_chat_index(id) == g_spaces.shown {
			// A restored roster can predate ui-state. Keep one current conversation,
			// using reopen time before send time, regardless of pin or drag order.
			if settled || snoozed {
				sec = .Settled
			} else if current_chat < 0 || c.top_key[i] > c.top_key[current_chat] {
				if current_chat >= 0 do c.section[current_chat] = .Settled
				current_chat, sec = i, .Space_Chat
			} else {
				sec = .Settled
			}
		} else if len(id) > 0 && sec != .Hidden {
			sec = .Settled // retired space
		}
		if row_dup_hidden(a) do sec = .Hidden // dup_resume.odin: another row shows this conversation
		c.section[i] = sec
	}
	if sbg_auto_close(app, now) do changed = true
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
				k.b = sec == .Pinned ? i64(i) : -c.top_key[i]
				ord := sbo_ord(app, agent_id(&app.agents[i]))
				if ord > 0 do k.a, k.b = 1, ord
				if sec == .Active do k.a += i64(app.agents[i].group) * 2
			case .Archived:
				k.b = i64(i)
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
	sbu_sort(app, now) // sidebar_gather.odin
}

// Chats nobody touched for SBG_AUTO_CLOSE_S close by themselves, where their own time puts them. Never
// one that is open, at work, pinned, with news, a question or unsent words, nor one whose helpers are not
// quiet too. Terminals and notes stay until closed. True when a view changed (the caller saves).
@(private = "file")
sbg_auto_close :: proc(app: ^App_State, now: i64) -> (changed: bool) {
	if !g_sbg_auto_close || len(app.ui_view.path) == 0 do return false
	c := &app.sbg
	at := now - SBG_AUTO_CLOSE_S
	for i in 0 ..< min(app.agent_count, MAX_AGENTS) {
		a := &app.agents[i]
		sec := c.section[i]
		if a.space_id[0] != 0 || row_kind(a) != .Chat || (sec != .Active && sec != .Ungrouped) || c.play[i] || c.woke[i] do continue
		if c.sort_key[i] <= 0 || max(c.top_key[i], a.last_viewed_at, a.status_completed_at, a.status_failed_at) > at do continue
		if si, _ := find_split_for_agent(app, i); si >= 0 || is_agent_visible(app, i) do continue
		if a.parent_id_len > 0 && find_agent_idx_by_id(app, string(a.parent_id_buf[:a.parent_id_len])) >= 0 do continue // goes with its parent
		id := agent_id(a)
		if len(id) == 0 || thread_draft_has(app, i) || !sbg_quiet_since(app, i, at, 0) do continue
		v, _ := ui_view_get(&app.ui_view, id)
		v.settled_at = max(c.top_key[i], a.last_viewed_at) + SBG_AUTO_CLOSE_S
		v.settled_working, v.snooze_q = false, false
		_ = ui_view_put(&app.ui_view, id, v)
		c.section[i], c.settled_at[i] = .Settled, v.settled_at
		changed = true
	}
	return
}

when ODIN_TEST {
	@(thread_local)
	g_sbg_auto_close: bool // tests make chats of any age and expect them where they put them
} else {
	g_sbg_auto_close := true
}

// Whether thread `i` is listed under `p`. A settled parent keeps a child that has been
// quiet since: putting a finished job away puts its helpers away too. A child that works, asks
// something or finished something later, and one brought back by hand, stands in its own section,
// and so does one whose own child does. A child put away on its own leaves a parent that was not.
@(private = "file")
sbg_rides :: proc(app: ^App_State, i, p: int) -> bool {
	c := &app.sbg
	if row_dup_hidden(&app.agents[i]) do return false
	// A move changes where the chat is listed, not who it can talk to.
	if app.agents[i].group != app.agents[p].group {
		for idx in ([2]int{i, p}) do if t := app_store_thread_for_agent(app, idx); t != nil && t.cwd_fixed do return false
	}
	ps := c.section[p]
	if ps == .Hidden do return false
	if c.section[i] == ps do return true
	if c.section[i] == .Settled do return false
	if ps != .Settled do return true
	return sbg_quiet_since(app, i, c.settled_at[p], 0)
}

@(private = "file")
sbg_quiet_since :: proc(app: ^App_State, i: int, at: i64, depth: int) -> bool {
	c := &app.sbg
	a := &app.agents[i]
	if a.pinned || row_working(a) || a.needs_attention do return false
	if sbg_asks(resolve_agent_status(a)) do return false
	if max(c.sort_key[i], a.status_completed_at, a.status_failed_at) > at do return false
	if v, ok := ui_view_get(&app.ui_view, agent_id(a)); ok && (v.unsettled_at > at || v.woke_at > at) do return false
	if depth >= 8 do return true
	id := agent_id(a)
	for j in 0 ..< app.agent_count {
		b := &app.agents[j]
		if j == i || b.archived || b.parent_id_len == 0 || string(b.parent_id_buf[:b.parent_id_len]) != id do continue
		if c.section[j] != .Settled && c.section[j] != .Hidden && !sbg_quiet_since(app, j, at, depth + 1) do return false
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
			kids[kn] = Sbg_Key{b = -c.top_key[i], idx = i32(i)}
			if ord := sbo_ord(app, agent_id(&app.agents[i])); ord > 0 do kids[kn].a, kids[kn].b = 1, ord
			kn += 1
		}
	}
	c.kids_n[idx] = i16(kn)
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
	xm_drop(agent_id(&app.agents[idx])) // christmas.odin
	v.settled_at = diri_now_unix()
	v.settled_working = row_working(a)
	v.unsettled_at = 0
	v.snoozed_until = 0
	v.snoozed_at = 0
	v.snooze_q = sbg_asks(resolve_agent_status(a)) // the question it was closed with
	v.woke_at = 0
	// Settling clears the pin too.
	if a.pinned do toggle_pin_session(app, idx)
	sbg_commit(app, id, v, animate)
}

sbg_unsettle :: proc(app: ^App_State, idx: int, animate := false) {
	v, id, ok := sbg_view_for(app, idx)
	if !ok do return
	space_chat_promote(app, idx)
	if app.agents[idx].archived do sbg_clear_archived(app, idx) // an archived row listed as settled comes back too
	v.settled_at = 0
	v.settled_working = false
	v.snooze_q = false
	v.snoozed_until, v.snoozed_at = 0, 0
	v.ord = 0 // the top of its project, whatever place it was dragged to before
	v.unsettled_at = diri_now_unix()
	sbg_commit(app, id, v, animate)
}

// ⌘Z after a close: exactly as it was, its place and its pin too.
sbg_put_back :: proc(app: ^App_State, idx: int, was: Ui_Thread_View, pinned: bool) {
	_, id, ok := sbg_view_for(app, idx)
	if !ok do return
	if was.settled_at == 0 do space_chat_promote(app, idx)
	if pinned && !app.agents[idx].pinned do toggle_pin_session(app, idx)
	sbg_commit(app, id, was, true)
}

// Listed in Closed: closed here, or put off on the phone until its time.
sbg_closed_now :: proc(app: ^App_State, idx: int) -> bool {
	return sbg_settled_now(app, idx) || sbg_is_snoozed(app, idx)
}

// Looking at a closed chat opens it again: at the top of its project.
sbg_reopen :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= app.agent_count do return
	if sbg_closed_now(app, idx) || (app.agents[idx].space_id[0] != 0 && app.sbg.section[idx] == .Settled) do sbg_unsettle(app, idx, true)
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
		v.snooze_q = sbg_asks(resolve_agent_status(&app.agents[idx]))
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
	return idx >= 0 && idx < app.agent_count && app.sbg.valid && app.sbg.snoozed_until[idx] > diri_now_unix()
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

// Context menu entry for a closed row. An open one has Close, at the end of the menu.
sbg_ctx_items :: proc(app: ^App_State, idx: int, out: ^[CTX_MENU_MAX]Ctx_Menu_Item, n: ^int) {
	if idx < 0 || idx >= app.agent_count || n^ >= len(out) || !sbg_is_settled(app, idx) do return
	out[n^] = Ctx_Menu_Item{.Settle_Session, tr(app.locale, .Sbg_Ctx_Unsettle), false, 0}
	n^ += 1
}

// ── Menu (project scope) ────────────────────────────────────

SBG_MENU_ROW :: f32(30)
SBG_MENU_FOOT_GAP :: f32(5) // around the line above Choose folder…
SBG_MENU_MAX_ROWS :: 12 // a long project list scrolls instead of running off the window

sbg_menu_item_rect :: proc(m: ^Sbg_Menu, i: int) -> Rect {
	if f := sbg_menu_foot(m); f > 0 && i == m.count - 1 do return Rect{m.rect.x + 5, m.rect.y + m.rect.h - 5 - SBG_MENU_ROW + 2, m.rect.w - 10, SBG_MENU_ROW - 2}
	return Rect{m.rect.x + 5, m.rect.y + 5 + f32(i) * SBG_MENU_ROW - m.scroll, m.rect.w - 10, SBG_MENU_ROW - 2}
}

// "Choose folder…" stays below the projects, however many scroll.
@(private = "file")
sbg_menu_foot :: proc(m: ^Sbg_Menu) -> f32 {
	return m.kind == .Chat_Project ? SBG_MENU_ROW + SBG_MENU_FOOT_GAP : 0
}

@(private = "file")
sbg_menu_rows :: proc(m: ^Sbg_Menu) -> int {
	return m.kind == .Chat_Project ? m.count - 1 : m.count
}

// The row at a point, -1 = none.
@(private = "file")
sbg_menu_at :: proc(m: ^Sbg_Menu, x, y: f32) -> int {
	rows := sbg_menu_rows(m)
	if rows < m.count && rect_contains(sbg_menu_item_rect(m, rows), x, y) do return rows
	if !rect_contains(sbg_menu_list_rect(m), x, y) do return -1
	for i in 0 ..< rows do if rect_contains(sbg_menu_item_rect(m, i), x, y) do return i
	return -1
}

@(private = "file")
sbg_menu_list_rect :: proc(m: ^Sbg_Menu) -> Rect {
	return Rect{m.rect.x, m.rect.y + 5, m.rect.w, max(0, m.rect.h - 10 - sbg_menu_foot(m))}
}

@(private = "file")
sbg_menu_scroll_max :: proc(m: ^Sbg_Menu) -> f32 {
	return max(0, f32(sbg_menu_rows(m)) * SBG_MENU_ROW - sbg_menu_list_rect(m).h)
}

sbg_menu_wheel :: proc(app: ^App_State, x, y, dy: f32) {
	m := &app.sbg.menu
	m.scroll = clamp(m.scroll - dy, 0, sbg_menu_scroll_max(m))
	sbg_menu_hover(app, x, y)
}

// Scrolls the keyboard-highlighted row into view.
sbg_menu_follow :: proc(app: ^App_State, i: int) {
	m := &app.sbg.menu
	if i >= 0 && i < sbg_menu_rows(m) {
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
	if m.kind == .Chat_Project do h += SBG_MENU_FOOT_GAP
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

sbg_open_chat_projects :: proc(app: ^App_State, idx: int) {
	m := &app.sbg.menu
	m^ = Sbg_Menu{kind = .Chat_Project}
	can_move, projects := chat_project_choices(app, idx, m)
	if !projects {
		m.kind = .None
		if can_move do chat_project_pick_folder(app, sbsel_id_str(&m.chat))
		return
	}
	w := min(f32(340), max(200, app.win_w - 16))
	x := clamp(app.ctx_menu.pos_x, 8, max(8, app.win_w - w - 8))
	sbg_open_menu(app, {x, app.ctx_menu.pos_y, 0, 0}, w, m.grp_n + 1, false)
}

sbg_open_scope_menu :: proc(app: ^App_State, anchor: Rect, animate := true) {
	m := &app.sbg.menu
	m^ = Sbg_Menu{kind = .Scope}
	w: f32 = 200
	for g in 0 ..< app.group_count {
		if !spaces_lists(g) do continue
		m.grps[m.grp_n] = i16(g)
		m.grp_n += 1
		w = max(w, min(300, measure_text(group_label(&app.groups[g], app.locale), 12.5, .Regular) + 74))
	}
	sbg_open_menu(app, anchor, w, 1 + m.grp_n + remote_scope_menu_extra(), true, animate)
}

sbg_menu_confirm :: proc(app: ^App_State, i: int, animate: bool) {
	m := &app.sbg.menu
	if i < 0 || i >= m.count do return
	switch m.kind {
	case .None:
	case .Chat_Project:
		if i == m.grp_n {
			chat := m.chat
			m.kind = .None
			chat_project_pick_folder(app, sbsel_id_str(&chat))
			return
		}
		g := int(m.grps[i])
		if chat_project_matches(app, g) && m.paths[i] == text_hash(app.client.state.groups[g].path) {
			chat_project_request(app, find_agent_idx_by_id(app, sbsel_id_str(&m.chat)), g)
		}
	case .Scope:
		if i - 1 >= m.grp_n {
			remote_scope_menu_confirm(app, i - 1 - m.grp_n) // remote_ui.odin: machines
		} else {
			sbg_set_scope(app, i > 0 ? int(m.grps[i - 1]) : -1)
		}
	}
	m.kind = .None
}

sbg_menu_hover :: proc(app: ^App_State, x, y: f32) {
	m := &app.sbg.menu
	if i := sbg_menu_at(m, x, y); i >= 0 do behavior_set_roving_index(&app.beh, ID_SBG_MENU, i32(i))
}

sbg_menu_click :: proc(app: ^App_State, x, y: f32) {
	m := &app.sbg.menu
	i := sbg_menu_at(m, x, y)
	if i < 0 do return
	behavior_dismiss_top(&app.beh)
	sbg_menu_confirm(app, i, true)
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
	rows := sbg_menu_rows(m)
	if rows < m.count {
		fr, on := sbg_menu_item_rect(m, rows), roving == i32(rows)
		if on && !skin_draw_menu_row(dl, fr, th, true, 8.0) do draw_rect(dl, fr, th.hover_fill, 8.0)
		chat_project_draw_item(dl, app, m, rows, fr, on, th)
	}
	lr := sbg_menu_list_rect(m)
	list_old := clip_push(dl, lr)
	defer dl.clip = list_old
	fade := scroll_fade_push(dl, lr, m.scroll, f32(rows) * SBG_MENU_ROW)
	defer dl.fade = fade
	for i in 0 ..< rows {
		ir := sbg_menu_item_rect(m, i)
		if ir.y + ir.h < lr.y || ir.y > lr.y + lr.h do continue
		rov := roving == i32(i)
		if rov {
			if !skin_draw_menu_row(dl, ir, th, true, 8.0) do draw_rect(dl, ir, th.hover_fill, 8.0)
		}
		switch m.kind {
		case .None:
		case .Chat_Project:
			chat_project_draw_item(dl, app, m, i, ir, rov, th)
		case .Scope:
			if i - 1 >= m.grp_n {
				remote_scope_menu_draw_item(dl, app, i - 1 - m.grp_n, ir, rov, th) // remote_ui.odin
				continue
			}
			grp := i > 0 ? int(m.grps[i - 1]) : -1
			on := app.sbg.scope == grp + 1
			tx := ir.x + 32
			lbl := tr(app.locale, .Sbg_All_Projects)
			if i > 0 {
				sbg_draw_tile(dl, app, grp, ir.x + 17, ir.y + ir.h * 0.5, th, 1.0)
				lbl = grp < app.group_count ? group_label(&app.groups[grp], app.locale) : ""
			} else {
				draw_ui_icon(dl, .Filter_Lines, ir.x + 17, ir.y + ir.h * 0.5, 13.0, rov ? skin_selection_fg(th, true, th.text) : th.text_muted)
			}
			tx_col := rov ? skin_selection_fg(th, true, th.text) : (on ? th.text : th.text_secondary)
			draw_text_ellipsized(dl, lbl, tx, ir, max(0, ir.x + ir.w - 28 - tx), 12.5, tx_col, .Regular)
			if on do draw_ui_icon(dl, .Check, ir.x + ir.w - 14, ir.y + ir.h * 0.5, 11.5, rov ? skin_selection_fg(th, true, th.text_secondary) : th.text_secondary)
		}
	}
}

// ── Layout ──────────────────────────────────────────────────────────────────

SBG_MARGIN   :: f32(12) // from the sidebar's edges to its rows (compute_sidebar_geom_in_box)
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
	sg.sbg.meta[SB_SPACE_ROW] = {section = .Space_Chat}
	if c.sec_len[.Space_Chat] > 0 {
		idx := int(c.items[c.sec_start[.Space_Chat]].idx)
		sg.rows[SB_SPACE_ROW].agent_idx = idx
		sg.sbg.act_r[SB_SPACE_ROW] = sbg_close_btn_rect(app, idx, .Space_Chat, sg.rows[SB_SPACE_ROW].r)
	}
	return sbu_layout(app, sg, inner_x, inner_w, y_in, top_y, row_h, row_step) // sidebar_gather.odin
}

// Lays the list out, `scroll` down. `up`: with the active chats of every project above the projects.
sbg_lay :: proc(app: ^App_State, sg: ^Sidebar_Geom, inner_x, inner_w, y_in, top_y, row_h, row_step, scroll: f32, up: bool) -> f32 {
	c := &app.sbg
	g := &sg.sbg
	c.win_h = sg.bounds.y + sg.bounds.h
	g.closed_n = c.sec_top[.Settled]
	if g.closed_n == 0 do c.closed_open, c.closed_out, c.closed_move = false, false, false
	if g.closed_n > 0 && !c.closed_open && !c.closed_out {
		// Under the list, always the same height, so scrolling never moves it or the list.
		g.closed_bar = true
		shelf := min(SBG_SHELF_H, sg.list_vp_r.h)
		g.closed_r = Rect{inner_x, sg.list_vp_r.y + sg.list_vp_r.h - shelf, inner_w, shelf}
		sg.list_vp_r.h = max(0, sg.list_vp_r.h - SBG_SHELF_H - 4)
	}
	y := y_in - 8

	// Project filter: an icon button at the right end of the New row, centred on the folder chevrons.
	g.scope_r = {}
	for ri in 0 ..< sg.row_count {
		if sg.rows[ri].kind != .New_Chat do continue
		nr := sg.rows[ri].r
		g.scope_r = skin_sidebar_filter_rect(Rect{inner_x + inner_w - SBG_SLOT_DOT_INSET - SBG_SCOPE_BTN * 0.5, nr.y + (nr.h - SBG_SCOPE_BTN) * 0.5, SBG_SCOPE_BTN, SBG_SCOPE_BTN})
		break
	}
	g.sched_r = sched_button_rect(g.scope_r) // sched_button.odin

	emitted_split: [MAX_SPLITS]bool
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
			sbg_note_row_y(app, idx, rr.y - top_y + scroll, in_folder)
			y^ += row_step
			return
		}
		ri := sg.row_count
		sg.rows[ri] = Sidebar_Hit_Row{.Agent, idx, -1, rr}
		sg.row_close_r[ri] = {}
		sg.sbg.meta[ri] = Sbg_Row_Meta{section = it.section, depth = it.depth, last = it.last, in_folder = in_folder}
		sg.sbg.act_r[ri] = {}
		sg.sbg.act_r[ri] = sbg_close_btn_rect(app, idx, it.section, rr)
		sbg_note_row_y(app, idx, rr.y - top_y + scroll, in_folder)
		sg.row_count += 1
		y^ += row_step
	}

	// The active ones first, when they are on top. What is listed there is not listed below.
	above := false // something is listed above the projects
	if up && c.up.n > 0 {
		for work in ([2]bool{false, true}) {
			o0, o1 := work ? c.up.need_n : 0, work ? c.up.n : c.up.need_n
			if o0 == o1 do continue
			if above do y += 8
			y0 := y
			y = sbu_label(sg, work, inner_x, inner_w, y)
			y1, rows0, splits0 := y, sg.row_count, g.split_n
			for k0 in c.up.order[o0:o1] {
				for k := int(k0); k == int(k0) || (k < c.count && c.items[k].depth > 0); k += 1 {
					emit(app, sg, &emitted_split, c.items[k], false, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
				}
			}
			for ri in rows0 ..< sg.row_count do sg.sbg.meta[ri].up = true
			if g.split_n > splits0 do sbg_relast(sg, rows0)
			if y == y1 { // its split is listed elsewhere
				y = y0
				g.up.label[work ? 1 : 0] = {}
				continue
			}
			above = true
		}
	}
	g.up.grip = c.up.n > 0
	g.up.grip_y = above ? y + 6 : y + 1
	y += above ? 8 : 0
	sbu_note_rest(app, sg, scroll - top_y)
	y += 6 // the same gap over whatever comes first
	first_y := y

	// Only the direct conversation is fixed. Helpers stay in the scroll view.
	if sl := int(c.sec_len[.Space_Chat]); sl > 1 {
		start := int(c.sec_start[.Space_Chat])
		for it in c.items[start+1:start+sl] {
			emit(app, sg, &emitted_split, it, false, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
		}
	}
	// No-project rows (after the no-project draft, home_drafts.odin), then pinned rows.
	if ny := home_draft_emit_row(app, sg, -1, false, inner_x, inner_w, y, row_h, row_step); ny != y {
		y = c.sec_len[.Ungrouped] > 0 ? ny : ny + 6
	}
	top_secs := [2]Sbg_Section{.Ungrouped, .Pinned}
	for sec in top_secs {
		s0, sl := int(c.sec_start[sec]), int(c.sec_len[sec])
		rows0, splits0 := sg.row_count, g.split_n
		y0 := y
		away := false // it and its children are on top
		for k in s0 ..< s0 + sl {
			if c.items[k].depth == 0 do away = up && sbu_is_up(app, int(c.items[k].idx))
			if away do continue
			emit(app, sg, &emitted_split, c.items[k], false, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
		}
		if g.split_n > splits0 do sbg_relast(sg, rows0)
		if y > y0 do y += 6
	}

	// Project folders: what is open in each, newest first, first 6 shown (then "Show N more" / "Show less").
	// Folded, a project keeps what is at work, has news or is on screen, and the session open before this one;
	// it counts the rest.
	sg.group_count = min(app.group_count, MAX_GROUPS)
	prev := sbc_previous(app) // sidebar_close.odin
	prev_folder := false
	quiet := 0
	for grp in 0 ..< sg.group_count {
		sg.group_lbl_y[grp] = y
		sg.group_end_y[grp] = y
		if !spaces_lists(grp) do continue // spaces.odin
		gl := int(c.grp_len[grp])
		if gl == 0 && c.scope != grp + 1 && !home_draft_shows_folder(app, grp) {
			quiet += 1
			continue
		}
		// The first project keeps its spacing under New; later ones open with a clear gap, so a header
		// reads with the rows below it. The gap is outside both projects' [lbl_y, end_y] spans.
		y += prev_folder ? SBG_PROJECT_GAP - SBG_FOLDER_GAP_IN : y > first_y ? 6 : 0
		prev_folder = true
		g.folder_vis[grp] = true
		sg.group_lbl_y[grp] = y
		sbu_note_header(app, grp, y - top_y + scroll) // sidebar_gather.odin
		sg.group_hdr_r[grp] = Rect{inner_x, y, inner_w, SBG_FOLDER_H}
		sg.group_plus_r[grp] = sbg_new_word_rect(app, sg.group_hdr_r[grp])
		y += SBG_FOLDER_H + SBG_FOLDER_GAP_IN
		collapsed := app.groups[grp].collapsed
		y = home_draft_emit_row(app, sg, grp, collapsed, inner_x, inner_w, y, row_h, row_step) // draft first
		g0 := int(c.grp_start[grp])
		rows0, splits0 := sg.row_count, g.split_n
		if collapsed {
			away := false
			for k in g0 ..< g0 + gl {
				it := c.items[k]
				if it.depth == 0 do away = up && sbu_is_up(app, int(it.idx))
				if away do continue
				show := sbg_keeps_row(app, int(it.idx), prev)
				// A parent stays with a helper that does.
				for j := k + 1; !show && j < g0 + gl && c.items[j].depth > it.depth; j += 1 do show = sbg_keeps_row(app, int(c.items[j].idx), prev)
				if show {
					emit(app, sg, &emitted_split, it, true, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
				} else if it.depth == 0 {
					g.folder_hidden[grp] += 1
				}
			}
		} else {
			show_all := c.show_all[grp]
			top := 0
			hidden := 0
			parent_shown, away := false, false
			for k in g0 ..< g0 + gl {
				it := c.items[k]
				idx := int(it.idx)
				if it.depth == 0 do away = up && sbu_is_up(app, idx)
				if away do continue
				if it.depth == 0 {
					if si := split_row_of(app, idx); si >= 0 && (emitted_split[si] || !sbg_split_here(app, si, idx)) {
						parent_shown = true
					} else {
						in_preview := top < SBG_FOLDER_PREVIEW
						selected := sbg_row_selected(app, idx)
						for j := k + 1; !selected && j < g0 + gl && c.items[j].depth > 0; j += 1 {
							selected = sbg_row_selected(app, int(c.items[j].idx))
						}
						top += 1
						if !in_preview && !selected do hidden += 1
						parent_shown = show_all || in_preview || selected
					}
				}
				if parent_shown {
					emit(app, sg, &emitted_split, it, true, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
				}
			}
			if hidden > 0 {
				g.more_r[grp] = Rect{inner_x, y, inner_w, SBG_MORE_H}
				g.more_n[grp] = show_all ? -1 : i32(hidden)
				y += SBG_MORE_H + 2
			}
		}
		if g.split_n > splits0 do sbg_relast(sg, rows0)
		sg.group_end_y[grp] = y
	}

	// Projects with nothing open: a grey name each, one click from a new session there.
	if quiet > 0 && c.scope == 0 {
		y += prev_folder ? SBG_PROJECT_GAP - SBG_FOLDER_GAP_IN : y > first_y ? 6 : 0
		left := c.quiet_all ? quiet : min(quiet, SBG_QUIET_FIRST)
		g.quiet_more_n = i32(quiet - left)
		for grp in 0 ..< sg.group_count {
			if g.folder_vis[grp] || left == 0 || !spaces_lists(grp) do continue
			left -= 1
			g.quiet_r[grp] = Rect{inner_x, y, inner_w, SBG_FOLDER_H}
			y += SBG_FOLDER_H
		}
		if g.quiet_more_n > 0 {
			g.quiet_more_r = Rect{inner_x, y, inner_w, SBG_MORE_H}
			y += SBG_MORE_H + 2
		}
	}

	closed_dy := f32(0) // on its way, Closed is this far from its place in the list
	if c.closed_open || c.closed_out {
		y += SBG_PROJECT_GAP
		g.closed_y = y
		low := sg.list_vp_r.y + max(0, sg.list_vp_r.h - SBG_SHELF_H)
		g.closed_r = Rect{inner_x, clamp(y, sg.list_vp_r.y, low), inner_w, SBG_SHELF_H}
		g.closed_stuck, g.closed_low = y < sg.list_vp_r.y, y > low
		if c.closed_move {
			g.closed_moving, g.closed_stuck, g.closed_low = true, false, false
			g.closed_r.y = clamp(sg.list_vp_r.y + c.closed_at.value, sg.list_vp_r.y, low)
			closed_dy = g.closed_r.y - c.closed_in - y
			y += closed_dy
		}
		y += SBG_SHELF_H + 2
		top := 0
		for k in int(c.sec_start[.Settled]) ..< int(c.sec_start[.Settled] + c.sec_len[.Settled]) {
			it := c.items[k]
			if it.depth == 0 do top += 1
			if top > SBG_CLOSED_FIRST && !c.closed_all do break
			emit(app, sg, &emitted_split, it, false, inner_x, inner_w, &y, row_h, row_step, top_y, scroll)
		}
		if n := g.closed_n - SBG_CLOSED_FIRST; n > 0 && !c.closed_all {
			g.closed_more_n = n
			g.closed_more_r = Rect{inner_x, y, inner_w, SBG_MORE_H}
			y += SBG_MORE_H + 2
		}
	}

	if c.up.pass == .Rest do c.up.pass_n = c.pass
	return y - closed_dy + 8
}

@(private = "file")
sbg_row_selected :: proc(app: ^App_State, idx: int) -> bool {
	return idx == app.active_agent || is_agent_visible(app, idx)
}

// A split is listed where its leading session is; when that one isn't listed, where the first of the others is.
@(private = "file")
sbg_split_here :: proc(app: ^App_State, si, idx: int) -> bool {
	lead := split_lead(app, si) // split_hold.odin
	if lead == idx || lead < 0 || split_row_of(app, lead) != si do return true
	c := &app.sbg
	up := c.up.pass == .Up || (c.up.pass == .Rest && c.up.on)
	if up && sbu_is_up(app, lead) { // with the active ones every row is listed
		for it in c.items[:c.count] do if int(it.idx) == lead do return false
		return true
	}
	#partial switch c.section[lead] {
	case .Ungrouped, .Pinned:
		return false
	case .Active:
		g := app.agents[lead].group
		if g < 0 || g >= MAX_GROUPS || c.parent[lead] >= 0 do return true
		if app.groups[g].collapsed && !sbg_keeps_row(app, lead, sbc_previous(app)) do return true
		g0, gl := int(c.grp_start[g]), int(c.grp_len[g])
		top := 0
		for k in g0 ..< g0 + gl {
			it := c.items[k]
			if up && sbu_is_up(app, int(it.idx)) do continue
			if int(it.idx) == lead {
				if app.groups[g].collapsed || c.show_all[g] || top < SBG_FOLDER_PREVIEW || sbg_row_selected(app, lead) do return false
				for j := k + 1; j < g0 + gl && c.items[j].depth > 0; j += 1 {
					if sbg_row_selected(app, int(c.items[j].idx)) do return false
				}
				return true
			}
			if it.depth == 0 do top += 1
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
	// A split can contain the fixed agent. Its other panes still scroll.
	for p, i in panes[:n] {
		if p >= 0 && p == sg.rows[SB_SPACE_ROW].agent_idx {
			for j in i ..< n-1 do panes[j] = panes[j+1]
			n -= 1
			break
		}
	}
	y0 := y^
	room := sg.row_count + n <= len(sg.rows) - 40
	first := sg.row_count
	tree: [SX_PANES]Sbg_Row_Meta
	sbg_split_depths(app, it, panes[:n], &tree)
	for p, k in panes[:n] {
		rr := Rect{x, y^, k == 0 ? w - SBG_MAP_W : w, row_h}
		y^ += row_step
		if p >= 0 do sbg_note_row_y(app, p, rr.y - top_y + scroll, in_folder)
		if !room do continue
		ri := sg.row_count
		sg.rows[ri] = Sidebar_Hit_Row{p >= 0 ? .Agent : .Split, p, si, rr}
		sg.row_close_r[ri] = {}
		sg.sbg.meta[ri] = Sbg_Row_Meta{section = it.section, in_folder = in_folder, depth = tree[k].depth, beside = tree[k].beside, map_w = k == 0 ? SBG_MAP_W : 0}
		sg.sbg.act_r[ri] = {}
		if p >= 0 do sg.sbg.act_r[ri] = sbg_close_btn_rect(app, p, it.section, rr)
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

// Where the rows of a split are now: they glide.
@(private = "file")
sbg_split_rect :: proc(sg: ^Sidebar_Geom, g: Sbg_Split, app: ^App_State, vp_top, vp_bot: f32) -> (r: Rect, ok: bool) {
	if split_drag_floating(&app.sb_drag) && app.sb_drag.split_idx == g.si do return // in hand (split_hold.odin)
	if split_drag_floating(&app.sb_settle) && app.sb_settle.split_idx == g.si do return
	y_of :: proc(sg: ^Sidebar_Geom, app: ^App_State, ri: int) -> f32 {
		row, m := sg.rows[ri], sg.sbg.meta[ri]
		if row.kind != .Agent do return row.r.y
		a := &app.agents[row.agent_idx]
		return row.r.y + a.y_off_sp.value + ((m.in_folder && a.group >= 0 && a.group < app.group_count) ? app.groups[a.group].y_off_sp.value : 0)
	}
	if g.n == 0 do return
	top, last := y_of(sg, app, g.ri), y_of(sg, app, g.ri + g.n - 1)
	r = Rect{g.r.x, min(top, last), g.r.w, abs(last - top) + sg.rows[g.ri].r.h}
	return r, r.y + r.h >= vp_top && r.y <= vp_bot
}

// The ground the rows of a split share.
sbg_draw_split :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, g: Sbg_Split, app: ^App_State, th: ^Theme, vp_top, vp_bot: f32) {
	r, ok := sbg_split_rect(sg, g, app, vp_top, vp_bot)
	if !ok || skin_draw_split_group(dl, r, th) do return
	fill := th.hover_fill
	fill[3] *= 0.6
	draw_rect(dl, r, fill, 16)
}

// Its map: the panes to scale, the one with the focus bright.
sbg_draw_split_map :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, g: Sbg_Split, app: ^App_State, th: ^Theme, mx, my, vp_top, vp_bot: f32) {
	r, ok := sbg_split_rect(sg, g, app, vp_top, vp_bot)
	if !ok do return
	dy := r.y - g.r.y
	th := th
	if g.n > 0 && skin_has_ruled_lists(th) {
		row := sg.rows[g.ri]
		if row.kind == .Agent && row.agent_idx == app.active_agent {
			on_sel := new_clone(th^, context.temp_allocator)
			on_sel.text = skin_selection_fg(th, true, th.text)
			on_sel.primary_bg = on_sel.text
			th = on_sel
		}
	}
	m := g.map_r
	m.y += dy
	m_hov := rect_contains(m, mx, my)
	if !skin_draw_button(dl, m, 4.0, th, .Toolbar_Icon, m_hov, false, -1.0) {
		if m_hov do draw_rect(dl, m, th.hover_fill, 7)
	}
	split_draw_map(dl, app, g.si, Rect{m.x + 4, m.y + 4, m.w - 8, m.h - 8}, th, -1e6, -1e6)
}

// The row of a pane that has no session yet.
sbg_draw_draft_pane_row :: proc(dl: ^Draw_List, row: Sidebar_Hit_Row, m: Sbg_Row_Meta, app: ^App_State, th: ^Theme, sm: Size_Metrics) -> bool {
	sp := &app.splits[row.split_idx]
	r := row.r
	sel := app.active_agent < 0 && sp.focused == -1 - row.agent_idx && split_active_index(app) == row.split_idx
	full := skin_has_ruled_lists(th) ? Rect{r.x, r.y, r.w + m.map_w, r.h} : r
	skin_draw_list_rule(dl, full, SBG_MARGIN, th)
	if sel {
		sel_r := skin_has_ruled_lists(th) ? skin_list_row_rect(th, full, SBG_MARGIN) : skin_row_light_rect(r, m.map_w, th)
		if !skin_draw_selection_row(dl, sel_r, r.h * 0.5, th) do draw_rect(dl, r, th.active_fill, r.h * 0.5)
	} else do skin_draw_row_rule(dl, r.x, r.y + r.h, r.w + m.map_w, th) // skin_blades.odin
	p_th := skin_sidebar_theme(th)
	pth := &p_th
	fg := skin_selection_fg(pth, sel, sel ? pth.text : pth.text_secondary)
	ic := skin_selection_fg(pth, sel, sel ? pth.text : pth.text_muted)
	tx := r.x + 32
	if m.depth > 0 { // as deep as the child it is beside, its mark where that one has a logo
		tx = sbg_draw_elbow(dl, r, m, sel, th)
		draw_plus_icon(dl, tx + 6, r.y + r.h * 0.5, ic, 4)
		tx += 17
	} else do draw_plus_icon(dl, r.x + 16, r.y + r.h * 0.5, ic, 4.5)
	draw_text_ellipsized(dl, tr(app.locale, .Split_New_Session), tx, r, max(0, r.x + r.w - 12 - tx), sm.body_pt - 0.5, fg, .Regular)
	return false
}

// A split in small. In a title bar (split_motion.odin) its parts can be pressed; the one under the pointer lights.
split_draw_map :: proc(dl: ^Draw_List, app: ^App_State, si: int, r: Rect, th: ^Theme, mx, my: f32) -> (hit: int) {
	hit = -1
	t := split_shown_tree(app, si)
	lay := sx_solve(&t, r.w, r.h, {}, true)
	sp := &app.splits[si]
	shown := split_active_index(app) == si
	skinned := th != nil && theme_skin(th).id != .Default && !skin_is_blades(th) // its primary green is the ground here
	for p in 0 ..< SX_PANES {
		if !lay.has[p] do continue
		q := lay.r[p]
		c := Rect{r.x + q.x + 0.5, r.y + q.y + 0.5, max(2, q.w - 1), max(2, q.h - 1)}
		is_foc := (p == sp.focused && p != SX_HELD)
		col := dl != nil ? ((skinned && is_foc && shown) ? th.primary_bg : th.text) : Color{}
		col[3] = is_foc ? (shown ? (skinned ? f32(0.92) : f32(0.72)) : 0.46) : (skinned ? 0.24 : 0.2)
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
		if dl != nil do draw_rect(dl, c, col, skin_pane_radius(th, 1.5))
	}
	return
}

// A folded project still lists this row. Its work and news are as of the last rebuild, so a row does not
// appear under the pointer (sbg_ensure).
@(private = "file")
sbg_keeps_row :: proc(app: ^App_State, idx, prev: int) -> bool {
	keeps :: proc(app: ^App_State, idx, prev: int) -> bool {return app.sbg.play[idx] || idx == prev || is_agent_visible(app, idx)}
	if keeps(app, idx, prev) do return true
	// The rows of a split stay together.
	if si := split_row_of(app, idx); si >= 0 do for p in app.splits[si].panes[:app.splits[si].pane_count] do if p >= 0 && p < app.agent_count && keeps(app, p, prev) do return true
	return false
}

@(private = "file")
sbg_word_rect :: proc(app: ^App_State, s: Str_Id, r: Rect) -> Rect {
	w := measure_text(tr(app.locale, s), SBG_WORD_PT, .Regular) + 24
	return Rect{r.x + r.w - w, r.y, w, r.h}
}

// The close button a row shows on hover, in place of its mark. A closed row has none: a click opens it.
sbg_close_btn_rect :: proc(app: ^App_State, idx: int, sec: Sbg_Section, r: Rect) -> Rect {
	if sec == .Settled || len(agent_id(&app.agents[idx])) == 0 do return {}
	return Rect{r.x + r.w - SBG_SLOT_DOT_INSET - 12, r.y + (r.h - 22) * 0.5, 24, 22} // centred where the mark was
}

// The word New a project's name shows on hover.
sbg_new_word_rect :: proc(app: ^App_State, hdr: Rect) -> Rect {
	r := sbg_word_rect(app, .Sbg_New, hdr)
	r.x -= skin_list_chevron_w()
	return r
}

// What the pointer can reach of the list at (x, y): not the rows under Closed's name at an edge.
sbg_list_hit :: proc(sg: ^Sidebar_Geom, x, y: f32) -> bool {
	return rect_contains(sg.list_vp_r, x, y) && !sg.sbg.closed_moving && !sbu_grip_hit(sg, x, y) && !((sg.sbg.closed_stuck || sg.sbg.closed_low) && rect_contains(sg.sbg.closed_r, x, y))
}

// Where the rows are drawn, and how the list fades into each end of it. The fade at an end goes away as
// Closed's name comes up to it and comes back once the name stays there, so nothing jumps on the way.
sbg_list_clip :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> (vp: Rect, fade: Scroll_Fade) {
	g := &sg.sbg
	vp = sg.list_vp_r
	off := app.sidebar_scroll.offset
	above, below := off, sg.content_h - sg.list_vp_r.h - off
	if g.closed_moving { // the list ends at the name
		vp.h = max(0, g.closed_r.y - 4 - vp.y)
		below = g.closed_y - g.closed_r.y
	} else if app.sbg.closed_open {
		low := vp.y + vp.h - SBG_SHELF_H // the name's lowest place
		below = g.closed_low ? g.closed_y - low : min(below, (low - g.closed_y) * 0.8)
		if g.closed_low do vp.h = max(0, vp.h - SBG_SHELF_H - 4)
		above = g.closed_stuck ? vp.y - g.closed_y : min(off, (g.closed_y - vp.y) * 0.8)
		if g.closed_stuck {
			vp.y += SBG_SHELF_H
			vp.h = max(0, vp.h - SBG_SHELF_H)
		}
	}
	if t, b := g.up.pin_top * SBU_ROOM, g.up.pin_bot * SBU_ROOM; t + b > 0 { // sidebar_gather.odin: the grip's room
		vp.y += t
		vp.h = max(0, vp.h - t - b)
		above, below = above + t, below + b
	}
	return vp, scroll_fade_ends(vp, above, below, SBG_FADE)
}

// Where Closed's chats are drawn while it is on its way: from its name down.
sbg_closed_sheet :: proc(app: ^App_State, sg: ^Sidebar_Geom) -> (vp: Rect, fade: Scroll_Fade) {
	r := sg.sbg.closed_r
	vp = sg.list_vp_r
	bottom := vp.y + vp.h
	vp.y = r.y + r.h
	vp.h = max(0, bottom - vp.y)
	below := min(sg.content_h - sg.list_vp_r.h - app.sidebar_scroll.offset, vp.h * 0.8)
	return vp, scroll_fade_ends(vp, app.sbg.closed_in, below, SBG_FADE)
}

// Opens or shuts Closed. Its name and its chats go there as one piece (sbg_closed_frame).
sbg_toggle_closed :: proc(app: ^App_State, sg: ^Sidebar_Geom) {
	c := &app.sbg
	if sg.sbg.closed_r.w <= 0 do return
	c.closed_open = !c.closed_open
	c.closed_out = !c.closed_open
	if !c.closed_move do c.closed_at.vel, c.jump_sp.vel = 0, 0
	c.closed_at.value = sg.sbg.closed_r.y - sg.list_vp_r.y
	if c.closed_open {
		if !c.closed_move do c.closed_keep = app.sidebar_scroll.offset
		c.closed_all, c.closed_in = false, 0
	} else if !c.closed_move {
		c.closed_in = max(0, sg.list_vp_r.y - sg.sbg.closed_y)
	}
	c.closed_move, c.closed_flip = true, true
}

SBG_CLOSED_TIME :: f32(0.28)

// Once a frame, with the list laid out. `relayout`: the list was scrolled or Closed moved.
// The name and the scroll start together and arrive together.
sbg_closed_frame :: proc(app: ^App_State, sg: ^Sidebar_Geom, dt: f32) -> (relayout, moving: bool) {
	c := &app.sbg
	sa := &app.sidebar_scroll
	if !c.closed_move do return
	low := max(0, sg.list_vp_r.h - SBG_SHELF_H) // the name's lowest place
	if c.closed_flip {
		c.closed_flip = false
		to := min(sa.offset, c.closed_keep)
		c.closed_at.target = low
		if c.closed_open {
			top := sg.sbg.closed_y - sg.list_vp_r.y + sa.offset // its place in the list
			to = clamp(top - sg.list_vp_r.h * 0.3, sa.offset, max(sa.offset, sg.content_h - sg.list_vp_r.h))
			c.closed_at.target = clamp(top - to, 0, low)
		}
		// A long list does not fly past: it goes by one screen at most.
		sa.offset = clamp(sa.offset, to - sg.list_vp_r.h, to + sg.list_vp_r.h)
		c.jump_sp.value, c.jump_sp.target = sa.offset, to
		c.jump = true
		if sb_swipe_reduce_motion() {
			c.closed_at.value, c.closed_at.vel = c.closed_at.target, 0
			c.jump_sp.value, c.jump_sp.vel = to, 0
		}
	}
	if c.jump && abs(sa.offset - c.jump_sp.value) > 0.5 do c.jump = false // scrolled by hand meanwhile
	if c.jump {
		moving = spring_step(&c.jump_sp, dt, SBG_CLOSED_TIME, eps = SPRING_EPS_PX)
		sa.offset = c.jump_sp.value
	} else if c.closed_open {
		c.closed_at.target = clamp(sg.sbg.closed_y - sg.list_vp_r.y, 0, low)
	}
	moving |= spring_step(&c.closed_at, dt, SBG_CLOSED_TIME, eps = SPRING_EPS_PX)
	if !moving do c.closed_move, c.closed_out, c.jump = false, false, false
	return true, true
}

@(private = "file")
sbg_note_row_y :: proc(app: ^App_State, idx: int, rel_y: f32, in_folder: bool) {
	c := &app.sbg
	if idx < 0 || idx >= MAX_AGENTS do return
	if c.up.pass != .Rest { // sidebar_gather.odin: on the way between two layouts
		k := c.up.pass == .Up ? 1 : 0
		c.up.ys[k][idx], c.up.seen[k][idx] = rel_y, true
		return
	}
	c.up.inside[idx] = in_folder
	if c.kick && c.row_pass[idx] == c.pass - 1 {
		d := c.row_y[idx] - rel_y
		if g := app.agents[idx].group; in_folder && g >= 0 && g < MAX_GROUPS do d -= c.up.hdr_d[g] // its project's name takes it along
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

// The Closed line, wherever it is drawn. Before the list's own clicks: shut, it is not in the list.
sbg_closed_hit :: proc(sg: ^Sidebar_Geom, x, y: f32) -> bool {
	g := &sg.sbg
	return g.closed_r.w > 0 && rect_contains(g.closed_r, x, y) && (g.closed_bar || rect_contains(sg.list_vp_r, x, y))
}

sbg_closed_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	if !sbg_closed_hit(sg, x, y) do return false
	sbg_toggle_closed(app, sg)
	return true
}

// Sidebar list clicks owned by this layout. Returns true when handled.
sbg_handle_click :: proc(app: ^App_State, sg: ^Sidebar_Geom, x, y: f32) -> bool {
	g := &sg.sbg
	c := &app.sbg
	if rect_contains(g.scope_r, x, y) {
		sbg_open_scope_menu(app, g.scope_r, true)
		return true
	}
	if sched_button_click(app, g.sched_r, x, y) do return true // sched_button.odin
	if rect_contains(sg.fixed_r, x, y) {
		if idx := sg.rows[SB_SPACE_ROW].agent_idx; idx >= 0 && rect_contains(g.act_r[SB_SPACE_ROW], x, y) {
			sbc_close_one(app, idx)
			return true
		}
		return false
	}
	if project_style_header_click(app, sg, x, y) do return true // project_style.odin: tile -> icon picker
	sb_anchor_click(app, sg, x, y) // sidebar_anchor.odin
	if sbg_tree_handle_click(app, sg, x, y) do return true // sidebar_tree.odin
	for ri in 0 ..< sg.row_count {
		row := sg.rows[ri]
		if row.kind != .Agent || !rect_contains(row.r, x, y) do continue
		ar := g.act_r[ri]
		if ar.w <= 0 || !rect_contains(ar, x, y) do break
		if ad_dissolving(row.agent_idx) do return true // archive_dissolve.odin: already going
		if sbsel_row_close(app, sg, ri) do return true // sidebar_select.odin: closes the selection
		sbc_close_one(app, row.agent_idx)
		return true
	}
	for grp in 0 ..< sg.group_count {
		if g.more_r[grp].w > 0 && rect_contains(g.more_r[grp], x, y) {
			c.show_all[grp] = g.more_n[grp] > 0
			return true
		}
		if g.quiet_r[grp].w > 0 && rect_contains(g.quiet_r[grp], x, y) {
			start_new_chat_home(app, grp)
			return true
		}
	}
	if g.quiet_more_r.w > 0 && rect_contains(g.quiet_more_r, x, y) {
		c.quiet_all = true
		return true
	}
	if g.closed_more_r.w > 0 && rect_contains(g.closed_more_r, x, y) {
		c.closed_all = true
		return true
	}
	return false
}

// ── Drawing ─────────────────────────────────────────────────────────────────

// Project icon (project_icons.odin), or its letter tile until one is found.
sbg_draw_tile :: proc(dl: ^Draw_List, app: ^App_State, grp: int, cx, cy: f32, th: ^Theme, alpha: f32) {
	if grp < 0 || grp >= app.group_count do return
	if pg := &app.groups[grp]; draw_project_icon(dl, sidebar_group_path(pg), cx, cy, 14, th, alpha, label = group_label(pg, app.locale)) do return
	r := Rect{cx - 7, cy - 7, 14, 14}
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
	if skin_draw_folder_badge(dl, r, string(letter[:ln]), th, alpha) do return
	fill := th.text
	fill[3] = (th.dark ? 0.10 : 0.08) * alpha
	draw_rect(dl, r, fill, 4.0)
	col := th.text_secondary
	col[3] *= alpha
	lw := measure_text(string(letter[:ln]), 8.5, .Semibold)
	draw_text_centered_y(dl, string(letter[:ln]), cx - lw * 0.5, r, 8.5, col, .Semibold)
}

dim :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}

sbg_failed_color :: proc(th: ^Theme) -> Color {
	return th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626)
}

// New and its controls stay outside the scrolling clip.
sbg_draw_new_controls :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, mx, my: f32, hov_ok: bool) {
	g, c := &sg.sbg, &app.sbg
	// Project filter button (New row): the funnel, or the scoped project's icon so the scope stays visible.
	// Hover is the sidebar's fluid pill (main.odin targets this rect); an open menu keeps it lit.
	g_th := skin_sidebar_btn_theme(th) // skin_luna.odin
	gth := &g_th
	if g.scope_r.w > 0 {
		r := g.scope_r
		menu_open := c.menu.kind == .Scope && behavior_is_open(&app.beh, ID_SBG_MENU)
		h := menu_open || (hov_ok && rect_contains(r, mx, my))
		if !skin_draw_button(dl, r, 6.0, th, skin_sidebar_btn_kind(th, menu_open), h, menu_open, -1.0) {
			if menu_open do draw_rect(dl, r, th.hover_fill, 8.0)
		}
		cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
		if c.scope > 0 && c.scope - 1 < app.group_count {
			sbg_draw_tile(dl, app, c.scope - 1, cx, cy, th, 1.0)
		} else {
			ic := (menu_open && theme_skin(th).button_style != .Flat) ? skin_primary_btn_fg(th) : (h ? gth.text_secondary : gth.text_muted)
			draw_ui_icon(dl, .Filter_Lines, cx, cy, 13.0, ic)
		}
		tip(r, tr(app.locale, .Sbg_Tip_Filter_Project), "", 0, !hov_ok || menu_open)
	}
	if g.sched_r.w > 0 do sched_button_draw(dl, app, g.sched_r, gth, mx, my, hov_ok) // sched_button.odin
}

sbg_draw_chrome :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked, is_floating: bool, vp_top, vp_bot: f32) {
	g := &sg.sbg
	c := &app.sbg
	hov_ok := !blocked && !is_floating
	visible :: proc(r: Rect, vp_top, vp_bot: f32) -> bool {return r.w > 0 && r.y + r.h >= vp_top && r.y <= vp_bot}
	lbl_pt := sm.cap_pt + 0.5

	p_th := skin_sidebar_theme(th)
	pth := &p_th
	// Folder headers and "Show N more" / "Show less" rows (they scroll out of view separately)
	for grp in 0 ..< sg.group_count {
		if !g.folder_vis[grp] do continue
		if (is_floating && app.sb_drag.kind == .Group && app.sb_drag.src_idx == grp) || sb_settling(app, .Group, grp) do continue
		hr := sg.group_hdr_r[grp]
		hr.y += app.groups[grp].y_off_sp.value
		if visible(hr, vp_top, vp_bot) {
			ga := arrive_group_alpha(grp) // welcome_arrive.odin: a first run's project shows with its first row
			q0 := dl.count
			if ga > 0 do sbg_draw_folder_header(dl, sg, app, grp, hr, pth, sm, mx, my, hov_ok && rect_contains(hr, mx, my), 0)
			arrive_fade_since(dl, q0, ga)
		}
		mr := g.more_r[grp]
		if mr.w > 0 {
			mr.y += app.groups[grp].y_off_sp.value
			if visible(mr, vp_top, vp_bot) {
				q0 := dl.count
				sbg_draw_folder_more(dl, app, mr, g.more_n[grp], hov_ok && rect_contains(mr, mx, my), lbl_pt, pth)
				arrive_fade_since(dl, q0, 1 - g.up.more_fade[grp])
			}
		}
	}

	for grp in 0 ..< sg.group_count {
		r := g.quiet_r[grp]
		if !visible(r, vp_top, vp_bot) do continue
		if chat_project_draw_target(dl, app, grp, r, pth, sm) do continue
		h := hov_ok && rect_contains(r, mx, my)
		if h {
			if !skin_draw_hover_row(dl, r, r.h * 0.5, pth) do draw_rect(dl, r, pth.hover_fill, r.h * 0.5)
		}
		sbg_draw_tile(dl, app, grp, r.x + 16, r.y + r.h * 0.5, pth, h ? 1.0 : 0.6)
		right: f32 = 12
		if h {
			nr := sbg_new_word_rect(app, r)
			sbg_draw_word(dl, app, .Sbg_New, nr, true, pth)
			right = r.x + r.w - nr.x
		}
		draw_text_ellipsized(dl, group_label(&app.groups[grp], app.locale), r.x + 32, r, max(0, r.w - 32 - right), sm.body_pt - 0.5, h ? pth.text : pth.text_muted, .Regular)
	}
	more :: proc(dl: ^Draw_List, app: ^App_State, r: Rect, s: Str_Id, n: i32, h: bool, pt: f32, th: ^Theme) {
		if h {
			if !skin_draw_hover_row(dl, r, r.h * 0.5, th) do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		}
		buf: [64]u8
		draw_text_ellipsized(dl, fmt.bprintf(buf[:], tr(app.locale, s), n), r.x + 32, r, max(0, r.w - 44), pt, h ? th.text : th.text_muted, .Regular)
	}
	if r := g.quiet_more_r; visible(r, vp_top, vp_bot) do more(dl, app, r, .Sbg_More_Projects, g.quiet_more_n, hov_ok && rect_contains(r, mx, my), lbl_pt, pth)
	if r := g.closed_more_r; visible(r, vp_top, vp_bot) && !g.closed_moving do more(dl, app, r, .Sbg_More, g.closed_more_n, hov_ok && rect_contains(r, mx, my), lbl_pt, pth)
}

@(private = "file")
sbg_draw_folder_more :: proc(dl: ^Draw_List, app: ^App_State, mr: Rect, more_n: i32, hov: bool, pt: f32, th: ^Theme) {
	if hov {
		if !skin_draw_hover_row(dl, mr, mr.h * 0.5, th) do draw_rect(dl, mr, th.hover_fill, mr.h * 0.5)
	}
	buf: [48]u8
	txt := more_n > 0 ? fmt.bprintf(buf[:], tr(app.locale, .Sbg_Show_More), more_n) : tr(app.locale, .Sbg_Show_Less)
	col := hov ? th.text : th.text_muted
	draw_ui_icon(dl, more_n > 0 ? .Chevron_Down : .Chevron_Up, mr.x + 16, mr.y + mr.h * 0.5, 11.0, col)
	draw_text_ellipsized(dl, txt, mr.x + 32, mr, max(0, mr.w - 40), pt, col, .Regular)
}

// The Closed line: which way it opens, its name, how many. It scrolls with the list only while open and
// between its edges; otherwise it is drawn over the list's edges (draw_sidebar_contents).
sbg_draw_closed :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32, blocked, is_floating: bool) {
	g := &sg.sbg
	c := &app.sbg
	if g.closed_r.w <= 0 do return
	r := g.closed_r
	p_th := skin_sidebar_theme(th)
	th := &p_th
	h := !blocked && !is_floating && sbg_closed_hit(sg, mx, my)
	boxed := skin_draw_list_heading(dl, r, th) // skin_luna.odin
	if h && !boxed {
		if !skin_draw_hover_row(dl, r, r.h * 0.5, th) do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	name, count := h ? th.text : th.text_secondary, h ? th.text_secondary : th.text_muted
	if glow := sbd_glow(app); glow > 0.01 { // sidebar_drop_settle.odin: a row held over it
		if !skin_draw_hover_row(dl, r, r.h * 0.5, th, glow) {
			fill := th.active_fill
			fill[3] *= glow
			draw_rect(dl, r, fill, r.h * 0.5)
		}
		for k in 0 ..< 4 do name[k] += (th.text[k] - name[k]) * glow
	}
	if boxed {
		skin_draw_list_chevron(dl, r, c.closed_open, h, th)
		skin_draw_heading_text(dl, tr(app.locale, .Sbg_Settled), r.x + 12, r, max(0, r.w - 80), sm.body_pt - 0.5, h, th)
	} else {
		draw_ui_icon(dl, c.closed_open ? .Chevron_Down : .Chevron_Right, r.x + 16, r.y + r.h * 0.5, 11.0, h ? th.text_secondary : th.text_muted)
		draw_text_ellipsized(dl, tr(app.locale, .Sbg_Settled), r.x + 32, r, max(0, r.w - 80), sm.body_pt - 0.5, name, .Regular)
	}
	cbuf: [12]u8
	cs := ad_count_text(cbuf[:], g.closed_n) // archive_dissolve.odin: counted when the grains land, with one tick
	dy, lift := ad_tick()
	cr := r
	cr.w -= skin_list_chevron_w()
	cr.y += dy
	for k in 0 ..< 4 do count[k] += (th.text[k] - count[k]) * lift
	sbg_draw_count(dl, cs, cr, sm.cap_pt, count)
}

SBG_WORD_PT :: f32(12.5)
SBG_LOGO_QUIET :: f32(0.5) // a logo is bright while its agent works or has news
SBG_FADE :: f32(24)

@(private = "file")
sbg_draw_word :: proc(dl: ^Draw_List, app: ^App_State, s: Str_Id, r: Rect, hov: bool, th: ^Theme) {
	p_th := skin_sidebar_theme(th)
	draw_text_centered_y(dl, tr(app.locale, s), r.x + 12, r, SBG_WORD_PT, hov ? p_th.text : p_th.text_muted, .Regular)
}

// Folder header: tile, project name, how many rows it puts away when folded, the word New on hover.
sbg_draw_folder_header :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, app: ^App_State, grp: int, hr: Rect, th: ^Theme, sm: Size_Metrics, mx, my: f32, hov: bool, dx: f32) -> bool {
	g := &sg.sbg
	if chat_project_draw_target(dl, app, grp, hr, th, sm) do return false
	banded := skin_draw_section_band(dl, hr, SBG_MARGIN, hov, th)
	boxed := skin_draw_list_heading(dl, hr, th) // skin_luna.odin
	if boxed do skin_draw_list_chevron(dl, hr, !app.groups[grp].collapsed, hov, th)
	if hov && !banded && !boxed {
		if !skin_draw_hover_row(dl, hr, hr.h * 0.5, th) do draw_rect(dl, hr, th.hover_fill, hr.h * 0.5)
	}
	if glow := sbd_folder_glow(app, grp); glow > 0.01 { // sidebar_drop_settle.odin: collapsed folder receiving row
		fill := th.active_fill
		fill[3] *= glow
		draw_rect(dl, hr, fill, skin_row_radius(th, hr.h * 0.5))
	}
	mid := hr.y + hr.h * 0.5
	project_style_draw_trigger(dl, app, grp, hr, mx, my, hov, th) // project_style.odin
	sbg_draw_tile(dl, app, grp, hr.x + 16, mid, th, 1.0)
	chev_w := skin_list_chevron_w()
	right_w := 12 + chev_w
	if hov {
		nr := sg.group_plus_r[grp]
		nr.x += dx
		nr.y = hr.y
		if banded do draw_text_centered_y(dl, tr(app.locale, .Sbg_New), nr.x + 12, nr, SBG_WORD_PT, Color{1, 1, 1, rect_contains(nr, mx, my) ? 1.0 : 0.85}, .Semibold)
		else do sbg_draw_word(dl, app, .Sbg_New, nr, rect_contains(nr, mx, my), th)
		right_w = nr.w + chev_w
	} else if n := g.folder_hidden[grp]; n > 0 {
		cbuf: [12]u8
		sbg_draw_count(dl, fmt.bprintf(cbuf[:], "%d", n), Rect{hr.x, hr.y, hr.w - chev_w, hr.h}, sm.cap_pt, banded ? Color{1, 1, 1, 0.92} : th.text_muted)
		right_w = 36 + chev_w
	}
	if boxed {
		skin_draw_heading_text(dl, group_label(&app.groups[grp], app.locale), hr.x + 32, hr, max(0, hr.w - 32 - right_w), sm.body_pt - 0.5, hov, th)
		return false
	}
	name_col := th.text
	name_col[3] *= 0.92
	if banded {
		nw := max(0, hr.w - 32 - right_w)
		label := group_label(&app.groups[grp], app.locale)
		draw_text_ellipsized(dl, label, hr.x + 32, Rect{hr.x, hr.y + 1.0, hr.w, hr.h}, nw, sm.body_pt, Color{0.22, 0.28, 0.34, 0.60}, .Bold)
		draw_text_ellipsized(dl, label, hr.x + 32, hr, nw, sm.body_pt, Color{1, 1, 1, 1}, .Bold)
		return false
	}
	skin_draw_etched_text(dl, group_label(&app.groups[grp], app.locale), hr.x + 32, hr, max(0, hr.w - 32 - right_w), sm.body_pt - 0.5, name_col, theme_skin(th).etched_chrome_text ? .Semibold : .Medium, th)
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
	row_hov := !blocked && !is_floating && rect_contains(rr, mx, my)
	act := sg.sbg.act_r[ri]
	act.y += dy
	if sw := sb_swipe_offset(app, idx); sw != 0 || g_spaces.want && sb_swipe_holds(app, idx) { // sidebar_swipe.odin: the row follows the fingers
		if g_spaces.want { // spaces.odin: it goes home on the page, which is kept with it there
			q := dl.count
			old := clip_push(dl, rr)
			_ = sbg_draw_row(dl, rr, idx, m, {}, sel, false, 0, app, th, sm, -1, -1)
			dl.clip = old
			spaces_keep_row(dl.quads[q:dl.count], rr)
			dl.count = q
		}
		g_spaces.row_q[0] = dl.count
		sb_swipe_draw_gap(dl, app, rr, sw, th, sm)
		g_spaces.row_q[1] = dl.count
		defer g_spaces.row_q[2] = dl.count
		old := clip_push(dl, rr)
		defer dl.clip = old
		rr.x += sw // the hover buttons stay hidden: the row being swiped reads as itself
		return sbg_draw_row(dl, rr, idx, m, {}, sel, false, 0, app, th, sm, mx, my)
	}
	marked := sbsel_row_marked(app, idx)
	p_th := skin_sidebar_theme(th)
	pth := &p_th
	q0, crumbling := ad_row_begin(dl, idx, rr, sel || marked, pth) // archive_dissolve.odin
	anim := sbg_draw_row(dl, rr, idx, m, act, sel, row_hov, 0, app, pth, sm, mx, my)
	if crumbling do ad_row_end(dl, idx, q0, rr, scroll_shown(&app.sidebar_scroll), (sel || marked) ? pth.text : pth.text_secondary)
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
	Left_On,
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
	case .Left_On:
		return woke ? .Woke : .Left_On
	case .Idle:
	}
	return woke ? .Woke : .None
}

// What stands at the right end of a row is centred this far from it: marks, counts, letters, the filter.
// The settings button below them is too (compute_sidebar_geom_in_box).
SBG_SLOT_DOT_INSET :: f32(14)

// The middle of a count `w` wide at the right end of r. A long one keeps clear of the round end.
sbg_count_cx :: proc(r: Rect, w: f32) -> f32 {
	return r.x + r.w - max(SBG_SLOT_DOT_INSET, w * 0.5 + 7)
}

@(private = "file")
sbg_draw_count :: proc(dl: ^Draw_List, s: string, r: Rect, pt: f32, col: Color) {
	w := measure_text(s, pt, .Regular)
	draw_text_centered_y(dl, s, sbg_count_cx(r, w) - w * 0.5, r, pt, col, .Regular)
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
	case .Left_On:
		return .Tip_St_Left_On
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

// The line from a row's parent to it. Returns where its text starts.
sbg_draw_elbow :: proc(dl: ^Draw_List, r: Rect, m: Sbg_Row_Meta, emph: bool, th: ^Theme) -> f32 {
	ex := r.x + 32 + 5 + f32(m.depth - 1) * 14
	lc := emph ? th.border_strong : th.border
	lc[3] = clamp(lc[3] * 1.3, 0.14, 0.55)
	if !m.beside || !m.last do draw_rect(dl, Rect{ex, r.y - 1, 1, m.last ? (r.h * 0.5 + 1) : (r.h + 2)}, lc, 0.5)
	if !m.beside do draw_rect(dl, Rect{ex, r.y + r.h * 0.5, 7, 1}, lc, 0.5)
	return ex + 12
}

// Room a child row has for its agent's logo, between the elbow and the title.
sbg_child_mark_w :: proc(app: ^App_State, idx: int) -> f32 {
	kind := row_kind(&app.agents[idx])
	return kind == .Terminal || (kind == .Chat && app.sbg.logo[idx] != .None) ? 17 : 0
}

// Draws one thread row: optional tree elbow, left identity slot, title, and at the right end its mark
// (row_marks.odin), which hover swaps for the close button. A row with nothing to say ends with its title.
sbg_draw_row :: proc(dl: ^Draw_List, r: Rect, idx: int, m: Sbg_Row_Meta, act: Rect, sel, hov: bool, lifted: f32, app: ^App_State, th: ^Theme, sm: Size_Metrics, mx, my: f32) -> (anim: bool) {
	a := &app.agents[idx]
	c := &app.sbg
	rad := r.h * 0.5
	full := skin_has_ruled_lists(th) ? Rect{r.x, r.y, r.w + m.map_w, r.h} : r
	light_r := skin_has_ruled_lists(th) ? skin_list_row_rect(th, full, SBG_MARGIN) : skin_row_light_rect(r, m.map_w, th) // its highlight
	g_ca_mark_key = ca_mark_key_for(string(a.id_buf[:a.id_len])) // ca_marks.odin: the row's spinner layer follows the thread
	defer g_ca_mark_key = 0
	if lifted > 0.01 {
		if !skin_draw_popover_box(dl, r, th, level = 3, fallback_r = rad, alpha = lifted, shadow_tier = 1) {
			sh_a := (th.dark ? f32(0.42) : f32(0.14)) * lifted
			draw_shadow(dl, r, rad, 14.0 * lifted, 5.0 * lifted, Color{0, 0, 0, sh_a})
			draw_rect(dl, r, surface_color(th, 3), rad, dim(th.border_strong, lifted), 1.0)
		}
	} else if marked := sbsel_row_marked(app, idx); marked {
		// sidebar_select.odin: in the selection. The open row keeps the skin's highlight, which its words are inked for.
		if !sel || !skin_draw_selection_row(dl, light_r, rad, th) do draw_rect(dl, light_r, sbsel_tint(th, sel), skin_row_radius(th, rad))
	} else {
		skin_draw_list_rule(dl, full, SBG_MARGIN, th)
		if sel {
			if !skin_draw_selection_row(dl, light_r, rad, th) do draw_rect(dl, r, th.active_fill, rad)
		} else {
			skin_draw_row_rule(dl, r.x, r.y + r.h, r.w + m.map_w, th) // skin_blades.odin
		}
	}
	sel_classic := sel && lifted < 0.01 && skin_has_classic_selection(th)
	icon_th := th^ // what stands on the row is drawn with: on a skin's highlight, the ink of that
	if sel_classic {
		icon_th.dark = skin_selection_is_dark_bg(th)
		icon_th.text = skin_selection_fg(th, true, th.text)
		icon_th.text_secondary = icon_th.text
		icon_th.text_muted = skin_selection_sub_fg(th, true, th.text_muted)
		icon_th.border_strong = dim(icon_th.text, 0.44)
	}
	emph := sel || lifted > 0.01 || sbsel_row_marked(app, idx)
	mid := r.y + r.h * 0.5
	status := resolve_agent_status(a)
	woke := idx < MAX_AGENTS && c.woke[idx]
	kind := sbg_slot_kind(status, woke)
	if m.section == .Settled || m.section == .Archived do kind = kind == .Working ? Sbg_Slot_Kind.Working : Sbg_Slot_Kind.None
	row_a: f32 = 1
	// Under a skin a state lights the whole row, and the marks are measured on that (row_ink.odin).
	skinned := skin_measures_marks(th)
	band := Row_Band.None
	if skinned && lifted < 0.01 && sbsel_row_marked(app, idx) {
		band = .Picked
	} else if skinned && !sel && lifted < 0.01 {
		#partial switch kind {
		case .Approval, .Input: band = .Waiting
		case .Failed: band = .Failed
		case .Done, .Woke: band = .Done
		}
	}
	ink := row_ink_for(th, sel_classic || sel && lifted < 0.01, band, lifted > 0.01)
	ink.white = sel_classic && skin_selection_inverts(th) && skin_selection_is_dark_bg(th)
	// approval_breath.odin: a row whose agent waits on the person breathes, gathered at its mark;
	// once answered its light settles out.
	if lifted < 0.01 {
		bkey := ca_mark_key_for(string(a.id_buf[:a.id_len]))
		if skinned {
			if band == .Waiting && kind == .Approval do breath_row(dl, r, {}, bkey, th, light_r)
			else if band == .Waiting || band == .Failed do skin_draw_state_band(dl, light_r, rad, row_band_color(band, th), 1, th)
			else if band == .Done do state_edge_done_band(dl, light_r, rad, idx, th)
			else if !sel do breath_row_settle(dl, r, bkey, th, light_r)
		} else if kind == .Approval {
			breath_row(dl, r, {r.x + r.w - SBG_SLOT_DOT_INSET, mid}, bkey, th)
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
		tx = sbg_draw_elbow(dl, r, m, emph, &icon_th)
		// Who it is: agents opened side by side are often different ones.
		if mw := sbg_child_mark_w(app, idx); mw > 0 {
			idle_a := theme_skin(th).idle_logo_alpha > 0 ? theme_skin(th).idle_logo_alpha : SBG_LOGO_QUIET
			if row_kind(a) == .Terminal do term_row_draw_icon(dl, app, idx, tx + 6, mid, sel_classic ? skin_selection_fg(th, true, th.text) : (emph ? th.text : th.text_muted), row_a, &icon_th, &ink)
			else do draw_agent_logo(dl, c.logo[idx], tx + 6, mid, 11.5, row_ink_logo(&ink, c.logo[idx], &icon_th, max(row_a, idle_a)))
			tx += mw
		}
	}
	icon_col := row_ink(&ink, sel_classic ? skin_selection_fg(th, true, th.text) : (emph ? th.text : th.text_muted))
	idle_logo_a := theme_skin(th).idle_logo_alpha > 0 ? theme_skin(th).idle_logo_alpha : SBG_LOGO_QUIET
	if m.section == .Space_Chat && a.space_id[0] != 0 {
		sp_mark(dl, g_spaces.shown, r.x + 16, mid, 1, th)
	} else if sbg_tree_draw_toggle(dl, app, idx, r, m.depth, hov, emph, &icon_th) {
		// sidebar_tree.odin: collapse chevron in the icon slot
	} else if (m.up || !m.in_folder && m.section != .Settled) && m.depth == 0 && row_kind(a) == .Chat && a.group >= 0 && a.group < app.group_count && m.section != .Ungrouped {
		sbg_draw_tile(dl, app, a.group, r.x + 16, mid, th, (m.up || hov || emph) ? 1.0 : max(f32(0.45), idle_logo_a))
	} else if m.depth == 0 {
		icx := r.x + 16
		switch row_kind(a) {
		case .Chat:
			// Same glyph column as TUI agent rows: the thread's provider logo, else a quiet chat glyph.
			if lid := c.logo[idx]; lid != .None {
				draw_agent_logo(dl, lid, icx, mid, 12.5, row_ink_logo(&ink, lid, &icon_th, emph || kind != .None ? 1 : idle_logo_a))
			} else {
				draw_ui_icon(dl, .Message_Chat_Circle, icx, mid, 13.0, dim(icon_col, row_a))
			}
		case .Browser:
			draw_browser_agent_icon(dl, app, a, icx, mid, row_ink(&ink, sel_classic ? skin_selection_fg(th, true, th.text) : (emph ? th.text : th.status_active)), 13.0)
		case .Phone:
			draw_phone_pane_icon(dl, icx, mid, icon_col, 13.0)
		case .Note:
			draw_notes_icon(dl, icx, mid, icon_col, 13.0)
		case .Diff:
			draw_ui_icon(dl, diff_pane_icon(), icx, mid, 13.0, icon_col)
		case .Plugin:
			draw_ui_icon(dl, plugin_ui_icon(row_plugin_id(a)), icx, mid, 13.0, icon_col)
		case .Terminal:
			term_row_draw_icon(dl, app, idx, icx, mid, icon_col, row_a, &icon_th, &ink)
		}
	}

	if lifted < 0.01 && rename_is(a) { // session_rename.odin
		rename_draw(dl, app, r, tx, th)
		return
	}

	// Right end.
	slot_w: f32 = 0
	if hov && lifted < 0.01 && act.w > 0 {
		// A check puts a chat in Closed; an X ends what has nothing to come back to (sidebar_close.odin).
		h := rect_contains(act, mx, my)
		skinned_btn := h && skin_draw_button(dl, act, 4.0, th, .Toolbar_Icon, true, false, -1.0)
		if h && !skinned_btn do draw_rect(dl, act, th.hover_fill, 6.0)
		act_col := skinned_btn ? th.text : (sel_classic ? skin_selection_fg(th, true, th.text) : (h ? th.text : th.text_secondary))
		draw_ui_icon(dl, sbc_shelves(app, idx) ? .Check : .X_Close, act.x + act.w * 0.5, act.y + act.h * 0.5, 12.5, act_col)
		tip_hov(h, act, tr(app.locale, .Sbg_Close), "", idx)
		slot_w = r.x + r.w - act.x
	} else if lw := limit_draw_row_slot(dl, app, a, r, &icon_th, sm, hov, mx, my); lw > 0 {
		slot_w = lw // usage_limit.odin: the time it resumes
	} else if kind != .None {
		// Owner: no status words in the sidebar. The status name lives in the row hover card (row_card.odin).
		anim |= row_mark_draw(dl, idx, kind, status, r.x + r.w - SBG_SLOT_DOT_INSET, mid, &icon_th, app.elapsed_sec, emph, &ink)
		slot_w = SBG_SLOT_DOT_INSET + 8
	} else if pr := row_pr_merged(app, idx); pr != nil && m.section != .Settled && m.section != .Archived {
		anim |= row_pr_draw(dl, pr, r.x + r.w - SBG_SLOT_DOT_INSET, mid, &icon_th, emph, &ink) // row_pr.odin
		slot_w = SBG_SLOT_DOT_INSET + 8
	} else if lpr := row_pr_linked(app, idx); lpr != nil && m.section != .Settled && m.section != .Archived {
		slot_w = row_pr_linked_draw(dl, lpr, r, mid, &icon_th, sm, emph, sel_classic, &ink) // row_pr.odin
	} else if m.section == .Settled && m.depth == 0 && a.group >= 0 {
		sbg_draw_tile(dl, app, a.group, r.x + r.w - SBG_SLOT_DOT_INSET, mid, th, 0.8)
		slot_w = SBG_SLOT_DOT_INSET + 8
	}
	if n := c.kids_n[idx]; n > 0 && slot_w < 24 && sbg_tree_is_collapsed(app, idx) && m.depth == 0 { // sidebar_tree.odin: its helpers, put away
		buf: [12]u8
		cr := r
		cr.w -= slot_w // left of its mark
		sbg_draw_count(dl, fmt.bprintf(buf[:], "%d", n), cr, sm.cap_pt, icon_th.text_muted)
		slot_w += 24
	}

	slot_w += remote_row_badge(dl, app, idx, r, r.x + r.w - 12 - slot_w, &icon_th, sm, hov, &ink) // remote.odin: server glyph + link trouble
	// Title: bright when it has news (unread, woke, failed, a question), receded otherwise.
	unread := kind == .Done || kind == .Woke || kind == .Failed || kind == .Input || kind == .Approval
	tcol := sel_classic ? skin_selection_fg(th, true, th.text) : th.text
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
	if m.section == .Space_Chat && a.space_id[0] != 0 do title = privacy_mode_active() ? "Diri" : space_chat_label(app.locale, g_spaces.shown)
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
	if mr := sg.sbg.more_r[grp]; mr.w > 0 {
		mr.x += dx
		mr.y += dy
		sbg_draw_folder_more(dl, app, mr, sg.sbg.more_n[grp], false, sm.cap_pt + 0.5, th)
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
