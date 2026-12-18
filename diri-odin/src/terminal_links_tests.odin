package diri

import "core:fmt"
import "core:testing"

@(private = "file")
feed_pr :: proc(ts: ^Term_Session, i: int) {
	term_feed(ts, transmute([]u8)fmt.tprintf("\x1b]8;id=x%d;https://github.com/acme/app/pull/%d\x1b\\PR #%d\x1b]8;;\x1b\\\r\n", i, i, i), 0)
}

// Every "PR #N" row must open pull/N or nothing. Returns how many rows open, and the newest row
// that doesn't (0 = all do).
@(private = "file")
check_pr_rows :: proc(t: ^testing.T, ts: ^Term_Session) -> (opened, newest_dead: int) {
	rows := len(ts.sb_lines) + ts.primary.rows
	for r in 0 ..< rows {
		ts.scroll_offset = max(len(ts.sb_lines) - r, 0)
		window_row := r - (len(ts.sb_lines) - ts.scroll_offset)
		n := 0
		for c in term_row_cells_at_abs(ts, i64(r)) do if c.ch >= '0' && c.ch <= '9' do n = n * 10 + int(c.ch - '0')
		if n == 0 do continue
		url, ok := term_link_at_cell(ts, 1, window_row)
		if !ok {
			newest_dead = max(newest_dead, n)
			continue
		}
		testing.expect_value(t, url, fmt.tprintf("https://github.com/acme/app/pull/%d", n))
		opened += 1
	}
	ts.scroll_offset = 0
	return
}

@(test)
test_many_links_each_open_their_own :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	for i in 1 ..= 600 do feed_pr(ts, i)
	opened, dead := check_pr_rows(t, ts)
	testing.expect_value(t, opened, 600)
	testing.expect_value(t, dead, 0)
}

@(test)
test_link_table_overflow_never_opens_another_link :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	for i in 1 ..= 1900 do feed_pr(ts, i)
	opened, dead := check_pr_rows(t, ts)
	testing.expect(t, len(ts.hyperlinks) <= TERM_MAX_HYPERLINKS)
	testing.expect(t, opened >= TERM_LINKS_KEEP, "the newest links still open")
	testing.expect_value(t, dead, 1900 - opened) // only the oldest rows lost theirs
}

@(test)
test_links_redrawn_in_place_are_reclaimed :: proc(t: ^testing.T) {
	ts := term_session_create(80, 24)
	defer term_session_destroy(ts)
	feed_pr(ts, 7)
	for i in 1000 ..< 5000 { // a status line that keeps changing its link
		term_feed(ts, transmute([]u8)fmt.tprintf("\r\x1b]8;;https://e.com/%d\x07now\x1b]8;;\x07", i), 0)
	}
	url, ok := term_link_at_cell(ts, 1, 0)
	testing.expect(t, ok && url == "https://github.com/acme/app/pull/7", "a link still on screen survives")
	url, ok = term_link_at_cell(ts, 1, 1)
	testing.expect(t, ok && url == "https://e.com/4999", "the redrawn link is the latest one")
}

@(test)
test_snapshot_link_limits :: proc(t: ^testing.T) {
	a := term_session_create(80, 24)
	defer term_session_destroy(a)
	for i in 1 ..= 600 do feed_pr(a, i)
	for max_links in ([]int{DTERM_LINKS_COMPAT, TERM_MAX_HYPERLINKS}) {
		buf := make([dynamic]u8, context.temp_allocator)
		dterm_snapshot_encode(a, &buf, max_links)
		b := term_session_create(80, 24)
		defer term_session_destroy(b)
		testing.expect(t, dterm_snapshot_apply(b, buf[:]), "snapshot applies")
		testing.expect(t, len(b.hyperlinks) <= max_links)
		opened, dead := check_pr_rows(t, b)
		testing.expect_value(t, opened, min(600, max_links))
		testing.expect_value(t, dead, 600 - opened)
	}
	testing.expect_value(t, len(a.hyperlinks), 600) // encoding leaves the session alone
}
