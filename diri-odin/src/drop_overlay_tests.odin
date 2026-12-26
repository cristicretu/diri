package diri

import "core:sync"
import "core:testing"

@(private = "file")
drop_test_surfaces :: proc(s: ^Drop_Overlay) {
	// Split: chat pane (with its composer) on the left, terminal on the right.
	s.surface_count = 0
	drop_add_surface(s, .Composer, Rect{20, 600, 360, 120}, 0, 3)
	drop_add_surface(s, .Chat, Rect{0, 0, 400, 760}, 0, 3)
	drop_add_surface(s, .Terminal, Rect{400, 0, 400, 760}, 1, 4)
}

@(test)
drop_debounce_survives_exit_enter_pairs :: proc(t: ^testing.T) {
	s: Drop_Overlay
	drop_test_surfaces(&s)
	s.payload = Drop_Payload{items = 1, images = 1}
	drop_on_update(&s, 100, 100)
	_ = drop_tick(&s, 1.0 / 60.0, 0)
	testing.expect_value(t, s.target.kind, Drop_Target_Kind.Chat)

	// dragExited then dragEntered within the debounce (crossing a child view): no flicker.
	drop_on_leave(&s)
	_ = drop_tick(&s, 0.02, 0)
	testing.expect(t, s.hovering, "still hovering inside the debounce")
	testing.expect_value(t, s.target.kind, Drop_Target_Kind.Chat)
	drop_on_update(&s, 110, 100)
	for _ in 0 ..< 10 do _ = drop_tick(&s, 0.02, 0)
	testing.expect(t, s.hovering, "re-entry cancels the pending leave")
	testing.expect_value(t, s.fade, f32(1))

	// A real exit (or Esc mid-drag, which AppKit reports as exit): gone after the debounce, then fades.
	drop_on_leave(&s)
	_ = drop_tick(&s, 0.05, 0)
	testing.expect(t, s.hovering, "not yet")
	_ = drop_tick(&s, 0.02, 0)
	testing.expect(t, !s.hovering, "leave lands after the debounce")
	testing.expect_value(t, s.target.kind, Drop_Target_Kind.None)
	testing.expect(t, s.fade < 1, "fading out")
	testing.expect_value(t, s.shown.kind, Drop_Target_Kind.Chat) // drawn while it fades
	for _ in 0 ..< 10 do _ = drop_tick(&s, 0.02, 0)
	testing.expect_value(t, s.fade, f32(0))
	testing.expect(t, !drop_tick(&s, 0.02, 0), "idle once faded")
}

@(test)
drop_fade_timings :: proc(t: ^testing.T) {
	s: Drop_Overlay
	drop_test_surfaces(&s)
	s.payload = Drop_Payload{items = 2}
	drop_on_update(&s, 100, 100)
	testing.expect(t, drop_tick(&s, 0.06, 0), "animating in")
	testing.expect(t, s.fade > 0.45 && s.fade < 0.55, "half way at 60 ms of 120 ms")
	testing.expect(t, drop_alpha(&s) > s.fade, "eased out: ahead of linear")
	_ = drop_tick(&s, 0.07, 0)
	testing.expect_value(t, s.fade, f32(1))
	drop_on_drop(&s) // a drop hides at once, no debounce
	_ = drop_tick(&s, 0.05, 0)
	testing.expect(t, s.fade > 0.45 && s.fade < 0.55, "half way at 50 ms of 100 ms")
	_ = drop_tick(&s, 0.06, 0)
	testing.expect_value(t, s.fade, f32(0))
}

