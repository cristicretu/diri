package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
cm_repo :: proc(dir: string, branches: ..string) {
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/heads", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/HEAD", dir), transmute([]u8)string("ref: refs/heads/main\n"))
	for b in branches do _ = os.write_entire_file(fmt.tprintf("%s/.git/refs/heads/%s", dir, b), transmute([]u8)string("deadbeef\n"))
}

@(private = "file")
cm_pick :: proc(c: ^Checkout_State, name: string) {
	for b, i in c.branches do if b == name {
		checkout_choose(c, i + 1)
		return
	}
}

// The branch last picked in a project is what the next session there starts from: after visiting
// another project, after a relaunch, and until another one is picked.
@(test)
test_checkout_remembers_choice_per_project :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := fmt.tprintf("/tmp/diri-checkout-memory-%d", time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(tmp)
	a, b := fmt.tprintf("%s/a", tmp), fmt.tprintf("%s/b", tmp)
	cm_repo(a, "main", "dev", "old")
	cm_repo(b, "main", "dev")

	c: Checkout_State
	defer checkout_destroy(&c)
	checkout_sync_for_path(&c, a)
	cm_pick(&c, "dev")
	testing.expect_value(t, c.mode, Checkout_Mode.New_Worktree)
	checkout_sync_for_path(&c, b)
	checkout_choose(&c, 0)
	testing.expect_value(t, checkout_selected_branch(&c), "main")
	checkout_sync_for_path(&c, a)
	testing.expect_value(t, c.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&c), "dev")

	// Working in the folder itself is remembered too.
	checkout_choose(&c, 0)
	checkout_sync_for_path(&c, b)
	checkout_sync_for_path(&c, a)
	testing.expect_value(t, c.mode, Checkout_Mode.Local)
	cm_pick(&c, "old")

	// Relaunch.
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1`)
	checkout_write_json(&c, &sb)
	strings.write_byte(&sb, '}')
	root, err := json.parse(sb.buf[:], allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	d: Checkout_State
	defer checkout_destroy(&d)
	checkout_sync_for_path(&d, a) // home loads its project before layout.json is read
	testing.expect_value(t, d.mode, Checkout_Mode.Local)
	checkout_read_json(&d, root.(json.Object))
	testing.expect_value(t, d.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&d), "old")
	checkout_sync_for_path(&d, b)
	testing.expect_value(t, d.mode, Checkout_Mode.Local)

	// The branch was deleted: the default one, not a worktree that fails to start.
	_ = os.remove(fmt.tprintf("%s/.git/refs/heads/old", a))
	checkout_sync_for_path(&d, a)
	testing.expect_value(t, d.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&d), "main")
}

// Real repository: git's branch order landing after the pill showed keeps the remembered branch.
@(test)
test_checkout_remembered_survives_git_order :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tmp := fmt.tprintf("/tmp/diri-checkout-memory-git-%d", time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(tmp)
	run :: proc(args: ..string) -> bool {
		state, _, _, err := proc_exec(os.Process_Desc{command = args}, context.temp_allocator)
		return err == nil && state.exited && state.exit_code == 0
	}
	if !testing.expect(t, run("git", "init", "-q", "-b", "main", tmp)) do return
	if !testing.expect(t, run("git", "-C", tmp, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "one")) do return
	for i in 0 ..< 30 do if !testing.expect(t, run("git", "-C", tmp, "branch", fmt.tprintf("b-%02d", i))) do return

	c: Checkout_State
	defer checkout_destroy(&c)
	checkout_sync_for_path(&c, tmp)
	testing.expect_value(t, len(c.branches), 31) // all of them, not the first ten
	cm_pick(&c, "b-27")
	checkout_sync_for_path(&c, "/nonexistent")
	checkout_sync_for_path(&c, tmp)
	testing.expect_value(t, checkout_selected_branch(&c), "b-27")
	testing.expect(t, checkout_refine_now_for_test(&c), "refined")
	testing.expect_value(t, c.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&c), "b-27")
	testing.expect_value(t, checkout_branch_at(&c, 1), "b-27") // after the current branch, in reach without searching
}
