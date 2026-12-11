package diri

import "core:fmt"
import "core:os"
import "../sysport/posix"
import "core:testing"

@(private = "file")
un_t_in :: proc(staged: string, now: f32) -> Un_In {
	return {staged = staged, now = now, key = true, clear = true, settled = true}
}

// Steps 10 times a second from `from` to `to`; true when the updater was told to install.
@(private = "file")
un_t_run :: proc(n: ^Update_Note, in_: Un_In, from, to: f32) -> (asked: bool) {
	i := in_
	for k in 0 ..= int((to - from) * 10 + 0.5) {
		i.now = from + f32(k) * 0.1
		_, install := un_step(n, i)
		asked ||= install
	}
	return
}

@(test)
test_update_note_nothing_without_an_updater :: proc(t: ^testing.T) {
	n: Update_Note
	wake, install := un_step(&n, un_t_in("", 100))
	testing.expect_value(t, n.phase, Un_Phase.None)
	testing.expect(t, wake == 0 && !install, "nothing scheduled, nothing installed")
	un_act(&n, .Restart, 100) // ⌘K's action with nothing staged
	testing.expect_value(t, n.phase, Un_Phase.None)
	sg := Sidebar_Geom{usage_r = {12, 600, 200, 28}, settings_r = {220, 600, 28, 28}}
	update_note_layout(&sg, .EN)
	testing.expect_value(t, sg.usage_r.w, f32(200))
	testing.expect_value(t, sg.update_r, Rect{})
}

@(test)
test_update_note_arrives_opens_once_and_is_put_off :: proc(t: ^testing.T) {
	n: Update_Note
	wake, _ := un_step(&n, un_t_in("2.0.1", 10))
	testing.expect_value(t, n.phase, Un_Phase.Small)
	testing.expect(t, wake > 0 && wake <= UN_OPEN_AFTER, "one wake, to open")
	wake, _ = un_step(&n, un_t_in("2.0.1", 10.5))
	testing.expect_value(t, n.phase, Un_Phase.Open)
	testing.expect(t, un_was_shown(&n))
	testing.expect_value(t, wake, UN_OPEN_FOR) // one wake for the whole time it is open

	un_act(&n, .Later, 12)
	testing.expect_value(t, n.phase, Un_Phase.Small)
	wake, _ = un_step(&n, un_t_in("2.0.1", 12))
	testing.expect_value(t, wake, f32(0))
	asked := un_t_run(&n, un_t_in("2.0.1", 0), 12, 400)
	testing.expect(t, n.phase == .Small && !asked, "put off: it stays the entry")

	un_act(&n, .Entry, 401)
	testing.expect_value(t, n.phase, Un_Phase.Open) // on demand
	_ = un_t_run(&n, un_t_in("2.0.1", 0), 401, 401 + UN_OPEN_FOR + 0.2)
	testing.expect_value(t, n.phase, Un_Phase.Small) // goes back by itself
}

@(test)
test_update_note_waits_for_a_good_moment :: proc(t: ^testing.T) {
	n: Update_Note
	busy := un_t_in("2.0.1", 0)
	busy.clear = false // a press, a drag, a menu, or the pointer where it would open
	_ = un_t_run(&n, busy, 10, 20)
	testing.expect_value(t, n.phase, Un_Phase.Small)
	away := un_t_in("2.0.1", 0)
	away.key = false
	_ = un_t_run(&n, away, 20, 30)
	testing.expect_value(t, n.phase, Un_Phase.Small)
	testing.expect(t, !un_was_shown(&n), "not counted as seen")
	wake, _ := un_step(&n, away)
	testing.expect_value(t, wake, f32(0))
	_ = un_t_run(&n, un_t_in("2.0.1", 0), 30, 30.6)
	testing.expect_value(t, n.phase, Un_Phase.Open)

	// The clock stands still under the pointer and behind other windows.
	hover := un_t_in("2.0.1", 0)
	hover.hover = true
	_ = un_t_run(&n, hover, 31, 100)
	_ = un_t_run(&n, away, 100, 200)
	testing.expect_value(t, n.phase, Un_Phase.Open)
}

@(test)
test_update_note_newer_version_replaces_a_staged_one :: proc(t: ^testing.T) {
	n: Update_Note
	_ = un_t_run(&n, un_t_in("2.0.1", 0), 0, 1)
	testing.expect_value(t, n.phase, Un_Phase.Open)
	_, _ = un_step(&n, un_t_in("2.0.2", 2)) // under an open note: nothing moves
	testing.expect_value(t, n.phase, Un_Phase.Open)
	testing.expect_value(t, un_ver(&n), "2.0.2")
	un_act(&n, .Later, 3)
	_ = un_t_run(&n, un_t_in("2.0.2", 0), 3, 60)
	testing.expect_value(t, n.phase, Un_Phase.Small)
	_ = un_t_run(&n, un_t_in("2.0.3", 0), 60, 62) // a third one may say so, once
	testing.expect_value(t, n.phase, Un_Phase.Open)
	un_act(&n, .Later, 63)
	_ = un_t_run(&n, un_t_in("2.0.3", 0), 63, 120)
	testing.expect_value(t, n.phase, Un_Phase.Small)
}

