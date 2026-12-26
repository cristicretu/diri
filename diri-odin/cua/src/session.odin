package cua

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// MULTI-AGENT SESSION MANAGER & HARD-CAPPED PING-PONG ARENAS
//
// Guarantees:
// - Up to MAX_SESSIONS (16) agents run concurrently without interfering.
// - Surface leases prevent two agents from fighting over the same tab/app/sim.
// - Each session owns two fixed ping-pong arenas (prev + curr snapshot), reset
//   in O(1) on every observe() — zero memory growth even over 10,000 steps.
// - Atomic batch execution (`act_batch`) runs N form fields / clicks in one
//   round-trip and emits compact cursor motion telemetry.
// ═════════════════════════════════════════════════════════════════════════════

Agent_Session :: struct {
	active:       bool,
	slot:         u32,
	agent_id:     string,
	surface_id:   string,
	rgba:         u32,
	last_x, last_y: f32,
	seq:          u64,
	tree_revision: u64, // Monotonic revision bumped only when snapshot content changes

	// Ping-pong snapshot arenas (hard memory ceiling, zero leak by design)
	arena_backing: [2][]u8,
	arenas:        [2]mem.Arena,
	snaps:         [2]Ui_Snapshot,
	curr_idx:      int,

	// Persistent per-session stable ref IDs across desktop AX snapshots
	stable_refs:          map[u64]u16,
	next_ref:             u16,

	focus_note:           string, // set when an app came to the front during the running batch (heap)
	unconfirmed_clicks:   int,    // Linux: sent by coordinates in this batch, with no word from the app
	vision_mode:          bool,   // sticky when cua_observe(mode:"vision") was requested on a desktop window
	snapshot_is_filtered: bool,   // true when curr snapshot came from a queried/filtered observe
	atlas:                Scroll_Atlas, // bounded virtual scroll working memory (32 pages / 2,048 entries)
	coord_crops:          Coord_Crop_Cache, // lazy 16-slot micro-crop cache for raw (x, y) fast_path targets
	last_used_at:  time.Time,
	last_snap_at:  time.Time,
}

Session_Manager :: struct {
	sessions:         [MAX_SESSIONS]Agent_Session,
	virtual_displays: [MAX_VIRTUAL_DISPLAYS]Virtual_Display_Owner,
	motion_log:       [dynamic]Motion_Event, // Recent cursor events (bounded ring, max 64)
	overlay_on:       bool,
	tint:             u32, // agent's sidebar icon colour (DIRI_CUA_TINT, 0xRRGGBBAA); 0 = neutral
}

session_manager_init :: proc(sm: ^Session_Manager, enable_overlay := true) {
	sm^ = {}
	sm.overlay_on = enable_overlay
	sm.motion_log = make([dynamic]Motion_Event, 0, 64)
}

session_manager_destroy :: proc(sm: ^Session_Manager) {
	if sm == nil do return
	for i := 0; i < MAX_SESSIONS; i += 1 {
		session_release_slot(sm, u32(i))
	}
	vdisp_release_all(sm)
	for ev in sm.motion_log {
		delete(ev.surface_id)
		delete(ev.agent_name)
		delete(ev.label)
	}
	delete(sm.motion_log)
	sm^ = {}
}

session_find_by_surface :: proc(sm: ^Session_Manager, surface_id: string) -> ^Agent_Session {
	for i := 0; i < MAX_SESSIONS; i += 1 {
		if sm.sessions[i].active && sm.sessions[i].surface_id == surface_id {
			return &sm.sessions[i]
		}
	}
	return nil
}

session_owner_of :: proc(sm: ^Session_Manager, surface_id: string) -> string {
	if s := session_find_by_surface(sm, surface_id); s != nil {
		return s.agent_id
	}
	return coord_lease_owner(surface_id, context.temp_allocator)
}

// Acquires an exclusive lease on `surface_id` for `agent_id` (both in-process and cross-process via flock).
// Idempotent if `agent_id` already owns `surface_id`; fails cleanly if leased by another agent.
session_acquire :: proc(
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
) -> (sess: ^Agent_Session, err_msg: string) {
	if len(surface_id) == 0 do return nil, "surface_id is required"
	eff_agent := len(agent_id) > 0 ? agent_id : DEFAULT_AGENT_ID

	if existing := session_find_by_surface(sm, surface_id); existing != nil {
		if existing.agent_id == eff_agent {
			existing.last_used_at = time.now()
			vdisp_touch_surface(sm, surface_id)
			return existing, ""
		}
		return nil, fmt.tprintf("surface %s is already leased by %s", surface_id, existing.agent_id)
	}

	if cok, cerr := coord_lease_acquire(surface_id, eff_agent); !cok {
		return nil, cerr
	}

	free_slot := -1
	for i := 0; i < MAX_SESSIONS; i += 1 {
		if !sm.sessions[i].active {
			free_slot = i
			break
		}
	}
	if free_slot < 0 {
		coord_lease_release(surface_id)
		return nil, fmt.tprintf("all %d concurrent agent session slots are in use", MAX_SESSIONS)
	}

	s := &sm.sessions[free_slot]
	s^ = {}
	s.active = true
	s.slot = u32(free_slot)
	s.agent_id = strings.clone(eff_agent)
	s.surface_id = strings.clone(surface_id)
	s.rgba = sm.tint != 0 ? sm.tint : CURSOR_NEUTRAL_RGBA
	s.last_x = 0.5
	s.last_y = 0.5
	s.last_used_at = time.now()

	// Allocate fixed ping-pong arenas (compact 256 KiB per half = 512 KiB per active agent)
	HALF_BYTES :: 256 * 1024
	s.arena_backing[0] = make([]u8, HALF_BYTES)
	s.arena_backing[1] = make([]u8, HALF_BYTES)
	mem.arena_init(&s.arenas[0], s.arena_backing[0])
	mem.arena_init(&s.arenas[1], s.arena_backing[1])
	scroll_atlas_init(&s.atlas)
	s.stable_refs = make(map[u64]u16, 64)
	s.next_ref = 1
	return s, ""
}

