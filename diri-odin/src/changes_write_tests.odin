package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

changes_test_action :: proc(t: ^testing.T, root, path: string, op: Diff_Git_Op, cancel := false, change_index := false) -> bool {
	s := changes_discover(root)
	defer changes_release(s)
	i := changes_find(s, path)
	if !testing.expectf(t, i >= 0,"%s missing: %v", path, s.issues[:]) do return false
	j := Changes_Write{snap = s, selected = i, op = op, message="Review only", cancelled = cancel}
	res, err := changes_preview(s, i, &j.version)
	defer diff_result_free(res)
	if !testing.expectf(t, res != nil,"preview %s: %v", path, err) do return false
	if change_index {
		_ = os.write_entire_file(fmt.tprintf("%s/api/extra", root),"keep me\n")
		_, _ = cp_git(fmt.tprintf("%s/api", root), {"add","--","extra"})
	}
	return changes_execute(&j)
}

@(test)
test_changes_write_isolation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	api, web := fmt.tprintf("%s/api", root), fmt.tprintf("%s/web", root)
	file := fmt.tprintf("%s/src/index.ts", api)
	target :: "api/src/index.ts"
	web_head, _ := cp_git(web, {"rev-parse","HEAD"})
	web_status, _ := cp_git(web, {"status","--porcelain"})
	testing.expect(t, !changes_test_action(t, root, target, .Commit),"empty index")
	testing.expect(t, !changes_test_action(t, root, target, .Stage_File, cancel = true),"switched while queued")
	testing.expect(t, changes_test_action(t, root, target, .Stage_File))
	cached, _ := cp_git(api, {"diff","--cached","--name-only"})
	testing.expect_value(t, cached,"src/index.ts")
	testing.expect(t, changes_test_action(t, root, target, .Unstage_File))
	cached, _ = cp_git(api, {"diff","--cached","--name-only"})
	testing.expect_value(t, cached,"")
	testing.expect(t, changes_test_action(t, root, target, .Discard_File))
	testing.expect_value(t, cp_test_read(file),"export const version = 1\n")
	_ = os.write_entire_file(file,"staged\n")
	testing.expect(t, changes_test_action(t, root, target, .Stage_File))
	_ = os.write_entire_file(file,"not staged\n")
	_ = os.write_entire_file(fmt.tprintf("%s/new.ts", api),"untracked\n")
	testing.expect(t, changes_test_action(t, root, target, .Commit))
	committed, _ := cp_git(api, {"show","HEAD:src/index.ts"})
	testing.expect_value(t, committed,"staged")
	testing.expect_value(t, cp_test_read(file),"not staged\n")
	remaining, _ := cp_git(api, {"status","--porcelain"})
	testing.expect(t, strings.contains(remaining,"?? new.ts") && strings.contains(remaining," M src/index.ts"), remaining)
	testing.expect(t, !changes_test_action(t, root, target, .Discard_File, change_index = true))
	testing.expect_value(t, cp_test_read(file),"not staged\n")
	testing.expect(t, changes_test_action(t, root,"api/new.ts", .Discard_File))
	testing.expect(t, !os.exists(fmt.tprintf("%s/new.ts", api)))
	_, _ = cp_git(api, {"config","user.email",""})
	_, _ = cp_git(api, {"config","user.name",""})
	testing.expect(t, !changes_test_action(t, root, target, .Commit))
	cached, _ = cp_git(api, {"diff","--cached","--name-only"})
	testing.expect_value(t, cached,"extra")
	head, _ := cp_git(web, {"rev-parse","HEAD"})
	status, _ := cp_git(web, {"status","--porcelain"})
	testing.expect_value(t, web_head, head)
	testing.expect_value(t, web_status, status)
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/src/index.ts", web)),"export const version = 'web'\n")
}

@(test)
test_changes_replacement_and_rename :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	api := fmt.tprintf("%s/api", root)
	_, _ = cp_git(api, {"restore","--","src/index.ts"})
	_, _ = cp_git(api, {"mv","src/index.ts","src/new.ts"})
	s := changes_discover(root)
	defer changes_release(s)
	i := changes_find(s,"api/src/index.ts")
	if !testing.expect(t, i >= 0 && s.files[i].project=="api/src/new.ts") do return
	j := Changes_Write{snap = s, selected = i, op = .Discard_File}
	res, _ := changes_preview(s, i, &j.version)
	defer diff_result_free(res)
	if !testing.expect(t, res != nil) do return
	_ = os.write_entire_file(fmt.tprintf("%s/src/index.ts", api),"replacement")
	testing.expect(t, !changes_execute(&j))
	testing.expect_value(t, cp_test_read(fmt.tprintf("%s/src/index.ts", api)),"replacement")
	_ = os.remove(fmt.tprintf("%s/src/index.ts", api))
	testing.expect(t, changes_test_action(t, root,"api/src/new.ts", .Unstage_File))
	testing.expect(t, os.rename(api, fmt.tprintf("%s/old", root)) == nil)
	testing.expect(t, os.rename(fmt.tprintf("%s/web", root), api) == nil)
	testing.expect(t, !changes_execute(&j))
}

// The commit button runs the person's hooks and signs like their own git commit.
@(test)
test_changes_commit_runs_hooks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	api := fmt.tprintf("%s/api", root)
	commit :: proc(t: ^testing.T, root: string) -> (ok: bool, why: string) {
		s := changes_discover(root)
		defer changes_release(s)
		j := Changes_Write{snap = s, selected = changes_find(s, "api/src/index.ts"), op = .Commit, message = "Review only"}
		res, _ := changes_preview(s, j.selected, &j.version)
		defer diff_result_free(res)
		ok = changes_execute(&j)
		why = strings.clone(j.error, context.temp_allocator)
		changes_own(&j.error, "")
		return
	}
	_, _ = cp_git(api, {"add", "src/index.ts"})
	hook := fmt.tprintf("%s/.git/hooks/pre-commit", api)
	_ = os.make_directory_all(fmt.tprintf("%s/.git/hooks", api))
	_ = os.write_entire_file(hook, "#!/usr/bin/env sh\necho 'lint: 2 problems' >&2\nexit 1\n")
	when ODIN_OS != .Windows do _ = os.chmod(hook, os.perm(0o755))
	ok, why := commit(t, root)
	testing.expect(t, !ok, "the hook refused it")
	testing.expect_value(t, why, "lint: 2 problems")
	_ = os.remove(hook)
	_, _ = cp_git(api, {"config", "commit.gpgsign", "true"})
	_, _ = cp_git(api, {"config", "gpg.program", fmt.tprintf("%s/no-such-gpg", root)})
	ok, why = commit(t, root)
	testing.expect(t, !ok && why != "", "no unsigned commit when signing is asked for")
	log, _ := cp_git(api, {"log", "--format=%s"})
	testing.expect_value(t, log, "initial")
	_, _ = cp_git(api, {"config", "commit.gpgsign", "false"})
	ok, _ = commit(t, root)
	testing.expect(t, ok)
}
