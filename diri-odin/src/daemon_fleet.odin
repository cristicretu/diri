package diri

// Hundreds of agents at once.
//
// The daemon's loop used to look at every agent on every wakeup: two reads and a wait4 each, so the
// work per wakeup grew with the number of agents, and so did the number of wakeups. Only the first
// ~60 agents fitted in the poll set; the rest were read on its 25 ms timeout. Starting a turn wrote
// state.json and sent every app the whole state, three times, so starting N agents cost N² (200
// froze the app for 5 s; at 300 its connection passed the output cap and was dropped).
//
// Now:
//   - every agent is in the poll set, and only those with something to read are read;
//   - what depends on the clock (and wait4) runs for all of them every fleet_tick_ms;
//   - above FLEET_PACE_JOBS agents their output is taken at most every FLEET_PACE_MS, so one wakeup
//     serves many. Apps, the CLI and MCP are still answered at once;
//   - a burst of starts, steers or finishes shares one state event and one state.json
//     (daemon_state_soon, daemon_save_soon), at the end of the loop turn. Above FLEET_PACE_JOBS
//     agents a save may wait longer, up to FLEET_SAVE_WAIT_MAX. What a crash in that time costs:
//     text and prompts are in the journal, synced, before their agent runs (thread_journal.odin),
//     but a turn that had just ended may be taken up again, and a queued message sent twice.
//
// Why a later state event is still right: it carries whole messages, so it includes any text sent
// before it, and an app that gets text for a message it doesn't know yet ignores it.
//
// scripts/bench/fleet.py measures all of it.

import "core:testing"
import "core:time"

FLEET_PACE_JOBS :: 32
FLEET_PACE_MS :: 4
FLEET_CLIENT_BUDGET :: 8 * time.Millisecond // of one loop turn, before agents and other clients get theirs
FLEET_SPREAD :: 8 // a state event or save that took t waits 8t before the next: at most 1/9 of the daemon's time
FLEET_STATE_WAIT_MAX :: 100 * time.Millisecond
FLEET_SAVE_WAIT_MAX :: 250 * time.Millisecond

Daemon_Fleet :: struct {
	on:         bool, // inside daemon_run's loop; elsewhere everything happens at once
	touched:    bool, // a client asked for something this turn: look at every job
	full_at:    time.Tick,
	jobs_at:    time.Tick, // when agents' output was last taken
	state:      Fleet_Due,
	save:       Fleet_Due,
	turns:      Fleet_Due, // interrupted_turns.json (turn_resume.odin)
}

Fleet_Due :: struct {
	due:  bool,
	at:   time.Tick, // when it last finished
	cost: time.Duration,
}

fleet_tick_ms :: proc(jobs: int) -> i64 {return jobs > FLEET_PACE_JOBS ? 100 : 25}

// Whether to leave agents out of this turn's poll, and for how long.
fleet_hold_ms :: proc(d: ^Daemon) -> i32 {
	if len(d.jobs) <= FLEET_PACE_JOBS do return 0
	left := FLEET_PACE_MS * time.Millisecond - time.tick_since(d.fleet.jobs_at)
	return left > 0 ? i32((left + time.Millisecond - 1) / time.Millisecond) : 0
}

// Whether this turn looks at every job and not only at those with output.
fleet_full_turn :: proc(d: ^Daemon) -> bool {
	if !d.fleet.on do return true
	now := time.tick_now()
	if !d.fleet.touched && time.tick_diff(d.fleet.full_at, now) < time.Duration(fleet_tick_ms(len(d.jobs))) * time.Millisecond do return false
	d.fleet.touched = false
	d.fleet.full_at = now
	return true
}

daemon_state_soon :: proc(d: ^Daemon) {
	if d.fleet.on do d.fleet.state.due = true
	else do daemon_broadcast_state(d)
}

daemon_save_soon :: proc(d: ^Daemon) {
	if d.fleet.on do d.fleet.save.due = true
	else do daemon_save_state(d)
}

