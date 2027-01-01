package diri

import "core:os"
import "core:testing"

// Keep this out of proc_exec.odin: Windows skips files with shell fixtures.
// A second wait must find no child, including in the Windows Job table.
@(test)
test_proc_exec_reaps_timed_commands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for limit in ([2]int{0, 3}) {
		st, _, _, err := proc_exec({command = {checkpoint_git_bin(), "--version"}}, context.temp_allocator, 5000, {limit, 0})
		if limit == 0 do testing.expect(t, err == nil && st.exit_code == 0)
		else do testing.expect(t, err == .Short_Buffer)
		if !testing.expect(t, st.exited && st.pid > 0) do return
		testing.expect_value(t, diri_proc_wait_nonblock(i32(st.pid), nil), i32(-1))
	}
}
