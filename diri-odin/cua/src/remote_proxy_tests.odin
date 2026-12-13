package cua

import "core:strings"
import "core:testing"

@(test)
test_remote_cua_host_validation :: proc(t: ^testing.T) {
	testing.expect(t, remote_cua_valid_host("forge"))
	testing.expect(t, remote_cua_valid_host("cristi@forge.tail448b12.ts.net"))
	testing.expect(t, remote_cua_valid_host("gpu-box_01:2222"))

	testing.expect(t, !remote_cua_valid_host(""))
	testing.expect(t, !remote_cua_valid_host("-oProxyCommand=evil"))
	testing.expect(t, !remote_cua_valid_host("forge; rm -rf /"))
	testing.expect(t, !remote_cua_valid_host("forge $(whoami)"))
	testing.expect(t, !remote_cua_valid_host("forge`id`"))
	testing.expect(t, !remote_cua_valid_host("host with spaces"))
}

@(test)
test_remote_cua_surface_wrap_and_rewrite :: proc(t: ^testing.T) {
	h, inner, is_r := remote_cua_parse_surface("r:forge:tab:ABC123")
	testing.expect(t, is_r)
	testing.expect_value(t, h, "forge")
	testing.expect_value(t, inner, "tab:ABC123")

	_, _, not_r := remote_cua_parse_surface("tab:LOCAL1")
	testing.expect(t, !not_r)

	_, _, bad_h := remote_cua_parse_surface("r:-evil:tab:1")
	testing.expect(t, !bad_h)

	raw := "[tab:ABC123] PulseOps | http://127.0.0.1:3000/\n{\"id\":\"win:991\",\"other\":\"r:forge:tab:ALREADY\"}"
	rewritten, first := remote_cua_rewrite_surfaces("forge", raw, context.temp_allocator)
	testing.expect_value(t, first, "r:forge:tab:ABC123")
	testing.expect(t, strings.contains(rewritten, "[r:forge:tab:ABC123]"), rewritten)
	testing.expect(t, strings.contains(rewritten, `"id":"r:forge:win:991"`), rewritten)
	testing.expect(t, strings.contains(rewritten, `"r:forge:tab:ALREADY"`), rewritten)
	testing.expect(t, !strings.contains(rewritten, "r:forge:r:forge:"), rewritten)
}

@(test)
test_remote_cua_platform_parsing :: proc(t: ^testing.T) {
	p1, ok1 := remote_cua_parse_platform("Linux x86_64")
	testing.expect(t, ok1 && p1 == "linux-amd64")

	p2, ok2 := remote_cua_parse_platform("Linux aarch64")
	testing.expect(t, ok2 && p2 == "linux-arm64")

	p3, ok3 := remote_cua_parse_platform("Darwin arm64")
	testing.expect(t, ok3 && p3 == "darwin-arm64")

	_, ok4 := remote_cua_parse_platform("Darwin x86_64")
	testing.expect(t, !ok4, "macOS x86_64 is not a supported Remote Helper target")

	_, ok5 := remote_cua_parse_platform("FreeBSD amd64")
	testing.expect(t, !ok5)
}
