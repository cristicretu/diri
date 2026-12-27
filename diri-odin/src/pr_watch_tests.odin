package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// HERMETIC UNIT TESTS & HEADLESS METAL VISUAL CAPTURE FOR PR WATCH REACTOR
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_pr_watch_url_detection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// 1. Canonical extraction from varied formats.
	m, at, _ := pr_extract_url_from_line("Opened [PR #1746](https://github.com/cristicretu/diri/pull/1746/files) for review.")
	testing.expect(t, at >= 0, "extracts markdown PR URL")
	testing.expect_value(t, m.number, 1746)
	testing.expect_value(t, m.owner, "cristicretu")
	testing.expect_value(t, m.repo, "diri")
	testing.expect_value(t, m.url, "https://github.com/cristicretu/diri/pull/1746")

	// Bare domain without scheme.
	m2, at2, _ := pr_extract_url_from_line("See github.com/acme/parser/pull/42.")
	testing.expect(t, at2 >= 0, "extracts bare github.com PR URL")
	testing.expect_value(t, m2.number, 42)
	testing.expect_value(t, m2.url, "https://github.com/acme/parser/pull/42")

	// Reject malformed URLs and lookalike hosts.
	_, bad1, _ := pr_extract_url_from_line("https://notgithub.com/acme/parser/pull/42")
	testing.expect_value(t, bad1, -1)
	_, bad2, _ := pr_extract_url_from_line("https://github.com/acme/parser/pull/0")
	testing.expect_value(t, bad2, -1)
	_, bad3, _ := pr_extract_url_from_line("https://github.com/acme/parser/issues/42")
	testing.expect_value(t, bad3, -1)

	// 2. Turn detection prefers `gh pr create` output over earlier mentioned PRs and ignores --body args.
	steps := []string{
		"Checked existing https://github.com/cristicretu/diri/pull/1001",
		`Run gh pr create --title "feat: pr watch" --body "follows https://github.com/cristicretu/diri/pull/999"`,
	}
	tool_outs := []string{
		"https://github.com/cristicretu/diri/pull/1746\n",
	}
	best, found := pr_detect_from_turn_output("All checks green. Opened PR #1746.", steps, tool_outs)
	testing.expect(t, found, "detects created PR from tool output")
	testing.expect(t, best.created, "marks created PR")
	testing.expect_value(t, best.number, 1746)
	testing.expect_value(t, best.url, "https://github.com/cristicretu/diri/pull/1746")

	// 3. Direct assistant output URL detection when no tool output is present.
	best2, found2 := pr_detect_from_turn_output("I opened the PR at https://github.com/cristicretu/diri/pull/1800.", nil, nil)
	testing.expect(t, found2, "detects PR URL from assistant prose")
	testing.expect(t, best2.created, "create prose sets created=true")
	testing.expect_value(t, best2.number, 1800)

	// 4. Plain mentioned URL without create marker still returns found=true, created=false.
	best3, found3 := pr_detect_from_turn_output("Reviewing https://github.com/cristicretu/diri/pull/1801 now.", nil, nil)
	testing.expect(t, found3, "detects mentioned PR URL")
	testing.expect(t, !best3.created, "plain mention is not marked created")
	testing.expect_value(t, best3.number, 1801)
}

