package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Hermetic tests for GitHub PR review threads (pr_review_threads.odin):
// - URL & cursor validation
// - GraphQL pagination (threads + replies), cycle detection, budget cap, GraphQL errors, zero leaks
// - Thread-to-diff-line mapping (RIGHT, LEFT, multi-line, outdated fallback, off-hunk file top, Unified + Split)
// - Reply / Resolve / Unresolve / Fix-with-agent payloads and responses
// - Cache TTL, git ref/push invalidation, debounce, and failure backoff
// - Headless Metal visual capture (dark + light + open reply/resolved) when DIRI_PR_REVIEW_PNG=<dir>

@(test)
test_pr_review_url_and_cursor_validation :: proc(t: ^testing.T) {
	owner, name, num, ok := pr_review_parse_pr_url("https://github.com/cristicretu/diri/pull/1752")
	testing.expect(t, ok, "valid PR URL")
	testing.expect_value(t, owner, "cristicretu")
	testing.expect_value(t, name, "diri")
	testing.expect_value(t, num, 1752)

	owner, name, num, ok = pr_review_parse_pr_url("  https://github.com/acme/repo-1.2/pull/42/files#diff-1  ")
	testing.expect(t, ok, "valid PR URL with suffix")
	testing.expect_value(t, owner, "acme")
	testing.expect_value(t, name, "repo-1.2")
	testing.expect_value(t, num, 42)

	for bad in ([?]string{
		"",
		"http://github.com/a/b/pull/1",
		"https://evil.com/a/b/pull/1",
		"https://github.com/../b/pull/1",
		"https://github.com/a/b/issues/1",
		"https://github.com/a/b/pull/0",
		"https://github.com/a/b/pull/abc",
		"https://github.com/a/b/pull/-5",
	}) {
		_, _, _, bok := pr_review_parse_pr_url(bad)
		testing.expectf(t, !bok, "should reject %q", bad)
	}

	testing.expect(t, pr_review_valid_cursor("Y3Vyc29yOnYyOpHOAB1234=="), "valid base64 cursor")
	testing.expect(t, !pr_review_valid_cursor(""), "empty cursor rejected")
	testing.expect(t, !pr_review_valid_cursor("bad cursor"), "space rejected")
	testing.expect(t, !pr_review_valid_cursor("line\nbreak"), "control char rejected")
}

@(private = "file")
Pr_Test_Mock_Server :: struct {
	responses: []string,
	calls:     int,
	payloads:  [dynamic]string,
}

@(private = "file")
pr_test_mock_call :: proc(
	payload: string,
	max_bytes: int,
	ud: rawptr,
	allocator: runtime.Allocator,
) -> (
	stdout: string,
	truncated: bool,
	err: Pr_Review_Err,
	err_msg: string,
) {
	srv := (^Pr_Test_Mock_Server)(ud)
	append(&srv.payloads, strings.clone(payload, context.temp_allocator))
	if srv.calls >= len(srv.responses) {
		return "", false, .Decode, "unexpected extra call"
	}
	resp := srv.responses[srv.calls]
	srv.calls += 1
	if max_bytes > 0 && len(resp) > max_bytes {
		return "", true, .Budget_Exceeded, "truncated"
	}
	return strings.clone(resp, allocator), false, .None, ""
}

