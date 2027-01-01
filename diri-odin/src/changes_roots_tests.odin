package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(test)
test_changes_paths :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for p in ([]string{"../api/x", "/api/x", "a/.git/HEAD", "a/./x", "C:/work/x", "api/../web/x", "web//x", "a/x\x00b", "api/"}) do testing.expect(t, !changes_relative(p), p)
	for p in ([]string{"a/-file", "b/src/index.ts", "api/*[a]", "web/中文 x"}) do testing.expect(t, changes_relative(p), p)
	testing.expect_value(t, changes_project_rel("/work","/work2/api/x"), "")
	testing.expect_value(t, changes_project_rel("/work","/work/b/x"), "b/x")
	testing.expect_value(t, changes_project_rel("/work","index.ts"), "")
	testing.expect(t, ftree_name_cmp("api2","api10") < 0)
	sb := strings.builder_make(context.temp_allocator)
	json_write_str(&sb, `C:\dev\work`)
	testing.expect_value(t, strings.to_string(sb), `"C:\\dev\\work"`)
	for i in 0 ..< 550 do strings.write_string(&sb, "/x")
	long := fmt.tprintf("/project%s", strings.to_string(sb)[len(`"C:\\dev\\work"`):])
	testing.expect_value(t, changes_project_rel(long, fmt.tprintf("%s/api/x", long)), "api/x")
	when ODIN_OS == .Windows {
		testing.expect_value(t, changes_project_rel("C:/dev/work", `c:\dev\WORK\web\x`),"web/x")
		testing.expect(t, !changes_local("//server/share") && !changes_local("C:/") && !changes_local("//?/C:/work"))
	} else {
		testing.expect(t, changes_relative(`web/a\b`))
	}
}

@(test)
test_changes_records :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	raw :: "# branch.oid (initial)\x00# branch.head main\x002 R. N... 1 1 1 a b R100 new x\x00old x\x00? sub/file\x00"
	r: Changes_Root
	files := make([dynamic]Changes_File, context.temp_allocator)
	testing.expect_value(t, changes_records(raw, &r, &files), .None)
	if !testing.expect_value(t, len(files), 2) do return
	testing.expect(t, r.unborn && r.staged && files[0].old == "old x" && files[1].rel == "sub/file")
	testing.expect_value(t, changes_merge(files[:],"R100\x00old x\x00new x\x00","0\t0\t\x00old x\x00new x\x00"), .None)
	for bad in ([]string{raw[:len(raw)-1], "# branch.oid invalid\x00", raw+"? ../outside\x00", raw+"\x00"}) {
		clear(&files)
		r = {}
		testing.expect(t, changes_records(bad, &r, &files) != .None)
	}
}

changes_fixture :: proc(t: ^testing.T) -> string {
	root := wtc_realpath(fmt.tprintf("%s/diri-changes-%d", TEST_TMP, os.get_pid()))
	wl_remove_tree(root)
	_ = os.make_directory_all(root)
	root = wtc_realpath(root)
	when ODIN_OS == .Windows do root = win_path_long(root)
	for name in ([]string{"web","api","shared"}) {
		dir := fmt.tprintf("%s/%s", root, name)
		_ = os.make_directory_all(fmt.tprintf("%s/src", dir))
		_, _ = cp_git(dir, {"init","-q","-b","main"})
		// Discard restores the exact LF bytes this fixture writes, even on Git for Windows.
		_, configured := cp_git(dir, {"config", "--local", "core.autocrlf", "false"})
		testing.expect(t, configured)
		_, _ = cp_git(dir, {"config","user.name","Ada"})
		_, _ = cp_git(dir, {"config","user.email","ada@example.com"})
		path := fmt.tprintf("%s/src/index.ts", dir)
		_ = os.write_entire_file(path, "export const version = 1\n")
		_, _ = cp_git(dir, {"add","src/index.ts"})
		_, ok := cp_git(dir, {"commit","-qm","initial"})
		testing.expect(t, ok)
		if name != "shared" do _ = os.write_entire_file(path, fmt.tprintf("export const version = '%s'\n", name))
	}
	return root
}