@(test)
test_pr_watch_state_json_roundtrip_and_no_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	{
		context.allocator = mem.tracking_allocator(&track)
		s: Store_State
		store_state_init(&s)
		defer store_state_destroy(&s)

		append(&s.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})

		// Thread 1: linked PR with watch + dedup state.
		th1 := Store_Thread{
			id         = strings.clone("t-pr-1"),
			group_idx  = 0,
			title      = strings.clone("PR watch reactor"),
			cwd        = strings.clone("/tmp/diri"),
			model_id   = strings.clone("claude-opus-5-5"),
			updated_at = 1798377000,
			pr = Thread_PR_Link{
				number                  = 1746,
				url                     = strings.clone("https://github.com/cristicretu/diri/pull/1746"),
				title                   = strings.clone("feat: PR Watch Reactor"),
				branch                  = strings.clone("odin/t3-w2-7-pr-watch-reactor"),
				head_sha                = strings.clone("abc1234deadbeef"),
				state                   = .Open,
				checks                  = .Failing,
				review                  = .Changes_Requested,
				checks_failed           = 2,
				checks_passed           = 4,
				checks_pending          = 1,
				watch                   = true,
				watch_handled_sha       = strings.clone("abc1234deadbeef"),
				watch_handled_checks    = strings.clone("ci/test\nci/lint"),
				watch_handled_review_id = strings.clone("PRR_kwDO12345"),
				watch_wake_count        = 2,
				polled_at               = 1798377999,
			},
		}
		append(&s.threads, th1)

		// Thread 2: no linked PR (must emit zero pr_* keys in state.json).
		th2 := Store_Thread{
			id         = strings.clone("t-plain-2"),
			group_idx  = 0,
			title      = strings.clone("Refactor tokenizer"),
			cwd        = strings.clone("/tmp/diri"),
			model_id   = strings.clone("claude-opus-5-5"),
			updated_at = 1798376000,
		}
		append(&s.threads, th2)

		sb := strings.builder_make()
		defer strings.builder_destroy(&sb)
		store_state_write_json(&sb, &s)
		raw := strings.to_string(sb)

		// Verify additive keys are present for Thread 1 and absent for Thread 2.
		testing.expect(t, strings.contains(raw, `"pr_number":1746`), "pr_number serialized")
		testing.expect(t, strings.contains(raw, `"pr_checks":"failing"`), "pr_checks serialized")
		testing.expect(t, strings.contains(raw, `"pr_review":"changes_requested"`), "pr_review serialized")
		testing.expect(t, strings.contains(raw, `"pr_watch":true`), "pr_watch serialized")
		idx_t2 := strings.index(raw, `"t-plain-2"`)
		testing.expect(t, idx_t2 > 0 && !strings.contains(raw[idx_t2:], `"pr_number"`), "threads without a PR emit zero pr_* clutter")

		// Round-trip 1: general json.Object parser.
		parsed_obj: Store_State
		store_state_init(&parsed_obj)
		defer store_state_destroy(&parsed_obj)
		val, jerr := json.parse(transmute([]u8)raw)
		testing.expect_value(t, jerr, json.Error.None)
		defer json.destroy_value(val)
		if root, ok := val.(json.Object); ok {
			testing.expect(t, store_state_parse_whole(root, &parsed_obj), "json.Object parse succeeds")
		}
		testing.expect_value(t, len(parsed_obj.threads), 2)
		if len(parsed_obj.threads) == 2 {
			p := &parsed_obj.threads[0].pr
			testing.expect_value(t, p.number, 1746)
			testing.expect_value(t, p.url, "https://github.com/cristicretu/diri/pull/1746")
			testing.expect_value(t, p.title, "feat: PR Watch Reactor")
			testing.expect_value(t, p.branch, "odin/t3-w2-7-pr-watch-reactor")
			testing.expect_value(t, p.head_sha, "abc1234deadbeef")
			testing.expect_value(t, p.state, Pr_State.Open)
			testing.expect_value(t, p.checks, Pr_Checks_State.Failing)
			testing.expect_value(t, p.review, Pr_Review_State.Changes_Requested)
			testing.expect_value(t, p.checks_failed, 2)
			testing.expect_value(t, p.checks_passed, 4)
			testing.expect_value(t, p.checks_pending, 1)
			testing.expect_value(t, p.watch, true)
			testing.expect_value(t, p.watch_handled_sha, "abc1234deadbeef")
			testing.expect_value(t, p.watch_handled_checks, "ci/test\nci/lint")
			testing.expect_value(t, p.watch_handled_review_id, "PRR_kwDO12345")
			testing.expect_value(t, p.watch_wake_count, 2)
			testing.expect_value(t, p.polled_at, i64(1798377999))
			testing.expect(t, !pr_link_has(&parsed_obj.threads[1].pr), "plain thread stays unlinked")
		}

		// Round-trip 2: fast streaming state.json parser (`store_state_parse_json` -> `sjp_parse_thread`).
		parsed_fast: Store_State
		store_state_init(&parsed_fast)
		defer store_state_destroy(&parsed_fast)
		testing.expect(t, store_state_parse_json(transmute([]u8)raw, &parsed_fast), "fast streaming parser succeeds")
		testing.expect_value(t, len(parsed_fast.threads), 2)
		if len(parsed_fast.threads) == 2 {
			p := &parsed_fast.threads[0].pr
			testing.expect_value(t, p.number, 1746)
			testing.expect_value(t, p.url, "https://github.com/cristicretu/diri/pull/1746")
			testing.expect_value(t, p.state, Pr_State.Open)
			testing.expect_value(t, p.checks, Pr_Checks_State.Failing)
			testing.expect_value(t, p.review, Pr_Review_State.Changes_Requested)
			testing.expect_value(t, p.checks_failed, 2)
			testing.expect_value(t, p.checks_passed, 4)
			testing.expect_value(t, p.checks_pending, 1)
			testing.expect_value(t, p.watch, true)
			testing.expect_value(t, p.watch_handled_sha, "abc1234deadbeef")
			testing.expect_value(t, p.watch_handled_checks, "ci/test\nci/lint")
			testing.expect_value(t, p.watch_handled_review_id, "PRR_kwDO12345")
			testing.expect_value(t, p.watch_wake_count, 2)
			testing.expect_value(t, p.polled_at, i64(1798377999))
			testing.expect(t, !pr_link_has(&parsed_fast.threads[1].pr), "plain thread stays unlinked in fast parser")
		}
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_pr_watch_gh_json_parsing_and_rate_limit :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	view_js := `{
		"number": 1746,
		"title": "feat: PR Watch Reactor",
		"url": "https://github.com/cristicretu/diri/pull/1746",
		"state": "OPEN",
		"isDraft": false,
		"headRefName": "odin/t3-w2-7-pr-watch-reactor",
		"headRefOid": "1111111aaaaaaa",
		"reviewDecision": "CHANGES_REQUESTED",
		"statusCheckRollup": [
			{"__typename": "CheckRun", "name": "build-macos", "status": "COMPLETED", "conclusion": "SUCCESS"},
			{"__typename": "CheckRun", "name": "unit-tests", "status": "COMPLETED", "conclusion": "FAILURE"},
			{"__typename": "StatusContext", "context": "ci/lint", "state": "ERROR"},
			{"__typename": "CheckRun", "name": "build-linux", "status": "IN_PROGRESS", "conclusion": ""}
		],
		"latestReviews": [
			{"id": "PRR_old", "author": {"login": "bob"}, "state": "COMMENTED", "submittedAt": "2026-12-27T10:00:00Z", "body": "nice"},
			{"id": "PRR_req1", "author": {"login": "alice"}, "state": "CHANGES_REQUESTED", "submittedAt": "2026-12-27T12:00:00Z", "body": "Please handle rate limit backoff."}
		]
	}`

	snap, ok := pr_watch_parse_gh_view(view_js)
	testing.expect(t, ok, "parses gh pr view JSON")
	testing.expect_value(t, snap.number, 1746)
	testing.expect_value(t, snap.state, Pr_State.Open)
	testing.expect_value(t, snap.checks, Pr_Checks_State.Failing)
	testing.expect_value(t, snap.checks_failed, 2)
	testing.expect_value(t, snap.checks_passed, 1)
	testing.expect_value(t, snap.checks_pending, 1)
	testing.expect_value(t, len(snap.failed_check_names), 2)
	if len(snap.failed_check_names) == 2 {
		testing.expect_value(t, snap.failed_check_names[0], "ci/lint")
		testing.expect_value(t, snap.failed_check_names[1], "unit-tests")
	}
	testing.expect_value(t, snap.review, Pr_Review_State.Changes_Requested)
	testing.expect_value(t, snap.review_id, "PRR_req1")
	testing.expect_value(t, snap.review_author, "alice")
	testing.expect(t, strings.contains(snap.review_body, "rate limit backoff"), "captures review body excerpt")

	// `gh pr list` picks open PR over older merged PR.
	list_js := `[
		{"number": 1600, "title": "old", "url": "https://github.com/cristicretu/diri/pull/1600", "state": "MERGED", "isDraft": false, "headRefName": "feat/x", "headRefOid": "0000000", "statusCheckRollup": []},
		{"number": 1750, "title": "active", "url": "https://github.com/cristicretu/diri/pull/1750", "state": "OPEN", "isDraft": true, "headRefName": "feat/x", "headRefOid": "2222222", "statusCheckRollup": [{"name": "ci", "status": "COMPLETED", "conclusion": "SUCCESS"}]}
	]`
	lsnap, lok := pr_watch_parse_gh_list(list_js)
	testing.expect(t, lok, "parses gh pr list JSON")
	testing.expect_value(t, lsnap.number, 1750)
	testing.expect_value(t, lsnap.state, Pr_State.Draft)
	testing.expect_value(t, lsnap.checks, Pr_Checks_State.Passing)

	// Rate-limit detection.
	testing.expect(t, pr_watch_is_rate_limited("gh: API rate limit exceeded for user"), "detects primary rate limit")
	testing.expect(t, pr_watch_is_rate_limited("HTTP 429: Too Many Requests"), "detects 429")
	testing.expect(t, pr_watch_is_rate_limited("You have exceeded a secondary rate limit"), "detects secondary rate limit")
	testing.expect(t, !pr_watch_is_rate_limited("no pull requests found for branch"), "normal error is not rate limit")
}

