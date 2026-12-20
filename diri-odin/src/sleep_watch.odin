package diri

// How the daemon knows the computer slept: the wall clock went on and the awake clock didn't.
// Time asleep is nobody's fault, so a request for permission doesn't run out over a night with the
// lid closed (approvals.odin), and what came due meanwhile starts one at a time once the network has
// had a moment (schedules_daemon.odin).
//
// Not time.tick_now: on a Mac that clock goes on during sleep.

import "core:testing"

Sleep_Watch :: struct {
	wall:  i64, // unix seconds, at the last look
	awake: i64, // ms
}

SLEEP_MIN_S :: i64(20) // less is a busy moment, or the clock being set

sleep_watch :: proc(w: ^Sleep_Watch, wall, awake: i64) -> (slept: i64) {
	if w.wall > 0 do slept = (wall - w.wall) - (awake - w.awake) / 1000
	w^ = {wall = wall, awake = awake}
	return slept >= SLEEP_MIN_S ? slept : 0
}

// Each loop turn, before anything looks at how long something has waited.
daemon_sleep_tick :: proc(d: ^Daemon, wall, awake: i64) {
	from := d.sleep.wall
	slept := sleep_watch(&d.sleep, wall, awake)
	if slept == 0 do return
	dlog("awake again after %d min", slept / 60)
	d.schedules.sleep_from, d.schedules.sleep_to = from, wall
	d.schedules.late_after = wall + SCHED_LATE_GAP_S
	for &th in d.state.threads do for &a in th.tool_approvals do a.slept += slept
}

@(test)
test_time_asleep_is_not_time_waited :: proc(t: ^testing.T) {
	w: Sleep_Watch
	testing.expect_value(t, sleep_watch(&w, 1000, 50_000), 0)
	testing.expect_value(t, sleep_watch(&w, 1060, 110_000), 0) // a slow minute, awake
	testing.expect_value(t, sleep_watch(&w, 1060 + 8 * 3600, 111_000), 8 * 3600 - 1)
	testing.expect_value(t, sleep_watch(&w, 1061 + 8 * 3600, 112_000), 0)
	testing.expect_value(t, sleep_watch(&w, 500, 113_000), 0) // the clock was set back
}