@(test)
test_pr_review_graphql_pagination_and_zero_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	page1 := `{
		"data": {
			"repository": {
				"pullRequest": {
					"reviewThreads": {
						"pageInfo": {"hasNextPage": true, "endCursor": "CUR_T1"},
						"nodes": [
							{
								"id": "PRRT_1",
								"isResolved": false,
								"isOutdated": false,
								"path": "src/auth.odin",
								"line": 42,
								"startLine": 40,
								"originalLine": 42,
								"originalStartLine": 40,
								"diffSide": "RIGHT",
								"startDiffSide": "RIGHT",
								"comments": {
									"pageInfo": {"hasNextPage": true, "endCursor": "CUR_C1"},
									"nodes": [
										{
											"id": "PRRC_1",
											"url": "https://github.com/acme/app/pull/7#discussion_r1",
											"body": "Check nil before dereferencing session.",
											"createdAt": "2026-12-27T10:00:00Z",
											"author": {"login": "alex"},
											"viewerDidAuthor": false,
											"replyTo": null
										}
									]
								}
							}
						]
					}
				}
			}
		}
	}`
	replies_page2 := `{
		"data": {
			"node": {
				"comments": {
					"pageInfo": {"hasNextPage": false, "endCursor": null},
					"nodes": [
						{
							"id": "PRRC_2",
							"url": "https://github.com/acme/app/pull/7#discussion_r2",
							"body": "Good catch, should we return false or an error?",
							"createdAt": "2026-12-27T10:05:00Z",
							"author": null,
							"viewerDidAuthor": true,
							"replyTo": {"id": "PRRC_1"}
						}
					]
				}
			}
		}
	}`
	page2 := `{
		"data": {
			"repository": {
				"pullRequest": {
					"reviewThreads": {
						"pageInfo": {"hasNextPage": false, "endCursor": null},
						"nodes": [
							{
								"id": "PRRT_2",
								"isResolved": true,
								"isOutdated": true,
								"path": "src/auth.odin",
								"line": null,
								"startLine": null,
								"originalLine": 18,
								"originalStartLine": null,
								"diffSide": "LEFT",
								"startDiffSide": "LEFT",
								"comments": {
									"pageInfo": {"hasNextPage": false, "endCursor": null},
									"nodes": [
										{
											"id": "PRRC_3",
											"url": "https://github.com/acme/app/pull/7#discussion_r3",
											"body": "Old cleanup path can be deleted.",
											"createdAt": "2026-12-26T15:00:00Z",
											"author": {"login": "maya"},
											"viewerDidAuthor": false,
											"replyTo": null
										}
									]
								}
							}
						]
					}
				}
			}
		}
	}`

	resps := [3]string{page1, replies_page2, page2}
	srv := Pr_Test_Mock_Server{responses = resps[:], payloads = make([dynamic]string, 0, 4, context.temp_allocator)}
	threads, err, emsg := pr_review_fetch_threads_with("acme", "app", 7, PR_REVIEW_TOTAL_BUDGET, PR_REVIEW_OUTPUT_LIMIT, pr_test_mock_call, &srv, alloc)
	testing.expect_value(t, err, Pr_Review_Err.None)
	testing.expect_value(t, emsg, "")
	testing.expect_value(t, srv.calls, 3)
	testing.expect_value(t, len(threads), 2)

	t0 := &threads[0]
	testing.expect_value(t, t0.id, "PRRT_1")
	testing.expect_value(t, t0.path, "src/auth.odin")
	testing.expect_value(t, t0.line, i32(42))
	testing.expect_value(t, t0.start_line, i32(40))
	testing.expect_value(t, t0.diff_side, Pr_Diff_Side.Right)
	testing.expect_value(t, t0.is_resolved, false)
	testing.expect_value(t, len(t0.comments), 2)
	testing.expect_value(t, t0.comments[0].author, "alex")
	testing.expect_value(t, t0.comments[1].author, "ghost") // null author fallback
	testing.expect_value(t, t0.comments[1].reply_to_id, "PRRC_1")

	t1 := &threads[1]
	testing.expect_value(t, t1.id, "PRRT_2")
	testing.expect_value(t, t1.line, i32(0))
	testing.expect_value(t, t1.original_line, i32(18))
	testing.expect_value(t, t1.diff_side, Pr_Diff_Side.Left)
	testing.expect_value(t, t1.is_resolved, true)
	testing.expect_value(t, t1.is_outdated, true)

	// Verify pagination variables were passed cleanly.
	testing.expect(t, strings.contains(srv.payloads[1], `"after":"CUR_C1"`), "reply page cursor")
	testing.expect(t, strings.contains(srv.payloads[2], `"after":"CUR_T1"`), "thread page cursor")

	pr_review_threads_free(&threads, alloc)

	// Cycle detection: repeating CUR_T1 must fail cleanly with zero leaks.
	cycle_resps := [2]string{page1, page1}
	// Replace replies call so page1 has no comment pagination for cycle test.
	cycle_page := `{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":true,"endCursor":"SAME"},"nodes":[]}}}}}`
	cycle_resps = {cycle_page, cycle_page}
	srv2 := Pr_Test_Mock_Server{responses = cycle_resps[:], payloads = make([dynamic]string, 0, 4, context.temp_allocator)}
	c_threads, cerr, _ := pr_review_fetch_threads_with("acme", "app", 7, PR_REVIEW_TOTAL_BUDGET, PR_REVIEW_OUTPUT_LIMIT, pr_test_mock_call, &srv2, alloc)
	testing.expect_value(t, cerr, Pr_Review_Err.Decode)
	testing.expect_value(t, len(c_threads), 0)

	// Output budget enforcement: budget smaller than page1 must return Budget_Exceeded with zero leaks.
	srv3 := Pr_Test_Mock_Server{responses = resps[:], payloads = make([dynamic]string, 0, 4, context.temp_allocator)}
	b_threads, berr, _ := pr_review_fetch_threads_with("acme", "app", 7, 128, 128, pr_test_mock_call, &srv3, alloc)
	testing.expect_value(t, berr, Pr_Review_Err.Budget_Exceeded)
	testing.expect_value(t, len(b_threads), 0)

	// GraphQL errors array must return Graphql_Error with message and zero leaks.
	err_resps := [1]string{`{"errors":[{"message":"Resource not accessible by integration"}]}`}
	srv4 := Pr_Test_Mock_Server{responses = err_resps[:], payloads = make([dynamic]string, 0, 2, context.temp_allocator)}
	e_threads, eerr, e_msg := pr_review_fetch_threads_with("acme", "app", 7, PR_REVIEW_TOTAL_BUDGET, PR_REVIEW_OUTPUT_LIMIT, pr_test_mock_call, &srv4, alloc)
	testing.expect_value(t, eerr, Pr_Review_Err.Graphql_Error)
	testing.expect_value(t, e_msg, "Resource not accessible by integration")
	testing.expect_value(t, len(e_threads), 0)

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_pr_review_mutations_and_agent_prompt :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	// Reply mutation payload must be valid JSON with proper escaping.
	rep_json := pr_review_build_reply_mutation("PRRT_99", "Fixed in \"next\" commit.\nPTAL!")
	val, jerr := json.parse(transmute([]u8)rep_json, allocator = context.temp_allocator)
	testing.expect_value(t, jerr, json.Error.None)
	root := val.(json.Object)
	vars := root["variables"].(json.Object)
	testing.expect_value(t, json_obj_str(vars, "threadId"), "PRRT_99")
	testing.expect_value(t, json_obj_str(vars, "body"), "Fixed in \"next\" commit.\nPTAL!")
	testing.expect(t, strings.contains(json_obj_str(root, "query"), "addPullRequestReviewThreadReply"), "reply mutation name")

	// Resolve & Unresolve payloads.
	res_json := pr_review_build_resolve_mutation("PRRT_99", true)
	testing.expect(t, strings.contains(res_json, "resolveReviewThread"), "resolve mutation")
	unres_json := pr_review_build_resolve_mutation("PRRT_99", false)
	testing.expect(t, strings.contains(unres_json, "unresolveReviewThread"), "unresolve mutation")

	// Parse reply response and verify zero leaks.
	reply_resp := `{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"PRRC_99","url":"https://github.com/a/b/pull/1#r99","body":"Done!","createdAt":"2026-12-27T12:00:00Z","author":{"login":"giga"},"viewerDidAuthor":true,"replyTo":{"id":"PRRC_1"}}}}}`
	c, rerr, _ := pr_review_parse_reply_resp(reply_resp, alloc)
	testing.expect_value(t, rerr, Pr_Review_Err.None)
	testing.expect_value(t, c.id, "PRRC_99")
	testing.expect_value(t, c.author, "giga")
	testing.expect_value(t, c.body, "Done!")
	pr_review_comment_free(&c, alloc)

	// Parse resolve & unresolve responses.
	tid, is_res, serr, _ := pr_review_parse_resolve_resp(`{"data":{"resolveReviewThread":{"thread":{"id":"PRRT_99","isResolved":true}}}}`, true)
	testing.expect_value(t, serr, Pr_Review_Err.None)
	testing.expect_value(t, tid, "PRRT_99")
	testing.expect_value(t, is_res, true)

	tid2, is_res2, uerr, _ := pr_review_parse_resolve_resp(`{"data":{"unresolveReviewThread":{"thread":{"id":"PRRT_99","isResolved":false}}}}`, false)
	testing.expect_value(t, uerr, Pr_Review_Err.None)
	testing.expect_value(t, tid2, "PRRT_99")
	testing.expect_value(t, is_res2, false)

	// Agent prompt formatting: file path, line range, snippet, and full thread.
	th := Pr_Review_Thread{
		id          = "PRRT_1",
		path        = "src/a.txt",
		line        = 4,
		start_line  = 2,
		diff_side   = .Right,
		is_outdated = false,
		comments    = make([dynamic]Pr_Review_Comment, 0, 2, context.temp_allocator),
	}
	append(&th.comments, Pr_Review_Comment{author = "alex", body = "Rename TWO back to lowercase."})
	append(&th.comments, Pr_Review_Comment{author = "maya", body = "Agreed, keep it consistent."})

	p := diff_parse_patch(DIFF_TEST_PATCH)
	defer diff_patch_destroy(&p)
	snip := pr_review_extract_snippet(&p, &th)
	testing.expect(t, strings.contains(snip, "+TWO\n"), "snippet includes added line")
	prompt := pr_review_agent_prompt(&th, snip)
	testing.expect(t, strings.contains(prompt, "src/a.txt:2-4\n"), "prompt has exact path and range")
	testing.expect(t, strings.contains(prompt, "> +TWO\n"), "prompt quotes snippet")
	testing.expect(t, strings.contains(prompt, "@alex: Rename TWO back to lowercase."), "prompt includes first comment")
	testing.expect(t, strings.contains(prompt, "@maya: Agreed, keep it consistent."), "prompt includes follow-up")

	// Outdated LEFT thread prompt marks both (old) and (outdated).
	old_th := Pr_Review_Thread{
		id            = "PRRT_OLD",
		path          = "src/a.txt",
		line          = 0,
		original_line = 2,
		diff_side     = .Left,
		is_outdated   = true,
		comments      = make([dynamic]Pr_Review_Comment, 0, 1, context.temp_allocator),
	}
	append(&old_th.comments, Pr_Review_Comment{author = "alex", body = "Why drop this line?"})
	old_prompt := pr_review_agent_prompt(&old_th, "-two\n")
	testing.expect(t, strings.contains(old_prompt, "src/a.txt:2 (old) (outdated)\n"), "old + outdated markers")

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_pr_review_line_mapping_unified_and_split :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)

	pr_review_store_reset(&g_pr_rev)
	defer pr_review_store_reset(&g_pr_rev)

	p := diff_parse_patch(DIFF_TEST_PATCH)
	diff_enrich(&p, nil)
	res := Diff_Result{patch = p}
	v: Diff_View
	v.res = &res
	defer {
		delete(v.rows)
		delete(v.row_y)
		delete(v.file_row)
		delete(v.stops)
		delete(v.gaps)
		delete(v.expand)
		delete(v.collapsed)
		delete(v.edit_snip)
		diff_patch_destroy(&res.patch)
	}

	h := runtime.heap_allocator()
	e := new(Pr_Review_Cache_Entry, h)
	e.cwd = strings.clone("/tmp/repo", h)
	e.branch = strings.clone("feat/test", h)
	e.has_pr = true
	e.loaded = true
	e.threads = make([dynamic]Pr_Review_Thread, 0, 4, h)

	// 0: RIGHT line 4 on src/a.txt (unresolved)
	t0 := Pr_Review_Thread{id = strings.clone("T0", h), path = strings.clone("src/a.txt", h), line = 4, diff_side = .Right, comments = make([dynamic]Pr_Review_Comment, 0, 1, h)}
	append(&t0.comments, Pr_Review_Comment{id = strings.clone("C0", h), author = strings.clone("alex", h), body = strings.clone("Right-side comment", h)})
	// 1: LEFT line 2 on src/a.txt (deleted line "-two", unresolved)
	t1 := Pr_Review_Thread{id = strings.clone("T1", h), path = strings.clone("src/a.txt", h), line = 2, diff_side = .Left, comments = make([dynamic]Pr_Review_Comment, 0, 1, h)}
	append(&t1.comments, Pr_Review_Comment{id = strings.clone("C1", h), author = strings.clone("maya", h), body = strings.clone("Left-side comment", h)})
	// 2: Outdated line outside hunks (originalLine = 999 -> anchored at file top)
	t2 := Pr_Review_Thread{id = strings.clone("T2", h), path = strings.clone("src/a.txt", h), line = 0, original_line = 999, diff_side = .Right, is_outdated = true, comments = make([dynamic]Pr_Review_Comment, 0, 1, h)}
	append(&t2.comments, Pr_Review_Comment{id = strings.clone("C2", h), author = strings.clone("sam", h), body = strings.clone("Outdated off-hunk", h)})
	// 3: Resolved thread on RIGHT line 2 (hidden by default)
	t3 := Pr_Review_Thread{id = strings.clone("T3", h), path = strings.clone("src/a.txt", h), line = 2, diff_side = .Right, is_resolved = true, comments = make([dynamic]Pr_Review_Comment, 0, 1, h)}
	append(&t3.comments, Pr_Review_Comment{id = strings.clone("C3", h), author = strings.clone("lee", h), body = strings.clone("Resolved nit", h)})

	append(&e.threads, t0, t1, t2, t3)
	g_pr_rev.entries = make([dynamic]^Pr_Review_Cache_Entry, 0, 2, h)
	append(&g_pr_rev.entries, e)
	g_pr_rev.active_entry = e

	unres, resol := pr_review_counts()
	testing.expect_value(t, unres, 3)
	testing.expect_value(t, resol, 1)

	// Unified layout, show_resolved = false -> 3 PR_Thread rows (T2 at file top, T1 under -two, T0 under +four).
	diff_view_build_rows(&v, 800)
	pr_rows := make([dynamic]int, 0, 4, context.temp_allocator)
	for r, ri in v.rows {
		if r.kind == .PR_Thread do append(&pr_rows, ri)
	}
	testing.expect_value(t, len(pr_rows), 3)
	// T2 (off-hunk outdated) should sit right after file 0 header (row 1).
	testing.expect_value(t, v.rows[pr_rows[0]].a, i32(2))
	testing.expect_value(t, pr_rows[0], v.file_row[0] + 1)
	// T1 (LEFT line 2) sits immediately after the "-two" line row.
	testing.expect_value(t, v.rows[pr_rows[1]].a, i32(1))
	prev_o, _ := dv_row_nos(&v, v.rows[pr_rows[1] - 1])
	testing.expect_value(t, prev_o, i32(2))
	// T0 (RIGHT line 4) sits immediately after the "+four" line row.
	testing.expect_value(t, v.rows[pr_rows[2]].a, i32(0))
	_, prev_n := dv_row_nos(&v, v.rows[pr_rows[2] - 1])
	testing.expect_value(t, prev_n, i32(4))

	// Toggling show_resolved reveals T3 (4 total PR_Thread rows).
	g_pr_rev.show_resolved = true
	diff_view_build_rows(&v, 800)
	pr_cnt := 0
	for r in v.rows do if r.kind == .PR_Thread do pr_cnt += 1
	testing.expect_value(t, pr_cnt, 4)

	// Split layout also anchors both LEFT and RIGHT threads cleanly.
	v.layout = .Split
	diff_view_build_rows(&v, 800)
	split_cnt := 0
	for r in v.rows do if r.kind == .PR_Thread do split_cnt += 1
	testing.expect_value(t, split_cnt, 4)
}

