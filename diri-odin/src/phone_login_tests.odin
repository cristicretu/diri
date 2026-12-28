package diri

import "core:strings"
import "core:testing"

@(test)
test_phone_login_page_goes_to_who_typed :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	defer phone_login_forget_all()
	URL :: "https://claude.com/cai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A55606%2Fcallback&state=a"
	T0 :: i64(1_000_000)

	phone_login_typed("dt-login", T0)
	testing.expect(t, !phone_login_offer("dt-login", URL, T0), "no phone shows it")

	sub: Phone_Sub
	if !testing.expect(t, phone_sub_open(&sub, .Term, "dt-login")) do return
	defer phone_sub_close(&sub)
	testing.expect(t, !phone_login_offer("dt-login", URL, T0), "an app that doesn't open pages")
	phone_sub_takes_pages(&sub)
	testing.expect(t, !phone_login_offer("dt-other", URL, T0), "another terminal")
	testing.expect(t, !phone_login_offer("", URL, T0), "no terminal")
	testing.expect(t, !phone_login_offer("dt-login", URL, T0 + PHONE_LOGIN_TYPED_MS + 1), "typed too long ago")
	phone_login_typed("dt-login", T0)
	phone_login_typed_here("dt-login")
	testing.expect(t, !phone_login_offer("dt-login", URL, T0), "then typed at the Mac")
	phone_login_typed("dt-login", T0)
	testing.expect(t, phone_login_offer("dt-login", URL, T0 + 10))
	testing.expect(t, phone_login_offer("dt-login", "https://example.com/b", T0 + 10))

	sb := strings.builder_make(context.temp_allocator)
	sent: i64
	phone_login_frames(&sb, "dt-login", &sent, T0 + 20)
	out := strings.to_string(sb)
	testing.expect_value(t, strings.count(out, "event: open\n"), 2)
	testing.expect(t, strings.contains(out, URL), out)
	strings.builder_reset(&sb)
	phone_login_frames(&sb, "dt-login", &sent, T0 + 30)
	testing.expect_value(t, strings.builder_len(sb), 0) // each once on one stream
	again: i64
	phone_login_frames(&sb, "dt-other", &again, T0 + 30)
	testing.expect_value(t, strings.builder_len(sb), 0)
	phone_login_frames(&sb, "dt-login", &again, T0 + 30)
	testing.expect_value(t, again, sent) // a stream that reconnects gets them under the same numbers
	strings.builder_reset(&sb)
	old: i64
	phone_login_frames(&sb, "dt-login", &old, T0 + 20 + PHONE_LOGIN_KEEP_MS)
	testing.expect_value(t, strings.builder_len(sb), 0)
}

// The phone puts a link back together from the rows that carry on: on the screen and in the history.
@(test)
test_phone_rows_say_they_carry_on :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ts := term_session_create(10, 4, true)
	defer term_session_destroy(ts)
	term_feed(ts, transmute([]u8)string("0123456789ab\r\n0123456789\r\nabcdefghi jk\r\nend"), 0)
	g: Phone_Grid
	defer phone_grid_destroy(&g)
	phone_grid_capture(ts, &g, 0)
	h := Phone_History{before = 100, limit = 100}
	defer { delete(h.cells); delete(h.ends) }
	phone_history_copy(ts, &h)
	testing.expect_value(t, h.size, 2)
	sb := strings.builder_make(context.temp_allocator)
	phone_history_json(&sb, &h)
	testing.expect(t, strings.contains(strings.to_string(sb), `{"runs":[{"t":"0123456789","fg":null,"bg":null,"a":0}],"wrapped":true},{"runs":[{"t":"ab","fg":null,"bg":null,"a":0}],"wrapped":false}`), strings.to_string(sb))
	strings.builder_reset(&sb)
	phone_snapshot_json(&sb, &g, 0)
	out := strings.to_string(sb)
	testing.expect(t, strings.contains(out, `"0123456789","fg":null,"bg":null,"a":0}],"wrapped":false}`), out)
	testing.expect(t, strings.contains(out, `"abcdefghi ","fg":null,"bg":null,"a":0}],"wrapped":true}`), out) // the space at the edge is kept
}

@(test)
test_phone_login_ports_are_left_alone :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer phone_login_forget_all()
	T0 :: i64(1_000_000)
	phone_login_note("visit:https://a.example/auth?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A8085%2F&state=1", T0)
	phone_login_note("https://a.example/auth?from=http://localhost&redirect_uri=http://127.0.0.1:8086/cb", T0)
	phone_login_note("https://a.example/auth?redirect_uri=http%3a%2f%2flocalhost%3a8087", T0)
	for p in 8085 ..= 8087 do testing.expect(t, phone_login_waits(p, T0 + 10))
	testing.expect(t, !phone_login_waits(8085, T0 + PHONE_LOGIN_WAIT_MS + 1))
	// Servers, settings and nonsense are not sign-ins.
	phone_login_note("Local:http://localhost:5173/ API_URL=http://localhost:5174 ?x=http://localhost:99999 =http://localhost:5175 ?a=http://localhost ?b=https://localhost:5176", T0)
	phone_login_note("see https://nextjs.org/docs GET /api/auth/signin?callbackUrl=http%3A%2F%2Flocalhost%3A5173%2F 302\nhttp://localhost:3000/login?next=http://localhost:5174", T0)
	for p in 5173 ..= 5176 do testing.expect(t, !phone_login_waits(p, T0))
}
