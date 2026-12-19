package diri

import "core:strings"
import "core:sync"
import "core:testing"

// ── Composer footer ─────────────────────────────────────────────────────────

@(private = "file")
Footer_Case :: struct {
	name:                  string,
	model_w:               f32, // the model label's text width
	meter_w, perm_w:       f32,
	chip_full, chip_short: f32,
	chip_compact:          f32, // 0 = FOOTER_CHIP_COMPACT_W
}

@(private = "file")
overlaps :: proc(a, b: Rect) -> bool {
	if a.w <= 0 || b.w <= 0 do return false
	return a.x < b.x + b.w - 0.01 && b.x < a.x + a.w - 0.01
}

// The composer's settings row as draw_ff_input_message + composer_footer_draw lay it out, for a
// composer `comp_w` wide (composer_split.odin). `right` is the "+" + mic cluster on the right.
@(private = "file")
footer_at :: proc(c: Footer_Case, comp_w: f32) -> (attach, model, right: Rect, out: Footer_Out) {
	g := composer_geom(Rect{0, 0, comp_w, 120}, .Default, c.model_w, sched_armed = c.chip_compact == 0)
	model = g.model
	right = Rect{g.attach.x, g.meta.y, comp_w - g.attach.x, g.meta.h}
	out = composer_footer_layout(Footer_In{
		left = model.x + model.w + FOOTER_GAP, right = g.attach.x - FOOTER_GAP, y = g.meta.y, h = g.meta.h,
		meter_w = c.meter_w, perm_w = c.perm_w, perm_icon_w = PERM_CTRL_ICON_W,
		chip_full_w = c.chip_full, chip_short_w = c.chip_short, chip_compact_w = c.chip_compact, chip_h = 22,
	})
	return
}

@(test)
test_composer_footer_never_overlaps :: proc(t: ^testing.T) {
	cases := []Footer_Case{
		{"all chips", 150, 46, 90, 330, 230, 0},
		{"unarmed opt-in chip", 150, 46, 90, 250, 88, SCHED_CHIP_COMPACT_OFF},
		{"long schedule text", 150, 46, 90, 980, 760, 0},
		{"long model name", 620, 46, 90, 330, 230, 0},
		{"no chip", 150, 46, 90, 0, 0, 0},
		{"home, no meter", 150, 0, 90, 330, 230, 0},
	}
	for c in cases {
		for w := f32(300); w <= 1400; w += 3 {
			attach, model, right, out := footer_at(c, w)
			items := [6]Rect{attach, model, out.meter, out.perm, out.chip, right}
			names := [6]string{"+", "model", "meter", "permissions", "schedule", "row end"}
			for i in 0 ..< len(items) {
				if items[i].w > 0 && (items[i].x < 0 || items[i].x + items[i].w > w + 0.01) {
					testing.expectf(t, false, "%s at %.0f: %s outside the composer", c.name, w, names[i])
				}
				for j in i + 1 ..< len(items) {
					if overlaps(items[i], items[j]) {
						testing.expectf(t, false, "%s at %.0f: %s overlaps %s (%v / %v)", c.name, w, names[i], names[j], items[i], items[j])
					}
				}
			}
			if out.chip_mode == .Fit do testing.expectf(t, out.chip.w >= min(FOOTER_CHIP_MIN, c.chip_short) - 0.01, "%s at %.0f: chip too thin", c.name, w)
			// What Return does is always on screen when the words are a schedule.
			if c.chip_full > 0 do testing.expectf(t, out.chip_mode != .Hidden, "%s at %.0f: chip hidden", c.name, w)
		}
	}

	// A wide window: everything at full size, the model chip as wide as its label needs.
	_, model, _, out := footer_at(cases[0], 900)
	testing.expect_value(t, out.chip_mode, Footer_Chip.Full)
	testing.expect_value(t, out.perm_mode, Footer_Perm.Full)
	testing.expect(t, out.meter.w > 0)
	full_model_w := model.w
	testing.expect(t, full_model_w >= 150 + COMPOSER_CHIP_CHEV_W, "label fits")

	// The chip gives way first: at a width where the full chip doesn't fit, the permission label
	// is still whole.
	_, _, _, out = footer_at(cases[0], 600)
	testing.expect(t, out.chip_mode == .Short || out.chip_mode == .Fit, "chip shortened")
	testing.expect_value(t, out.perm_mode, Footer_Perm.Full)

	// A long schedule truncates while the permission label stays.
	_, _, _, out = footer_at(cases[2], 760)
	testing.expect_value(t, out.chip_mode, Footer_Chip.Fit)
	testing.expect_value(t, out.perm_mode, Footer_Perm.Full)

	// Narrow: the permission control is down to its icon and the chip to its clock and ✕; the
	// model label keeps at least its name ("Claude Opus 5.5" is about 110 wide).
	_, model, _, out = footer_at(cases[0], 340)
	testing.expect_value(t, out.perm_mode, Footer_Perm.Icon)
	testing.expect_value(t, out.chip_mode, Footer_Chip.Compact)
	testing.expect(t, model.w - COMPOSER_CHIP_LABEL_X - COMPOSER_CHIP_CHEV_W >= 110, "model name readable")
	_, model, _, out = footer_at(cases[0], 480)
	testing.expect_value(t, model.w, full_model_w)

	// A long model name ellipsizes and leaves the permission control room beside it.
	_, model2, right2, out2 := footer_at(cases[3], 760)
	testing.expect(t, model2.w < 620, "long name ellipsizes")
	testing.expect(t, model2.w > 300, "and stays readable")
	testing.expect(t, out2.perm_mode != .Hidden, "permissions still there")
	testing.expect(t, out2.perm.x + out2.perm.w <= right2.x, "inside the row")
}

