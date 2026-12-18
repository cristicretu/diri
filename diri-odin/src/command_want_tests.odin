#+build darwin, linux
package diri

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// A chat reopened after a launch: the first "/name" on screen asks the daemon for the chat's list,
// once. Messages without one, and chats on other machines, ask for nothing.
@(test)
test_sent_command_asks_for_its_list :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // the app's lists
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	sv: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK, "socketpair") do return
	defer { posix.close(sv[0]); posix.close(sv[1]) }
	_ = posix.fcntl(sv[1], .SETFL, posix.O_Flags{.NONBLOCK})
	app := new(App_State)
	defer free(app)
	app.client.fd = i32(sv[0])

	read :: proc(fd: posix.FD) -> string {
		buf := make([]u8, 4096, context.temp_allocator)
		n := posix.read(fd, raw_data(buf), len(buf))
		return n > 0 ? string(buf[:n]) : ""
	}
	th := Store_Thread{model_id = "claude-opus-5-5", cwd = "/diri-test/cmd-want", group_idx = -1}
	m := Store_Message{from_user = true, text = "look at src/main and 1/2"}
	cmd_names_want(app, &th, &m)
	testing.expect_value(t, read(sv[1]), "")
	m.text = "please /code-review this"
	th.host = "forge"
	cmd_names_want(app, &th, &m)
	testing.expect_value(t, read(sv[1]), "")
	th.host = ""
	for _ in 0 ..< 3 do cmd_names_want(app, &th, &m) // three frames
	got := read(sv[1])
	testing.expect_value(t, strings.count(got, "commands_get"), 1)
	testing.expectf(t, strings.contains(got, `"agent":"claude","cwd":"/diri-test/cmd-want"`), "%q", got)
}