session_release_slot :: proc(sm: ^Session_Manager, slot: u32) {
	if int(slot) >= MAX_SESSIONS do return
	s := &sm.sessions[slot]
	if !s.active do return
	if cua_hal_overlay_loop_running() {
		hide_ev := Cua_Cursor_Overlay_Event{agent_slot = slot, kind = u8(Motion_Kind.Hide)}
		cua_hal_cursor_overlay(&hide_ev)
	}
	coord_lease_release(s.surface_id)
	// Automatically tear down any virtual display owned by this session's surface.
	_ = vdisp_release_for_surface(sm, s.surface_id)
	// Close any warm per-window Reflex 120 Hz SCStream when this session is released.
	if pref := surface_id_prefix(s.surface_id); pref == "mirror" || pref == "win" {
		if colon := strings.index_byte(s.surface_id, ':'); colon > 0 {
			if wid_i, ok_w := strconv.parse_int(s.surface_id[colon + 1:]); ok_w && wid_i > 0 {
				reflex_sidecar_session_close_wid(u32(wid_i))
			}
		}
	}
	delete(s.agent_id)
	delete(s.surface_id)
	delete(s.focus_note)
	delete(s.stable_refs)
	delete(s.arena_backing[0])
	delete(s.arena_backing[1])
	scroll_atlas_destroy(&s.atlas)
	coord_crop_cache_destroy(&s.coord_crops)
	s^ = {}
}

session_release :: proc(sm: ^Session_Manager, surface_id: string, agent_id := "") -> bool {
	s := session_find_by_surface(sm, surface_id)
	if s == nil do return false
	if len(agent_id) > 0 && s.agent_id != agent_id do return false
	session_release_slot(sm, s.slot)
	return true
}

session_active_count :: proc(sm: ^Session_Manager) -> int {
	n := 0
	for i := 0; i < MAX_SESSIONS; i += 1 {
		if sm.sessions[i].active do n += 1
	}
	return n
}

// Releases any session whose lease has been completely idle for at least `max_idle`
// (unless it matches `skip_surface`, e.g. an active recording). Prevents long-lived
// chat sessions from holding exclusive Device Hub / window locks indefinitely between turns.
session_release_idle :: proc(sm: ^Session_Manager, max_idle: time.Duration, skip_surface := "") -> int {
	if sm == nil || max_idle <= 0 do return 0
	now := time.now()
	released := 0
	for i := 0; i < MAX_SESSIONS; i += 1 {
		s := &sm.sessions[i]
		if !s.active do continue
		if len(skip_surface) > 0 && s.surface_id == skip_surface do continue
		if time.diff(s.last_used_at, now) >= max_idle {
			session_release_slot(sm, u32(i))
			released += 1
		}
	}
	// Also reap any standalone (unbound) virtual displays that have been idle longer than max_idle.
	released += vdisp_release_idle(sm, max_idle, skip_surface)
	return released
}

session_curr_snapshot :: proc(s: ^Agent_Session) -> ^Ui_Snapshot {
	if s == nil || s.seq == 0 do return nil
	return &s.snaps[s.curr_idx]
}

session_prev_snapshot :: proc(s: ^Agent_Session) -> ^Ui_Snapshot {
	if s == nil || s.seq < 2 do return nil
	return &s.snaps[1 - s.curr_idx]
}

// Flips the ping-pong arena, wipes the stale half in O(1), and writes the new
// compacted snapshot directly into the fresh arena.
session_commit_snapshot :: proc(
	s: ^Agent_Session,
	kind: Surface_Kind,
	title: string,
	url_or_app: string,
	raw_nodes: []Ui_Node,
	max_nodes: int,
	find := "",
	window_id := u32(0),
) -> (prev: ^Ui_Snapshot, curr: ^Ui_Snapshot) {
	prev_idx := s.curr_idx
	next_idx := s.seq == 0 ? 0 : (1 - s.curr_idx)

	mem.arena_free_all(&s.arenas[next_idx])
	a := mem.arena_allocator(&s.arenas[next_idx])

	s.seq += 1
	now := time.now()
	s.last_used_at = now
	s.last_snap_at = now
	dst := &s.snaps[next_idx]
	dst^ = Ui_Snapshot{
		seq        = s.seq,
		surface_id = strings.clone(s.surface_id, a),
		kind       = kind,
		title      = strings.clone(title, a),
		url_or_app = strings.clone(url_or_app, a),
		window_id  = window_id,
	}
	is_filtered := len(strings.trim_space(find)) > 0
	if is_filtered {
		compact_nodes_into_snapshot(raw_nodes, dst, max_nodes, a, find)
	} else {
		compact_nodes_into_snapshot(raw_nodes, dst, max_nodes, a, find, &s.stable_refs, &s.next_ref)
	}
	content_same := false
	if s.seq >= 2 && s.tree_revision > 0 {
		prev_snap := &s.snaps[prev_idx]
		content_same = prev_snap.hash == dst.hash && prev_snap.title == dst.title && prev_snap.url_or_app == dst.url_or_app
	}
	if !content_same {
		now_ns := time.to_unix_nanoseconds(time.now())
		now_us := now_ns > 0 ? u64(now_ns / 1000) : u64(0)
		s.tree_revision = max(s.tree_revision + 1, now_us)
	}
	dst.revision = s.tree_revision
	target_guard_populate_snapshot(dst, window_id, a)
	s.curr_idx = next_idx
	s.snapshot_is_filtered = len(strings.trim_space(find)) > 0
	scroll_atlas_index_snapshot(&s.atlas, dst)

	if s.seq >= 2 {
		return &s.snaps[prev_idx], dst
	}
	return nil, dst
}