@(test)
test_changes_classify :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Outside the source checkout, so its .git cannot mask the fixture.
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	s := changes_discover(root, true)
	defer changes_release(s)
	testing.expect(t, s.kind == .Parent && len(s.roots) == 0)
	one := changes_discover(fmt.tprintf("%s/api/src", root))
	defer changes_release(one)
	testing.expect_value(t, one.kind, .Single)
	_ = os.make_directory_all(fmt.tprintf("%s/bad", root))
	_ = os.write_entire_file(fmt.tprintf("%s/bad/.git", root), "gitdir: ../api/.git\n")
	_, ok := cp_git(fmt.tprintf("%s/web", root), {"worktree","add","--detach","../linked"})
	testing.expect(t, ok)
	all := changes_discover(root)
	defer changes_release(all)
	testing.expectf(t, len(all.roots) == 4 && len(all.issues) == 1, "roots %d, issues %v", len(all.roots), all.issues[:])
}

// What git reports for one file must never hide the rest of its repository.
@(test)
test_changes_odd_states :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	find :: proc(s: ^Changes_Snapshot, path: string) -> ^Changes_File {
		for &f in s.files do if f.project == path do return &f
		return nil
	}
	Case :: enum {Touched, Kept, Moved_Rewritten, Renames_Off, Moved_Deleted, Shared}
	for c in Case {
		root := changes_fixture(t)
		defer wl_remove_tree(root)
		api := fmt.tprintf("%s/api", root)
		file := fmt.tprintf("%s/src/index.ts", api)
		_, _ = cp_git(api, {"restore", "--", "src/index.ts"})
		b := strings.builder_make(context.temp_allocator)
		for i in 0 ..< 40 do fmt.sbprintf(&b, "line %d of the original\n", i)
		_ = os.write_entire_file(fmt.tprintf("%s/big.ts", api), strings.to_string(b))
		_, _ = cp_git(api, {"add", "big.ts"})
		_, _ = cp_git(api, {"commit", "-qm", "big"})
		_ = os.write_entire_file(fmt.tprintf("%s/other.ts", api), "other\n")
		moved := fmt.tprintf("%s/moved.ts", api)
		repos := 3
		switch c {
		case .Touched:
			testing.expect(t, os.change_times(file, time.unix(1_700_000_000, 0), time.unix(1_700_000_000, 0)) == nil)
		case .Kept: _, _ = cp_git(api, {"rm", "--cached", "-q", "src/index.ts"})
		case .Moved_Rewritten:
			_, _ = cp_git(api, {"mv", "big.ts", "moved.ts"})
			strings.builder_reset(&b)
			for i in 0 ..< 40 do fmt.sbprintf(&b, "rewritten %d\n", i * 7)
			_ = os.write_entire_file(moved, strings.to_string(b))
		case .Renames_Off:
			_, _ = cp_git(api, {"mv", "big.ts", "moved.ts"})
			_, _ = cp_git(api, {"config", "status.renames", "false"})
		case .Moved_Deleted:
			_, _ = cp_git(api, {"mv", "big.ts", "moved.ts"})
			_ = os.remove(moved)
		case .Shared: _, _ = cp_git(root, {"clone", "-q", "--shared", "api", "twin"})
		}
		s := changes_discover(root)
		defer changes_release(s)
		testing.expectf(t, len(s.roots) == repos && len(s.issues) == (c == .Shared ? 1 : 0), "%v: %v", c, s.issues[:])
		testing.expectf(t, find(s, "api/other.ts") != nil, "%v hides the other change", c)
		f: ^Changes_File
		#partial switch c {
		case .Touched: testing.expect(t, find(s, "api/src/index.ts") == nil, "unchanged")
		case .Kept:
			f = find(s, "api/src/index.ts")
			testing.expect(t, f != nil && f.status == 'D' && f.problem == .Kept && len(s.files) == 3 && s.roots[0].staged)
		case .Moved_Rewritten:
			old := find(s, "api/big.ts")
			f = find(s, "api/moved.ts")
			testing.expect(t, f != nil && old != nil && f.status == 'A' && old.status == 'D')
		case .Renames_Off:
			f = find(s, "api/moved.ts")
			testing.expect(t, f != nil && f.status == 'R' && f.old == "big.ts")
		case .Shared:
			testing.expect(t, len(s.issues) == 1 && s.issues[0].reason == .Shared)
		}
		for &file, i in s.files {
			if file.problem != .None do continue
			v: Changes_Selection
			res, e := changes_preview(s, i, &v)
			testing.expectf(t, res != nil, "%v %s: %v", c, file.project, e)
			diff_result_free(res)
		}
	}
}

