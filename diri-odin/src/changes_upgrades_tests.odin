package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ── 1. Diff Find tests ──────────────────────────────────────────────────────

@(private = "file")
DF_TEST_PATCH :: `diff --git a/src/alpha.odin b/src/alpha.odin
index 1111111..2222222 100644
--- a/src/alpha.odin
+++ b/src/alpha.odin
@@ -1,3 +1,4 @@
 package demo
-token_old := 1
+Token_New := 2
+other := 3
 diff_keep := 4
diff --git a/src/beta.odin b/src/beta.odin
index 3333333..4444444 100644
--- a/src/beta.odin
+++ b/src/beta.odin
@@ -1,2 +1,3 @@
 package demo
+use_TOKEN := true
+done := false
`

@(test)
test_diff_find_multifile_wrap_and_auto_unfold :: proc(t: ^testing.T) {
	p := diff_parse_patch(DF_TEST_PATCH)
	diff_enrich(&p, nil)
	r := Diff_Result{patch = p, serial = 42}
	v: Diff_View
	v.res = &r
	v.body_r = Rect{0, 0, 800, 400}
	df: Diff_Find
	defer {
		delete(v.rows)
		delete(v.row_y)
		delete(v.file_row)
		delete(v.gaps)
		delete(v.expand)
		delete(v.collapsed)
		delete(v.edit_snip)
		delete(df.hits)
		diff_patch_destroy(&r.patch)
	}

	// Collapse the second file before searching.
	v.collapsed[dv_key(&v, "src/beta.odin")] = true
	diff_view_build_rows(&v, 800)
	testing.expect(t, v.collapsed[dv_key(&v, "src/beta.odin")], "beta starts collapsed")

	// Open find and type mixed-case query: matches across BOTH files (including collapsed beta).
	diff_find_open(&df, &v)
	_ = field_append_text(&df.field, "token", false)
	diff_find_refresh(&df, &v)

	testing.expect_value(t, len(df.hits), 3) // token_old, Token_New, use_TOKEN
	testing.expect_value(t, df.cur, 0)
	testing.expect_value(t, df.hits[0].file, i32(0))
	testing.expect_value(t, df.hits[1].file, i32(0))
	testing.expect_value(t, df.hits[2].file, i32(1))

	// Enter -> hit 1 (still alpha).
	diff_find_go(&df, &v, 1)
	testing.expect_value(t, df.cur, 1)
	testing.expect(t, v.collapsed[dv_key(&v, "src/beta.odin")], "beta stays collapsed until navigated to")

	// Enter -> hit 2 (inside collapsed beta) MUST auto-unfold beta.odin.
	diff_find_go(&df, &v, 1)
	testing.expect_value(t, df.cur, 2)
	testing.expect(t, !v.collapsed[dv_key(&v, "src/beta.odin")], "navigating to match inside collapsed file unfolds it")

	// Enter -> wraps around to hit 0.
	diff_find_go(&df, &v, 1)
	testing.expect_value(t, df.cur, 0)

	// ⇧Enter -> wraps backward to hit 2.
	diff_find_go(&df, &v, -1)
	testing.expect_value(t, df.cur, 2)

	// Works in Split layout too.
	v.layout = .Split
	v.collapsed[dv_key(&v, "src/beta.odin")] = true
	diff_view_build_rows(&v, 800)
	diff_find_reveal(&df, &v)
	testing.expect(t, !v.collapsed[dv_key(&v, "src/beta.odin")], "split layout reveal also unfolds collapsed file")
}

// ── 2. Commits log parsing & diff selection tests ───────────────────────────

