package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// TESTS: Two-click PR Approve, GitHub PR Artifacts, Open Chat File Link in Diff,
// and macOS Memory-Pressure Breakdown + One-Click Move Banner.
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_pr_approve_eligibility_and_two_click_state_machine :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	prev_viewer := prt_viewer_login(context.temp_allocator)
	defer prt_test_set_viewer(prev_viewer, len(prev_viewer) > 0)

	// 1. Pure eligibility rules: open non-draft PR by another author, not yet approved by viewer.
	testing.expect(t, prt_pr_can_approve(.Open, "alice", "bob", false), "open PR by another author is eligible")
	testing.expect(t, !prt_pr_can_approve(.Open, "bob", "bob", false), "cannot approve own PR")
	testing.expect(t, !prt_pr_can_approve(.Open, "Bob", "bob", false), "login match is case-insensitive")
	testing.expect(t, !prt_pr_can_approve(.Draft, "alice", "bob", false), "draft PR is not eligible")
	testing.expect(t, !prt_pr_can_approve(.Merged, "alice", "bob", false), "merged PR is not eligible")
	testing.expect(t, !prt_pr_can_approve(.Closed, "alice", "bob", false), "closed PR is not eligible")
	testing.expect(t, !prt_pr_can_approve(.Unknown, "alice", "bob", false), "unknown PR state is not eligible")
	testing.expect(t, !prt_pr_can_approve(.Open, "alice", "bob", true), "already approved by viewer is not eligible")
	testing.expect(t, !prt_pr_can_approve(.Open, "", "bob", false), "missing author is not eligible")
	testing.expect(t, !prt_pr_can_approve(.Open, "alice", "", false), "missing viewer login is not eligible")

	// 2. JSON parsing populates author, headRefOid, and viewer_approved from latestReviews.
	prt_test_set_viewer("bob")
	pr_js := `{
		"number": 412,
		"title": "Harden SSH reconnect path",
		"url": "https://github.com/cristicretu/diri/pull/412",
		"state": "OPEN",
		"isDraft": false,
		"headRefName": "fix/ssh-reconnect",
		"headRefOid": "abcdef1234567890abcdef1234567890abcdef12",
		"author": {"login": "alice"},
		"reviewDecision": "REVIEW_REQUIRED",
		"mergeable": "MERGEABLE",
		"latestReviews": [
			{"author": {"login": "carol"}, "state": "COMMENTED"},
			{"author": {"login": "bob"}, "state": "APPROVED"}
		],
		"statusCheckRollup": []
	}`
	val, jerr := json.parse(transmute([]u8)pr_js, allocator = context.temp_allocator)
	testing.expect_value(t, jerr, json.Error.None)
	obj := val.(json.Object)

	p, ok := prt_pr_from_json(obj, false, "bob")
	testing.expect(t, ok, "PR JSON parsed")
	testing.expect_value(t, prt_str(p.author_buf[:], p.author_len), "alice")
	testing.expect_value(t, prt_str(p.head_oid_buf[:], p.head_oid_len), "abcdef1234567890abcdef1234567890abcdef12")
	testing.expect(t, p.viewer_approved, "bob's APPROVED review detected")

	// Different viewer ("dave") has not approved yet.
	p_dave, ok_d := prt_pr_from_json(obj, false, "dave")
	testing.expect(t, ok_d && !p_dave.viewer_approved, "dave has not approved yet")

	// Workspace_Inspect_State receives the same fields via workspace_apply_pr_json and prt_apply_pr.
	wi: Workspace_Inspect_State
	workspace_apply_pr_json(obj, &wi, "dave")
	prt_test_set_viewer("dave")
	testing.expect(t, ws_pr_can_approve(&wi), "dave can approve alice's open PR")
	prt_test_set_viewer("alice")
	testing.expect(t, !ws_pr_can_approve(&wi), "alice cannot approve her own PR")

	// Persistence round-trip preserves author, head_oid, and viewer_approved.
	rec: Prt_Thread
	ws_set(rec.id_buf[:], &rec.id_len, "t-pr-auth")
	rec.prs[0] = p
	rec.pr_count = 1
	ser := prt_serialize({rec}, context.temp_allocator)
	back: [2]Prt_Thread
	testing.expect_value(t, prt_parse_file(ser, back[:]), 1)
	testing.expect_value(t, prt_str(back[0].prs[0].author_buf[:], back[0].prs[0].author_len), "alice")
	testing.expect_value(t, prt_str(back[0].prs[0].head_oid_buf[:], back[0].prs[0].head_oid_len), "abcdef1234567890abcdef1234567890abcdef12")
	testing.expect(t, back[0].prs[0].viewer_approved, "viewer_approved persists")

	// 3. Two-click arm / auto-disarm / confirm state machine.
	st: Pr_Approve_State
	url := "https://github.com/cristicretu/diri/pull/412"

	// First click arms in place (does NOT submit).
	sub1 := pr_approve_click(&st, url, 412, 10.0)
	testing.expect(t, !sub1, "first click only arms")
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Armed)

	// Before 3.0 s: stays armed.
	testing.expect(t, !pr_approve_tick(&st, 12.9), "stays armed before 3 s")
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Armed)

	// At 3.0 s: auto-disarms cleanly.
	testing.expect(t, pr_approve_tick(&st, 13.0), "auto-disarms at 3 s")
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Idle)

	// Re-arm and click again after expiry -> re-arms instead of firing unexpectedly.
	testing.expect(t, !pr_approve_click(&st, url, 412, 20.0))
	testing.expect(t, !pr_approve_click(&st, url, 412, 23.5), "expired arm re-arms instead of submitting")
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Armed)

	// Second click within 3.0 s submits!
	sub2 := pr_approve_click(&st, url, 412, 25.0)
	testing.expect(t, sub2, "second click within 3 s submits")
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Submitting)

	// While submitting or once approved, extra clicks are no-ops.
	testing.expect(t, !pr_approve_click(&st, url, 412, 25.2))
	st.stage = .Approved
	testing.expect(t, !pr_approve_click(&st, url, 412, 26.0))

	// Failed state allows retrying by arming cleanly.
	st.stage = .Failed
	testing.expect(t, !pr_approve_click(&st, url, 412, 30.0))
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Armed)

	// Switching PR resets armed state.
	pr_approve_sync_pr(&st, "https://github.com/cristicretu/diri/pull/999", 999)
	testing.expect_value(t, st.stage, Pr_Approve_Stage.Idle)
}