// A repository that is not a plain folder on this disk still has its branch on the card.
@(test)
test_changes_card_keeps_repositories :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		root := strings.clone(changes_fixture(t))
		defer {wl_remove_tree(root); delete(root)}
		api, link := fmt.aprintf("%s/api", root), fmt.aprintf("%s-link", root)
		defer {delete(api); delete(link)}
		_ = os.remove(link)
		if !testing.expect(t, os.symlink(api, link) == nil) do return
		defer os.remove(link)
		defer changes_own(&g_bg_ws_cwd, "")
		for p in ([2]string{api, link}) {
			changes_own(&g_bg_ws_cwd, p)
			g_bg_ws_project = true
			bg_ws_inspect_work(nil) // frees the temporary memory
			r := &g_bg_ws_result
			testing.expect(t, r.is_git_repo && string(r.branch_buf[:r.branch_len]) == "main" && r.changed_files == 1 && r.changes == .Single, p)
		}
		changes_own(&g_bg_ws_cwd, root)
		bg_ws_inspect_work(nil)
		testing.expect(t, !g_bg_ws_result.is_git_repo && g_bg_ws_result.changes == .Parent)
		g_bg_ws_project = false
	}
}

@(test)
test_changes_read_only :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	api := fmt.tprintf("%s/api", root)
	_ = os.write_entire_file(fmt.tprintf("%s/-[x]", api),"untracked\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.git/info/exclude", api),"ignored\n")
	_ = os.write_entire_file(fmt.tprintf("%s/ignored", api),"hidden")
	idx := fmt.tprintf("%s/.git/index", api)
	before, _ := changes_info(idx)
	s := changes_discover(root)
	defer changes_release(s)
	if !testing.expectf(t, len(s.files) == 3 && len(s.roots) == 3, "kind %v, issues %v, files %d", s.kind, s.issues[:], len(s.files)) do return
	for &f, i in s.files {
		v: Changes_Selection
		res, e := changes_preview(s, i, &v)
		testing.expectf(t, res != nil && e == .None,"%s: %v", f.project, e)
		if res == nil do continue
		testing.expect_value(t, diff_file_display_path(&res.patch.files[0]), f.project)
		diff_result_free(res)
	}
	after, _ := changes_info(idx)
	testing.expect_value(t, changes_version(before), changes_version(after))
	_, _ = cp_git(api, {"add","src/index.ts"})
	_ = os.write_entire_file(fmt.tprintf("%s/src/index.ts", api),"export const version = 1\n")
	offset := changes_discover(root)
	defer changes_release(offset)
	testing.expectf(t, len(offset.files) > 0 && offset.files[0].problem == .Offset, "%v %v", offset.files[:], offset.issues[:])
}