@(test)
drop_target_follows_surface_under_pointer :: proc(t: ^testing.T) {
	s: Drop_Overlay
	drop_test_surfaces(&s)
	s.payload = Drop_Payload{items = 1}
	surf := s.surfaces[:s.surface_count]
	testing.expect_value(t, drop_resolve(surf, 100, 100).kind, Drop_Target_Kind.Chat)
	testing.expect_value(t, drop_resolve(surf, 100, 650).kind, Drop_Target_Kind.Composer) // composer wins over its pane
	testing.expect_value(t, drop_resolve(surf, 600, 300).kind, Drop_Target_Kind.Terminal)
	testing.expect_value(t, drop_resolve(surf, 600, 300).pane, 1)
	testing.expect_value(t, drop_resolve(surf, 900, 300).kind, Drop_Target_Kind.None) // sidebar

	drop_on_update(&s, 100, 100)
	for _ in 0 ..< 10 do _ = drop_tick(&s, 0.02, 0)
	drop_on_update(&s, 600, 300)
	_ = drop_tick(&s, 0.01, 0)
	testing.expect_value(t, s.shown.kind, Drop_Target_Kind.Terminal) // moves with the pointer, no re-fade
	testing.expect_value(t, s.fade, f32(1))
	testing.expect_value(t, string(s.label[:s.label_len]), "Paste path")

	// Over the sidebar: nothing is shown and AppKit is told the drop is refused.
	drop_on_update(&s, 900, 300)
	_ = drop_tick(&s, 0.01, 0)
	testing.expect_value(t, s.target.kind, Drop_Target_Kind.None)
	testing.expect(t, !s.accept, "refused outside a surface")
}

@(test)
drop_no_surfaces_for_internal_drags_or_palettes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // which sheets are open is app-wide
	defer sync.mutex_unlock(&g_dterm_test_mu)
	app := new(App_State)
	defer free(app)
	s: Drop_Overlay
	app.active_agent = -1
	drop_build_surfaces(app, &s, Rect{0, 0, 800, 760}, 40, Rect{100, 600, 600, 120}, -1)
	testing.expect_value(t, s.surface_count, 2) // home: composer + sheet
	app.sb_drag.phase = Sidebar_Drag_Lifted{} // dragging a sidebar row / tab
	drop_build_surfaces(app, &s, Rect{0, 0, 800, 760}, 40, Rect{100, 600, 600, 120}, -1)
	testing.expect_value(t, s.surface_count, 0)
	app.sb_drag.phase = nil
	app.beh.overlay_count = 1 // ⌘K palette open
	drop_build_surfaces(app, &s, Rect{0, 0, 800, 760}, 40, Rect{100, 600, 600, 120}, -1)
	testing.expect_value(t, s.surface_count, 0)
}

@(test)
drop_copy_per_payload :: proc(t: ^testing.T) {
	Case :: struct {
		kind:     Drop_Target_Kind,
		p:        Drop_Payload,
		attached: int,
		want:     string,
		accept:   bool,
	}
	cases := [?]Case{
		{.Chat, {items = 1, images = 1}, 0, "Attach image", true},
		{.Chat, {items = 1, images = 1, raw_image = 1}, 0, "Attach image", true}, // browser image, no file
		{.Chat, {items = 1}, 0, "Attach file", true},
		{.Chat, {items = 1, folders = 1}, 0, "Attach folder", true},
		{.Chat, {items = 3}, 0, "Attach 3 files", true},
		{.Chat, {items = 3, images = 3}, 0, "Attach 3 images", true},
		{.Chat, {items = 3, images = 1, folders = 1}, 0, "Attach 3 files", true},
		{.Composer, {items = 2, folders = 2}, 0, "Attach 2 folders", true},
		{.Chat, {items = 3, unreadable = 1}, 0, "Attach 2 files, 1 can't be read", true},
		{.Chat, {items = 1, unreadable = 1}, 0, "Can't read this file", false},
		{.Chat, {items = 4, unreadable = 4}, 0, "Can't read these files", false},
		{.Chat, {items = 120, images = 118, unreadable = 2}, 0, "Attach 100 of 118 images", true},
		{.Chat, {items = 5}, 98, "Attach 2 of 5 files", true},
		{.Chat, {items = 1}, 100, "Can't attach more than 100 files", false},
		{.Terminal, {items = 1, folders = 1}, 0, "Paste path", true},
		{.Terminal, {items = 3, unreadable = 3}, 0, "Paste 3 paths", true}, // a path is still a path
		{.Terminal, {items = 50}, 100, "Paste 32 of 50 paths", true},
		{.Note, {items = 1, images = 1}, 0, "Insert path", true},
		{.Note, {items = 2}, 0, "Insert 2 paths", true},
		{.None, {items = 2}, 0, "", false},
		{.Chat, {}, 0, "", false},
	}
	for c in cases {
		got, ok := drop_copy(c.kind, c.p, c.attached)
		testing.expectf(t, got == c.want && ok == c.accept, "%v %v attached=%d: got %q/%v, want %q/%v", c.kind, c.p, c.attached, got, ok, c.want, c.accept)
	}
}

