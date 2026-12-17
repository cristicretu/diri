package diri

import "core:testing"

@(test)
test_sidebar_drag_phases :: proc(t: ^testing.T) {
	Want :: struct {
		phase:                                   Sidebar_Drag_Phase,
		active, floating, lifted, out, settling: bool,
	}
	for w in ([?]Want{
		{phase = nil},
		{phase = Sidebar_Drag_Press{}}, // let go here it is a click
		{phase = Sidebar_Drag_Lifted{}, active = true, floating = true, lifted = true},
		{phase = Sidebar_Drag_Out{}, active = true, floating = true, out = true},
		{phase = Sidebar_Drag_Settling{}, floating = true, settling = true},
	}) {
		for kind in Sidebar_Drag_Kind {
			d := Sidebar_Drag_State{phase = w.phase, kind = kind}
			testing.expect_value(t, sb_drag_active(&d), w.active)
			testing.expect_value(t, sb_drag_floating(&d), w.floating)
			testing.expect_value(t, sb_drag_lifted(&d), w.lifted)
			testing.expect_value(t, sb_drag_out(&d), w.out)
			testing.expect_value(t, sb_drag_settling(&d), w.settling)
			held := w.phase != nil
			testing.expect_value(t, sb_drag_is_session(&d), held && kind != .Group)
			testing.expect_value(t, sb_drag_is_split(&d), held && kind == .Split)
			testing.expect_value(t, sb_drag_is_group(&d), held && kind == .Group)
		}
	}
}

@(test)
test_sidebar_drag_settles_into_its_slot :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	sg := new(Sidebar_Geom)
	defer free(sg)
	sg.rows[0] = Sidebar_Hit_Row{.Agent, 0, 0, Rect{10, 100, 200, 30}}
	sg.row_count = 1
	d := &app.sb_drag
	d^ = {phase = Sidebar_Drag_Lifted{}, kind = .Agent, cur_x = 60, cur_y = 240}
	testing.expect(t, !sb_drag_settle_step(app, sg, false, 1.0 / 120) && sb_drag_lifted(d), "still held: nothing settles")
	sb_drag_settle(d, 10, 100)
	testing.expect(t, sb_drag_settling(d) && !sb_drag_active(d))
	frames := 0
	for sb_drag_settle_step(app, sg, false, 1.0 / 120) && frames < 600 {
		frames += 1
		if frames == 5 do sg.rows[0].r.y = 130 // a row above it opened: the slot moved
	}
	testing.expectf(t, frames > 5 && frames < 600, "%d frames", frames)
	testing.expect(t, d.phase == nil, "in its slot the drag is over")
}