@(test)
test_pr_watch_state_machine_dedup_and_no_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	{
		context.allocator = mem.tracking_allocator(&track)
		link: Thread_PR_Link
		defer pr_link_destroy(&link)

		testing.expect(t, pr_link_bind(&link, 1746, "https://github.com/cristicretu/diri/pull/1746", "odin/pr-watch"))
		testing.expect(t, !link.watch, "watch is opt-in (off by default)")

		// 1. Light status sync with watch OFF: updates checks/review but never wakes.
		fail_one := []string{"unit-tests"}
		snap1 := Pr_Watch_Snapshot{
			number             = 1746,
			url                = "https://github.com/cristicretu/diri/pull/1746",
			title              = "PR Watch Reactor",
			branch             = "odin/pr-watch",
			head_sha           = "aaaa1111",
			state              = .Open,
			checks             = .Failing,
			checks_failed      = 1,
			failed_check_names = fail_one,
			review             = .None,
		}
		d0 := pr_watch_evaluate(&link, snap1, 1000)
		testing.expect(t, d0.changed, "light sync records status change")
		testing.expect(t, !d0.should_wake, "watch OFF never wakes")
		testing.expect_value(t, link.checks, Pr_Checks_State.Failing)

		// 2. Enable opt-in Watch PR: pending -> passing does not wake.
		link.watch = true
		snap_pass := Pr_Watch_Snapshot{
			number        = 1746,
			url           = link.url,
			head_sha      = "aaaa1111",
			state         = .Open,
			checks        = .Passing,
			checks_passed = 3,
			review        = .Approved,
		}
		d1 := pr_watch_evaluate(&link, snap_pass, 1060)
		testing.expect(t, !d1.should_wake, "passing checks + approved never wakes")
		testing.expect_value(t, link.checks, Pr_Checks_State.Passing)
		testing.expect_value(t, link.review, Pr_Review_State.Approved)

		// 3. CI fails on SHA aaaa1111 -> wakes ONCE.
		d2 := pr_watch_evaluate(&link, snap1, 1120)
		testing.expect(t, d2.should_wake, "CI failure wakes watched thread")
		testing.expect_value(t, d2.wake_reason, Pr_Watch_Wake_Reason.Checks_Failed)
		testing.expect(t, strings.contains(d2.wake_prompt, "unit-tests"), "wake prompt names failing check")
		testing.expect(t, strings.contains(d2.wake_prompt, "aaaa111"), "wake prompt names short SHA")
		testing.expect_value(t, link.watch_wake_count, 1)

		// 4. Re-poll same SHA aaaa1111 with same failing check -> NO wake (deduplicated!).
		d3 := pr_watch_evaluate(&link, snap1, 1180)
		testing.expect(t, !d3.should_wake, "no duplicate wake for already-handled SHA + check")
		testing.expect_value(t, link.watch_wake_count, 1)

		// 5. A second distinct check fails on same SHA -> wakes once for only the new check.
		fail_two := []string{"ci/lint", "unit-tests"}
		snap_two := snap1
		snap_two.checks_failed = 2
		snap_two.failed_check_names = fail_two
		d4 := pr_watch_evaluate(&link, snap_two, 1240)
		testing.expect(t, d4.should_wake, "new failing check wakes once")
		testing.expect(t, strings.contains(d4.wake_prompt, "ci/lint"), "prompt mentions new check")
		testing.expect(t, !strings.contains(d4.wake_prompt, "unit-tests"), "prompt omits already-reported check")
		testing.expect_value(t, link.watch_wake_count, 2)

		// Re-poll with both checks failing -> NO wake.
		d5 := pr_watch_evaluate(&link, snap_two, 1300)
		testing.expect(t, !d5.should_wake, "no wake after both checks handled on same SHA")

		// 6. Reviewer requests changes -> wakes ONCE, deduplicated by review_id.
		snap_rev := snap_two
		snap_rev.review = .Changes_Requested
		snap_rev.review_id = "PRR_42"
		snap_rev.review_author = "alice"
		snap_rev.review_body = "Fix the backoff math."
		d6 := pr_watch_evaluate(&link, snap_rev, 1360)
		testing.expect(t, d6.should_wake, "changes requested wakes watched thread")
		testing.expect_value(t, d6.wake_reason, Pr_Watch_Wake_Reason.Changes_Requested)
		testing.expect(t, strings.contains(d6.wake_prompt, "@alice"), "prompt names reviewer")
		testing.expect(t, strings.contains(d6.wake_prompt, "Fix the backoff math."), "prompt includes excerpt")

		// Re-poll with same review_id -> NO wake.
		d7 := pr_watch_evaluate(&link, snap_rev, 1420)
		testing.expect(t, !d7.should_wake, "same review ID never wakes twice")

		// 7. New commit pushed (head_sha advances to bbbb2222):
		//    - Old review_id PRR_42 still does NOT re-wake.
		//    - Check failure dedup & wake count reset for the new SHA.
		snap_new_sha := snap_rev
		snap_new_sha.head_sha = "bbbb2222"
		snap_new_sha.checks = .Failing
		snap_new_sha.checks_failed = 1
		snap_new_sha.failed_check_names = fail_one
		d8 := pr_watch_evaluate(&link, snap_new_sha, 1480)
		testing.expect(t, d8.should_wake, "new SHA allows fresh CI failure wake")
		testing.expect_value(t, d8.wake_reason, Pr_Watch_Wake_Reason.Checks_Failed)
		testing.expect_value(t, link.watch_wake_count, 1)

		// Re-poll bbbb2222 -> NO wake.
		d9 := pr_watch_evaluate(&link, snap_new_sha, 1540)
		testing.expect(t, !d9.should_wake, "no wake on already-handled new SHA")

		// 8. Circuit breaker caps wakes on the same SHA.
		link.watch_wake_count = PRW_MAX_WAKES_PER_SHA
		snap_cap := snap_new_sha
		snap_cap.review_id = "PRR_99"
		d10 := pr_watch_evaluate(&link, snap_cap, 1600)
		testing.expect(t, !d10.should_wake, "circuit breaker stops wakes once SHA budget exhausted")

		// 9. PR merges -> stops watching, sets merged_now, never wakes, and polling stops.
		snap_merged := Pr_Watch_Snapshot{
			number   = 1746,
			url      = link.url,
			head_sha = "bbbb2222",
			state    = .Merged,
			checks   = .Passing,
			review   = .Approved,
		}
		d11 := pr_watch_evaluate(&link, snap_merged, 1660)
		testing.expect(t, !d11.should_wake, "merged PR never wakes")
		testing.expect(t, d11.stopped_watch, "merged PR auto-disables watch")
		testing.expect(t, d11.merged_now, "merged_now signals worktree cleanup")
		testing.expect(t, !link.watch, "watch cleared on merge")
		testing.expect(t, !prw_poll_due(2000, 1660, 1660, false, .Merged), "merged PR never polls again")
		testing.expect(t, !prw_poll_due(2000, 1660, 1660, true, .Closed), "closed PR never polls again")
	}

	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(private = "file")
