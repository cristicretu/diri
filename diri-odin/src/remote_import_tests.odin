package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:testing"

// Fake `ssh -G`: how this fixture's ~/.ssh/config resolves each target. "forge" and
// "cristi@forge" are one machine (User cristi in the config); "gpu" is another.
@(private = "file")
FAKE_SSH_G :: `#!/bin/sh
[ "$1" = "-G" ] || exit 2
case "$3" in
  forge|cristi@forge|cristi@Forge) printf 'user cristi\nhostname forge\nport 22\n' ;;
  gpu) printf 'user root\nhostname gpu.example\nport 2222\n' ;;
  *) exit 255 ;;
esac
`

@(test)
test_remote_import_skips_hosts_already_added_under_another_name :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir := fmt.tprintf("/tmp/drimp%d", posix.getpid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	ssh := fmt.tprintf("%s/ssh", dir)
	_ = os.write_entire_file(ssh, transmute([]u8)string(FAKE_SSH_G))
	posix.chmod(strings.clone_to_cstring(ssh, context.temp_allocator), posix.S_IRWXU)

	testing.expect_value(t, remote_ssh_identity("cristi@forge", ssh), "cristi@forge:22")
	testing.expect_value(t, remote_ssh_identity("gpu", ssh), "root@gpu.example:2222")
	testing.expect_value(t, remote_ssh_identity("unknown", ssh), "")
	testing.expect_value(t, remote_ssh_identity("-oProxyCommand=x", ssh), "") // never an option

	list :: proc(xs: ..string) -> [dynamic]string {
		out: [dynamic]string
		for x in xs do append(&out, strings.clone(x))
		return out
	}
	free_list :: proc(l: ^[dynamic]string) {
		for s in l do delete(s)
		delete(l^)
	}

	// The owner's case: "forge" added by hand, Diri 1.0 knew it as cristi@forge.
	a := list("cristi@forge", "gpu")
	remote_import_drop_known(&a, {"forge"}, ssh)
	testing.expect_value(t, len(a), 1)
	if len(a) == 1 do testing.expect_value(t, a[0], "gpu")
	free_list(&a)

	// Fresh install: both come over, and a repeat in 1.0's own list collapses.
	b := list("cristi@forge", "forge", "gpu")
	remote_import_drop_known(&b, nil, ssh)
	testing.expect_value(t, len(b), 2)
	if len(b) == 2 {
		testing.expect_value(t, b[0], "cristi@forge")
		testing.expect_value(t, b[1], "gpu")
	}
	free_list(&b)

	// Same name: dropped without asking ssh. Unresolvable names are kept (ssh may know them later).
	c := list("forge", "unknown")
	remote_import_drop_known(&c, {"forge"}, ssh)
	testing.expect_value(t, len(c), 1)
	if len(c) == 1 do testing.expect_value(t, c[0], "unknown")
	free_list(&c)
}

@(test)
test_remote_import_reads_diri1_hosts_file :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	home := fmt.tprintf("/tmp/drimph%d", posix.getpid())
	d1 := fmt.tprintf("%s/Library/Application Support/Dirijor", home)
	_ = os.make_directory_all(fmt.tprintf("%s/sessions", d1))
	defer os.remove_all(home)
	// Diri 1.0's real shape (one host, its id, display name, ssh target and default folder).
	_ = os.write_entire_file(fmt.tprintf("%s/hosts.json", d1), transmute([]u8)string(`{
  "hosts": [
    { "id": "forge", "name": "Forge", "ssh": "cristi@forge", "defaultCwd": "~/code" },
    { "id": "bad", "name": "Bad", "ssh": "x; rm -rf ~" }
  ]
}`))
	p := wl_plan_scan(home)
	defer wl_plan_destroy(&p)
	testing.expect(t, wl_plan_found(&p, .Diri1))
	testing.expect_value(t, len(p.diri1_hosts), 1)
	if len(p.diri1_hosts) == 1 do testing.expect_value(t, p.diri1_hosts[0], "cristi@forge")
}

@(test)
test_remote_chat_holders_are_not_terminal_rows :: proc(t: ^testing.T) {
	for p in Agent_Provider do testing.expect(t, remote_listed_is_chat(provider_name(p)))
	for k in Tui_Agent_Kind do testing.expectf(t, !remote_listed_is_chat(fmt.tprint(k)), "%v", k)
}