@(test)
test_pr_review_cache_debounce_backoff_and_git_fingerprint :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Backoff doubles and caps cleanly.
	testing.expect_value(t, pr_review_failure_backoff(20, 160, 1), f64(20))
	testing.expect_value(t, pr_review_failure_backoff(20, 160, 2), f64(40))
	testing.expect_value(t, pr_review_failure_backoff(20, 160, 3), f64(80))
	testing.expect_value(t, pr_review_failure_backoff(20, 160, 4), f64(160))
	testing.expect_value(t, pr_review_failure_backoff(20, 160, 12), f64(160))

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	timing := Pr_Review_Timing{
		with_pr_ttl        = 120,
		without_pr_ttl     = 45,
		default_branch_ttl = 600,
		fail_init_backoff  = 20,
		fail_max_backoff   = 160,
		git_debounce       = 0.25,
	}

	e := new(Pr_Review_Cache_Entry, alloc)
	e.cwd = strings.clone("/tmp/repo", alloc)
	e.branch = strings.clone("feat/x", alloc)
	defer pr_review_entry_free(e, alloc)

	testing.expect(t, pr_review_cache_should_fetch(e, 100.0, false), "initial unloaded entry fetches")

	threads := make([dynamic]Pr_Review_Thread, 0, 1, alloc)
	append(&threads, Pr_Review_Thread{id = strings.clone("T1", alloc), path = strings.clone("a.odin", alloc), line = 10})
	pr_review_cache_apply_success(e, true, "https://github.com/a/b/pull/1", 1, threads, 100.0, timing, alloc)
	testing.expect(t, !pr_review_cache_should_fetch(e, 150.0, false), "fresh within TTL")
	testing.expect(t, pr_review_cache_should_fetch(e, 220.0, false), "stale past TTL")

	// Transient failure keeps last-good threads and schedules backoff.
	pr_review_cache_apply_failure(e, .Rate_Limited, 220.0, timing)
	testing.expect_value(t, len(e.threads), 1)
	testing.expect_value(t, e.failures, 1)
	testing.expect(t, !pr_review_cache_should_fetch(e, 230.0, false), "held during backoff")
	testing.expect(t, pr_review_cache_should_fetch(e, 240.0, false), "retries after backoff")

	// Git ref/push invalidation debounces for 0.25s then allows refetch immediately.
	pr_review_cache_invalidate_git(e, 225.0, timing)
	testing.expect(t, !pr_review_cache_should_fetch(e, 225.10, false), "debouncing")
	testing.expect(t, pr_review_cache_should_fetch(e, 225.30, false), "fires after debounce")

	// Git fingerprint changes when HEAD or remote ref changes on disk.
	dir := fmt.tprintf("%s/diri-pr-fp-%d-%d", os.get_env("TMPDIR", context.temp_allocator), os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/heads/feat", dir))
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/remotes/origin/feat", dir))
	defer os.remove_all(dir)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/.git/HEAD", dir), transmute([]u8)string("ref: refs/heads/feat/x\n")) == nil, "write HEAD")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/.git/refs/heads/feat/x", dir), transmute([]u8)string("1111111111111111111111111111111111111111\n")) == nil, "write local ref")
	fp1 := pr_review_git_fingerprint(dir, "feat/x")
	testing.expect(t, fp1 != 0, "fingerprint non-zero")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/.git/refs/remotes/origin/feat/x", dir), transmute([]u8)string("2222222222222222222222222222222222222222\n")) == nil, "write remote ref")
	fp2 := pr_review_git_fingerprint(dir, "feat/x")
	testing.expect(t, fp2 != fp1, "fingerprint changes after push updates remote ref")
}

