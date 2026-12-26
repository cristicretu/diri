package diri

import "core:strings"

// ── Diri 1.0 Status Reducer State Machine ────────────────────────────────────
//
// Direct Odin port of `diri/crates/diri-engine/src/status/mod.rs`.
// Pure, deterministic, clock-injected (`now_sec: f32`) so every debounce,
// anti-flicker, blocker hysteresis, and turn-completion edge case is unit-testable.

TERM_IDLE_CONFIRMATIONS    :: 3
TERM_IDLE_CONFIRM_CAP_SEC  :: 0.70
TERM_BLOCKER_CLEAR_SCANS   :: 2
TERM_QUIESCENCE_IDLE_SEC   :: 1.50

Term_Status_Reducer :: struct {
	turn_in_flight:        bool,
	idle_candidate_active: bool,
	idle_candidate_since:  f64,
	idle_confirms:         int,
	idle_strong:           bool,

	screen_blocker_active: bool,
	blocker_miss_scans:    int,

	screen_belief:         Manifest_State,
	last_screen_seq:       u64,
	has_screen_seq:        bool,
	last_matched_rule_id:  string,

	agent_seen:            bool,
	progress_base:         u32, // osc_progress_seq when the agent last changed: older progress is another program's
}

term_reducer_cancel_idle :: proc(r: ^Term_Status_Reducer) {
	r.idle_candidate_active = false
	r.idle_candidate_since = 0
	r.idle_confirms = 0
	r.idle_strong = false
}

term_reducer_on_user_input :: proc(ts: ^Term_Session) {
	if ts == nil do return
	ts.has_unread_notify = false
	ts.end.user_input = true // term_end.odin: a remote session someone typed into is kept at launch
	if now := app_clock_now(&g_app); now > 0 do ts.last_user_input_sec = now
	if ts.implicit_sync {
		ts.implicit_sync = false
		if !ts.sync_output do ts.has_sync_snapshot = false
	}
	if ts.status == .Done {
		ts.status = .Idle
	}
}

term_reducer_commit_idle :: proc(ts: ^Term_Session, now_sec: f64) {
	r := &ts.reducer
	if r.turn_in_flight || ts.was_working {
		ts.status = .Done
		ts.was_working = true
	} else {
		ts.status = .Idle
	}
	r.turn_in_flight = false
	term_reducer_cancel_idle(r)
	_ = now_sec
}

term_reducer_go_working :: proc(ts: ^Term_Session, clear_blocker: bool) {
	r := &ts.reducer
	term_reducer_cancel_idle(r)
	if clear_blocker {
		r.screen_blocker_active = false
		r.blocker_miss_scans = 0
	}
	r.turn_in_flight = true
	ts.was_working = true
	ts.status = .Working
}

term_reducer_confirm_idle :: proc(ts: ^Term_Session, now_sec: f64, strong: bool) {
	r := &ts.reducer
	if ts.status != .Working {
		if ts.status != .Done && ts.status != .Needs_Attention {
			ts.status = .Idle
		}
		return
	}
	if strong {
		r.idle_strong = true
	}
	if !r.idle_candidate_active {
		r.idle_candidate_active = true
		r.idle_candidate_since = now_sec
		r.idle_confirms = 0
	}
	r.idle_confirms += 1
	required := r.idle_strong ? 1 : TERM_IDLE_CONFIRMATIONS
	elapsed := now_sec - r.idle_candidate_since
	if r.idle_confirms >= required || (elapsed >= TERM_IDLE_CONFIRM_CAP_SEC && r.idle_confirms >= 1) {
		term_reducer_commit_idle(ts, now_sec)
	}
}

// Legacy compatibility helper: returns true ONLY for active Braille spinners (U+2801..U+28FF),
// NEVER for Claude Code's static idle indicator U+2733 (`✳`)!
term_has_spinner_rune :: proc(s: string) -> bool {
	for r in s {
		if r >= 0x2801 && r <= 0x28FF do return true
	}
	return false
}

