package diri

import "core:testing"

// Notes sit in the sidebar like any session: their age is the note's last save and they sort by
// it among the project's sessions (sbg_rebuild orders the Active section by -sort_ts).
note_sync_sort_ts :: proc(a: ^Agent_Thread, ed: ^Note_Editor_State) {
	if a == nil || ed == nil || !ed.loaded do return
	if ed.doc.updated_at > a.sort_ts do a.sort_ts = ed.doc.updated_at
}

@(test)
test_note_rows_sort_with_sessions_by_recency :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	app.group_count = 1
	now := i64(1_800_000_000)
	mk :: proc(app: ^App_State, kind: Session_Kind, id: string, ts: i64) {
		a := &app.agents[app.agent_count]
		a^ = Agent_Thread{kind = kind, term_slot = -1, browser_slot = -1, note_slot = -1, group = 0, sort_ts = ts}
		copy(a.id_buf[:], id)
		a.id_len = len(id)
		app.agent_count += 1
	}
	mk(app, .Terminal, "term-old", now - 86400)
	mk(app, .Note, "note-new", now - 60)
	mk(app, .Terminal, "term-mid", now - 3600)
	mk(app, .Note, "note-oldest", now - 9 * 86400)
	sbg_rebuild(app, now)

	order: [4]string
	n := 0
	for r in 0 ..< int(app.sbg.count) {
		idx := int(app.sbg.items[r].idx)
		if idx >= 0 && idx < app.agent_count && n < len(order) {
			order[n] = agent_id(&app.agents[idx])
			n += 1
		}
	}
	testing.expect_value(t, n, 4)
	testing.expect_value(t, order[0], "note-new")
	testing.expect_value(t, order[1], "term-mid")
	testing.expect_value(t, order[2], "term-old")
	testing.expect_value(t, order[3], "note-oldest")

	// A note that was edited moves up with its save time.
	ed: Note_Editor_State
	ed.loaded = true
	ed.doc.updated_at = now
	note_sync_sort_ts(&app.agents[3], &ed)
	testing.expect_value(t, app.agents[3].sort_ts, now)

	// Notes always have an age to show.
	buf: [32]u8
	testing.expect(t, len(sbg_age_label(buf[:], now, app.agents[1].sort_ts, .EN)) > 0)
}

@(test)
test_note_title_default_spellings :: proc(t: ^testing.T) {
	testing.expect(t, note_title_is_default(""))
	testing.expect(t, note_title_is_default("Untitled note"))
	testing.expect(t, note_title_is_default("Untitled Note"))
	testing.expect(t, note_title_is_default("  untitled "))
	testing.expect(t, !note_title_is_default("Release plan"))
	testing.expect_value(t, note_title_field_text("Untitled Note"), "")
	testing.expect_value(t, note_title_field_text("Plan"), "Plan")
}