// ── Headless Metal visual screenshot capture ────────────────────────────────

@(private = "file") PR_VIS_W :: f32(1440)
@(private = "file") PR_VIS_H :: f32(860)

@(private = "file")
PR_VIS_PATCH :: `diff --git a/src/session_cookie.odin b/src/session_cookie.odin
index 8e14a21..f9c2d10 100644
--- a/src/session_cookie.odin
+++ b/src/session_cookie.odin
@@ -10,15 +10,21 @@ Cookie_Opts :: struct {
 	max_age_sec: int,
 	http_only:   bool,
 	secure:      bool,
+	same_site:   Same_Site,
 }
 
 format_set_cookie :: proc(name, value: string, opts: Cookie_Opts, allocator := context.temp_allocator) -> string {
 	sb := strings.builder_make(allocator)
 	fmt.sbprintf(&sb, "%s=%s; Path=/", name, value)
 	if opts.max_age_sec > 0 {
 		fmt.sbprintf(&sb, "; Max-Age=%d", opts.max_age_sec)
 	}
-	if opts.http_only do strings.write_string(&sb, "; HttpOnly")
-	if opts.secure do strings.write_string(&sb, "; Secure")
+	if opts.http_only do strings.write_string(&sb, "; HttpOnly")
+	if opts.secure do strings.write_string(&sb, "; Secure")
+	switch opts.same_site {
+	case .Lax:    strings.write_string(&sb, "; SameSite=Lax")
+	case .Strict: strings.write_string(&sb, "; SameSite=Strict")
+	case .None:   strings.write_string(&sb, "; SameSite=None")
+	}
 	return strings.to_string(sb)
 }
diff --git a/src/auth_handler.odin b/src/auth_handler.odin
index 12ab34c..77de89f 100644
--- a/src/auth_handler.odin
+++ b/src/auth_handler.odin
@@ -40,7 +40,8 @@ issue_session :: proc(w: ^Response_Writer, token: string) {
 	hdr := format_set_cookie("diri_sid", token, Cookie_Opts{
 		max_age_sec = 86400,
 		http_only   = true,
 		secure      = true,
+		same_site   = .Lax,
 	})
 	response_set_header(w, "Set-Cookie", hdr)
 }
`