@(test)
test_pr_artifacts_parse_sanitize_and_60s_cache :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. PR URL owner/repo/number parsing.
	owner, repo, num, ok := pr_url_parse_owner_repo("https://github.com/cristicretu/diri/pull/1294")
	testing.expect(t, ok, "valid PR URL parses")
	testing.expect_value(t, owner, "cristicretu")
	testing.expect_value(t, repo, "diri")
	testing.expect_value(t, num, 1294)

	_, _, _, ok_bad := pr_url_parse_owner_repo("https://github.com/../evil/pull/1")
	testing.expect(t, !ok_bad, "path traversal owner rejected")
	_, _, _, ok_issue := pr_url_parse_owner_repo("https://github.com/cristicretu/diri/issues/5")
	testing.expect(t, !ok_issue, "issue URL rejected")

	// 2. Artifact JSON parsing: filters expired and mismatched SHA, classifies Markdown/HTML/Other.
	sample_json := `{
		"total_count": 4,
		"artifacts": [
			{
				"id": 101,
				"name": "test-summary.md",
				"size_in_bytes": 4096,
				"archive_download_url": "https://api.github.com/repos/cristicretu/diri/actions/artifacts/101/zip",
				"expired": false,
				"workflow_run": {"id": 9001, "head_sha": "sha-current", "head_branch": "feat/pr-actions"}
			},
			{
				"id": 102,
				"name": "coverage-report.html",
				"size_in_bytes": 45056,
				"archive_download_url": "https://api.github.com/repos/cristicretu/diri/actions/artifacts/102/zip",
				"expired": false,
				"workflow_run": {"id": 9001, "head_sha": "sha-current", "head_branch": "feat/pr-actions"}
			},
			{
				"id": 103,
				"name": "old-summary.md",
				"size_in_bytes": 2048,
				"expired": true,
				"workflow_run": {"id": 9001, "head_sha": "sha-current", "head_branch": "feat/pr-actions"}
			},
			{
				"id": 104,
				"name": "other-commit-report.html",
				"size_in_bytes": 8192,
				"expired": false,
				"workflow_run": {"id": 8999, "head_sha": "sha-older", "head_branch": "feat/pr-actions"}
			}
		]
	}`
	arts: [PR_ARTIFACTS_MAX]Pr_Artifact
	n := pr_artifacts_parse_json(sample_json, "sha-current", "feat/pr-actions", arts[:])
	testing.expect_value(t, n, 2)
	if n == 2 {
		testing.expect_value(t, arts[0].id, i64(101))
		testing.expect_value(t, pr_artifact_name(&arts[0]), "test-summary.md")
		testing.expect_value(t, arts[0].kind, Pr_Artifact_Kind.Markdown)
		testing.expect_value(t, arts[1].id, i64(102))
		testing.expect_value(t, pr_artifact_name(&arts[1]), "coverage-report.html")
		testing.expect_value(t, arts[1].kind, Pr_Artifact_Kind.Html)
	}

	// Safe filename sanitization prevents directory traversal.
	safe := pr_artifact_safe_filename(102, "../../etc/passwd", ".html", context.temp_allocator)
	testing.expect(t, !strings.contains(safe, "/") && !strings.contains(safe, ".."), "sanitized filename has no traversal")
	testing.expect(t, strings.has_suffix(safe, ".html"), "sanitized filename preserves .html extension")

	// 3. 60 s per-(PR URL, SHA) cache TTL & invalidation on SHA change.
	cache: Pr_Artifacts_Cache
	url := "https://github.com/cristicretu/diri/pull/1294"
	pr_artifacts_cache_store(&cache, url, "sha-current", arts[:n], 1000)

	got, fresh := pr_artifacts_cache_lookup(&cache, url, "sha-current", 1059)
	testing.expect(t, fresh && len(got) == 2, "cache is fresh at 59 s")

	got_stale, fresh_stale := pr_artifacts_cache_lookup(&cache, url, "sha-current", 1060)
	testing.expect(t, !fresh_stale && len(got_stale) == 2, "cache expires at 60 s")

	got_other_sha, fresh_other := pr_artifacts_cache_lookup(&cache, url, "sha-next", 1010)
	testing.expect(t, !fresh_other && len(got_other_sha) == 0, "new SHA misses previous SHA entry")
}