@(test)
test_diff_commits_parse_and_real_repo :: proc(t: ^testing.T) {
	// Empty repo output parses cleanly to 0 commits.
	raw0, cs0 := diff_commits_parse("")
	defer { delete(raw0); delete(cs0) }
	testing.expect_value(t, len(cs0), 0)

	// Multi-commit log with special characters in subjects, unicode, and 0-file merge commit.
	sample := strings.concatenate({
		"\x1eaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\x1faaaaaaa\x1ffix(ui): handle \"quotes\" | pipes & $(vars) — café\x1fJane Doe\x1f2 hours ago\n",
		" 3 files changed, 42 insertions(+), 7 deletions(-)\n",
		"\x1ebbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\x1fbbbbbbb\x1fMerge branch 'main'\x1fBob\x1f1 day ago\n",
		"\x1ecccccccccccccccccccccccccccccccccccccccc\x1fccccccc\x1finitial commit\x1fAlice\x1f3 days ago\n",
		" 1 file changed, 10 insertions(+)\n",
	}, context.temp_allocator)
	raw, cs := diff_commits_parse(sample)
	defer { delete(raw); delete(cs) }
	testing.expect_value(t, len(cs), 3)
	if len(cs) == 3 {
		testing.expect_value(t, cs[0].short_hash, "aaaaaaa")
		testing.expect_value(t, cs[0].subject, `fix(ui): handle "quotes" | pipes & $(vars) — café`)
		testing.expect_value(t, cs[0].author, "Jane Doe")
		testing.expect_value(t, cs[0].rel_date, "2 hours ago")
		testing.expect_value(t, cs[0].files_n, 3)
		testing.expect_value(t, cs[0].additions, 42)
		testing.expect_value(t, cs[0].deletions, 7)

		testing.expect_value(t, cs[1].short_hash, "bbbbbbb")
		testing.expect_value(t, cs[1].files_n, 0)

		testing.expect_value(t, cs[2].short_hash, "ccccccc")
		testing.expect_value(t, cs[2].files_n, 1)
		testing.expect_value(t, cs[2].additions, 10)
	}

	// Real scratch repo: 2 commits, inspect both HEAD and root commit diffs.
	repo := cp_test_make_repo("commits")
	if len(repo) == 0 {
		testing.expect(t, false, "git repo setup failed")
		return
	}
	defer os.remove_all(repo)
	_ = os.write_entire_file(fmt.tprintf("%s/second.odin", repo), transmute([]u8)string("package p\n\nx := 1\n"))
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"-c", "user.name=Dev", "-c", "user.email=d@t", "commit", "-q", "-m", "add second.odin"})

	log := diff_commits_load_log(repo, context.allocator)
	defer diff_commits_log_free(log)
	testing.expect_value(t, log.err, "")
	testing.expect_value(t, len(log.commits), 2)
	if len(log.commits) != 2 do return
	testing.expect_value(t, log.commits[0].subject, "add second.odin")
	testing.expect_value(t, log.commits[0].files_n, 1)

	// Load latest commit diff (parent..HEAD).
	p0, l0, e0 := diff_load_commit(repo, log.commits[0].hash, log.commits[0].short_hash, log.commits[0].subject, context.allocator)
	defer diff_patch_destroy(&p0)
	testing.expect_value(t, e0, "")
	testing.expect(t, strings.contains(l0, "add second.odin"), "label has subject")
	testing.expect_value(t, len(p0.files), 1)
	if len(p0.files) == 1 {
		testing.expect_value(t, diff_file_display_path(&p0.files[0]), "second.odin")
		testing.expect_value(t, p0.files[0].status, Diff_File_Status.Added)
	}

	// Load root commit diff (empty-tree..root).
	p1, _, e1 := diff_load_commit(repo, log.commits[1].hash, log.commits[1].short_hash, log.commits[1].subject, context.allocator)
	defer diff_patch_destroy(&p1)
	testing.expect_value(t, e1, "")
	testing.expect(t, len(p1.files) >= 1, "root commit shows added files")
}

// ── 3. Workspace file filtering, binary/size guard & quote formatting tests ─