@(private = "file")
pr_vis_frames :: proc(n: int, name: string) { // literals only: app_frame frees temp memory
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	ev := [1]Event{{kind = .Mouse_Move, x = PR_VIS_W * 0.5, y = 8}}
	for _ in 0 ..< n {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(ev[:]), 1, PR_VIS_W, PR_VIS_H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	if len(name) == 0 do return
	dir := os.get_env("DIRI_PR_REVIEW_PNG", context.temp_allocator)
	if len(dir) == 0 do return
	_ = os.make_directory_all(dir)
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s.png", dir, name), context.temp_allocator), qc, PR_VIS_W, PR_VIS_H, &bg[0])
}

@(test)
test_pr_review_threads_visual :: proc(t: ^testing.T) {
	out_dir := os.get_env("DIRI_PR_REVIEW_PNG", context.temp_allocator)
	if len(out_dir) == 0 do return

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)

	home := fmt.aprintf("%s/../build/test-homes/pr-review-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	repo := fmt.aprintf("%s/repo", home)
	_ = os.make_directory_all(repo)
	defer {wl_remove_tree(home); delete(home); delete(repo)}

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		pr_review_store_reset(&g_pr_rev)
		diff_git_status_free(&g_dga.status)
		g_dv.res = nil
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	app_init()

	// Seed a realistic chat session + open Changes pane beside it.
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":236.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-cookie"}},"groups":[{{"name":"auth-service","path":"%s"}}],"threads":[`, repo)
	fmt.sbprintf(&b, `{{"id":"t-cookie","group_idx":0,"title":"Cookie SameSite hardening","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, repo, diri_now_unix())
	fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"Add SameSite attribute support to session cookies and default auth_handler to Lax.","steps":[]}},`)
	fmt.sbprintf(&b, `{{"from_user":false,"model_id":"claude-opus-5-5","text":"Added Same_Site to Cookie_Opts, emitted the attribute in format_set_cookie, and set same_site = .Lax in issue_session.","steps":[]}}`)
	strings.write_string(&b, "]}]}")
	state_path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)strings.to_string(b)) == nil) do return
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-cookie"))

	// Open the Changes pane in a split and inject our deterministic patch + open PR + review threads.
	diff_view_open(&g_app, repo, true)
	h := runtime.heap_allocator()
	res := new(Diff_Result, h)
	res.cwd = strings.clone(repo, h)
	res.scope = .Branch
	res.label = strings.clone("vs origin/main", h)
	res.patch = diff_parse_patch(PR_VIS_PATCH, h)
	diff_enrich(&res.patch, nil)
	res.serial = 9001
	defer diff_result_free(res)

	g_dv.scope = .Branch
	g_dv.layout = .Unified
	g_dv.res = res
	g_dv.dirty = true

	// Mock open PR status in footer (so PR #418 shows cleanly).
	diff_git_status_free(&g_dga.status)
	ws_set(g_dga.cwd[:], &g_dga.cwd_len, repo)
	g_dga.status = Diff_Git_Status{
		cwd         = strings.clone(repo, h),
		is_repo     = true,
		branch      = strings.clone("fix/cookie-samesite", h),
		upstream    = strings.clone("origin/fix/cookie-samesite", h),
		has_remote  = true,
		has_commits = true,
		has_open_pr = true,
		pr_number   = 418,
		pr_url      = strings.clone("https://github.com/acme/auth-service/pull/418", h),
		has_gh      = true,
		loaded      = true,
	}

	// Inject realistic GitHub PR review threads (unresolved multi-comment, unresolved LEFT/outdated, and 1 resolved).
	pr_review_store_reset(&g_pr_rev)
	e := new(Pr_Review_Cache_Entry, h)
	e.cwd = strings.clone(repo, h)
	e.branch = strings.clone("fix/cookie-samesite", h)
	e.pr_url = strings.clone("https://github.com/acme/auth-service/pull/418", h)
	e.pr_number = 418
	e.has_pr = true
	e.loaded = true
	e.next_refresh_at = pr_review_now() + 3600
	e.threads = make([dynamic]Pr_Review_Thread, 0, 3, h)

	th1 := Pr_Review_Thread{
		id            = strings.clone("PRRT_418_1", h),
		path          = strings.clone("src/session_cookie.odin", h),
		line          = 27,
		start_line    = 24,
		original_line = 27,
		diff_side     = .Right,
		comments      = make([dynamic]Pr_Review_Comment, 0, 2, h),
	}
	append(&th1.comments, Pr_Review_Comment{
		id         = strings.clone("C1", h),
		author     = strings.clone("sarah-chen", h),
		body       = strings.clone("Browsers reject SameSite=None unless Secure is also set. Should we force Secure when same_site == .None or return an error?", h),
		created_at = strings.clone("2026-12-27T14:20:00Z", h),
		url        = strings.clone("https://github.com/acme/auth-service/pull/418#discussion_r101", h),
	})
	append(&th1.comments, Pr_Review_Comment{
		id         = strings.clone("C2", h),
		author     = strings.clone("m-kowalski", h),
		body       = strings.clone("Good point — forcing Secure when SameSite=None avoids silently dropped cookies in Safari.", h),
		created_at = strings.clone("2026-12-27T15:05:00Z", h),
		url        = strings.clone("https://github.com/acme/auth-service/pull/418#discussion_r102", h),
	})

	th2 := Pr_Review_Thread{
		id            = strings.clone("PRRT_418_2", h),
		path          = strings.clone("src/auth_handler.odin", h),
		line          = 44,
		original_line = 44,
		diff_side     = .Right,
		comments      = make([dynamic]Pr_Review_Comment, 0, 1, h),
	}
	append(&th2.comments, Pr_Review_Comment{
		id         = strings.clone("C3", h),
		author     = strings.clone("sarah-chen", h),
		body       = strings.clone("Let's add a unit test covering Lax, Strict, and None in session_cookie_tests.odin.", h),
		created_at = strings.clone("2026-12-27T15:12:00Z", h),
		url        = strings.clone("https://github.com/acme/auth-service/pull/418#discussion_r103", h),
	})

	th3 := Pr_Review_Thread{
		id            = strings.clone("PRRT_418_3", h),
		path          = strings.clone("src/session_cookie.odin", h),
		line          = 13,
		original_line = 13,
		diff_side     = .Right,
		is_resolved   = true,
		is_outdated   = true,
		comments      = make([dynamic]Pr_Review_Comment, 0, 1, h),
	}
	append(&th3.comments, Pr_Review_Comment{
		id         = strings.clone("C4", h),
		author     = strings.clone("m-kowalski", h),
		body       = strings.clone("Nit: align the struct field spacing with secure.", h),
		created_at = strings.clone("2026-12-27T11:00:00Z", h),
		url        = strings.clone("https://github.com/acme/auth-service/pull/418#discussion_r100", h),
	})

	append(&e.threads, th1, th2, th3)
	g_pr_rev.entries = make([dynamic]^Pr_Review_Cache_Entry, 0, 2, h)
	append(&g_pr_rev.entries, e)
	g_pr_rev.active_entry = e
	g_dv.dirty = true

	// 1. Dark mode: unresolved inline PR review threads + "1 resolved" toggle.
	pr_vis_frames(20, "pr-review-dark")

	// 2. Light mode: same state.
	toggle_dark_mode(&g_app)
	pr_vis_frames(20, "pr-review-light")

	// 3. Dark mode with resolved thread expanded + inline Reply composer open on th1.
	toggle_dark_mode(&g_app)
	g_pr_rev.show_resolved = true
	g_pr_rev.reply_thread = strings.clone("PRRT_418_1", h)
	_ = field_append_text(&g_pr_rev.reply_field, "Will force Secure whenever SameSite=None is selected.", true)
	g_dv.dirty = true
	pr_vis_frames(5, "")
	g_dv.scroll.offset = 240
	scroll_area_still(&g_dv.scroll)
	pr_vis_frames(15, "pr-review-reply-dark")

	// 4. Verify "Fix with agent" hands the thread straight into the chat composer!
	ok_send := pr_review_send_to_agent(&g_app, &g_dv, 0)
	testing.expect(t, ok_send, "Fix with agent delivers prompt")
	comp := field_str(&g_app.composer_field)
	testing.expect(t, strings.contains(comp, "src/session_cookie.odin:24-27"), "composer got file + line range")
	testing.expect(t, strings.contains(comp, "@sarah-chen:"), "composer got reviewer thread")
}