@(test)
test_diff_file_lookup_for_chat_links :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	patch_text := strings.concatenate({
		"diff --git a/diri-odin/src/ws_popover.odin b/diri-odin/src/ws_popover.odin\n",
		"--- a/diri-odin/src/ws_popover.odin\n",
		"+++ b/diri-odin/src/ws_popover.odin\n",
		"@@ -1,1 +1,2 @@\n",
		" package diri\n",
		"+// added\n",
		"diff --git a/diri-odin/src/old_removed.odin b/dev/null\n",
		"deleted file mode 100644\n",
		"--- a/diri-odin/src/old_removed.odin\n",
		"+++ /dev/null\n",
		"@@ -1,1 +0,0 @@\n",
		"-gone\n",
		"diff --git a/packages/a/index.ts b/packages/a/index.ts\n",
		"--- a/packages/a/index.ts\n",
		"+++ b/packages/a/index.ts\n",
		"@@ -1,1 +1,1 @@\n",
		"-a\n+b\n",
		"diff --git a/packages/b/index.ts b/packages/b/index.ts\n",
		"--- a/packages/b/index.ts\n",
		"+++ b/packages/b/index.ts\n",
		"@@ -1,1 +1,1 @@\n",
		"-c\n+d\n",
	}, context.temp_allocator)
	p := diff_parse_patch(patch_text, context.temp_allocator)

	cwd := "/Users/dev/dirijor"
	// Exact relative path with line/col and diri-file: scheme.
	mp, fi, ok := diff_patch_find_file(&p, cwd, "diri-file:diri-odin/src/ws_popover.odin:42:7")
	testing.expect(t, ok && fi == 0 && mp == "diri-odin/src/ws_popover.odin", "diri-file with line:col matches")

	// Absolute file:// URL inside cwd.
	mp2, _, ok2 := diff_patch_find_file(&p, cwd, "file:///Users/dev/dirijor/diri-odin/src/ws_popover.odin")
	testing.expect(t, ok2 && mp2 == "diri-odin/src/ws_popover.odin", "file:// absolute URL matches")

	// Diff prefix + #L line anchor.
	mp3, _, ok3 := diff_patch_find_file(&p, cwd, "./b/diri-odin/src/ws_popover.odin#L19")
	testing.expect(t, ok3 && mp3 == "diri-odin/src/ws_popover.odin", "./b/ prefix with #L matches")

	// Unique suffix ("ws_popover.odin").
	mp4, _, ok4 := diff_patch_find_file(&p, cwd, "ws_popover.odin:12")
	testing.expect(t, ok4 && mp4 == "diri-odin/src/ws_popover.odin", "unique basename suffix matches")

	// Deleted file matches on old_path.
	mp5, fi5, ok5 := diff_patch_find_file(&p, cwd, "diri-odin/src/old_removed.odin")
	testing.expect(t, ok5 && fi5 == 1 && mp5 == "diri-odin/src/old_removed.odin", "deleted file matches old_path")

	// Ambiguous basename ("index.ts" changed in two packages) must not guess arbitrarily.
	_, _, ok_amb := diff_patch_find_file(&p, cwd, "index.ts:1")
	testing.expect(t, !ok_amb, "ambiguous basename does not falsely match")
	mp_spec, _, ok_spec := diff_patch_find_file(&p, cwd, "packages/b/index.ts:1")
	testing.expect(t, ok_spec && mp_spec == "packages/b/index.ts", "qualified path disambiguates")

	// Non-boundary suffix ("popover.odin") and non-diff file ("README.md") do not match.
	_, _, ok_part := diff_patch_find_file(&p, cwd, "popover.odin:5")
	testing.expect(t, !ok_part, "partial filename without slash boundary rejected")
	_, _, ok_miss := diff_patch_find_file(&p, cwd, "README.md")
	testing.expect(t, !ok_miss, "file absent from diff does not match")

	// Context menu builder adds "Open in diff" when g_ctx_file_diff is valid.
	saved_ctx := g_app.ctx_menu
	saved_fd := g_ctx_file_diff
	defer {
		g_app.ctx_menu = saved_ctx
		g_ctx_file_diff = saved_fd
	}
	g_ctx_file_diff = {valid = true, scope = .Uncommitted}
	ws_set(g_ctx_file_diff.cwd_buf[:], &g_ctx_file_diff.cwd_len, cwd)
	ws_set(g_ctx_file_diff.path_buf[:], &g_ctx_file_diff.path_len, "diri-odin/src/ws_popover.odin")
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .File_Link}
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	cnt := build_ctx_menu_items(&g_app, &items)
	testing.expect_value(t, cnt, 1)
	testing.expect_value(t, items[0].action, Ctx_Action.Open_In_Diff)
	testing.expect_value(t, items[0].label, "Open in diff")
}