@(test)
test_workspace_file_guard_and_quote_formatting :: proc(t: ^testing.T) {
	// Binary / oversized (> 1 MB) / safe text guards.
	bin := []u8{0x89, 'P', 'N', 'G', 0x00, 0x01}
	testing.expect(t, strings.has_prefix(file_view_guard_notice(bin, 1024), "Binary file"), "binary detected")
	txt := transmute([]u8)string("hello world\n")
	testing.expect(t, strings.has_prefix(file_view_guard_notice(txt, 2 * 1024 * 1024, DIFF_FILE_MAX_BYTES), "File too large"), ">1 MB guarded")
	testing.expect_value(t, file_view_guard_notice(txt, i64(len(txt)), DIFF_FILE_MAX_BYTES), "")

	// Single-line and multi-line quote formatting.
	loc1, md1 := file_quote_format("src/diff_view.odin", 42, 42, "x := 1\n")
	testing.expect_value(t, loc1, "src/diff_view.odin:42")
	testing.expect_value(t, md1, "```odin\nx := 1\n```")

	loc2, md2 := file_quote_format("web/app.tsx", 18, 12, "const a = 1\nconst b = 2")
	testing.expect_value(t, loc2, "web/app.tsx:12-18")
	testing.expect_value(t, md2, "```ts\nconst a = 1\nconst b = 2\n```")

	// Backtick fence escaping when quoted snippet contains ```.
	_, md3 := file_quote_format("README.md", 1, 3, "```sh\necho hi\n```")
	testing.expect(t, strings.contains(md3, "````md\n"), "uses 4-backtick fence when snippet has triple backticks")

	// Selection line extraction (handles trailing col-0 newline selection).
	d := new(File_Doc, context.temp_allocator)
	d.kind = .Text
	d.rel = "src/demo.odin"
	d.lines = make([dynamic]File_Line, 0, 4, context.temp_allocator)
	d.states = make([dynamic]Syn_State, 0, 5, context.temp_allocator)
	fd_set_text(d, "line1\nline2\nline3\nline4")
	d.anc = Fd_Pos{1, 0}
	d.cur = Fd_Pos{3, 0} // dragged down to start of line 4 -> covers lines 2..3 (1-based)
	lo, hi, code, ok := file_quote_selection_lines(d)
	testing.expect(t, ok, "selection extracted")
	testing.expect_value(t, lo, i32(2))
	testing.expect_value(t, hi, i32(3))
	testing.expect_value(t, code, "line2\nline3")

	// Drops quote + optional note into composer_quotes & composer_field.
	test_app_wide_lock()
	defer test_app_wide_unlock()
	composer_quotes_clear()
	defer composer_quotes_clear()
	app := new(App_State)
	defer free(app)
	testing.expect(t, fv_send_quote_to_composer(app, "src/demo.odin", 2, 3, "line2\nline3", "please simplify this"))
	testing.expect_value(t, g_cq.n, 1)
	testing.expect_value(t, g_cq.q[0].who, "src/demo.odin:2-3")
	testing.expect(t, strings.contains(g_cq.q[0].text, "line2\nline3"), "quote includes code")
	composed := composer_inline_export(app, field_str(&app.composer_field))
	testing.expect(t, strings.contains(composed, "> `src/demo.odin:2-3`\n"), "composed prompt carries file:range")
	testing.expect(t, strings.contains(composed, "> line2\n> line3"), "composed prompt carries code")
	testing.expect_value(t, composer_inline_typed(field_str(&app.composer_field)), " \nplease simplify this")
	testing.expect(t, strings.has_suffix(composed, "\n\nplease simplify this"), "the note follows what it is about")
}

// ── 4. Git commit/push/PR state derivation & argv building tests ────────────