@(test)
drop_insert_paths_into_note :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	ed: Note_Editor_State
	ed.active_block_idx = -1
	_ = note_insert_block(&ed.doc, 0, .Paragraph, "first")
	ok := drop_insert_into_note(app, &ed, []string{"/tmp/a.png", "/tmp/b dir"})
	testing.expect(t, ok)
	testing.expect_value(t, len(ed.doc.blocks), 3)
	testing.expect_value(t, ed.doc.blocks[1].text, "/tmp/a.png")
	testing.expect_value(t, ed.doc.blocks[2].text, "/tmp/b dir")
	testing.expect(t, ed.dirty, "saved like a typed edit")
	ed.active_block_idx = 0 // editing the first block: paths go right after it
	_ = drop_insert_into_note(app, &ed, []string{"/x"})
	testing.expect_value(t, ed.doc.blocks[1].text, "/x")
	for &b in ed.doc.blocks {
		delete(b.id); delete(b.text); delete(b.detail); delete(b.lang); delete(b.icon)
	}
	delete(ed.doc.blocks)
	delete(ed.doc.last_editor)
}

// Every kind of session, alone and in a split: what it takes files on.
@(test)
drop_surfaces_per_session_kind :: proc(t: ^testing.T) {
	test_app_wide_lock() // which sheets are open is app-wide
	defer test_app_wide_unlock()
	app := new(App_State)
	defer free(app)
	sheet, comp := Rect{0, 0, 800, 600}, Rect{100, 500, 600, 80}
	app.agent_count = 1
	s: Drop_Overlay
	for kind in Session_Kind {
		want: []Drop_Target_Kind
		switch kind {
		case .Chat:          want = {.Composer, .Chat}
		case .Terminal:      want = {.Terminal}
		case .Note:          want = {.Note}
		case .Browser, .Phone, .Diff, .Plugin: want = {}
		}
		app.agents[0] = Agent_Thread{data = session_data_empty(kind)}
		app.active_agent = 0
		drop_build_surfaces(app, &s, sheet, 40, comp, -1)
		testing.expectf(t, s.surface_count == len(want), "%v alone: %d surfaces", kind, s.surface_count)
		for w, i in want do testing.expect(t, s.surfaces[i].kind == w && s.surfaces[i].agent == 0 && s.surfaces[i].pane == -1)

		app.splits[0] = {active = true, pane_count = 2}
		app.splits[0].panes[0], app.splits[0].panes[1] = 0, -1 // the session, and a ⌘D pane
		app.split_vis.pane_rects[0], app.split_vis.pane_rects[1] = {0, 0, 400, 600}, {400, 0, 400, 600}
		app.split_vis.pane_comp_rects[0], app.split_vis.pane_comp_rects[1] = {20, 500, 360, 80}, {420, 500, 360, 80}
		drop_build_surfaces(app, &s, sheet, 40, comp, 0)
		testing.expectf(t, s.surface_count == len(want) + 2, "%v in a split: %d surfaces", kind, s.surface_count)
		for w, i in want do testing.expect(t, s.surfaces[i].kind == w && s.surfaces[i].agent == 0 && s.surfaces[i].pane == 0)
		for w, i in ([2]Drop_Target_Kind{.Composer, .Chat}) {
			x := s.surfaces[len(want) + i]
			testing.expect(t, x.kind == w && x.agent == -1 && x.pane == 1)
		}
	}
	// Home: the new chat's composer.
	app.active_agent = -1
	drop_build_surfaces(app, &s, sheet, 40, comp, -1)
	testing.expect(t, s.surface_count == 2 && s.surfaces[0].kind == .Composer && s.surfaces[0].agent == -1)
}