@(test)
test_memory_pressure_sorting_visibility_and_dismiss :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	// 1. Byte formatting.
	b: [32]u8
	testing.expect_value(t, mem_format_bytes(u64(1_503_238_554), b[:]), "1.4 GB") // ~1.4 GiB
	testing.expect_value(t, mem_format_bytes(u64(680 * 1024 * 1024), b[:]), "680 MB")
	testing.expect_value(t, mem_format_bytes(u64(64 * 1024 * 1024), b[:]), "64 MB")

	mk :: proc(id, lbl: string, mb: u64, movable := true) -> (s: Mem_Session_Sample) {
		ws_set(s.agent_id_buf[:], &s.agent_id_len, id)
		ws_set(s.label_buf[:], &s.label_len, lbl)
		s.rss_bytes = mb * 1024 * 1024
		s.can_move = movable
		return
	}

	// 2. Below significance threshold (< 512 MiB total) -> stays hidden even on Warning/Critical.
	small := [?]Mem_Session_Sample{
		mk("s1", "Claude", 200),
		mk("s2", "Codex", 180),
	}
	out: [MEM_PRESSURE_MAX_ROWS]Mem_Session_Sample
	n_sm, tot_sm, show_sm := mem_pressure_select_rows(small[:], .Warning, .Normal, out[:])
	testing.expect(t, !show_sm && n_sm == 0 && tot_sm == u64(380 * 1024 * 1024), "below 512 MiB stays quiet")

	// 3. Above threshold: filters < 64 MiB, sorts descending by RSS, caps at top 3.
	heavy := [?]Mem_Session_Sample{
		mk("s-tiny", "Shell", 24),
		mk("s-mid", "Terminal", 640),
		mk("s-top", "Claude", 1434),
		mk("s-fourth", "Gemini", 320),
		mk("s-second", "Codex", 960),
	}
	n, total, show := mem_pressure_select_rows(heavy[:], .Warning, .Normal, out[:])
	testing.expect(t, show, "banner visible on Warning with significant memory")
	testing.expect_value(t, n, 3)
	testing.expect_value(t, total, u64((24 + 640 + 1434 + 320 + 960) * 1024 * 1024))
	testing.expect_value(t, mem_sample_label(&out[0]), "Claude")
	testing.expect_value(t, mem_sample_label(&out[1]), "Codex")
	testing.expect_value(t, mem_sample_label(&out[2]), "Terminal")

	// 4. Normal pressure always hides banner.
	n_norm, _, show_norm := mem_pressure_select_rows(heavy[:], .Normal, .Normal, out[:])
	testing.expect(t, !show_norm && n_norm == 0, "Normal pressure hides banner")

	// 5. Dismiss / escalation / Normal-reset state transitions.
	st: Mem_Pressure_State
	testing.expect(t, mem_pressure_on_level(&st, .Warning), "transition Normal -> Warning requests sample")
	st.visible = true
	mem_pressure_dismiss(&st)
	testing.expect(t, !st.visible && st.dismissed_level == .Warning, "dismiss hides Warning banner")

	// Stays hidden if Warning repeats.
	testing.expect(t, !mem_pressure_on_level(&st, .Warning), "dismissed Warning does not re-sample")
	_, _, show_dis := mem_pressure_select_rows(heavy[:], .Warning, st.dismissed_level, out[:])
	testing.expect(t, !show_dis, "dismissed Warning stays hidden")

	// Escalating Warning -> Critical re-surfaces the banner!
	testing.expect(t, mem_pressure_on_level(&st, .Critical), "escalation to Critical re-surfaces banner")
	_, _, show_crit := mem_pressure_select_rows(heavy[:], .Critical, st.dismissed_level, out[:])
	testing.expect(t, show_crit, "Critical bypasses Warning dismissal")

	// Dismissing Critical keeps it hidden until pressure returns to Normal.
	mem_pressure_dismiss(&st)
	testing.expect(t, !mem_pressure_on_level(&st, .Critical), "dismissed Critical stays hidden")
	testing.expect(t, !mem_pressure_on_level(&st, .Normal), "Normal clears state")
	testing.expect_value(t, st.dismissed_level, Mem_Pressure_Level.Normal)
	testing.expect(t, mem_pressure_on_level(&st, .Warning), "new Warning episode after Normal surfaces again")
}

