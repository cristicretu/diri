package diri

import "core:testing"

@(test)
test_sched_button_look :: proc(t: ^testing.T) {
	testing.expect_value(t, sched_button_look(nil), Sched_Btn_Look{})

	quiet := []Sched_C_Run{{state = .Done, seen = true}, {state = .Failed, seen = true}, {state = .Skipped}}
	paused := []Sched_C{{paused = true, runs = quiet}, {}}
	testing.expect_value(t, sched_button_look(paused), Sched_Btn_Look{shown = true})

	working := []Sched_C_Run{{state = .Running}, {state = .Done, seen = false}}
	testing.expect_value(t, sched_button_look([]Sched_C{{runs = working}}), Sched_Btn_Look{shown = true, running = true})

	failed := []Sched_C_Run{{state = .Failed, seen = false}}
	testing.expect_value(t, sched_button_look([]Sched_C{{runs = quiet}, {runs = failed}}), Sched_Btn_Look{shown = true, failed = true})

	both := []Sched_C{{runs = working}, {runs = failed}}
	testing.expect_value(t, sched_button_look(both), Sched_Btn_Look{shown = true, running = true, failed = true})
}

@(test)
test_sched_button_sits_left_of_filter :: proc(t: ^testing.T) {
	scope := Rect{240, 50, SBG_SCOPE_BTN, SBG_SCOPE_BTN}
	testing.expect_value(t, sched_button_rect_for(scope, false), Rect{})
	testing.expect_value(t, sched_button_rect_for({}, true), Rect{})
	r := sched_button_rect_for(scope, true)
	testing.expect_value(t, r.w, scope.w)
	testing.expect_value(t, r.h, scope.h)
	testing.expect_value(t, r.y, scope.y)
	testing.expect(t, r.x + r.w <= scope.x, "the clock ends before the filter button")
	testing.expect(t, scope.x - (r.x + r.w) <= 4, "and sits right beside it")
}
