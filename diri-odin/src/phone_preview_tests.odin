package diri

import "core:testing"

@(test)
test_preview_lsof_keeps_loopback_listeners :: proc(t: ^testing.T) {
	out := "p501\nn127.0.0.1:5173\nn[::1]:5173\np502\nn*:6006\np503\nn192.168.1.4:8080\np504\nn[::]:3000\nn127.0.0.1:3000\n"
	ls: [8]Preview_Listen
	n := preview_parse_lsof(out, ls[:])
	testing.expect_value(t, n, 3)
	testing.expect_value(t, ls[0], Preview_Listen{pid = 501, port = 5173, everywhere = false})
	testing.expect_value(t, ls[1], Preview_Listen{pid = 502, port = 6006, everywhere = true})
	testing.expect_value(t, ls[2], Preview_Listen{pid = 504, port = 3000, everywhere = true})
}

@(test)
test_preview_title_entities :: proc(t: ^testing.T) {
	testing.expect_value(t, preview_unescape("Harbor &amp; tide"), "Harbor & tide")
	testing.expect_value(t, preview_unescape("Docs\n   home"), "Docs home")
	testing.expect_value(t, preview_unescape("Plain"), "Plain")
}
