package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(test)
test_diff_git_porcelain_v1_and_path_safety :: proc(t: ^testing.T) {
	raw := "M  src/staged.odin\x00 M src/unstaged.odin\x00MM src/partial.odin\x00?? src/new.odin\x00R  src/renamed.odin\x00src/old.odin\x00"
	files, staged := diff_git_parse_porcelain_v1_z(raw)
	defer {
		for k in files do delete(k)
		delete(files)
	}
	testing.expect_value(t, staged, 3)
	testing.expect_value(t, files["src/staged.odin"], Diff_File_Stage.Staged)
	testing.expect_value(t, files["src/unstaged.odin"], Diff_File_Stage.Unstaged)
	testing.expect_value(t, files["src/partial.odin"], Diff_File_Stage.Partial)
	testing.expect_value(t, files["src/new.odin"], Diff_File_Stage.Untracked)
	testing.expect_value(t, files["src/renamed.odin"], Diff_File_Stage.Staged)
	_, has_old := files["src/old.odin"]
	testing.expect(t, !has_old, "rename source path must be consumed, not added")

	testing.expect(t, diff_git_safe_rel_path("src/app.odin"))
	testing.expect(t, !diff_git_safe_rel_path(""))
	testing.expect(t, !diff_git_safe_rel_path("/etc/passwd"))
	testing.expect(t, !diff_git_safe_rel_path("../escape.txt"))
	testing.expect(t, !diff_git_safe_rel_path("src/../../escape.txt"))
}

@(test)
test_diff_git_file_staging_discard_and_smart_commit :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	repo := fmt.aprintf("%s/../build/test-homes/diff-stage-file-%d", #directory, os.get_pid())
	wl_remove_tree(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))
	defer {
		diff_git_status_free(&g_dga.status)
		wl_remove_tree(repo)
		delete(repo)
	}

	_ = os.write_entire_file(fmt.tprintf("%s/src/a.txt", repo), transmute([]u8)string("alpha\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/src/b.txt", repo), transmute([]u8)string("beta\n"))
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "init"})

	// Dirty two tracked files and add one untracked file.
	_ = os.write_entire_file(fmt.tprintf("%s/src/a.txt", repo), transmute([]u8)string("alpha-edited\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/src/b.txt", repo), transmute([]u8)string("beta-edited\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/src/untracked.txt", repo), transmute([]u8)string("scratch\n"))

	// Stage only src/a.txt.
	ok, err_s := diff_git_stage_file_sync(repo, "src/a.txt")
	testing.expectf(t, ok, "stage a.txt: %s", err_s)
	diff_git_status_load_now(repo)
	testing.expect_value(t, g_dga.status.staged_count, 1)
	testing.expect_value(t, diff_git_file_stage("src/a.txt"), Diff_File_Stage.Staged)
	testing.expect_value(t, diff_git_file_stage("src/b.txt"), Diff_File_Stage.Unstaged)
	testing.expect_value(t, diff_git_file_stage("src/untracked.txt"), Diff_File_Stage.Untracked)

	// Smart Commit commits ONLY staged file a.txt, leaving b.txt & untracked.txt untouched.
	ok, err_s = diff_git_commit_sync(repo, "commit a only", staged_only = true)
	testing.expectf(t, ok, "smart commit: %s", err_s)
	diff_git_status_load_now(repo)
	testing.expect_value(t, g_dga.status.staged_count, 0)
	testing.expect_value(t, diff_git_file_stage("src/a.txt"), Diff_File_Stage.None)
	testing.expect_value(t, diff_git_file_stage("src/b.txt"), Diff_File_Stage.Unstaged)
	testing.expect_value(t, diff_git_file_stage("src/untracked.txt"), Diff_File_Stage.Untracked)

	// Stage then unstage b.txt.
	ok, err_s = diff_git_stage_file_sync(repo, "src/b.txt")
	testing.expectf(t, ok, "stage b.txt: %s", err_s)
	diff_git_status_load_now(repo)
	testing.expect_value(t, diff_git_file_stage("src/b.txt"), Diff_File_Stage.Staged)
	ok, err_s = diff_git_unstage_file_sync(repo, "src/b.txt")
	testing.expectf(t, ok, "unstage b.txt: %s", err_s)
	diff_git_status_load_now(repo)
	testing.expect_value(t, diff_git_file_stage("src/b.txt"), Diff_File_Stage.Unstaged)

	// Discard tracked b.txt restores HEAD content.
	ok, err_s = diff_git_discard_file_sync(repo, "src/b.txt")
	testing.expectf(t, ok, "discard b.txt: %s", err_s)
	b_raw, b_err := os.read_entire_file(fmt.tprintf("%s/src/b.txt", repo), context.temp_allocator)
	testing.expect(t, b_err == nil && string(b_raw) == "beta\n", "b.txt restored to HEAD")

	// Discard untracked file removes it from disk.
	ok, err_s = diff_git_discard_file_sync(repo, "src/untracked.txt")
	testing.expectf(t, ok, "discard untracked.txt: %s", err_s)
	testing.expect(t, !os.exists(fmt.tprintf("%s/src/untracked.txt", repo)), "untracked file deleted")
}