g_prw_test_wakes: int
@(private = "file")
g_prw_test_last_tid: [64]u8
@(private = "file")
g_prw_test_last_tid_len: int

@(private = "file")
prw_test_wake_hook :: proc(d: ^Daemon, thread_id: string, prompt: string) {
	g_prw_test_wakes += 1
	g_prw_test_last_tid_len = copy(g_prw_test_last_tid[:], thread_id)
}

@(test)
test_pr_watch_daemon_reactor_backoff_and_wakes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	// Scheduling & backoff math.
	now := i64(1_800_000_000)
	testing.expect(t, prw_poll_due(now, now - 10, now - PRW_WATCH_POLL_SECS, true, .Open), "watched PR polls every 60s")
	testing.expect(t, !prw_poll_due(now, now - 10, now - PRW_WATCH_POLL_SECS + 1, true, .Open))
	testing.expect(t, prw_poll_due(now, now - 10, now - PRW_LIGHT_POLL_SECS, false, .Open), "unwatched recent PR polls every 3m")
	testing.expect(t, !prw_poll_due(now, now - 10, now - PRW_LIGHT_POLL_SECS + 1, false, .Open))
	testing.expect(t, !prw_poll_due(now, now - 2 * 86400, now - PRW_LIGHT_POLL_SECS, false, .Open), "older unwatched PR slows to 30m")
	testing.expect(t, prw_poll_due(now, now - 2 * 86400, now - PRW_OLD_POLL_SECS, false, .Open))
	testing.expect(t, !prw_poll_due(now, now - 4 * 86400, 0, false, .Open), "stale unwatched PR stops")
	testing.expect_value(t, prw_backoff_secs(1, false), PRW_BACKOFF_BASE_SECS)
	testing.expect_value(t, prw_backoff_secs(2, false), PRW_BACKOFF_BASE_SECS * 2)
	testing.expect_value(t, prw_backoff_secs(10, false), PRW_BACKOFF_MAX_SECS)
	testing.expect_value(t, prw_backoff_secs(1, true), PRW_RATE_LIMIT_SECS)

	// Hermetic daemon reactor round-trip.
	pr_watch_daemon_shutdown()
	defer pr_watch_daemon_shutdown()

	d: Daemon
	store_state_init(&d.state)
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{
		id         = strings.clone("t-reactor-1"),
		title      = strings.clone("Fix parser"),
		model_id   = strings.clone("claude-opus-5-5"),
		updated_at = now,
	})
	append(&d.state.threads[0].messages, Store_Message{
		from_user = false,
		text      = strings.clone("Opened PR https://github.com/cristicretu/diri/pull/1746."),
	})

	// 1. Auto-link when turn finishes.
	pr_watch_on_turn_finish(&d, &d.state.threads[0], 0)
	testing.expect_value(t, d.state.threads[0].pr.number, 1746)
	testing.expect_value(t, d.state.threads[0].pr.url, "https://github.com/cristicretu/diri/pull/1746")

	// 2. Enable Watch PR via daemon op.
	op_val, _ := json.parse(transmute([]u8)string(`{"op":"pr_watch_set","thread_id":"t-reactor-1","watch":true}`), allocator = context.temp_allocator)
	pr_watch_daemon_op(&d, -1, "pr_watch_set", op_val.(json.Object))
	testing.expect(t, d.state.threads[0].pr.watch, "pr_watch_set enables watch")

	// 3. Deliver a CI failure poll result -> wakes once; repeat same SHA -> zero wakes.
	g_prw_test_wakes = 0
	g_prw_test_last_tid_len = 0
	g_prw.wake_hook = prw_test_wake_hook
	defer g_prw.wake_hook = nil

	fail_names := []string{"ci/build"}
	res := [1]Prw_Result{{
		thread_id = "t-reactor-1",
		branch    = "odin/pr-watch",
		ok        = true,
		snap = Pr_Watch_Snapshot{
			number             = 1746,
			url                = "https://github.com/cristicretu/diri/pull/1746",
			title              = "feat: PR Watch Reactor",
			branch             = "odin/pr-watch",
			head_sha           = "deadbeef1234",
			state              = .Open,
			checks             = .Failing,
			checks_failed      = 1,
			failed_check_names = fail_names,
		},
	}}
	w1 := prw_apply_results(&d, res[:], now, false, false, true)
	testing.expect_value(t, w1, 1)
	testing.expect_value(t, g_prw_test_wakes, 1)
	testing.expect_value(t, string(g_prw_test_last_tid[:g_prw_test_last_tid_len]), "t-reactor-1")

	w2 := prw_apply_results(&d, res[:], now + 60, false, false, true)
	testing.expect_value(t, w2, 0)
	testing.expect_value(t, g_prw_test_wakes, 1)

	// 4. Rate limit backs off cleanly, and subsequent success clears backoff.
	_ = prw_apply_results(&d, nil, now + 120, true, false, false)
	testing.expect(t, g_prw.backoff_until == now + 120 + PRW_RATE_LIMIT_SECS, "rate limit sets cooldown")
	_ = prw_apply_results(&d, nil, now + 800, false, false, true)
	testing.expect_value(t, g_prw.backoff_until, i64(0))
	testing.expect_value(t, g_prw.consec_errors, 0)
}