// Guards actions against stale UI trees by comparing expected_rev with the session's
// monotonic tree_revision (0 = caller did not request revision gating).
session_check_revision :: proc(sess: ^Agent_Session, expected_rev: u64) -> (ok: bool, err_msg: string) {
	if expected_rev == 0 do return true, ""
	if sess == nil || sess.tree_revision == 0 {
		return false, "stale_tree: no snapshot observed yet"
	}
	if sess.tree_revision != expected_rev {
		return false, fmt.tprintf("stale_tree: expected rev=%d, current rev=%d; observe again", expected_rev, sess.tree_revision)
	}
	return true, ""
}

session_record_motion :: proc(sm: ^Session_Manager, s: ^Agent_Session, kind: Motion_Kind, to_x, to_y: f32, target: Rect, label: string) -> Motion_Event {
	ev := Motion_Event{
		agent_slot = s.slot,
		kind       = kind,
		from_x     = s.last_x,
		from_y     = s.last_y,
		to_x       = to_x,
		to_y       = to_y,
		target     = target,
		rgba       = s.rgba,
		surface_id = s.surface_id,
		agent_name = s.agent_id,
		label      = label,
	}
	s.last_x = to_x
	s.last_y = to_y

	// Bound telemetry history to 64 events
	if len(sm.motion_log) >= 64 {
		old := sm.motion_log[0]
		delete(old.surface_id)
		delete(old.agent_name)
		delete(old.label)
		ordered_remove(&sm.motion_log, 0)
	}
	stored := ev
	stored.surface_id = strings.clone(ev.surface_id)
	stored.agent_name = strings.clone(ev.agent_name)
	stored.label = strings.clone(ev.label)
	append(&sm.motion_log, stored)
	return ev
}

Mute_Result :: struct {
	has_result: bool,
	muted:      bool,
	persisted:  bool,
	pid:        i32,
	surface:    string,
}

batch_is_audio_control_only :: proc(actions: []Action) -> bool {
	if len(actions) == 0 do return false
	for act in actions {
		if _, is_mute := act.(Act_Mute); !is_mute do return false
	}
	return true
}

Batch_Report :: struct {
	executed:       int,
	stopped_early:  bool,
	elapsed_ms:     f64,
	diff_text:      string,
	diff_stats:     Ui_Diff_Stats,
	error_msg:      string,
	foreground:     string, // what came to the front, and whether it was undone ("" = nothing did)
	delivery:       string,
	verified:       bool,
	harvested:      []string, // deduplicated rows collected by `harvest_list` ops in this batch
	pipe_summary:   string,   // compact JSON summary when `harvest_list` wrote into a `@pipe:` dataset
	// Self-verifying action receipt fields (populated when `verify_state` / `auto_rewind` is set):
	state_verified: bool,
	observed_state: string,
	state_sim:      f32,
	retried_stuck:  int,
	ood_detected:   bool,
	rewound:        bool,
	// Post-action Eye-Hand Micro-Critic report (populated when `critic: true` is set):
	critic:         Critic_Report,
	// Pre-action Act-Time Target Guard report (populated when `fast_path: "shadow"|"guard"`):
	guard:          Target_Guard_Report,
	// Structured audio-control receipt (populated when `op: "mute"` runs in this batch):
	mute_result:    Mute_Result,
}

// Records that an app came to the front during this session's action (kept until the batch reports it).
// A click by coordinates is only known to have been sent: the desktop doesn't say whether the app
// took it, so the reply mustn't read as if the app had.
unconfirmed_clicks_note :: proc(diff: string, n: int, allocator := context.allocator) -> string {
	sep := len(diff) == 0 || strings.has_suffix(diff, "\n") ? "" : "\n"
	return fmt.aprintf("%s%s%d pointer action%s sent, not confirmed by the app. Check a screenshot before going on.\n",
		diff, sep, n, n == 1 ? "" : "s", allocator = allocator)
}

session_note_focus :: proc(s: ^Agent_Session, note: string) {
	if s == nil || len(note) == 0 do return
	if len(s.focus_note) == 0 {
		s.focus_note = strings.clone(note)
		return
	}
	joined := strings.concatenate({s.focus_note, " ", note})
	delete(s.focus_note)
	s.focus_note = joined
}

// Executes an atomic batch of actions on `surface_id`, emitting cursor telemetry
// for each step, settling cleanly, and returning a compact structural diff.
@(private = "file")
action_semantic_query_name :: proc(act: Action) -> string {
	#partial switch a in act {
	case Act_Click:  if a.ref == 0 do return a.name
	case Act_Fill:   if a.ref == 0 do return a.name
	case Act_Hover:  if a.ref == 0 do return a.name
	case Act_Clear:  if a.ref == 0 do return a.name
	case Act_Select: if a.ref == 0 do return a.name
	}
	return ""
}

// Pointer and keyboard steps that can follow each other without a pause or a look at the window.
action_is_direct_input :: proc(act: Action) -> bool {
	#partial switch a in act {
	case Act_Click:  return a.ref == 0 && len(a.name) == 0 && len(a.role) == 0 && !a.confirm && !spatial_anchor_active(a.spatial)
	case Act_Key, Act_Scroll, Act_Drag: return true
	case Act_Fill:   return a.ref == 0 && len(a.name) == 0 && len(a.role) == 0 && !a.critic && len(a.select_text) == 0
	}
	return false
}