@(test)
test_diff_git_hunk_staging_and_discard :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	repo := fmt.aprintf("%s/../build/test-homes/diff-stage-hunk-%d", #directory, os.get_pid())
	wl_remove_tree(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))
	defer {
		diff_git_status_free(&g_dga.status)
		wl_remove_tree(repo)
		delete(repo)
	}

	orig := "line01\nline02\nline03\nline04\nline05\nline06\nline07\nline08\nline09\nline10\n" +
		"line11\nline12\nline13\nline14\nline15\nline16\nline17\nline18\nline19\nline20\n"
	edited := "line01-TOP\nline02\nline03\nline04\nline05\nline06\nline07\nline08\nline09\nline10\n" +
		"line11\nline12\nline13\nline14\nline15\nline16\nline17\nline18\nline19\nline20-BOT\n"
	fpath := fmt.tprintf("%s/src/multi.txt", repo)
	_ = os.write_entire_file(fpath, transmute([]u8)orig)
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "init"})
	_ = os.write_entire_file(fpath, transmute([]u8)edited)

	patch, _, perr := diff_load(repo, "", .Uncommitted, runtime.heap_allocator())
	defer diff_patch_destroy(&patch)
	testing.expect_value(t, perr, "")
	testing.expect_value(t, len(patch.files), 1)
	testing.expect_value(t, patch.files[0].hunk_count, 2)

	// Stage ONLY hunk 0 -> file becomes Partial, index has TOP, worktree still has BOT unstaged.
	h0 := diff_build_hunk_patch(&patch, 0, 0)
	testing.expect(t, strings.contains(h0, "line01-TOP") && !strings.contains(h0, "line20-BOT"))
	ok, em := diff_git_stage_hunk_sync(repo, h0)
	testing.expectf(t, ok, "stage hunk 0: %s", em)
	diff_git_status_load_now(repo)
	testing.expect_value(t, g_dga.status.staged_count, 1)
	testing.expect_value(t, diff_git_file_stage("src/multi.txt"), Diff_File_Stage.Partial)
	cached_diff, _ := cp_git(repo, {"diff", "--cached"})
	testing.expect(t, strings.contains(cached_diff, "line01-TOP") && !strings.contains(cached_diff, "line20-BOT"), "only hunk 0 staged")

	// Discard ONLY hunk 1 -> worktree loses BOT while keeping staged TOP intact!
	h1 := diff_build_hunk_patch(&patch, 0, 1)
	ok, em = diff_git_discard_hunk_sync(repo, h1, staged = false)
	testing.expectf(t, ok, "discard hunk 1: %s", em)
	after_b, rerr := os.read_entire_file(fpath, context.temp_allocator)
	testing.expect(t, rerr == nil)
	after := string(after_b)
	testing.expect(t, strings.contains(after, "line01-TOP"), "hunk 0 preserved")
	testing.expect(t, !strings.contains(after, "line20-BOT") && strings.contains(after, "line20\n"), "hunk 1 discarded")
}