@(test)
test_diff_git_action_derivation_and_argv :: proc(t: ^testing.T) {
	// Unloaded or non-repo -> nothing shown.
	a0 := diff_git_derive_actions(Diff_Git_Status{})
	testing.expect(t, !a0.show_commit && !a0.show_push && !a0.show_open_pr && !a0.show_pr_link, "unloaded shows nothing")

	// Clean default branch -> nothing shown.
	a_clean := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "main", upstream = "origin/main",
		has_remote = true, is_default = true, has_base = true, has_commits = true, has_gh = true,
	})
	testing.expect(t, !a_clean.show_commit && !a_clean.show_push && !a_clean.show_open_pr && !a_clean.show_pr_link, "clean main shows nothing")

	// Uncommitted changes on a branch at base (no local commits yet) -> Commit only.
	a_dirty := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/x", has_remote = true, has_base = true, ahead_base = 0, dirty_count = 2, has_commits = true,
	})
	testing.expect(t, a_dirty.show_commit && !a_dirty.show_push && !a_dirty.show_open_pr, "dirty shows Commit only")

	// Initial commit on a new repo with remote and no base branch yet -> Push (-u) shown.
	a_init := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "main", has_remote = true, has_base = false, has_commits = true,
	})
	testing.expect(t, !a_init.show_commit && a_init.show_push && a_init.push_set_up && !a_init.show_open_pr, "initial commit with remote shows Push (-u)")

	// Feature branch with local commit and no upstream -> Push (-u) shown, Open PR not yet.
	a_noup := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/x", has_remote = true,
		has_base = true, has_commits = true, ahead_base = 1, has_gh = true,
	})
	testing.expect(t, !a_noup.show_commit && a_noup.show_push && a_noup.push_set_up && !a_noup.show_open_pr, "unpushed branch shows Push (-u)")

	// Feature branch ahead of existing upstream -> Push (no -u) shown.
	a_ahead := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/x", upstream = "origin/feat/x",
		has_remote = true, has_base = true, has_commits = true, ahead_upstream = 2, ahead_base = 3, has_gh = true,
	})
	testing.expect(t, a_ahead.show_push && !a_ahead.push_set_up && !a_ahead.show_open_pr, "ahead of upstream shows Push")

	// Pushed feature branch with no open PR -> Open PR shown!
	a_pr := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/x", upstream = "origin/feat/x",
		has_remote = true, has_base = true, has_commits = true, ahead_upstream = 0, ahead_base = 2, has_gh = true,
	})
	testing.expect(t, !a_pr.show_commit && !a_pr.show_push && a_pr.show_open_pr && !a_pr.show_pr_link, "pushed feature branch shows Open PR")

	// Pushed feature branch WITH open PR -> PR link shown, Open PR hidden!
	a_has_pr := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/x", upstream = "origin/feat/x",
		has_remote = true, has_base = true, has_commits = true, ahead_base = 2, has_gh = true,
		has_open_pr = true, pr_number = 77, pr_url = "https://github.com/org/repo/pull/77",
	})
	testing.expect(t, !a_has_pr.show_open_pr && a_has_pr.show_pr_link, "existing PR shows link instead of Open PR")

	// Detached HEAD never offers Push or Open PR.
	a_det := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, detached = true, has_remote = true, has_base = true, ahead_base = 1, has_gh = true,
	})
	testing.expect(t, !a_det.show_push && !a_det.show_open_pr, "detached HEAD hides push/PR")

	// Porcelain v2 parsing.
	p2 := "# branch.oid abc\n# branch.head feat/test\n# branch.upstream origin/feat/test\n# branch.ab +3 -1\n1 .M N... 100644 100644 100644 a b src/x.odin\n? new.txt\n"
	br, up, det, ahead, dirty := diff_git_parse_porcelain_v2(p2)
	testing.expect_value(t, br, "feat/test")
	testing.expect_value(t, up, "origin/feat/test")
	testing.expect(t, !det, "not detached")
	testing.expect_value(t, ahead, 3)
	testing.expect_value(t, dirty, 2)

	// Argv builders: shell metacharacters stay single literal arguments (no shell injection).
	evil := `fix: $(rm -rf /); echo "pwn" && 'ok'`
	cargv := diff_git_commit_argv("/usr/bin/git", evil)
	testing.expect_value(t, len(cargv), 4)
	testing.expect_value(t, cargv[0], "/usr/bin/git")
	testing.expect_value(t, cargv[1], "commit")
	testing.expect_value(t, cargv[2], "-m")
	testing.expect_value(t, cargv[3], evil)

	pargv1 := diff_git_push_argv("/usr/bin/git", "feat/my-branch", true)
	testing.expect_value(t, len(pargv1), 5)
	testing.expect_value(t, pargv1[2], "-u")
	testing.expect_value(t, pargv1[4], "feat/my-branch")

	pargv2 := diff_git_push_argv("/usr/bin/git", "feat/my-branch", false)
	testing.expect_value(t, len(pargv2), 2)

	gh1 := diff_git_open_pr_argv("/opt/homebrew/bin/gh", "", "")
	testing.expect_value(t, len(gh1), 4)
	testing.expect_value(t, gh1[3], "--fill")

	gh2 := diff_git_open_pr_argv("/opt/homebrew/bin/gh", evil, "body")
	testing.expect_value(t, len(gh2), 7)
	testing.expect_value(t, gh2[4], evil)

	// PR URL extraction & error extraction.
	url, num := diff_git_extract_pr_url("Creating pull request...\nhttps://github.com/cristicretu/diri/pull/123\n")
	testing.expect_value(t, url, "https://github.com/cristicretu/diri/pull/123")
	testing.expect_value(t, num, 123)
	testing.expect_value(t, diff_git_first_error_line("\npre-commit hook failed: lint error\ndetails\n", ""), "pre-commit hook failed: lint error")
}

// ── 5. Headless Metal visual verification (DIRI_UPGRADES_PNG=<dir>) ─────────

