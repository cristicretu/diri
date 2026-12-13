#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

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

	art_path := fmt.tprintf("%s/diri-cua-linux-amd64", root)
	_ = os.write_entire_file(art_path, transmute([]u8)string("FAKEBIN"))
	manifest := "linux-amd64\tfakebid1234567890\tdeadbeef\tdiri-cua-linux-amd64\n"
	_ = os.write_entire_file(fmt.tprintf("%s/manifest.tsv", root), transmute([]u8)manifest)

	fake_ssh := fmt.tprintf("%s/fake-ssh.sh", root)
	script := `#!/bin/sh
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

	v1, _ := json.parse(transmute([]u8)string(`{"url":"http://127.0.0.1:3000/","host":"forge"}`), allocator = context.temp_allocator)
	p1, e1 := mcp_dispatch_tool(&ctx, "cua_open", v1.(json.Object), context.temp_allocator)
	testing.expect(t, !e1, p1)
	testing.expect(t, strings.contains(p1, "[r:forge:tab:FAKE99]"), p1)
	testing.expect_value(t, ctx.last_surface, "r:forge:tab:FAKE99")

	v2, _ := json.parse(transmute([]u8)string(`{"actions":[{"op":"click","role":"button","name":"Go"}]}`), allocator = context.temp_allocator)
	p2, e2 := mcp_dispatch_tool(&ctx, "cua_act", v2.(json.Object), context.temp_allocator)
	testing.expect(t, !e2, p2)
	testing.expect(t, strings.contains(p2, "[r:forge:tab:FAKE99] changed"), p2)

	v3, _ := json.parse(transmute([]u8)string(`{"surface":"r:forge:tab:FAKE99"}`), allocator = context.temp_allocator)
	p3, e3 := mcp_dispatch_tool(&ctx, "cua_close", v3.(json.Object), context.temp_allocator)
	testing.expect(t, !e3, p3)
	testing.expect(t, strings.contains(p3, `"r:forge:tab:FAKE99"`), p3)
	testing.expect_value(t, ctx.last_surface, "")
}