// Opt-in Retina visual verification for Changes staging & discard:
// DIRI_DIFF_STAGING_PNG=<dir> renders dark + light PNGs of per-file/per-hunk staging controls,
// Commit N staged footer bar, and inline two-click Discard confirmation.
@(test)
test_diff_staging_visual_png :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_DIFF_STAGING_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	home := fmt.aprintf("%s/../build/test-homes/diff-stage-png-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	_ = os.make_directory_all(png)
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
		g_dv.confirm_kind = .None
		g_dv.mode = .Changes
		g_dv.scope = .Uncommitted
		g_dv.cwd_len = 0
		g_dv.tid_len = 0
		g_dv.res = nil
	}

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)

	repo := fmt.aprintf("%s/demo", home)
	defer delete(repo)
	_ = os.make_directory_all(fmt.tprintf("%s/src", repo))

	server_orig := "package demo\n\nimport \"core:fmt\"\n\nPORT :: 8080\n\nstart_server :: proc() {\n\tfmt.println(\"listening on\", PORT)\n}\n\n" +
		"// Request routing\n// Middleware\n// Logging\n// Metrics\n// Auth\n// Rate limits\n// Timeouts\n// Shutdown\n\n" +
		"stop_server :: proc() {\n\tfmt.println(\"stopping\")\n}\n"
	server_edit := "package demo\n\nimport \"core:fmt\"\n\nPORT :: 9090\n\nstart_server :: proc() {\n\tfmt.println(\"listening on\", PORT)\n}\n\n" +
		"// Request routing\n// Middleware\n// Logging\n// Metrics\n// Auth\n// Rate limits\n// Timeouts\n// Shutdown\n\n" +
		"stop_server :: proc() {\n\tfmt.println(\"graceful shutdown\")\n}\n"
	config_orig := "package demo\n\nMAX_CONNS :: 32\n"
	config_edit := "package demo\n\nMAX_CONNS :: 128\n"

	_ = os.write_entire_file(fmt.tprintf("%s/src/server.odin", repo), transmute([]u8)server_orig)
	_ = os.write_entire_file(fmt.tprintf("%s/src/config.odin", repo), transmute([]u8)config_orig)
	_, _ = cp_git(repo, {"init", "-q", "-b", "main"})
	_, _ = cp_git(repo, {"config", "user.name", "Ada"})
	_, _ = cp_git(repo, {"config", "user.email", "ada@example.com"})
	_, _ = cp_git(repo, {"add", "-A"})
	_, _ = cp_git(repo, {"commit", "-q", "-m", "initial"})
	_, _ = cp_git(repo, {"checkout", "-q", "-b", "feat/stage-hunks"})

	// Edit server.odin (2 hunks), stage only hunk 0 -> Partial.
	// Edit config.odin and stage fully -> Staged.
	// Add untracked notes.md -> Unstaged/Untracked.
	_ = os.write_entire_file(fmt.tprintf("%s/src/server.odin", repo), transmute([]u8)server_edit)
	_ = os.write_entire_file(fmt.tprintf("%s/src/config.odin", repo), transmute([]u8)config_edit)
	_ = os.write_entire_file(fmt.tprintf("%s/src/notes.md", repo), transmute([]u8)string("# Staging notes\n\nSelective commit ready.\n"))

	_, _ = diff_git_stage_file_sync(repo, "src/config.odin")
	{
		tmp_p, _, _ := diff_load(repo, "", .Uncommitted, runtime.heap_allocator())
		defer diff_patch_destroy(&tmp_p)
		for &f, fi in tmp_p.files {
			if diff_file_display_path(&f) == "src/server.odin" && f.hunk_count >= 2 {
				_, _ = diff_git_stage_hunk_sync(repo, diff_build_hunk_patch(&tmp_p, fi, f.first_hunk))
				break
			}
		}
	}

	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	state_path := fmt.tprintf("%s/state.json", dir)
	state_js := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-st"}},"groups":[{{"name":"demo","path":"%s"}}],"threads":[{{"id":"t-st","group_idx":0,"title":"Selective staging","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"Bump server port and max connections","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"Updated PORT in server.odin and MAX_CONNS in config.odin.","steps":[]}}]}}]}}`, repo, repo, diri_now_unix())
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)state_js) == nil, "state written") do return

	app_init()
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state), "state loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-st" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	qc: i32
	bg: [4]f32
	step :: proc(quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1840, 860, 1.0 / 60, quads, qcap, qc, bg, &dark, &ime)
	}
	shot_pair :: proc(png, stem: string, quads: [^]Quad, qcap: i32, qc: ^i32, bg: ^[4]f32) {
		nb: [128]u8
		for _ in 0 ..< 6 do step(quads, qcap, qc, bg)
		b := bg^; b[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.bprintf(nb[:], "%s/%s-dark.png", png, stem), context.temp_allocator), qc^, 1840, 860, &b[0])
		toggle_dark_mode(&g_app)
		for _ in 0 ..< 8 do step(quads, qcap, qc, bg)
		b = bg^; b[3] = 1
		_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.bprintf(nb[:], "%s/%s-light.png", png, stem), context.temp_allocator), qc^, 1840, 860, &b[0])
		toggle_dark_mode(&g_app)
		for _ in 0 ..< 4 do step(quads, qcap, qc, bg)
	}

	for _ in 0 ..< 10 do step(quads, qcap, &qc, &bg)
	diff_view_open(&g_app, repo, false)
	{
		r := new(Diff_Result, runtime.heap_allocator())
		p, lbl, err := diff_load(repo, "t-st", .Uncommitted, runtime.heap_allocator())
		r.cwd = strings.clone(repo, runtime.heap_allocator())
		r.tid = strings.clone("", runtime.heap_allocator())
		r.scope = .Uncommitted
		r.patch = p
		r.label = strings.clone(lbl, runtime.heap_allocator())
		r.err = strings.clone(err, runtime.heap_allocator())
		diff_cache_install(r)
	}
	diff_git_status_load_now(repo)
	g_dga.status.has_remote = true
	testing.expect_value(t, g_dga.status.staged_count, 2)

	// 1 & 2: Overview with Staged, Partial + per-hunk actions, Unstaged, and "Commit 2 staged" footer.
	shot_pair(png, "01-diff-staging", quads, qcap, &qc, &bg)

	// 3 & 4: Inline two-click Discard confirmation active on file 0.
	g_dv.confirm_kind = .File
	g_dv.confirm_file = 0
	g_dv.confirm_hunk = -1
	shot_pair(png, "02-discard-confirm", quads, qcap, &qc, &bg)
}