@(test)
test_changes_upgrades_headless_render :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	home := fmt.aprintf("%s/../build/test-homes/changes-up-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		diff_find_close(&g_df)
		diff_git_cancel_input()
		diff_git_status_free(&g_dga.status)
		g_dga.cwd_len = 0
		composer_quotes_clear()
		if g_dc.log != nil {
			diff_commits_log_free(g_dc.log)
			g_dc.log = nil
		}
		if g_dc.res != nil {
			if g_dv.res == g_dc.res do g_dv.res = nil
			diff_result_free(g_dc.res)
			g_dc.res = nil
		}
		g_dc.cwd_len = 0
		g_dc.selected = -1
		g_dc.sel_hash_len = 0
		for d in g_fv.docs do fd_destroy(d)
		clear(&g_fv.docs)
		g_fv.doc = nil
		g_fv.find_doc = nil
		if g_fv.idx != nil {
			files_index_free(g_fv.idx)
			g_fv.idx = nil
		}
		g_fv.idx_cwd_len = 0
		g_fv.match_idx = nil
		g_fv.quote_open = false
		clear(&g_dv.collapsed)
		g_dv.mode = .Changes
		g_dv.scope = .Uncommitted
		g_dv.cwd_len = 0
		g_dv.tid_len = 0
		g_dv.res = nil
	}

	png, has_png := os.lookup_env("DIRI_UPGRADES_PNG", context.allocator)
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)

	// Build a realistic 2-commit repo with uncommitted edits.
	repo := fmt.aprintf("%s/demo", home)
	defer delete(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/src/app.odin", repo), transmute([]u8)string("package demo\n\nmain :: proc() {\n\tvalue := 1\n\tprint(value)\n}\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.odin", repo), transmute([]u8)string("package demo\n\nhelper :: proc(x: int) -> int {\n\treturn x + 1\n}\n"))
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"-c", "user.name=Ada", "-c", "user.email=a@t", "commit", "-q", "-m", "initial scaffold"})
	_, _ = cp_git(repo, {"checkout", "-q", "-b", "feat/changes-ui"})
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.odin", repo), transmute([]u8)string("package demo\n\nhelper :: proc(x: int) -> int {\n\treturn x * 2\n}\n"))
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"-c", "user.name=Ada", "-c", "user.email=a@t", "commit", "-q", "-m", "double value in helper"})
	// Uncommitted edits across two files.
	_ = os.write_entire_file(fmt.tprintf("%s/src/app.odin", repo), transmute([]u8)string("package demo\n\nmain :: proc() {\n\tvalue := helper(21)\n\tprint(value)\n}\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.odin", repo), transmute([]u8)string("package demo\n\nhelper :: proc(x: int) -> int {\n\treturn x * 2 + 1\n}\n"))

	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	state_path := fmt.tprintf("%s/state.json", dir)
	state_js := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-up"}},"groups":[{{"name":"demo","path":"%s"}}],"threads":[{{"id":"t-up","group_idx":0,"title":"Changes upgrades","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Update helper and main","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Done — updated helper and main.","steps":[]}}]}}]}}`, repo, repo, diri_now_unix())
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)state_js) == nil, "state written") do return

	app_init()
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state), "state loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-up" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	qc: i32
	bg: [4]f32
	step :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32, events: []Event = nil) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), 1840, 860, 1.0 / 60, quads, qcap, qc, bg, &dark, &ime)
	}
	shot :: proc(png: string, name: string, quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32) {
		if len(png) == 0 do return
		step(quads, qcap, qc, bg)
		b := bg^
		b[3] = 1
		p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", png, name), context.temp_allocator)
		_ = diri_os_headless_render_png(p, qc^, 1840, 860, &b[0])
	}

	// Helper to capture both dark and light themes for a given state.
	shot_pair :: proc(png, stem: string, quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32) {
		if len(png) == 0 do return
		nb: [128]u8
		for _ in 0 ..< 4 do step(quads, qcap, qc, bg)
		shot(png, fmt.bprintf(nb[:], "%s-dark", stem), quads, qcap, qc, bg)
		toggle_dark_mode(&g_app)
		for _ in 0 ..< 8 do step(quads, qcap, qc, bg)
		shot(png, fmt.bprintf(nb[:], "%s-light", stem), quads, qcap, qc, bg)
		toggle_dark_mode(&g_app)
		for _ in 0 ..< 4 do step(quads, qcap, qc, bg)
	}

	for _ in 0 ..< 12 do step(quads, qcap, &qc, &bg)

	// Open Changes pane, load uncommitted diff & git status synchronously.
	diff_view_open(&g_app, repo, false)
	{
		r := new(Diff_Result, runtime.heap_allocator())
		p, lbl, err := diff_load(repo, "t-up", .Uncommitted, runtime.heap_allocator())
		r.cwd = strings.clone(repo, runtime.heap_allocator())
		r.tid = strings.clone("", runtime.heap_allocator())
		r.scope = .Uncommitted
		r.patch = p
		r.label = strings.clone(lbl, runtime.heap_allocator())
		r.err = strings.clone(err, runtime.heap_allocator())
		diff_cache_install(r)
	}
	diff_git_status_load_now(repo)
	// Simulate an existing remote so Push shows alongside Commit in the action bar.
	g_dga.status.has_remote = true
	for _ in 0 ..< 8 do step(quads, qcap, &qc, &bg)

	// 1. Diff Find with ⌘F + auto-unfold of a collapsed file.
	g_dv.collapsed[dv_key(&g_dv, "src/util.odin")] = true
	g_dv.dirty = true
	for _ in 0 ..< 2 do step(quads, qcap, &qc, &bg)
	testing.expect(t, g_dv.collapsed[dv_key(&g_dv, "src/util.odin")], "util.odin starts collapsed")

	ev_f := [1]Event{{kind = .Key_Down, key = .F, mods = MOD_CMD}}
	step(quads, qcap, &qc, &bg, ev_f[:])
	testing.expect(t, g_df.open && g_df.focused, "⌘F opens diff find bar")
	ev_t := Event{kind = .Text, text_len = 6}
	copy(ev_t.text[:], "helper")
	step(quads, qcap, &qc, &bg, []Event{ev_t})
	// Press Enter to step into the second match inside the collapsed file (auto-unfolds it).
	ev_enter := [1]Event{{kind = .Key_Down, key = .Enter}}
	step(quads, qcap, &qc, &bg, ev_enter[:])
	testing.expect(t, len(g_df.hits) >= 2, "diff find matches across files")
	testing.expect(t, !g_dv.collapsed[dv_key(&g_dv, "src/util.odin")], "Enter on match inside collapsed file unfolds it")
	shot_pair(png, "01-diff-find", quads, qcap, &qc, &bg)

	// 2. Inline Commit input.
	diff_find_close(&g_df)
	diff_git_open_input(.Commit)
	_ = field_append_text(&g_dga.input, "feat: wire helper in main", false)
	shot_pair(png, "02-git-commit", quads, qcap, &qc, &bg)
	diff_git_cancel_input()

	// 3. Commits scope + pushed feature branch showing Open PR in footer bar.
	diff_view_set_scope(.Commits)
	diff_commits_load_now(repo)
	g_dga.status.dirty_count = 0
	g_dga.status.upstream = strings.clone("origin/feat/changes-ui", runtime.heap_allocator())
	g_dga.status.ahead_upstream = 0
	g_dga.status.ahead_base = 1
	g_dga.status.has_gh = true
	g_dga.status.has_claude = true
	g_dga.status.has_open_pr = false
	for _ in 0 ..< 6 do step(quads, qcap, &qc, &bg)
	testing.expect(t, g_dc.log != nil && len(g_dc.log.commits) == 2, "commits loaded")
	testing.expect(t, g_dv.res != nil && len(g_dv.res.patch.files) == 1, "selected commit diff shown")
	shot_pair(png, "03-commits-and-open-pr", quads, qcap, &qc, &bg)

	// 4. Files mode + Quote bar + quoted card in composer.
	diff_view_set_mode(&g_app, .Files)
	fv_index_load_now(repo)
	fv_open("src/app.odin", sync = true)
	for _ in 0 ..< 4 do step(quads, qcap, &qc, &bg)
	g_fv.doc.anc = Fd_Pos{2, 0}
	g_fv.doc.cur = Fd_Pos{5, 0}
	fv_quote_begin()
	_ = field_append_text(&g_fv.quote_field, "Check this helper call", false)
	shot_pair(png, "04-files-quote-bar", quads, qcap, &qc, &bg)
	fv_quote_commit(&g_app)
	testing.expect_value(t, g_cq.n, 1)
	shot_pair(png, "05-composer-quoted-file", quads, qcap, &qc, &bg)
}