session_act_batch :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	actions: []Action,
	stop_on_change := false,
	allocator := context.allocator,
	skip_final_observe := false,
	batch_locked_input := false,
	fast_path := Fast_Path_Mode.Off,
) -> Batch_Report {
	t0 := time.now()
	report: Batch_Report
	if fast_path != .Off {
		report.guard.active = true
		report.guard.mode = fast_path
	}
	surface_id := surface_id
	if continuity_is_logical_alias(surface_id) {
		rsid, rok, rerr := continuity_resolve_surface(reg, sm, surface_id, context.temp_allocator)
		if !rok {
			report.error_msg = strings.clone(rerr, allocator)
			return report
		}
		surface_id = rsid
	}
	batch_info, have_batch_info := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator)
	batch_wid: u32 = have_batch_info ? batch_info.window_id : 0
	// Keep the warm 120 Hz SCStream open across consecutive batches on the same window_id
	// (closed cleanly on `session_release_slot` / idle reap / process exit) so `ocr_delta`
	// keeps its 0.4ms dirty-tile cache and never hits macOS SCStream close/reopen stalls.

	abort_start := cua_abort_stamp_read()

	defer {
		when ODIN_OS == .Linux do cua_linux_more(false) // however this ends
	}
	s, lerr := session_acquire(sm, surface_id, agent_id)
	if lerr != "" {
		report.error_msg = strings.clone(lerr, allocator)
		return report
	}

	audio_only := batch_is_audio_control_only(actions)
	initial_locked := have_batch_info && locked_input_should_enforce(batch_info) && locked_input_is_screen_locked()
	batch_used_locked := false

	// Ensure we have at least one snapshot so @refs can resolve (skip for pure audio/control batches
	// like `op: "mute"` and skip when screen-locked so locked-screen delivery never performs AX readback).
	need_snapshot := s.seq == 0 && !audio_only && !initial_locked
	when ODIN_OS == .Linux {
		// Points and keys need no elements, and here they would come from text recognition.
		if need_snapshot && !reg.mock_only && surface_id_prefix(surface_id) == "win" && !cua_linux_elements() {
			need_snapshot = false
			for act in actions {
				w, is_wait := act.(Act_Wait_Idle)
				if !action_is_direct_input(act) && !(is_wait && len(w.text) == 0 && len(w.not_text) == 0) do need_snapshot = true
			}
		}
	}
	if need_snapshot {
		if _, oerr := registry_observe(reg, sm, surface_id, agent_id, .Tree, MAX_NODES, context.temp_allocator); len(oerr) > 0 {
			report.error_msg = strings.clone(oerr, allocator)
			return report
		}
	}

	is_mirror := surface_id_prefix(surface_id) == "mirror"
	is_desktop := surface_id_prefix(surface_id) == "win"
	if is_mirror && !audio_only do cua_sync_mirror_audio_for_surface(reg, surface_id)
	last_was_wait := false
	last_committed_fresh := false
	last_was_home := false
	last_was_piped_harvest := false
	last_step_dmg_tok: u64 = 0
	prev_state_name := ""
	obs_state_tmp := ""
	harvested := make([dynamic]string, 0, 0, allocator)
	for act, idx in actions {
		// <1 µs mid-flight steering/abort check between every step so user interrupts
		// halt cursor execution within 1 frame (~8 ms) and pivot immediately.
		if cua_abort_stamp_triggered(abort_start) {
			_ = reflex_sidecar_abort(batch_wid)
			report.stopped_early = true
			report.error_msg = strings.clone("interrupted by user steer", allocator)
			break
		}
		if ma, is_mute := act.(Act_Mute); is_mute {
			persist := ma.has_persist ? ma.persist : true
			ok_m, pid_m, err_m := cua_audio_apply_mute(reg, surface_id, ma.muted, persist, context.temp_allocator)
			if !ok_m {
				report.error_msg = strings.clone(err_m, allocator)
				break
			}
			if len(report.mute_result.surface) > 0 do delete(report.mute_result.surface, allocator)
			report.mute_result = Mute_Result{
				has_result = true,
				muted      = ma.muted,
				persisted  = persist,
				pid        = pid_m,
				surface    = strings.clone(surface_id, allocator),
			}
			report.executed += 1
			continue
		}
		snap := session_curr_snapshot(s)
		// If an earlier step in this batch ran under screen-lock keys-only delivery and the Mac
		// unlocked before the next mutating step, abort cleanly instead of bleeding into the user's session.
		if batch_used_locked && action_is_mutating(act) && have_batch_info {
			mid_st := locked_input_probe_window(batch_info.pid, batch_info.window_id)
			cont := decide_locked_input_continue(mid_st)
			if !cont.allow {
				report.stopped_early = true
				report.error_msg = strings.clone(cont.detail, allocator)
				break
			}
		}
		step_locked_mode := initial_locked || batch_used_locked
		v_opts := action_verify_opts(act)
		want_verify := !step_locked_mode && (len(v_opts.verify_state) > 0 || v_opts.auto_rewind)
		want_learn := !step_locked_mode && len(v_opts.state_name) > 0

		// Pre-step visual checkpoint (Reflex) or <0.3ms frame_hash snapshot (fallback)
		// when self-verification or auto-rewind is requested on this step.
		step_info: Surface_Info
		has_step_info := false
		reflex_live := false
		cp_name := ""
		pre_cx, pre_cy, pre_cw, pre_ch: f32 = 0, 0, 1, 1
		pre_hash: u64 = 0
		if want_verify || want_learn {
			if si, si_ok := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); si_ok {
				step_info = si
				has_step_info = si.window_id != 0 && (si.kind == .Desktop_Window || si.kind == .Iphone_Mirror)
			}
			if has_step_info {
				reflex_live = reflex_sidecar_daemon_listening()
				if want_verify {
					cp_name = fmt.tprintf("step_%d_%s", idx, action_name(act))
					if reflex_live {
						_ = reflex_sidecar_checkpoint(step_info.window_id, step_info.pid, cp_name)
						_ = reflex_sidecar_state_diff_save_checkpoint(step_info.window_id, step_info.pid, step_info.app_or_url, cp_name)
					}
					// Always record cheap <0.3ms frame_hash for graceful fallback if Reflex is
					// unavailable or running an older daemon without `state_classify`.
					pre_cx, pre_cy, pre_cw, pre_ch, pre_hash = surface_frame_roi_and_hash(step_info)
				}
			}
		}

		// Pre-step canvas inspection when `Act_Drag{critic: true}` runs with Reflex live.
		pre_canvas_ci: Reflex_Canvas_Inspect_Result
		has_pre_canvas := false
		if da, is_drag := act.(Act_Drag); is_drag && da.critic {
			if si, si_ok := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); si_ok && si.window_id != 0 {
				if ci := reflex_sidecar_canvas_inspect(si.window_id, si.pid); ci.ok {
					pre_canvas_ci = ci
					has_pre_canvas = true
				}
			}
		}

		// Arm ScreenCaptureKit DamageSignal right before executing the desktop/mirror action
		// so post-action settles wake immediately on the first repainted frame (fixed timeout is ceiling).
		step_dmg_tok: u64 = 0
		if !reg.mock_only && !step_locked_mode && batch_wid != 0 && (is_mirror || is_desktop) {
			if _, is_hover := act.(Act_Hover); !is_hover {
				step_dmg_tok = damage_settle_arm(batch_wid)
			}
		}

		h_act, is_h_pre := act.(Act_Harvest_List)
		piped_harvest := is_h_pre && len(h_act.into) > 0
		pipe_tmp_rows := make([dynamic]string, 0, 0, context.temp_allocator)
		info_ptr: ^Surface_Info = have_batch_info ? &batch_info : nil
		step_used_locked := false
		guard_ptr: ^Target_Guard_Report = fast_path != .Off ? &report.guard : nil
		when ODIN_OS == .Linux {
			if is_desktop && !reg.mock_only {
				cua_linux_more(idx + 1 < len(actions) && !stop_on_change && action_is_direct_input(act) && action_is_direct_input(actions[idx + 1]))
			}
		}
		ok, aerr := registry_exec_action(reg, sm, s, snap, act, piped_harvest ? &pipe_tmp_rows : &harvested, info_ptr, batch_locked_input, &step_used_locked, fast_path, guard_ptr, allocator)
		if !ok && !step_locked_mode && !step_used_locked && strings.has_prefix(aerr, "no element matches ") {
			// If the cached snapshot was filtered by a prior `cua_find`/`cua_observe(find:...)`,
			// refresh the full unfiltered snapshot once so semantic selectors for other controls
			// in the same window resolve cleanly.
			if s.snapshot_is_filtered {
				if _, oerr := registry_observe(reg, sm, surface_id, agent_id, .Tree, MAX_NODES, context.temp_allocator); len(oerr) == 0 {
					snap = session_curr_snapshot(s)
					ok, aerr = registry_exec_action(reg, sm, s, snap, act, piped_harvest ? &pipe_tmp_rows : &harvested, info_ptr, batch_locked_input, &step_used_locked, fast_path, guard_ptr, allocator)
				}
			}
			// If a semantic-name action still missed (e.g. target sits past a dense 400-row table
			// that saturated the 256-node unfiltered cap), run a targeted in-traversal query walk!
			if !ok && strings.has_prefix(aerr, "no element matches ") {
				if qname := strings.trim_space(action_semantic_query_name(act)); len(qname) > 0 {
					if _, oerr := registry_observe(reg, sm, surface_id, agent_id, .Tree, MAX_NODES, context.temp_allocator, qname, false); len(oerr) == 0 {
						snap = session_curr_snapshot(s)
						ok, aerr = registry_exec_action(reg, sm, s, snap, act, piped_harvest ? &pipe_tmp_rows : &harvested, info_ptr, batch_locked_input, &step_used_locked, fast_path, guard_ptr, allocator)
					}
				}
			}
		}
		if step_used_locked {
			batch_used_locked = true
		}
		if !ok {
			if step_used_locked || report.guard.target_changed {
				report.stopped_early = true
			}
			report.error_msg = strings.clone(aerr, allocator)
			break
		}
		last_step_dmg_tok = step_dmg_tok
		if piped_harvest {
			prows := make([]Pipe_Row, len(pipe_tmp_rows), context.temp_allocator)
			for row_txt, ri in pipe_tmp_rows {
				pr := make(Pipe_Row, 2, context.temp_allocator)
				pr["text"] = row_txt
				prows[ri] = pr
			}
			_, _, perr := pipe_append(h_act.into, prows, h_act.dedupe_by)
			if len(perr) > 0 {
				report.error_msg = strings.clone(perr, allocator)
				break
			}
			if sum, serr := pipe_summary(h_act.into, 3, allocator); len(serr) == 0 {
				delete(report.pipe_summary, allocator)
				report.pipe_summary = sum
			}
		}
		report.executed += 1

		// Post-action Human Eye-Hand Micro-Critic (5ms ocr_delta / AXValue / 0.36ms canvas_inspect).
		// Strictly skipped during locked-screen keys-only delivery (no AX/OCR readback).
		if !batch_used_locked && !initial_locked {
		#partial switch ca in act {
		case Act_Fill:
			if ca.critic {
				if si, si_ok := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); si_ok {
					tn: ^Ui_Node = nil
					if snap != nil && (ca.ref > 0 || len(ca.role) > 0 || len(ca.name) > 0) {
						if n, rerr := resolve_target_node(snap, ca.ref, ca.role, ca.name, ca.nth); len(rerr) == 0 {
							tn = n
						}
					}
					tn = critic_resolve_text_target_node(snap, tn)
					report.critic = critic_verify_text_action(reg, si, tn, ca.text, ca.mode == .Replace && len(ca.select_text) == 0, ca.auto_fix, allocator)
				}
			}
		case Act_Patch_Text:
			if ca.critic {
				if si, si_ok := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); si_ok {
					tn: ^Ui_Node = nil
					if snap != nil && (ca.ref > 0 || len(ca.role) > 0 || len(ca.name) > 0) {
						if n, rerr := resolve_target_node(snap, ca.ref, ca.role, ca.name, ca.occurrence); len(rerr) == 0 {
							tn = n
						}
					}
					report.critic = critic_verify_patch_text_action(reg, si, snap, tn, ca, allocator)
				}
			}
		case Act_Drag:
			if ca.critic {
				if si, si_ok := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); si_ok && si.window_id != 0 {
					c_rep := critic_verify_canvas_drag(si, pre_canvas_ci, has_pre_canvas, ca.x0, ca.y0, ca.x1, ca.y1, ca.auto_fix, allocator)
					if c_rep.ran {
						report.critic = c_rep
					}
				}
			}
		}
		}

		// Self-verifying post-step receipt: classify visual state, retry once if stuck
		// (cos > 0.98 or unchanged frame_hash), and pause/escalate or auto-rewind on OOD.
		step_ood := false
		if want_verify && has_step_info {
			used_reflex_cls := false
			if reflex_live {
				_, _, _ = reflex_sidecar_wait_stable(step_info.window_id, step_info.pid, pre_cx, pre_cy, pre_cw, pre_ch, 55, 0.004, false, 350)
				cls_state, cls_sim, is_stuck, is_ood, cls_ok := reflex_sidecar_state_classify(
					step_info.window_id, step_info.pid, step_info.app_or_url, v_opts.verify_state, context.temp_allocator,
				)
				if cls_ok {
					used_reflex_cls = true
					if !is_stuck {
						if diff_sim, diff_ok := reflex_sidecar_state_diff(step_info.window_id, step_info.pid, step_info.app_or_url, cp_name); diff_ok && diff_sim > 0.98 {
							is_stuck = true
						}
					}
					if is_stuck {
						report.retried_stuck += 1
						rok, rerr := registry_exec_action(reg, sm, s, snap, act, &harvested)
						if !rok {
							report.error_msg = strings.clone(rerr, allocator)
							break
						}
						_, _, _ = reflex_sidecar_wait_stable(step_info.window_id, step_info.pid, pre_cx, pre_cy, pre_cw, pre_ch, 55, 0.004, false, 350)
						cls_state, cls_sim, is_stuck, is_ood, cls_ok = reflex_sidecar_state_classify(
							step_info.window_id, step_info.pid, step_info.app_or_url, v_opts.verify_state, context.temp_allocator,
						)
					}
					if cls_ok {
						obs_state_tmp = cls_state
						report.state_sim = cls_sim
						if is_ood {
							step_ood = true
							report.ood_detected = true
							report.stopped_early = true
							if v_opts.auto_rewind {
								_, _, rw_ok := reflex_sidecar_rewind(step_info.window_id, 1, cp_name, true)
								report.rewound = rw_ok
							}
							report.error_msg = fmt.aprintf(
								"ood_detected: unexpected state %q (expected %q, sim=%.2f)%s",
								cls_state, v_opts.verify_state, cls_sim,
								report.rewound ? "; auto-rewound to pre-step checkpoint" : "",
								allocator = allocator,
							)
							break
						}
						if len(v_opts.verify_state) > 0 {
							report.state_verified = true
						}
						if len(cls_state) > 0 do prev_state_name = cls_state
					}
				}
			}
			// Graceful fallback when Reflex isn't listening (or daemon lacks `state_classify`):
			// use <0.3ms `cua_hal_window_frame_hash` stuck detection and retry once if unchanged.
			if !used_reflex_cls && pre_hash != 0 {
				changed, _ := mirror_wait_frame_change(step_info.window_id, pre_cx, pre_cy, pre_cw, pre_ch, pre_hash, 15, 180)
				if !changed {
					report.retried_stuck += 1
					rok, rerr := registry_exec_action(reg, sm, s, snap, act, &harvested)
					if !rok {
						report.error_msg = strings.clone(rerr, allocator)
						break
					}
					changed, _ = mirror_wait_frame_change(step_info.window_id, pre_cx, pre_cy, pre_cw, pre_ch, pre_hash, 15, 180)
				}
				if changed && len(v_opts.verify_state) > 0 {
					report.state_verified = true
				}
			}
		}

		// Auto-learn named per-app visual state signature on verified step execution.
		if want_learn && !step_ood {
			if has_step_info && reflex_live {
				_, _, _ = reflex_sidecar_wait_stable(step_info.window_id, step_info.pid, pre_cx, pre_cy, pre_cw, pre_ch, 55, 0.004, false, 300)
				_ = reflex_sidecar_state_learn(step_info.window_id, step_info.pid, step_info.app_or_url, v_opts.state_name, prev_state_name, action_name(act))
			}
			prev_state_name = v_opts.state_name
		}
		w_act, is_wait := act.(Act_Wait_Idle)
		st_act, is_scroll_to := act.(Act_Scroll_To)
		_, is_harvest := act.(Act_Harvest_List)
		_, is_goto := act.(Act_Goto)
		_, is_menu := act.(Act_Menu)
		if is_wait || is_goto || is_menu {
			have_batch_info = false
		}
		last_was_wait = is_wait || is_harvest
		last_was_piped_harvest = piped_harvest
		last_committed_fresh = is_mirror && ((is_wait && (len(w_act.text) > 0 || len(w_act.not_text) > 0)) || (is_scroll_to && len(st_act.name) > 0) || is_harvest)
		is_home := false
		if ca, ok_c := act.(Act_Click); ok_c {
			if strings.equal_fold(ca.name, "Home") {
				is_home = true
			} else if ca.ref > 0 && snap != nil {
				if n, nok := snapshot_find_ref(snap, ca.ref); nok && strings.equal_fold(n.label, "Home") {
					is_home = true
				}
			}
		}
		last_was_home = is_home

		if stop_on_change && report.executed < len(actions) && !batch_used_locked && !initial_locked {
			prev_hash := snap != nil ? snap.hash : 0
			if is_mirror && !is_wait {
				ceil := is_home ? 300 : 140
				_, _ = damage_settle_wait(batch_wid, step_dmg_tok, ceil, ceil)
			} else if is_desktop && !is_wait && step_dmg_tok != 0 {
				_, _ = damage_settle_wait(batch_wid, step_dmg_tok, 120, 0)
			}
			_, _ = registry_observe(reg, sm, surface_id, agent_id, .Diff, MAX_NODES, context.temp_allocator)
			after := session_curr_snapshot(s)
			if after != nil && after.hash != prev_hash {
				report.stopped_early = true
				break
			}
		} else if is_mirror && idx + 1 < len(actions) {
			next_act := actions[idx + 1]
			_, next_is_wait := next_act.(Act_Wait_Idle)
			_, prev_is_key := act.(Act_Key)
			// Refresh snapshot after a TIMED wait (wait(ms)) if the following step uses a semantic
			// `name:` lookup. Skip when `last_committed_fresh` is true (wait(text) / scroll_to(name)
			// already committed the freshly matched screen — saves ~140ms per wait!).
			if is_wait && !last_committed_fresh {
				next_needs_snap := false
				switch na in next_act {
				case Act_Click: next_needs_snap = (len(na.name) > 0 || spatial_anchor_active(na.spatial)) && na.ref == 0
				case Act_Fill:  next_needs_snap = (len(na.name) > 0 || spatial_anchor_active(na.spatial)) && na.ref == 0
				case Act_Hover: next_needs_snap = (len(na.name) > 0 || spatial_anchor_active(na.spatial)) && na.ref == 0
				case Act_Clear: next_needs_snap = (len(na.name) > 0 || spatial_anchor_active(na.spatial)) && na.ref == 0
				case Act_Select: next_needs_snap = (len(na.name) > 0 || spatial_anchor_active(na.spatial)) && na.ref == 0
				case Act_Goto:  next_needs_snap = is_mirror && strings.equal_fold(strings.trim_space(na.url), "back")
				case Act_Gesture: next_needs_snap = (len(na.name) > 0 || spatial_anchor_active(na.spatial)) && na.ref == 0
				case Act_Scroll, Act_Scroll_To, Act_Scroll_To_Top, Act_Harvest_List, Act_Patch_Text, Act_Key, Act_Swipe, Act_Drag, Act_Menu, Act_Wait_Idle, Act_Upload, Act_Dialog, Act_Rewind, Act_Mute, Act_Watch, Act_Stream:
				}
				if next_needs_snap {
					_, _ = registry_observe(reg, sm, surface_id, agent_id, .Tree, MAX_NODES, context.temp_allocator)
				}
			} else if !is_wait && !next_is_wait && !prev_is_key {
				// Use Metal wait_stable on Home transitions when Reflex is running; otherwise
				// wake immediately on first ScreenCaptureKit damage frame (fixed timeout is ceiling).
				used_stable := false
				if is_home && reflex_sidecar_ready_for_wait() {
					if info, found := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); found && info.window_id != 0 {
						if _, _, sup := reflex_sidecar_wait_stable(info.window_id, info.pid, 0, 0, 1, 1, 65, 0.004, false, 450); sup {
							used_stable = true
						}
					}
				}
				if !used_stable {
					ceil := is_home ? 280 : 55
					_, _ = damage_settle_wait(batch_wid, step_dmg_tok, ceil, ceil)
				}
			}
		}
	}

	if len(obs_state_tmp) > 0 {
		report.observed_state = strings.clone(obs_state_tmp, allocator)
	}

	// Strict keys-only locked-screen delivery: never perform AX/OCR readback after typing/keys.
	if batch_used_locked || initial_locked {
		if len(report.error_msg) == 0 {
			report.diff_text = strings.clone("locked_input: keys-only delivery (AX readback skipped)", allocator)
		}
		if len(s.focus_note) > 0 {
			report.foreground = strings.clone(s.focus_note, allocator)
			delete(s.focus_note)
			s.focus_note = ""
		}
		report.harvested = harvested[:]
		report.elapsed_ms = time.duration_milliseconds(time.since(t0))
		return report
	}

	fast_path_clean := fast_path == .Guard && !report.guard.target_changed && len(report.error_msg) == 0
	if (skip_final_observe || fast_path_clean || last_was_piped_harvest || audio_only) && len(report.error_msg) == 0 {
		if len(s.focus_note) > 0 {
			report.foreground = strings.clone(s.focus_note, allocator)
			delete(s.focus_note)
			s.focus_note = ""
		}
		report.harvested = harvested[:]
		report.elapsed_ms = time.duration_milliseconds(time.since(t0))
		return report
	}

	// Let mirrored iPhone video streams deliver the post-action frame before OCR diffing.
	// Prefer 120 Hz Metal GPU settle when Reflex is listening, then ScreenCaptureKit
	// DamageSignal first-repaint wake, with the fixed timeout kept strictly as a ceiling.
	if is_mirror && report.executed > 0 && !last_was_wait {
		used_reflex_settle := false
		if batch_wid != 0 && reflex_sidecar_daemon_listening() {
			if info, found := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator); found && info.window_id != 0 {
				cx, cy, cw, ch, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
				if _, _, sup := reflex_sidecar_wait_stable(info.window_id, info.pid, cx, cy, cw, ch, last_was_home ? 75 : 55, 0.004, false, last_was_home ? 450 : 220); sup {
					used_reflex_settle = true
				}
			}
		}
		if !used_reflex_settle {
			ceil := last_was_home ? 240 : 110
			_, _ = damage_settle_wait(batch_wid, last_step_dmg_tok, ceil, ceil)
		}
	}

	// Final compact diff (or freshly committed snapshot tree when wait(text)/scroll_to(name)
	// already committed the newly loaded screen — avoids a redundant OCR pass AND prevents
	// returning "no changes" instead of the newly arrived profile/screen text).
	diff_text: string
	dstats: Ui_Diff_Stats
	oerr: string
	if last_committed_fresh && len(report.error_msg) == 0 {
		if curr := session_curr_snapshot(s); curr != nil {
			diff_text = format_snapshot_tree(curr, allocator)
			dstats.added = len(curr.nodes)
		}
	}
	when ODIN_OS == .Linux {
		// Put the person's focus and pointer back before anything slow. And don't read the whole
		// window with text recognition after every action, up to 2 s in a game, to say what a
		// screenshot shows better: that happens only when asked for.
		if is_desktop && !reg.mock_only {
			cua_linux_more(false)
			if len(diff_text) == 0 && report.executed > 0 && len(report.error_msg) == 0 && !cua_linux_elements() {
				diff_text = fmt.aprintf("[%s] done. This window's controls can't be read, so take a screenshot to see the result.\n", surface_id, allocator = allocator)
			}
		}
	}
	if len(diff_text) == 0 {
		diff_text, dstats, oerr = registry_observe_with_stats(reg, sm, surface_id, agent_id, .Diff, MAX_NODES, allocator)
		if is_mirror && report.executed > 0 && !last_was_wait && len(oerr) == 0 &&
		   dstats.added == 0 && dstats.removed == 0 && dstats.changed == 0 {
			retry_tok := (!reg.mock_only && batch_wid != 0) ? damage_settle_arm(batch_wid) : 0
			_, _ = damage_settle_wait(batch_wid, retry_tok, 140, 140)
			delete(diff_text, allocator)
			diff_text, dstats, oerr = registry_observe_with_stats(reg, sm, surface_id, agent_id, .Diff, MAX_NODES, allocator)
		}
	}
	if len(oerr) > 0 && len(report.error_msg) == 0 {
		report.error_msg = strings.clone(oerr, allocator)
	}
	if s.unconfirmed_clicks > 0 {
		if len(oerr) == 0 {
			noted := unconfirmed_clicks_note(diff_text, s.unconfirmed_clicks, allocator)
			delete(diff_text, allocator)
			diff_text = noted
		}
		s.unconfirmed_clicks = 0
	}
	report.diff_text = diff_text
	report.diff_stats = dstats
	report.harvested = harvested[:]
	if len(s.focus_note) > 0 {
		report.foreground = strings.clone(s.focus_note, allocator)
		delete(s.focus_note)
		s.focus_note = ""
	}
	report.elapsed_ms = time.duration_milliseconds(time.since(t0))
	return report
}