// Updates recognized TUI agent and reduces canonical session status from:
//   1. Foreground process name + OSC title + screen signatures (all 22 manifests)
//   2. OSC 9;4 progress, OSC 133 shell integration, OSC 9/99/777 notifications
//   3. Exact Diri 1.0 manifest rules & anti-flicker / blocker-hysteresis reducer
term_update_agent_and_status :: proc(ts: ^Term_Session, now_sec: f64) {
	if ts == nil do return

	// 1. Foreground program: inspected after output / input only, debounced (terminal_names.odin)
	if term_fg_tick(ts, now_sec) {
		ts.last_fg_poll_sec = now_sec
		ts.fg_proc_len = copy(ts.fg_proc_buf[:], term_fg_program(ts))
	}

	// 2. Extract visible screen lines when dirty or periodic tick
	need_scan := ts.dirty || (now_sec - ts.last_screen_scan >= 0.20) || !ts.reducer.has_screen_seq
	lines: []string
	if need_scan {
		ts.last_screen_scan = now_sec
		sc := term_active_screen(ts)
		lines = term_extract_screen_lines(ts, sc)
	}

	// 3. Recognize active TUI agent (fg_proc -> OSC title -> screen signature -> launch preset)
	detected := ts.launch_agent
	if fk, fok := term_fg_agent(ts); fok {
		detected = fk
	} else if fg := term_fg_proc(ts); len(fg) > 0 {
		if ak, ok := term_identify_agent_from_str(fg); ok {
			detected = ak
		} else if fg == "zsh" || fg == "bash" || fg == "fish" || fg == "sh" || (ODIN_OS == .Windows && term_is_shell_name(fg)) {
			detected = .Shell
		}
	}
	title := term_osc_title(ts)
	_, fg_known := term_fg_agent(ts)
	if detected == .Shell && len(title) > 0 && !fg_known {
		if ak, ok := term_identify_agent_from_str(title); ok {
			detected = ak
		}
	}
	if detected == .Shell && len(lines) > 0 && !fg_known {
		_, whole_low := term_join_lower(term_region_whole_recent(lines))
		if ak, ok := term_identify_agent_from_screen(whole_low); ok {
			detected = ak
		}
	}
	// OSC 9;4 progress belongs to the program that sent it, and the terminal keeps the last state
	// after that program quits: nvim 0.12 sends 9;4;0 when its plugins or language servers finish
	// loading. Left as "cleared", it read as done on every frame between two screen scans of a
	// Claude started later in that tab, which flipped between working and done for every turn.
	// Cleared, error and paused only count once the current agent sent them. Working counts either
	// way: the foreground check recognises an agent a moment after its first output.
	if ts.reducer.agent_seen && detected != ts.agent_kind do ts.reducer.progress_base = ts.osc_progress_seq
	ts.reducer.agent_seen = true
	ts.agent_kind = detected
	progress := ts.has_osc_progress &&
	            (ts.osc_progress_seq != ts.reducer.progress_base || ts.osc_progress_state == 1 || ts.osc_progress_state == 3)

	// 4. Exited is absorbing
	if ts.exited {
		ts.status = (ts.was_working || ts.reducer.turn_in_flight) ? .Done : .Idle
		return
	}

	r := &ts.reducer
	auth := term_manifest_authority(ts.agent_kind)

	// 5. Explicit OSC 9;4 error/paused or unread desktop notification -> Needs_Attention
	if (progress && (ts.osc_progress_state == 2 || ts.osc_progress_state == 4)) || ts.has_unread_notify {
		term_reducer_cancel_idle(r)
		ts.status = .Needs_Attention
		return
	}

	// 6. Explicit OSC 9;4 active progress (1 = normal, 3 = indeterminate) or OSC 133;C (running)
	osc_progress_working := progress && (ts.osc_progress_state == 1 || ts.osc_progress_state == 3)
	osc_progress_cleared := progress && (ts.osc_progress_state == 0)

	// 7. Evaluate Diri 1.0 manifest rules for non-ProcessOnly agents
	if auth != .Process_Only && need_scan {
		obs, matched := term_evaluate_manifest(
			ts.agent_kind,
			lines,
			title,
			ts.osc_progress_state,
			progress,
			ts.content_seq,
		)

		if matched {
			// Skip screens (e.g. Claude detailed transcript viewer) hold current state!
			if obs.state == .Skip {
				r.last_matched_rule_id = obs.matched_rule_id
				return
			}

			seq_changed := !r.has_screen_seq || r.last_screen_seq != obs.content_seq
			r.last_screen_seq = obs.content_seq
			r.has_screen_seq = true
			r.screen_belief = obs.state
			r.last_matched_rule_id = obs.matched_rule_id

			// Visible blocker beats everything except process exit
			if obs.state == .Blocked_Permission || obs.state == .Blocked_Question {
				r.screen_blocker_active = true
				r.blocker_miss_scans = 0
				term_reducer_cancel_idle(r)
				ts.status = .Needs_Attention
				return
			}

			// Blocker hysteresis: require BLOCKER_CLEAR_SCANS consecutive misses before clearing,
			// EXCEPT a strong idle signal (OSC 9;4;0 or OSC 133;D) or active progress clears it immediately!
			strong_clear := osc_progress_working || osc_progress_cleared || ts.osc133_state == .Done
			if r.screen_blocker_active {
				r.blocker_miss_scans += 1
				if r.blocker_miss_scans < TERM_BLOCKER_CLEAR_SCANS && !strong_clear {
					ts.status = .Needs_Attention
					return
				}
				r.screen_blocker_active = false
				r.blocker_miss_scans = 0
			}

			// Explicit OSC 9;4 working overrides idle prompt-box while progress is active
			if osc_progress_working {
				term_reducer_go_working(ts, true)
				return
			}

			switch obs.state {
			case .Working:
				term_reducer_go_working(ts, false)
				return
			case .Idle:
				// Strong idle when OSC 9;4;0 cleared, OSC 133;D fired, or idle title star / ready title!
				strong := osc_progress_cleared || ts.osc133_state == .Done ||
				          obs.matched_rule_id == "idle-title-star" ||
				          obs.matched_rule_id == "idle-osc-title" ||
				          obs.matched_rule_id == "idle-osc-check" ||
				          obs.matched_rule_id == "idle-progress-zero"
				if ts.status == .Working {
					if seq_changed || strong {
						term_reducer_confirm_idle(ts, now_sec, strong)
					} else if r.idle_candidate_active && (now_sec - r.idle_candidate_since) >= TERM_IDLE_CONFIRM_CAP_SEC {
						term_reducer_commit_idle(ts, now_sec)
					}
				} else if ts.status == .Needs_Attention {
					// Blocker just cleared and screen now reads idle
					term_reducer_cancel_idle(r)
					ts.status = (r.turn_in_flight || ts.was_working) ? .Done : .Idle
				} else if ts.status != .Done {
					ts.status = .Idle
				}
				return
			case .None, .Blocked_Permission, .Blocked_Question, .Skip:
			}
		} else {
			// No rule matched on this scan
			if r.screen_blocker_active {
				strong_clear := osc_progress_working || osc_progress_cleared || ts.osc133_state == .Done
				r.blocker_miss_scans += 1
				if r.blocker_miss_scans < TERM_BLOCKER_CLEAR_SCANS && !strong_clear {
					ts.status = .Needs_Attention
					return
				}
				r.screen_blocker_active = false
				r.blocker_miss_scans = 0
				if !osc_progress_working {
					ts.status = (r.turn_in_flight || ts.was_working) ? .Done : .Idle
				}
			}
			r.screen_belief = .None
		}
	}

	// 8. Periodic tick: finish pending idle confirmation cap even if no new bytes arrived!
	if ts.status == .Working && r.idle_candidate_active && (now_sec - r.idle_candidate_since) >= TERM_IDLE_CONFIRM_CAP_SEC {
		term_reducer_commit_idle(ts, now_sec)
		return
	}

	// 9. OSC 9;4 & OSC 133 & ProcessOnly / fallback handling
	// OSC 133;C comes from the shell (fish 4 sends it by itself) when it starts a command. For an
	// agent typed at that shell the command is the agent, running until it quits: it says nothing
	// about a turn. Read as working, it overrode the screen on every frame between two scans, and
	// an idle Claude flipped between done and working at the scan rate.
	if osc_progress_working || (ts.osc133_state == .Running && auth == .Process_Only) {
		term_reducer_go_working(ts, true)
		return
	}

	if auth == .Process_Only {
		if term_fg_shell_status(ts, now_sec) do return
		// Shell / Pi / Generic: honor Braille title spinner if present, otherwise OSC 133 / OSC 9;4
		if term_has_spinner_rune(title) {
			term_reducer_go_working(ts, false)
			return
		}
		if ts.osc133_state == .Done || ts.osc133_state == .Prompt || ts.osc133_state == .Input || osc_progress_cleared {
			if ts.status == .Working || ts.was_working {
				term_reducer_commit_idle(ts, now_sec)
			} else {
				ts.status = .Idle
			}
			return
		}
		if ts.status == .Working && (now_sec - ts.last_output_sec) >= TERM_QUIESCENCE_IDLE_SEC {
			term_reducer_commit_idle(ts, now_sec)
		}
		return
	}

	// 10. Screen_Primary agents whose manifest has no idle rule (OpenCode, Copilot, Droid, Kilo, Kimi,
	//     Kiro, Qoder): once the screen no longer reads as working and output has been quiet for
	//     TERM_QUIESCENCE_IDLE_SEC (or OSC 9;4;0 cleared), settle Working -> Done.
	//     While the last scan still read working, silence settles nothing: the next scan would put
	//     it back, and the row flipped between done and working at the scan rate.
	if ts.status == .Working && r.screen_belief != .Working {
		if osc_progress_cleared || ts.osc133_state == .Done || (now_sec - ts.last_output_sec) >= TERM_QUIESCENCE_IDLE_SEC {
			term_reducer_commit_idle(ts, now_sec)
		}
	}
}