@(private = "file")
due_in :: proc(f: ^Fleet_Due, most: time.Duration) -> time.Duration {
	return max(0, min(f.cost * FLEET_SPREAD, most) - time.tick_since(f.at))
}

// End of a loop turn: what is due and not too soon. Returns how long the next poll may sleep, in ms
// (-1: nothing waits).
fleet_flush :: proc(d: ^Daemon) -> (wait_ms: i32) {
	wait := time.Duration(-1)
	save_most := len(d.jobs) > FLEET_PACE_JOBS ? FLEET_SAVE_WAIT_MAX : 0
	if d.fleet.turns.due {
		if left := due_in(&d.fleet.turns, save_most); left > 0 do wait = left
		else do tr_flush(d, true)
	}
	if d.fleet.save.due {
		if left := due_in(&d.fleet.save, save_most); left > 0 do wait = wait < 0 ? left : min(wait, left)
		else do daemon_save_state(d)
	}
	if left := state_save_left(d); left >= 0 { // state_save.odin
		if left > 0 do wait = wait < 0 ? left : min(wait, left)
		else do daemon_save_state(d, now = true)
	}
	if d.fleet.state.due {
		if left := due_in(&d.fleet.state, FLEET_STATE_WAIT_MAX); left > 0 {
			wait = wait < 0 ? left : min(wait, left)
			daemon_state_part_tell(d) // little to send: an agent that waits for a child hears at once
		} else {
			daemon_broadcast_state(d)
		}
	}
	return wait < 0 ? -1 : i32((wait + time.Millisecond - 1) / time.Millisecond)
}

// Around a state event or a save, wherever it came from.
@(deferred_in_out = fleet_done)
fleet_doing :: proc(f: ^Fleet_Due) -> time.Tick {
	f.due = false
	return time.tick_now()
}

@(private = "file")
fleet_done :: proc(f: ^Fleet_Due, t0: time.Tick) {
	f.at = time.tick_now()
	f.cost = time.tick_diff(t0, f.at)
}

@(test)
test_fleet_shares_one_state_event :: proc(t: ^testing.T) {
	d: Daemon
	d.fleet.on = true
	for _ in 0 ..< 500 {
		daemon_state_soon(&d)
		daemon_save_soon(&d)
	}
	testing.expect(t, d.fleet.state.due && d.fleet.save.due, "nothing is written while the burst goes on")
	testing.expect_value(t, fleet_flush(&d), i32(-1))
	testing.expect(t, !d.fleet.state.due && !d.fleet.save.due, "one of each, and nothing left waiting")

	// The last one took long: the next waits, and the loop is told when to come back for it.
	resize(&d.jobs, FLEET_PACE_JOBS + 1)
	d.fleet.save = {due = true, at = time.tick_now(), cost = time.Second}
	ms := fleet_flush(&d)
	testing.expect(t, ms > 0 && ms <= 250, "wakes up for it")
	testing.expect(t, d.fleet.save.due, "still due")
	resize(&d.jobs, FLEET_PACE_JOBS) // with few agents a save never waits past the loop turn
	testing.expect_value(t, fleet_flush(&d), i32(-1))
	testing.expect(t, !d.fleet.save.due)
	delete(d.jobs)
	delete(d.clients)
}

@(test)
test_fleet_output_is_taken_in_rounds_only_when_many :: proc(t: ^testing.T) {
	d: Daemon
	d.fleet.on = true
	defer delete(d.jobs)
	d.fleet.jobs_at = time.tick_now()
	resize(&d.jobs, FLEET_PACE_JOBS)
	testing.expect_value(t, fleet_hold_ms(&d), i32(0))
	resize(&d.jobs, FLEET_PACE_JOBS + 1)
	testing.expect(t, fleet_hold_ms(&d) <= FLEET_PACE_MS, "never longer than a round")
	d.fleet.touched = true
	testing.expect(t, fleet_full_turn(&d), "a command looks at every job at once")
	testing.expect(t, !fleet_full_turn(&d), "and only once")
}
