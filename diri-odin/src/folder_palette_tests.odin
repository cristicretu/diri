package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
folder_test_dir :: proc(name: string) -> string {
	base := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(base) == 0 do base = "/tmp"
	dir := fmt.tprintf("%s/diri-folders-%s-%d-%d", base, name, os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
folder_test_mkdirs :: proc(root: string, rels: []string) {
	for r in rels do _ = os.make_directory_all(fmt.tprintf("%s/%s", root, r))
}

@(private = "file")
folder_test_has :: proc(idx: ^Folder_Index, rel: string) -> (Folder_Entry, bool) {
	want := fmt.tprintf("%s/%s", idx.root, rel)
	for e in idx.entries do if folder_index_path(idx, e) == want do return e, true
	return {}, false
}

@(test)
test_folder_fuzzy_prefers_exact_prefix_and_short :: proc(t: ^testing.T) {
	exact, ok1 := folder_fuzzy("diri", "diri")
	prefix, ok2 := folder_fuzzy("diri", "dirijor")
	inner, ok3 := folder_fuzzy("diri", "old-dirijor-backup")
	scatter, ok4 := folder_fuzzy("dj", "dirijor")
	_, miss := folder_fuzzy("xyz", "dirijor")
	testing.expect(t, ok1 && ok2 && ok3 && ok4 && !miss)
	testing.expect(t, exact > prefix, "exact name beats prefix")
	testing.expect(t, prefix > inner, "prefix beats a match in the middle")
	testing.expect(t, inner > scatter, "contiguous beats scattered")
	hl: Folder_Hl
	_, _ = folder_fuzzy("JOR", "dirijor", &hl)
	testing.expect_value(t, hl.n, 1)
	testing.expect_value(t, hl.r[0], [2]u16{4, 7})
}

@(test)
test_folder_search_ranks_projects_recents_git_other :: proc(t: ^testing.T) {
	home := "/Users/u"
	idx: Folder_Index
	defer folder_index_destroy(&idx)
	idx.root = strings.clone(home)
	folder_index_add(&idx, home, 0, FOLDER_REPO_NONE, 0)
	folder_index_add(&idx, "/Users/u/code", 1, FOLDER_REPO_NONE, 0)
	folder_index_add(&idx, "/Users/u/code/api", 2, FOLDER_REPO_NONE, 0)                // other
	folder_index_add(&idx, "/Users/u/work/api", 2, FOLDER_REPO_NONE, FOLDER_FLAG_GIT)  // git
	folder_index_add(&idx, "/Users/u/a/b/c/d/api", 5, FOLDER_REPO_NONE, FOLDER_FLAG_GIT) // deep git
	folder_index_add(&idx, "/Users/u/fun/api", 2, FOLDER_REPO_NONE, FOLDER_FLAG_GIT)   // also a project: deduped
	pinned := []Folder_Pinned{
		{path = "/Users/u/fun/api", tier = .Project},
		{path = "/Users/u/old/api", tier = .Recent},
	}
	out: [FOLDER_MAX_RESULTS]Folder_Result
	n := folder_search(&idx, pinned, home, "api", out[:])
	testing.expect_value(t, n, 5)
	want := [?]string{"/Users/u/fun/api", "/Users/u/old/api", "/Users/u/work/api", "/Users/u/a/b/c/d/api", "/Users/u/code/api"}
	for w, i in want {
		if i < n do testing.expectf(t, folder_result_path(&out[i]) == w, "rank %d: got %s want %s", i, folder_result_path(&out[i]), w)
	}
	testing.expect_value(t, out[0].tier, Folder_Tier.Project)
	testing.expect_value(t, out[0].hl_n, 1)

	// Path tokens: "work api" needs both, the folder name match is highlighted.
	n = folder_search(&idx, pinned, home, "work api", out[:])
	testing.expect_value(t, n, 1)
	testing.expect(t, folder_result_path(&out[0]) == "/Users/u/work/api")

	// Empty query: projects then recents, in their own sections; the index is not listed.
	n = folder_search(&idx, pinned, home, "  ", out[:])
	testing.expect_value(t, n, 2)
	testing.expect_value(t, out[0].section, Cmd_Section.Folder_Projects)
	testing.expect_value(t, out[1].section, Cmd_Section.Folder_Recent)

	// Narrowing from the previous keystroke's matches gives the same ranking as a full scan.
	matched: [dynamic]u32
	defer delete(matched)
	_ = folder_search(&idx, pinned, home, "a", out[:], nil, false, &matched)
	testing.expect(t, len(matched) >= 3)
	cands := make([]u32, len(matched))
	defer delete(cands)
	copy(cands, matched[:])
	full: [FOLDER_MAX_RESULTS]Folder_Result
	nf := folder_search(&idx, pinned, home, "ap", full[:])
	nn := folder_search(&idx, pinned, home, "ap", out[:], cands, true)
	testing.expect_value(t, nn, nf)
	for i in 0 ..< min(nn, nf) do testing.expect(t, folder_result_path(&out[i]) == folder_result_path(&full[i]))

	// Scattered letters only match names, never whole paths.
	testing.expect_value(t, folder_search(&idx, nil, home, "wkap", out[:]), 0)

	buf: [256]u8
	testing.expect(t, folder_display_path("/Users/u/fun/api", home, buf[:]) == "~/fun/api")
	testing.expect(t, folder_display_path("/Volumes/x", home, buf[:]) == "/Volumes/x")
	testing.expect(t, folder_display_path("/Users/uu", home, buf[:]) == "/Users/uu")
}

@(test)
test_folder_walk_skip_rules :: proc(t: ^testing.T) {
	root := folder_test_dir("walk")
	defer os.remove_all(root)
	folder_test_mkdirs(root, {
		"code/repo/.git", "code/repo/src/deep/deeper", "code/repo/node_modules/pkg", "code/repo/target/debug",
		"Library/Caches/x", ".hidden/inner", ".config/nvim", "Pictures/Photos Library.photoslibrary/db",
		"Apps/Thing.app/Contents", "a/b/c/d/e/f/g", "plain/sub",
	})
	_ = os.write_entire_file(fmt.tprintf("%s/code/notadir", root), transmute([]u8)string("x"))
	idx: Folder_Index
	defer folder_index_destroy(&idx)
	folder_walk(root, &idx, max_depth = 4, repo_depth_cap = 2)

	repo, has_repo := folder_test_has(&idx, "code/repo")
	testing.expect(t, has_repo, "repo indexed")
	testing.expect(t, repo.flags & FOLDER_FLAG_GIT != 0, "repo marked as git")
	testing.expect(t, repo.repo_depth == FOLDER_REPO_NONE, "repo root itself is outside any parent repo")
	src, has_src := folder_test_has(&idx, "code/repo/src")
	testing.expect(t, has_src && src.flags & FOLDER_FLAG_GIT == 0)
	_, has_deep := folder_test_has(&idx, "code/repo/src/deep")
	testing.expect(t, has_deep, "two levels below a repo root are indexed")
	_, has_deeper := folder_test_has(&idx, "code/repo/src/deep/deeper")
	testing.expect(t, !has_deeper, "the repo depth cap stops at two levels")
	_, has_cfg := folder_test_has(&idx, ".config/nvim")
	testing.expect(t, has_cfg, ".config is an allowed hidden folder")
	_, has_plain := folder_test_has(&idx, "plain/sub")
	testing.expect(t, has_plain)
	_, has_d := folder_test_has(&idx, "a/b/c/d")
	_, has_e := folder_test_has(&idx, "a/b/c/d/e")
	testing.expect(t, has_d && !has_e, "max depth bounds the walk")
	for rel in ([]string{"code/repo/.git", "code/repo/node_modules", "code/repo/target", "Library", ".hidden", "Pictures/Photos Library.photoslibrary", "Apps/Thing.app", "code/notadir"}) {
		_, has := folder_test_has(&idx, rel)
		testing.expectf(t, !has, "%s must be skipped", rel)
	}

	// Persisted index round-trips flags and depths.
	path := fmt.tprintf("%s/index.tsv", root)
	idx.built_unix = 1234
	testing.expect(t, folder_index_save(&idx, path))
	back: Folder_Index
	defer folder_index_destroy(&back)
	testing.expect(t, folder_index_load(&back, path, root))
	testing.expect_value(t, len(back.entries), len(idx.entries))
	testing.expect_value(t, back.built_unix, i64(1234))
	r2, ok2 := folder_test_has(&back, "code/repo")
	testing.expect(t, ok2 && r2.flags & FOLDER_FLAG_GIT != 0 && r2.mask == repo.mask)
	other: Folder_Index
	defer folder_index_destroy(&other)
	testing.expect(t, !folder_index_load(&other, path, "/somewhere/else"), "an index for another home is ignored")
}

@(test)
test_folder_recents_persist_mru_dedupe_cap :: proc(t: ^testing.T) {
	dir := folder_test_dir("recents")
	defer os.remove_all(dir)
	st: Folder_Palette_State
	st.recents_path = fmt.tprintf("%s/folder-recents.txt", dir)
	defer {
		for r in st.recents do delete(r)
		delete(st.recents)
	}
	folder_recents_push(&st, "/a")
	folder_recents_push(&st, "/b/")
	folder_recents_push(&st, "/a")
	testing.expect_value(t, len(st.recents), 2)
	testing.expect(t, st.recents[0] == "/a" && st.recents[1] == "/b")
	for i in 0 ..< FOLDER_MAX_RECENTS + 5 do folder_recents_push(&st, fmt.tprintf("/x%d", i))
	testing.expect_value(t, len(st.recents), FOLDER_MAX_RECENTS)
	testing.expect(t, folder_recents_save(&st))

	st2: Folder_Palette_State
	st2.recents_path = st.recents_path
	defer {
		for r in st2.recents do delete(r)
		delete(st2.recents)
	}
	folder_recents_load(&st2)
	testing.expect_value(t, len(st2.recents), FOLDER_MAX_RECENTS)
	testing.expect(t, st2.recents[0] == fmt.tprintf("/x%d", FOLDER_MAX_RECENTS + 4))
}

@(test)
test_folder_enter_reuses_project_or_adds_one :: proc(t: ^testing.T) {
	dir := folder_test_dir("enter")
	defer os.remove_all(dir)
	saved := g_folders
	defer g_folders = saved
	g_folders = {}
	g_folders.recents_path = fmt.tprintf("%s/folder-recents.txt", dir)
	defer {
		for r in g_folders.recents do delete(r)
		delete(g_folders.recents)
	}

	app := new(App_State)
	defer free(app)
	app.active_agent = -1
	existing := fmt.tprintf("%s/existing", dir)
	fresh := fmt.tprintf("%s/fresh", dir)
	folder_test_mkdirs(dir, {"existing", "fresh"})
	app.group_count = 1
	g := &app.groups[0]
	g.path_len = copy(g.path_buf[:], existing)
	g.name_len = copy(g.name_buf[:], "existing")

	gi := folder_palette_open_path(app, fmt.tprintf("%s/", existing))
	testing.expect_value(t, gi, 0)
	testing.expect_value(t, app.group_count, 1)
	testing.expect_value(t, app.new_chat_group, 0)
	testing.expect_value(t, app.active_agent, -1)
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)

	gi = folder_palette_open_path(app, fresh)
	testing.expect_value(t, gi, 1)
	testing.expect_value(t, app.group_count, 2)
	testing.expect_value(t, app.new_chat_group, 1)
	testing.expect(t, string(app.groups[1].path_buf[:app.groups[1].path_len]) == fresh)
	testing.expect(t, string(app.groups[1].name_buf[:app.groups[1].name_len]) == "fresh")

	testing.expect(t, len(g_folders.recents) == 2 && g_folders.recents[0] == fresh, "Enter records the folder as most recent")
	testing.expect(t, os.exists(g_folders.recents_path), "recents are persisted")
}