@(test)
test_update_note_restart_and_failed_restart :: proc(t: ^testing.T) {
	n: Update_Note
	_ = un_t_run(&n, un_t_in("2.0.1", 0), 0, 1)
	un_act(&n, .Restart, 2)
	testing.expect_value(t, n.phase, Un_Phase.Restarting)
	_, install := un_step(&n, un_t_in("2.0.1", 2.1))
	testing.expect(t, !install, "the press is seen first")
	un_act(&n, .Restart, 2.2) // a second click does nothing
	times := 0
	for k in 0 ..< 60 {
		_, again := un_step(&n, un_t_in("2.0.1", 2.2 + f32(k) * 0.1))
		if again do times += 1
	}
	testing.expect_value(t, times, 1)
	testing.expect_value(t, n.phase, Un_Phase.Restarting)
	_ = un_t_run(&n, un_t_in("2.0.1", 0), 8.2, 2 + UN_FAIL_AFTER + 0.1)
	testing.expect_value(t, n.phase, Un_Phase.Failed)
	un_act(&n, .Restart, 13)
	testing.expect(t, un_t_run(&n, un_t_in("2.0.1", 0), 13, 14), "Restart works again")
	_ = un_t_run(&n, un_t_in("2.0.1", 0), 14, 24)
	testing.expect_value(t, n.phase, Un_Phase.Failed)
	un_act(&n, .Later, 25)
	testing.expect_value(t, n.phase, Un_Phase.Small)
}

@(test)
test_update_note_back_after_the_restart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	path := fmt.tprintf("/tmp/diri-update-note-%d.json", posix.getpid())
	defer os.remove(path)
	old := Update_Note{path = path}
	old.shown_len = copy(old.shown[:], "2.0.1")
	un_save(&old, "200")
	now := diri_now_unix()

	n: Update_Note
	un_load(&n, path, "201", now)
	defer delete(n.path)
	testing.expect(t, n.back_due && n.grow.value == 1, "opens where the last window closed")
	waiting := un_t_in("", 0.1)
	waiting.settled = false
	wake, _ := un_step(&n, waiting)
	testing.expect(t, n.phase == .None && wake > 0, "waits to hear what runs")
	in_ := un_t_in("", 0.2)
	in_.alive = true
	_, _ = un_step(&n, in_)
	testing.expect(t, n.phase == .Back && n.back_alive)
	_ = un_t_run(&n, in_, 0.2, 0.2 + UN_BACK_FOR + 0.2)
	testing.expect_value(t, n.phase, Un_Phase.None)

	again: Update_Note // said once
	un_load(&again, path, "201", now)
	defer delete(again.path)
	testing.expect(t, !again.back_due)
	testing.expect_value(t, string(again.shown[:again.shown_len]), "2.0.1") // still not offered twice

	un_save(&old, "200") // reopened on the same build: it didn't update, so it doesn't say so
	same: Update_Note
	un_load(&same, path, "200", now)
	defer delete(same.path)
	testing.expect(t, !same.back_due)

	un_save(&old, "200") // a day later
	late: Update_Note
	un_load(&late, path, "201", now + 86400)
	defer delete(late.path)
	testing.expect(t, !late.back_due)

	quiet := Update_Note{back_due = true} // nothing ran: no claim about sessions
	_, _ = un_step(&quiet, un_t_in("", 0.2))
	testing.expect(t, quiet.phase == .Back && !quiet.back_alive)
}

// The daemon never answers: "Updated" still comes and goes.
@(test)
test_update_note_back_without_a_daemon :: proc(t: ^testing.T) {
	n := Update_Note{back_due = true}
	in_ := un_t_in("", 0)
	in_.settled = false
	_ = un_t_run(&n, in_, 0, UN_BACK_WAIT + UN_BACK_FOR + 0.3)
	testing.expect_value(t, n.phase, Un_Phase.None)
	testing.expect(t, !n.back_due)
}

// Another app in front, or the pointer resting on it: "Updated" still goes on time. A click sends it
// away at once.
@(test)
test_update_note_back_always_leaves :: proc(t: ^testing.T) {
	n := Update_Note{back_due = true}
	in_ := un_t_in("", 0)
	in_.key = false
	in_.hover = true
	wake, _ := un_step(&n, in_)
	testing.expect(t, n.phase == .Back && wake > 0)
	_ = un_t_run(&n, in_, 0, UN_BACK_FOR + 0.2)
	testing.expect_value(t, n.phase, Un_Phase.None)

	c := Update_Note{back_due = true}
	_, _ = un_step(&c, in_)
	un_act(&c, .Dismiss, 1)
	testing.expect_value(t, c.phase, Un_Phase.None)
}