// ── Headless Metal visual capture (opt-in via DIRI_PR_WATCH_PNG=<dir>) ───────

@(private = "file") PRW_SHOT_W :: f32(1240)
@(private = "file") PRW_SHOT_H :: f32(620)

@(test)
test_pr_watch_visual_render :: proc(t: ^testing.T) {
	out, ok := os.lookup_env("DIRI_PR_WATCH_PNG", context.allocator)
	if !ok do return
	defer delete(out)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/pr-watch-render-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}

	saved_chrome := g_chrome
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		g_chrome = saved_chrome
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	}

	now := diri_now_unix()
	repo := fmt.tprintf("%s/diri", home)
	_ = os.make_directory_all(repo)

	state_json := fmt.tprintf(`{{
		"version": 1,
		"prefs": {{
			"onboarding_completed": true,
			"dark_mode": true,
			"ui_zoom": 1.0,
			"sidebar_width": 256.0,
			"alerts_on": false,
			"sounds_on": false,
			"default_model": "claude-opus-5-5",
			"last_active_thread_id": "t-pass"
		}},
		"groups": [{{"name": "diri", "path": "%s"}}],
		"threads": [
			{{
				"id": "t-pass",
				"group_idx": 0,
				"title": "PR watch reactor",
				"cwd": "%s",
				"model_id": "claude-opus-5-5",
				"last_provider": "claude",
				"running": false,
				"updated_at": %d,
				"pr_number": 1746,
				"pr_url": "https://github.com/cristicretu/diri/pull/1746",
				"pr_title": "feat: PR Watch Reactor and auto-linking",
				"pr_branch": "odin/t3-w2-7-pr-watch-reactor",
				"pr_head_sha": "abc1234",
				"pr_state": "OPEN",
				"pr_checks": "passing",
				"pr_checks_passed": 6,
				"pr_review": "approved",
				"pr_watch": true,
				"messages": [
					{{"from_user": true, "model_id": "claude-opus-5-5", "text": "Open the PR and keep an eye on CI checks.", "steps": []}},
					{{"from_user": false, "model_id": "claude-opus-5-5", "text": "Opened https://github.com/cristicretu/diri/pull/1746 and linked it to this thread.\n\n- **Checks:** 6 passing (macOS, Linux, Windows, unit tests, big copies, contributor checks)\n- **Watch PR:** Enabled — will wake automatically on a new failing check or requested changes, deduplicated by head commit SHA.", "steps": []}}
				]
			}},
			{{
				"id": "t-fail",
				"group_idx": 0,
				"title": "Fix checkout total wrapping",
				"cwd": "%s",
				"model_id": "claude-opus-5-5",
				"last_provider": "claude",
				"running": false,
				"updated_at": %d,
				"pr_number": 1749,
				"pr_url": "https://github.com/cristicretu/diri/pull/1749",
				"pr_title": "fix: checkout total wrapping on narrow viewports",
				"pr_branch": "fix/checkout-wrap",
				"pr_head_sha": "def5678",
				"pr_state": "OPEN",
				"pr_checks": "failing",
				"pr_checks_failed": 2,
				"pr_checks_passed": 3,
				"pr_review": "changes_requested",
				"pr_watch": true,
				"messages": [
					{{"from_user": true, "model_id": "claude-opus-5-5", "text": "Watch PR #1749 and fix any CI or review feedback.", "steps": []}},
					{{"from_user": false, "model_id": "claude-opus-5-5", "text": "PR #1749 is linked and watched. Two CI checks failed on commit def5678 (unit-tests, ci/lint) and @alice requested changes.\n\nInvestigating the failing test assertion in checkout_total_tests.odin now.", "steps": []}}
				]
			}},
			{{
				"id": "t-pend",
				"group_idx": 0,
				"title": "Sidebar hover typography",
				"cwd": "%s",
				"model_id": "claude-opus-5-5",
				"last_provider": "claude",
				"running": false,
				"updated_at": %d,
				"pr_number": 1751,
				"pr_url": "https://github.com/cristicretu/diri/pull/1751",
				"pr_title": "polish: sidebar hover typography",
				"pr_branch": "polish/sidebar-type",
				"pr_state": "OPEN",
				"pr_checks": "pending",
				"pr_checks_pending": 2,
				"messages": []
			}},
			{{
				"id": "t-plain-1",
				"group_idx": 0,
				"title": "Audit memory pressure thresholds",
				"cwd": "%s",
				"model_id": "claude-opus-5-5",
				"last_provider": "claude",
				"running": false,
				"updated_at": %d,
				"messages": []
			}},
			{{
				"id": "t-plain-2",
				"group_idx": 0,
				"title": "Investigate cold start trace",
				"cwd": "%s",
				"model_id": "claude-opus-5-5",
				"last_provider": "claude",
				"running": false,
				"updated_at": %d,
				"messages": []
			}}
		]
	}}`, repo, repo, now, repo, now - 300, repo, now - 600, repo, now - 900, repo, now - 1200)

	state_path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(state_path, transmute([]u8)state_json) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(state_path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_prt_last_tick = 1e18 // keep test state hermetic (no background gh calls)
	g_chrome = chrome_default(.Mac)

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)

	render_frame :: proc(quads: [^]Quad, qcap: i32, evs: []Event = nil) -> (qc: i32, bg: [4]f32) {
		dark: bool
		ime: [4]f32
		// Keep ws_inspect aligned with the active thread's branch/PR for realistic toolbar + popover.
		if st := app_store_thread_for_agent(&g_app, g_app.active_agent); st != nil {
			wi := &g_app.ws_inspect
			wi.is_git_repo = true
			ws_set(wi.branch_buf[:], &wi.branch_len, len(st.pr.branch) > 0 ? st.pr.branch : "main")
			wi.additions, wi.deletions = st.id == "t-fail" ? 18 : 142, st.id == "t-fail" ? 6 : 12
			wi.has_pr = false
			wi.pr_number = 0
			wi.pr_checks_failed, wi.pr_checks_passed, wi.pr_checks_pend = 0, 0, 0
			wi.pr_review_len = 0
			pr_watch_sync_inspect(&g_app)
		}
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(evs), i32(len(evs)), PRW_SHOT_W, PRW_SHOT_H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
		dl := Draw_List{quads = quads, count = qc, cap = qcap}
		cy := toolbar_row_center_y()
		cols := [3]u32{0xFF5F57, 0xFEBC2E, 0x28C840}
		for i in 0 ..< 3 do draw_rect(&dl, Rect{traffic_lights_left() + f32(i) * 20 + 1, cy - 6, 12, 12}, rgba_hex(cols[i]), 6)
		qc = dl.count
		return
	}

	save_png :: proc(t: ^testing.T, out, name: string, qc: i32, bg_in: [4]f32) {
		p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", out, name), context.temp_allocator)
		bg := bg_in
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(p, qc, PRW_SHOT_W, PRW_SHOT_H, &bg[0]))
	}

	away := [1]Event{{kind = .Mouse_Move, x = 640, y = 420}}

	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		mode := dark ? "dark" : "light"

		// Shot 1: Passing PR selected in header (green dot + #1746 + eye), sidebar shows passing/failing/pending + clean non-PR rows.
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-pass"))
		qc: i32
		bg: [4]f32
		for _ in 0 ..< 35 do qc, bg = render_frame(quads, qcap, away[:])
		save_png(t, out, fmt.tprintf("pr-watch-passing-%s", mode), qc, bg)

		// Shot 2: Failing PR selected in header (red dot + #1749 + eye) with workspace popover open showing PR status + Watch PR switch.
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-fail"))
		for _ in 0 ..< 25 do qc, bg = render_frame(quads, qcap, away[:])
		// Click the top-right branch/PR toolbar button to open the popover cleanly.
		click := [2]Event{
			{kind = .Mouse_Move, x = PRW_SHOT_W - 60, y = toolbar_row_center_y()},
			{kind = .Mouse_Down, x = PRW_SHOT_W - 60, y = toolbar_row_center_y()},
		}
		_, _ = render_frame(quads, qcap, click[:])
		for _ in 0 ..< 35 do qc, bg = render_frame(quads, qcap, away[:])
		save_png(t, out, fmt.tprintf("pr-watch-failing-popover-%s", mode), qc, bg)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	}
}