when ODIN_TEST {
	@(test)
	test_session_revision_and_ax_id_url :: proc(t: ^testing.T) {
		sm: Session_Manager
		session_manager_init(&sm, enable_overlay = false)
		defer session_manager_destroy(&sm)

		s, err := session_acquire(&sm, "mock:rev", "a1")
		testing.expect_value(t, err, "")

		// Unobserved session fails non-zero revision check.
		ok0, _ := session_check_revision(s, 1)
		testing.expect(t, !ok0)
		ok_any, _ := session_check_revision(s, 0)
		testing.expect(t, ok_any)

		nodes1 := [2]Ui_Node{
			{role = .Button, flags = {.Enabled, .Focusable}, bounds = {0.1, 0.1, 0.2, 0.05}, label = "Save", automation_id = "btn_save", native_id = 1},
			{role = .Link,   flags = {.Enabled, .Focusable}, bounds = {0.1, 0.2, 0.3, 0.05}, label = "Docs", url = "https://diri.sh/docs", native_id = 2},
		}
		_, snap1 := session_commit_snapshot(s, .Desktop_Window, "Editor", "TestApp", nodes1[:], 64)
		testing.expect(t, snap1.revision > 0)
		rev1 := snap1.revision

		// Tree output surfaces id=, -> url, and rev= cleanly.
		tree1 := format_snapshot_tree(snap1, context.temp_allocator)
		testing.expect(t, strings.contains(tree1, fmt.tprintf("rev=%d", rev1)), tree1)
		testing.expect(t, strings.contains(tree1, "id=btn_save"), tree1)
		testing.expect(t, strings.contains(tree1, "-> https://diri.sh/docs"), tree1)

		// Matching revision passes.
		ok1, _ := session_check_revision(s, rev1)
		testing.expect(t, ok1)

		// Re-observing identical content keeps revision stable!
		_, snap2 := session_commit_snapshot(s, .Desktop_Window, "Editor", "TestApp", nodes1[:], 64)
		testing.expect_value(t, snap2.revision, rev1)

		// Changing content bumps revision strictly monotonically (> rev1).
		nodes2 := nodes1
		nodes2[0].label = "Saved"
		_, snap3 := session_commit_snapshot(s, .Desktop_Window, "Editor", "TestApp", nodes2[:], 64)
		testing.expect(t, snap3.revision > rev1)

		// Stale revision guard now rejects rev1 and accepts snap3.revision.
		ok_stale, err_stale := session_check_revision(s, rev1)
		testing.expect(t, !ok_stale && strings.contains(err_stale, "stale_tree"), err_stale)
		ok_fresh, _ := session_check_revision(s, snap3.revision)
		testing.expect(t, ok_fresh)
	}
}