@(test)
test_changes_comments :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-changes-comments-%d", TEST_TMP, os.get_pid())
	_ = os.make_directory_all(dir)
	defer wl_remove_tree(dir)
	s := Diff_Comment_Store{dir = dir}
	defer {diff_comments_clear(&s); delete(s.comments)}
	kb: [192]u8
	key := diff_comments_key("t-1559","/work", kb[:])
	diff_comments_load(&s, key)
	diff_comments_add(&s,"src/index.ts", DIFF_SIDE_NEW, 1, 1,"legacy","")
	s.project = true
	diff_comments_add(&s,"api/src/index.ts", DIFF_SIDE_NEW, 1, 1,"server","")
	diff_comments_add(&s,"web/src/index.ts", DIFF_SIDE_NEW, 1, 1,"client","")
	diff_comments_clear(&s)
	diff_comments_load(&s, key)
	text := diff_comments_prompt(&s,"Uncommitted")
	testing.expect(t, strings.contains(text,"api/src/index.ts:1") && strings.contains(text,"web/src/index.ts:1") && !strings.contains(text,"legacy"), text)
	diff_comments_remove(&s, 1)
	testing.expect_value(t, diff_comments_unsent(&s), 1)
	diff_comments_mark_sent(&s)
	testing.expect_value(t, diff_comments_unsent(&s), 0)
	s.project = false
	testing.expect_value(t, diff_comments_unsent(&s), 1)
}

@(test)
test_changes_limits_and_filters :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	api := fmt.tprintf("%s/api", root)
	_, _ = cp_git(api, {"config","filter.example.clean","false"})
	_, _ = cp_git(api, {"config","filter.example.required","true"})
	_ = os.write_entire_file(fmt.tprintf("%s/.gitattributes", api),"*.ts filter=example\n")
	_ = os.write_entire_file(fmt.tprintf("%s/blob", api),"x\x00y")
	_ = os.write_entire_file(fmt.tprintf("%s/empty", api),"")
	s := changes_discover(root)
	defer changes_release(s)
	i := changes_find(s,"api/src/index.ts")
	testing.expectf(t, i >= 0 && s.files[i].problem == .Untrusted,"%v", s.issues[:])
	testing.expect(t, changes_find(s,"web/src/index.ts") >= 0)
	v: Changes_Selection
	if j := changes_find(s,"api/blob"); testing.expect(t, j >= 0) {
		r, e := changes_preview(s, j, &v)
		testing.expect(t, r == nil && e == .Binary)
		diff_result_free(r)
	}
	if j := changes_find(s,"api/empty"); testing.expect(t, j >= 0) {
		r, e := changes_preview(s, j, &v)
		testing.expect(t, r != nil && e == .None)
		diff_result_free(r)
	}
	g := Changes_Git{cwd = api, deadline = dterm_now_ms()-1}
	_ = changes_git(&g, {"version"})
	testing.expect_value(t, g.err, .Timeout)
	g = {cwd = api, deadline = dterm_now_ms()+2000}
	_ = changes_git(&g, {"version"}, 3)
	testing.expect_value(t, g.err, .Output_Limit)
	for n in 0 ..< 258 do _ = os.write_entire_file(fmt.tprintf("%s/item-%d", root, n),"")
	bounded := changes_discover(root, true)
	defer changes_release(bounded)
	testing.expect(t, len(bounded.issues) > 0 && bounded.issues[0].reason == .Entry_Limit)
}

@(test)
test_changes_long_project :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 160 do strings.write_string(&b,"/project")
	p := strings.to_string(b)
	a, b2 := fmt.tprintf("%s/api", p), fmt.tprintf("%s/web", p)
	ga := add_or_select_project_folder(app, a,"api")
	gb := add_or_select_project_folder(app, b2,"web")
	defer for &g in app.groups[:app.group_count] do changes_own(&g.long_path,"")
	testing.expect(t, ga != gb && add_or_select_project_folder(app, a,"api") == ga)
	testing.expect_value(t, sidebar_group_path(&app.groups[ga]), a)
	testing.expect_value(t, sidebar_group_path(&app.groups[gb]), b2)
}

@(test)
test_changes_symlinks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := changes_fixture(t)
	defer wl_remove_tree(root)
	other := fmt.tprintf("%s/web", root)
	link := fmt.tprintf("%s/api/link", root)
	if os.symlink(other, link) != nil do return
	defer os.remove(link)
	_, ok := changes_file_version(fmt.tprintf("%s/api", root),"link/src/index.ts")
	testing.expect(t, !ok)
	_, ok = changes_file_version(fmt.tprintf("%s/api", root),"link")
	testing.expect(t, !ok)
	_, ok = changes_identity(link)
	testing.expect(t, !ok)
}
