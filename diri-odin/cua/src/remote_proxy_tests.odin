package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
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
	// Already-wrapped remote surface must NOT be double-prefixed!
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

@(test)
test_remote_cua_fake_ssh_proxy_roundtrip :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/diri-cua-rproxy-test-%d", i32(posix.getpid()))
	_ = os.remove_all(root)
	_ = os.make_directory(root)
	defer {
		remote_cua_shutdown_all()
		g_remote_cua_ssh_bin = ""
		g_remote_cua_dist_dir = ""
		_ = os.remove_all(root)
	}

	// Create fake artifact + manifest.tsv
	art_path := fmt.tprintf("%s/diri-cua-linux-amd64", root)
	_ = os.write_entire_file(art_path, transmute([]u8)string("FAKEBIN"))
	manifest := "linux-amd64\tfakebid1234567890\tdeadbeef\tdiri-cua-linux-amd64\n"
	_ = os.write_entire_file(fmt.tprintf("%s/manifest.tsv", root), transmute([]u8)manifest)

	// Fake `ssh` executable handling probe (`READY=...`) and persistent MCP stdio loop.
	fake_ssh := fmt.tprintf("%s/fake-ssh.sh", root)
	script := `#!/bin/sh
# Last argument is the remote command
cmd=""
for a in "$@"; do cmd="$a"; done
case "$cmd" in
  *"uname -sm"*)
    printf 'PLAT=Linux x86_64\nREADY=/home/test/.diri-odin/cua/bin/diri-cua-fakebid1234567890\n'
    exit 0
    ;;
  *" mcp"*)
    echo "Welcome noisy MOTD banner"
    while IFS= read -r line; do
      case "$line" in
        *'"initialize"'*)
          printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"fake-remote"}}}\n'
          ;;
        *'"cua_open"'*)
          printf '{"jsonrpc":"2.0","id":2,"result":{"isError":false,"content":[{"type":"text","text":"[tab:FAKE99] Forge App | http://127.0.0.1:3000/\\n@e1 button \\"Go\\""}]}}\n'
          ;;
        *'"cua_act"'*)
          printf '{"jsonrpc":"2.0","id":3,"result":{"isError":false,"content":[{"type":"text","text":"1/1 steps in 12 ms\\n[tab:FAKE99] changed"}]}}\n'
          ;;
        *'"cua_close"'*)
          printf '{"jsonrpc":"2.0","id":4,"result":{"isError":false,"content":[{"type":"text","text":"{\\"closed\\":true,\\"surface\\":\\"tab:FAKE99\\"}"}]}}\n'
          ;;
      esac
    done
    exit 0
    ;;
esac
exit 1
`
	_ = os.write_entire_file(fake_ssh, transmute([]u8)script)
	_ = posix.chmod(strings.clone_to_cstring(fake_ssh, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})

	g_remote_cua_ssh_bin = fake_ssh
	g_remote_cua_dist_dir = root

	reg: Surface_Registry
	sm: Session_Manager
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	defer registry_destroy(&reg)
	defer session_manager_destroy(&sm)
	ctx := Mcp_Context{reg = &reg, sm = &sm}
	defer delete(ctx.last_surface)

	// 1. cua_open with host:"forge" -> wraps surface to r:forge:tab:FAKE99 & sets last_surface!
	v1, _ := json.parse(transmute([]u8)string(`{"url":"http://127.0.0.1:3000/","host":"forge"}`), allocator = context.temp_allocator)
	p1, e1 := mcp_dispatch_tool(&ctx, "cua_open", v1.(json.Object), context.temp_allocator)
	testing.expect(t, !e1, p1)
	testing.expect(t, strings.contains(p1, "[r:forge:tab:FAKE99]"), p1)
	testing.expect_value(t, ctx.last_surface, "r:forge:tab:FAKE99")

	// 2. cua_act omitting surface & host -> routes automatically via last_surface to forge!
	v2, _ := json.parse(transmute([]u8)string(`{"actions":[{"op":"click","role":"button","name":"Go"}]}`), allocator = context.temp_allocator)
	p2, e2 := mcp_dispatch_tool(&ctx, "cua_act", v2.(json.Object), context.temp_allocator)
	testing.expect(t, !e2, p2)
	testing.expect(t, strings.contains(p2, "[r:forge:tab:FAKE99] changed"), p2)

	// 3. cua_close with r:forge:tab:FAKE99 -> routes to forge & clears last_surface!
	v3, _ := json.parse(transmute([]u8)string(`{"surface":"r:forge:tab:FAKE99"}`), allocator = context.temp_allocator)
	p3, e3 := mcp_dispatch_tool(&ctx, "cua_close", v3.(json.Object), context.temp_allocator)
	testing.expect(t, !e3, p3)
	testing.expect(t, strings.contains(p3, `"r:forge:tab:FAKE99"`), p3)
	testing.expect_value(t, ctx.last_surface, "")
}