// ── 2x Retina headless Metal PNG verification ────────────────────────────────
// Run with:
//   odin test src -define:PR_MEM_PNG_OUT=/tmp/diri-pr-mem-shots -define:ODIN_TEST_NAMES=diri.test_pr_actions_and_memory_png ...
PR_MEM_PNG_OUT :: #config(PR_MEM_PNG_OUT, "")

@(test)
test_pr_actions_and_memory_png :: proc(t: ^testing.T) {
	when PR_MEM_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(PR_MEM_PNG_OUT)
	g_marks_still = true

	// Save & restore touched globals cleanly.
	saved_active := g_app.active_agent
	saved_agents_n := g_app.agent_count
	saved_a0 := g_app.agents[0]
	saved_groups_n := g_app.group_count
	saved_g0 := g_app.groups[0]
	saved_wi := g_app.ws_inspect
	saved_viewer := prt_viewer_login(context.temp_allocator)
	saved_approve := g_pr_approve
	saved_art_cache := g_pr_art_cache
	saved_art_exp := g_pr_art_expanded
	saved_viewer_modal := g_pr_art_viewer
	saved_mem := g_mem_pressure
	saved_hosts_len := len(g_remote.hosts)
	defer {
		g_app.active_agent = saved_active
		g_app.agent_count = saved_agents_n
		g_app.agents[0] = saved_a0
		g_app.group_count = saved_groups_n
		g_app.groups[0] = saved_g0
		g_app.ws_inspect = saved_wi
		prt_test_set_viewer(saved_viewer, len(saved_viewer) > 0)
		g_pr_approve = saved_approve
		g_pr_art_cache = saved_art_cache
		g_pr_art_expanded = saved_art_exp
		g_pr_art_viewer = saved_viewer_modal
		g_mem_pressure = saved_mem
		for len(g_remote.hosts) > saved_hosts_len {
			h := pop(&g_remote.hosts)
			delete(h.name)
		}
		if saved_hosts_len == 0 {
			delete(g_remote.hosts)
			g_remote.hosts = nil
		}
	}

	// Setup a representative active local git session with an open PR authored by someone else.
	g_app.agent_count = max(1, g_app.agent_count)
	g_app.group_count = max(1, g_app.group_count)
	g_app.active_agent = 0
	g_app.agents[0] = Agent_Thread{group = 0}
	ws_set(g_app.agents[0].id_buf[:], &g_app.agents[0].id_len, "t-pr-demo")
	ws_set(g_app.groups[0].path_buf[:], &g_app.groups[0].path_len, "/Users/dev/dirijor")

	wi := &g_app.ws_inspect
	wi^ = {}
	ws_set(wi.cwd_buf[:], &wi.cwd_len, "/Users/dev/.diri-odin/worktrees/diri-pr-actions")
	ws_set(wi.editor_label_buf[:], &wi.editor_label_len, "Open in Zed")
	ws_set(wi.editor_id_buf[:], &wi.editor_id_len, "zed")
	wi.is_git_repo = true
	ws_set(wi.branch_buf[:], &wi.branch_len, "feat/pr-actions-and-memory-move")
	ws_set(wi.base_buf[:], &wi.base_len, "origin/main")
	wi.changes_vs_base = true
	wi.additions = 418
	wi.deletions = 52
	wi.has_pr = true
	wi.pr_number = 1294
	ws_set(wi.pr_title_buf[:], &wi.pr_title_len, "Harden remote reconnect and diff jump")
	pr_url := "https://github.com/cristicretu/diri/pull/1294"
	pr_sha := "9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c4d3e2f1a0b"
	ws_set(wi.pr_url_buf[:], &wi.pr_url_len, pr_url)
	ws_set(wi.pr_author_buf[:], &wi.pr_author_len, "alice")
	ws_set(wi.pr_head_oid_buf[:], &wi.pr_head_oid_len, pr_sha)
	wi.pr_state = .Open
	wi.pr_checks_passed = 6
	ws_set(wi.pr_review_buf[:], &wi.pr_review_len, "REVIEW_REQUIRED")
	prt_test_set_viewer("cristicretu")

	// Populate cached PR commit artifacts.
	arts: [3]Pr_Artifact
	arts[0] = Pr_Artifact{id = 501, size_bytes = 4210, kind = .Markdown}
	ws_set(arts[0].name_buf[:], &arts[0].name_len, "test-summary.md")
	arts[1] = Pr_Artifact{id = 502, size_bytes = 48_128, kind = .Html}
	ws_set(arts[1].name_buf[:], &arts[1].name_len, "coverage-report.html")
	arts[2] = Pr_Artifact{id = 503, size_bytes = 12_800, kind = .Markdown}
	ws_set(arts[2].name_buf[:], &arts[2].name_len, "bench-delta.md")
	g_pr_art_cache = {}
	pr_artifacts_cache_store(&g_pr_art_cache, pr_url, pr_sha, arts[:], diri_now_unix())
	g_pr_art_expanded = true

	// 1. PR Popover: resting Approve (left) + armed "Confirm approve?" (right), both with Artifacts list.
	for dark in ([2]bool{true, false}) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		w, h := f32(680), f32(470)
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)

		// Left: resting Approve state
		g_pr_approve = {}
		pr_approve_sync_pr(&g_pr_approve, pr_url, 1294)
		lx, ly := f32(28), f32(34)
		pop_l := ws_pop_build(&g_app, lx, ly, 0, 0)
		pr_l := Rect{lx, ly, WS_POP_W, pop_l.h}
		draw_surface(&dl, pr_l, 4, 14.0, &th, 2)
		old_l := clip_push(&dl, pr_l)
		ws_pop_draw(&dl, &g_app, &pop_l, pr_l, nil, &th, -100, -100)
		dl.clip = old_l

		// Right: armed "Confirm approve?" state (hovering first artifact row)
		g_pr_approve.stage = .Armed
		g_pr_approve.armed_at = 10.0
		rx, ry := f32(356), f32(34)
		pop_r := ws_pop_build(&g_app, rx, ry, 0, 0)
		pr_r := Rect{rx, ry, WS_POP_W, pop_r.h}
		draw_surface(&dl, pr_r, 4, 14.0, &th, 2)
		old_r := clip_push(&dl, pr_r)
		art0 := ws_pop_pr_art_rect(&pop_r, rx, 0)
		ws_pop_draw(&dl, &g_app, &pop_r, pr_r, nil, &th, art0.x + 20, art0.y + 10)
		dl.clip = old_r

		bg := th.surfaces[1]; bg[3] = 1
		path := fmt.tprintf("%s/pr-popover-approve-%s.png", PR_MEM_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	// 2. PR Artifact Viewer modal: rendered Markdown + HTML source with "Open in browser".
	md_sample := strings.concatenate({
		"## Test summary\n\n",
		"All **42** unit tests passed across macOS arm64, Linux amd64, and Windows amd64.\n\n",
		"- `pr_tracking`: approve eligibility and 3 s auto-disarm\n",
		"- `pr_artifacts`: commit SHA filtering and 60 s cache TTL\n",
		"- `diff_pane`: chat file link resolution in unified patches\n\n",
		"```odin\n",
		"testing.expect(t, prt_pr_can_approve(.Open, \"alice\", \"bob\", false))\n",
		"```\n",
	}, context.temp_allocator)
	for dark in ([2]bool{true, false}) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		w, h := f32(720), f32(420)
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)

		g_pr_art_viewer = {open = true, artifact_id = 501, size_bytes = 4210, kind = .Markdown, content = md_sample}
		ws_set(g_pr_art_viewer.name_buf[:], &g_pr_art_viewer.name_len, "test-summary.md")
		pr_artifact_viewer_draw(&dl, &g_app, w, h, 1.0, &th, -100, -100)

		bg := th.surfaces[1]; bg[3] = 1
		path := fmt.tprintf("%s/pr-artifact-viewer-%s.png", PR_MEM_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}
	g_pr_art_viewer.content = "" // borrowed from temp_allocator, do not free on restore

	// 2b. PR Artifact Viewer modal: HTML source view + "Open in browser" button.
	html_sample := strings.concatenate({
		"<!doctype html>\n",
		"<html lang=\"en\">\n",
		"<head>\n",
		"  <meta charset=\"utf-8\">\n",
		"  <title>Coverage Report — PR #1294</title>\n",
		"</head>\n",
		"<body>\n",
		"  <h1>Coverage summary</h1>\n",
		"  <!-- 94.2% statements covered across 6 modules -->\n",
		"  <p class=\"metric\">Statements: <strong>94.2%</strong></p>\n",
		"</body>\n",
		"</html>\n",
	}, context.temp_allocator)
	for dark in ([2]bool{true, false}) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		w, h := f32(720), f32(360)
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)

		g_pr_art_viewer = {open = true, artifact_id = 502, size_bytes = 48_128, kind = .Html, content = html_sample}
		ws_set(g_pr_art_viewer.name_buf[:], &g_pr_art_viewer.name_len, "coverage-report.html")
		pr_artifact_viewer_draw(&dl, &g_app, w, h, 1.0, &th, -100, -100)

		bg := th.surfaces[1]; bg[3] = 1
		path := fmt.tprintf("%s/pr-artifact-html-%s.png", PR_MEM_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}
	g_pr_art_viewer.content = ""

	// 3. Memory-Pressure Warning Banner with per-session RSS and Move + Stop actions.
	append(&g_remote.hosts, Remote_Host_Entry{name = strings.clone("forge")})
	g_mem_pressure = {
		started     = true,
		level       = .Warning,
		visible     = true,
		total_bytes = u64((1434 + 960 + 640) * 1024 * 1024),
		row_count   = 3,
	}
	r0 := &g_mem_pressure.rows[0]
	ws_set(r0.agent_id_buf[:], &r0.agent_id_len, "s-claude")
	ws_set(r0.label_buf[:], &r0.label_len, "Claude — Fix auth timeout")
	r0.logo = .Claude
	r0.rss_bytes = u64(1_503_238_554) // 1.4 GB
	r0.can_move = true

	r1 := &g_mem_pressure.rows[1]
	ws_set(r1.agent_id_buf[:], &r1.agent_id_len, "s-codex")
	ws_set(r1.label_buf[:], &r1.label_len, "Codex — Refactor glyph atlas")
	r1.logo = tui_agent_logo_id(.Codex)
	r1.rss_bytes = u64(960 * 1024 * 1024)
	r1.can_move = true

	r2 := &g_mem_pressure.rows[2]
	ws_set(r2.agent_id_buf[:], &r2.agent_id_len, "s-term")
	ws_set(r2.label_buf[:], &r2.label_len, "Terminal — cargo test")
	r2.logo = .None
	r2.rss_bytes = u64(640 * 1024 * 1024)
	r2.can_move = true

	for dark in ([2]bool{true, false}) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)
		w, h := f32(580), f32(200)
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)
		sheet := Rect{12, 12, w - 24, h - 24}
		draw_rect(&dl, sheet, th.surfaces[2], 12.0, th.border, 1.0)
		// First pass captures hit boxes so we can render with realistic hover on Row 0's Move button.
		mem_pressure_draw(&dl, &g_app, &th, sheet, 32.0, -100, -100, false)
		dl.count = 0
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)
		draw_rect(&dl, sheet, th.surfaces[2], 12.0, th.border, 1.0)
		hx := g_mem_pressure.row_hits[0].move_r.x + g_mem_pressure.row_hits[0].move_r.w * 0.5
		hy := g_mem_pressure.row_hits[0].move_r.y + g_mem_pressure.row_hits[0].move_r.h * 0.5
		mem_pressure_draw(&dl, &g_app, &th, sheet, 32.0, hx, hy, false)

		bg := th.surfaces[1]; bg[3] = 1
		path := fmt.tprintf("%s/memory-pressure-banner-%s.png", PR_MEM_PNG_OUT, dark ? "dark" : "light")
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}
}
