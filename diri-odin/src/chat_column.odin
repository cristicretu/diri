package diri

import "core:testing"

// ── Conversation column ──────────────────────────────────────────────────────
// Every chat lane (the sheet, or one split pane) gets one centred reading column. The
// person's bubbles, replies, work-log and subagent rows, ask cards and the composer all
// share its two edges, so nothing runs to the window edge and a line of body text stays
// under 100 characters at any window width (as in Claude.ai and ChatGPT).
//
// The reply author's logo hangs in a gutter left of the column, so reply text starts on
// the same edge as the composer. When the lane is too narrow to leave that gutter, the
// logo moves inside the column and reply content is indented by up to REPLY_INSET instead,
// little by little, so nothing jumps while the sidebar slides or the window is resized.

CHAT_COL_MAX         :: f32(640) // shared column, = the reply text measure when the logo hangs (~95 chars at 14.5pt)
CHAT_HOME_COL_MAX    :: f32(600)
CHAT_COL_MIN         :: f32(260)
CHAT_COL_MARGIN      :: f32(32)  // side margin once the window is narrower than the column
CHAT_PANE_COL_MIN    :: f32(160)
CHAT_PANE_COL_MARGIN :: f32(18)
REPLY_INSET          :: f32(26)  // logo slot inside the column: REPLY_GUTTER_DX + half the logo
REPLY_GUTTER_FIT     :: f32(44)  // lane margin the hanging logo needs (slot + breathing room)
CHAT_TABLE_EDGE      :: f32(48)  // a wide table may reach this close to the lane's right edge (clear of the prompt rail)

// The room a reply's wide table may take in a lane (words_table_scroll.odin).
chat_table_room :: proc(lane: Rect) -> Words_Wide {
	return {left = lane.x + CHAT_COL_MARGIN, right = lane.x + lane.w - CHAT_TABLE_EDGE}
}

// Centred column of at most `max_w` in a lane, keeping `margin` on both sides.
chat_lane_column :: proc(lane_x, lane_w, max_w, min_w, margin: f32) -> (col_x, col_w: f32) {
	w := min(max(min_w, lane_w - 2.0 * margin), max_w)
	return lane_x + (lane_w - w) * 0.5, w
}

// 0 when the logo can hang left of the column, otherwise the indent that makes room for it: all of it
// at the narrowest margin.
chat_reply_inset :: proc(lane_x, col_x: f32) -> f32 {
	return REPLY_INSET * clamp((REPLY_GUTTER_FIT - (col_x - lane_x)) / (REPLY_GUTTER_FIT - CHAT_COL_MARGIN), 0, 1)
}

@(test)
test_chat_column_widths_and_gutter :: proc(t: ^testing.T) {
	Case :: struct {
		lane_w:      f32,
		col_w:       f32,
		inset:       f32,
	}
	cases := [?]Case{
		{2300, 640, 0},  // wide window: capped column, logo hangs
		{1700, 640, 0},
		{1200, 640, 0},
		{740, 640, 0},   // 50pt margins: still room for the gutter
		{716, 640, 13},  // 38pt margins: logo halfway inside
		{700, 636, 26},  // narrower than the column: 32pt margins
		{300, 260, 26},  // floor
	}
	for c in cases {
		x, w := chat_lane_column(100, c.lane_w, CHAT_COL_MAX, CHAT_COL_MIN, CHAT_COL_MARGIN)
		testing.expectf(t, w == c.col_w, "lane %v: column %v, want %v", c.lane_w, w, c.col_w)
		testing.expectf(t, abs((x - 100) - (100 + c.lane_w - (x + w))) < 0.01, "lane %v: column is centred", c.lane_w)
		testing.expectf(t, chat_reply_inset(100, x) == c.inset, "lane %v: inset %v, want %v", c.lane_w, chat_reply_inset(100, x), c.inset)
		// The logo (centre REPLY_GUTTER_DX left of the reply text, REPLY_LOGO_PT wide) never leaves the lane.
		logo_l := x + chat_reply_inset(100, x) - REPLY_GUTTER_DX - REPLY_LOGO_PT * 0.5
		testing.expectf(t, logo_l >= 100 + 8 || (c.lane_w <= 300 && logo_l >= 100), "lane %v: logo left %v inside lane", c.lane_w, logo_l)
	}
	// Split panes: each pane centres its own column.
	x, w := chat_lane_column(1000, 1100, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN)
	testing.expect_value(t, w, CHAT_COL_MAX)
	testing.expect_value(t, x, 1000 + 230)
	_, w = chat_lane_column(0, 400, CHAT_COL_MAX, CHAT_PANE_COL_MIN, CHAT_PANE_COL_MARGIN)
	testing.expect_value(t, w, f32(364))
}

@(test)
test_chat_column_rect_ignores_window_width :: proc(t: ^testing.T) {
	// The conversation column is the same at 1200, 1700 and 2300pt sheets; only its x moves.
	for sw in ([?]f32{1200, 1700, 2300}) {
		x, w, inset := chat_column_rect(Rect{0, 0, sw, 900}, false)
		testing.expect_value(t, w, CHAT_COL_MAX)
		testing.expect_value(t, inset, f32(0))
		testing.expect_value(t, x, (sw - CHAT_COL_MAX) * 0.5)
	}
	_, hw, _ := chat_column_rect(Rect{0, 0, 2300, 900}, true)
	testing.expect_value(t, hw, CHAT_HOME_COL_MAX)
	_, nw, ninset := chat_column_rect(Rect{0, 0, 600, 900}, false)
	testing.expect_value(t, nw, f32(536))
	testing.expect_value(t, ninset, REPLY_INSET)
}