// ── Scheduled list ──────────────────────────────────────────────────────────

@(private = "file")
key :: proc(k: Key_Code) -> Event {return Event{kind = .Key_Down, key = k}}

@(test)
test_sched_list_keys :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	list := []Sched_C{
		{id = "s1", name = "Morning CI check", prompt = "Check CI", label = "Every weekday at 9:00"},
		{id = "s2", name = "Recap", prompt = "Write a recap", label = "Every Mon, Wed and Fri at 19:30", paused = true},
		{id = "diri1-c", name = "From 1.0", prompt = "Old one", label = "Every day at 9:00", paused = true, note = D1_NOTE_RUNNING},
	}
	saved_list, saved_page := g_sched_ui.list, g_sched_ui.page
	defer {
		g_sched_ui.list = saved_list
		sched_page_close()
		g_sched_ui.page = saved_page
		g_sched_list = {}
	}
	g_sched_ui.list = list
	g_sched_list = {}
	g_sched_list.test_accept = true
	sched_page_open(&g_app, .List, "")

	// ↓ picks the first row, Return opens that schedule, Escape comes back to the list.
	testing.expect(t, sched_event(&g_app, key(.Down)))
	testing.expect_value(t, g_sched_list.sel, 0)
	testing.expect(t, sched_event(&g_app, key(.Enter)))
	testing.expect_value(t, g_sched_ui.page, Sched_Page.Detail)
	testing.expect_value(t, sched_ui_page_id(), "s1")
	testing.expect(t, sched_event(&g_app, key(.Escape)))
	testing.expect_value(t, g_sched_ui.page, Sched_Page.List)
	testing.expect(t, sched_event(&g_app, key(.Down)))

	// ↑ stops at the top, ↓ at the bottom.
	for _ in 0 ..< 5 do sched_event(&g_app, key(.Up))
	testing.expect_value(t, g_sched_list.sel, 0)
	for _ in 0 ..< 5 do sched_event(&g_app, key(.Down))
	testing.expect_value(t, g_sched_list.sel, 2)

	// Space flips the switch: an ordinary row sends the change.
	g_sched_list.sel = 0
	g_sched_list.test_sent_len = 0
	testing.expect(t, sched_event(&g_app, key(.Space)))
	sent := string(g_sched_list.test_sent[:g_sched_list.test_sent_len])
	testing.expect(t, strings.contains(sent, `"id":"s1"`) && strings.contains(sent, `"paused":true`), sent)
	testing.expect(t, list[0].paused)

	// The 1.0 row asks first; Escape closes the question, not the page.
	for _ in 0 ..< 3 do sched_event(&g_app, key(.Down))
	g_sched_list.test_sent_len = 0
	testing.expect(t, sched_event(&g_app, key(.Space)))
	testing.expect_value(t, g_sched_d1.stage, Sched_D1_Stage.Ask)
	testing.expect_value(t, g_sched_list.test_sent_len, 0)
	testing.expect(t, sched_event(&g_app, key(.Escape)))
	testing.expect_value(t, g_sched_d1.stage, Sched_D1_Stage.Closed)
	testing.expect_value(t, g_sched_ui.page, Sched_Page.List)
	testing.expect(t, list[2].paused, "nothing changed")

	// "Turn on in both" turns Odin's copy on and leaves 1.0 alone.
	sched_list_toggle(&g_app, 2)
	sched_d1_choose(&g_app, false)
	sent = string(g_sched_list.test_sent[:g_sched_list.test_sent_len])
	testing.expect(t, strings.contains(sent, `"id":"diri1-c"`) && strings.contains(sent, `"paused":false`), sent)
	testing.expect_value(t, g_sched_d1.stage, Sched_D1_Stage.Closed)
}

// The page's "Next …" comes from the real calculation: "every weekday at 9:00" lands at 9:00
// local on a weekday, whatever the time now.
@(test)
test_sched_next_weekday_nine_is_local_nine :: proc(t: ^testing.T) {
	now := diri_now_unix()
	det := sched_detect("every weekday at 9:00, check CI", now, SCHED_LOCAL_ZONE, false)
	testing.expect(t, det.ok, "phrase parses")
	for k in 0 ..< 14 {
		at := now + i64(k) * 7 * 3600 // spread over two weeks, all hours
		next := sched_next_after(det.rule, at, SCHED_LOCAL_ZONE)
		l := sched_local(SCHED_LOCAL_ZONE, next)
		testing.expectf(t, l.hour == 9 && l.minute == 0, "next run at %02d:%02d local", l.hour, l.minute)
		testing.expectf(t, l.wday >= 1 && l.wday <= 5, "next run on a weekday, got %d", l.wday)
		testing.expect(t, next > at && next - at <= 3 * 86400 + 3600, "the next one, not a later one")
	}
}
