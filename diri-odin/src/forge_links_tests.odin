package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_forge_remote_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	Case :: struct {
		raw:      string,
		ok:       bool,
		kind:     Forge_Kind,
		host:     string,
		path:     string,
		web_url:  string,
	}

	cases := [?]Case{
		// GitHub
		{"git@github.com:cristicretu/diri.git", true, .GitHub, "github.com", "cristicretu/diri", "https://github.com/cristicretu/diri"},
		{"ssh://git@github.com:22/cristicretu/diri.git", true, .GitHub, "github.com", "cristicretu/diri", "https://github.com/cristicretu/diri"},
		{"https://github.com/cristicretu/diri.git", true, .GitHub, "github.com", "cristicretu/diri", "https://github.com/cristicretu/diri"},
		{"https://x-access-token:secret@github.com/cristicretu/diri/", true, .GitHub, "github.com", "cristicretu/diri", "https://github.com/cristicretu/diri"},

		// GitLab (gitlab.com, altssh, self-hosted, nested groups)
		{"git@gitlab.com:acme/platform/core/api.git", true, .GitLab, "gitlab.com", "acme/platform/core/api", "https://gitlab.com/acme/platform/core/api"},
		{"ssh://git@altssh.gitlab.com:443/acme/web.git", true, .GitLab, "gitlab.com", "acme/web", "https://gitlab.com/acme/web"},
		{"https://gitlab.corp.example/eng/infra/k8s/operator.git", true, .GitLab, "gitlab.corp.example", "eng/infra/k8s/operator", "https://gitlab.corp.example/eng/infra/k8s/operator"},
		{"ssh://git@gitlab.corp.example:2222/eng/sub/service.git", true, .GitLab, "gitlab.corp.example", "eng/sub/service", "https://gitlab.corp.example/eng/sub/service"},
		{"https://gitlab.internal.io:8443/team/sub/repo.git", true, .GitLab, "gitlab.internal.io", "team/sub/repo", "https://gitlab.internal.io:8443/team/sub/repo"},

		// Bitbucket (cloud, ssh/altssh, self-hosted)
		{"git@bitbucket.org:acme/payments.git", true, .Bitbucket, "bitbucket.org", "acme/payments", "https://bitbucket.org/acme/payments"},
		{"ssh://git@altssh.bitbucket.org:443/acme/payments.git", true, .Bitbucket, "bitbucket.org", "acme/payments", "https://bitbucket.org/acme/payments"},
		{"https://alice@bitbucket.org/acme/payments.git", true, .Bitbucket, "bitbucket.org", "acme/payments", "https://bitbucket.org/acme/payments"},
		{"git@bitbucket.corp.internal:team/service.git", true, .Bitbucket, "bitbucket.corp.internal", "team/service", "https://bitbucket.corp.internal/team/service"},

		// Invalid / non-forge / local paths
		{"", false, .Unknown, "", "", ""},
		{"/Users/dev/repo", false, .Unknown, "", "", ""},
		{"C:\\Users\\dev\\repo", false, .Unknown, "", "", ""},
		{"https://example.com/foo/bar.git", false, .Unknown, "", "", ""},
		{"git@github.com:onlyone.git", false, .Unknown, "", "", ""},
		{"git@github.com:a/b/c.git", false, .Unknown, "", "", ""},
	}

	for c in cases {
		r, ok := forge_parse_remote(c.raw, context.temp_allocator)
		testing.expectf(t, ok == c.ok, "remote %q ok=%v want=%v", c.raw, ok, c.ok)
		if !c.ok do continue
		testing.expectf(t, r.kind == c.kind, "remote %q kind=%v want=%v", c.raw, r.kind, c.kind)
		testing.expectf(t, r.host == c.host, "remote %q host=%q want=%q", c.raw, r.host, c.host)
		testing.expectf(t, r.repo_path == c.path, "remote %q path=%q want=%q", c.raw, r.repo_path, c.path)
		testing.expectf(t, r.web_url == c.web_url, "remote %q web=%q want=%q", c.raw, r.web_url, c.web_url)
	}

	// Compare & change-request URLs
	gl, _ := forge_parse_remote("git@gitlab.corp.example:acme/sub/api.git", context.temp_allocator)
	testing.expect_value(t, forge_compare_url(gl, "origin/main", "feat/retry-backoff"),
		"https://gitlab.corp.example/acme/sub/api/-/merge_requests/new?merge_request[source_branch]=feat%2Fretry-backoff&merge_request[target_branch]=main")
	testing.expect_value(t, forge_change_request_url(gl, 123), "https://gitlab.corp.example/acme/sub/api/-/merge_requests/123")

	bb, _ := forge_parse_remote("git@bitbucket.org:acme/payments.git", context.temp_allocator)
	testing.expect_value(t, forge_compare_url(bb, "main", "fix/timeout"),
		"https://bitbucket.org/acme/payments/pull-requests/new?source=fix%2Ftimeout&dest=main")
	testing.expect_value(t, forge_change_request_url(bb, 12), "https://bitbucket.org/acme/payments/pull-requests/12")

	gh, _ := forge_parse_remote("git@github.com:cristicretu/diri.git", context.temp_allocator)
	testing.expect_value(t, forge_compare_url(gh, "main", "odin/forges"),
		"https://github.com/cristicretu/diri/compare/main...odin%2Fforges?expand=1")
	testing.expect_value(t, forge_change_request_url(gh, 42), "https://github.com/cristicretu/diri/pull/42")
}

@(test)
test_forge_url_and_issue_id_parsing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	Url_Case :: struct {
		url:         string,
		ok:          bool,
		kind:        Forge_Link_Kind,
		host:        string,
		scope:       string,
		key:         string,
		display_key: string,
		canon_url:   string,
	}

	cases := [?]Url_Case{
		// GitLab MR (nested groups, self-hosted, /diffs suffix, +s ref format)
		{"https://gitlab.com/acme/platform/api/-/merge_requests/123", true, .GitLab_MR, "gitlab.com", "acme/platform/api", "123", "!123", "https://gitlab.com/acme/platform/api/-/merge_requests/123"},
		{"https://code.internal.corp/a/b/c/-/merge_requests/99/diffs?view=inline", true, .GitLab_MR, "code.internal.corp", "a/b/c", "99", "!99", "https://code.internal.corp/a/b/c/-/merge_requests/99"},
		{"https://gitlab.com/acme/web/-/merge_requests/42+s", true, .GitLab_MR, "gitlab.com", "acme/web", "42", "!42", "https://gitlab.com/acme/web/-/merge_requests/42"},
		{"https://gitlab.com/groups/acme/-/merge_requests/1", false, .Unknown, "", "", "", "", ""},

		// GitLab Issue (issues, incident, work_items)
		{"https://gitlab.com/acme/platform/api/-/issues/45", true, .GitLab_Issue, "gitlab.com", "acme/platform/api", "45", "#45", "https://gitlab.com/acme/platform/api/-/issues/45"},
		{"https://gitlab.corp.io/team/svc/-/issues/incident/18", true, .GitLab_Issue, "gitlab.corp.io", "team/svc", "18", "#18", "https://gitlab.corp.io/team/svc/-/issues/18"},
		{"https://gitlab.com/acme/web/-/work_items/77", true, .GitLab_Issue, "gitlab.com", "acme/web", "77", "#77", "https://gitlab.com/acme/web/-/issues/77"},
		{"https://gitlab.com/groups/acme/-/issues/4", false, .Unknown, "", "", "", "", ""},

		// Bitbucket PR
		{"https://bitbucket.org/acme/web/pull-requests/12", true, .Bitbucket_PR, "bitbucket.org", "acme/web", "12", "#12", "https://bitbucket.org/acme/web/pull-requests/12"},
		{"https://bitbucket.corp.io/team/svc/pull-requests/8/overview", true, .Bitbucket_PR, "bitbucket.corp.io", "team/svc", "8", "#8", "https://bitbucket.corp.io/team/svc/pull-requests/8"},

		// GitHub PR & Issue
		{"https://github.com/cristicretu/diri/pull/1290/files", true, .GitHub_PR, "github.com", "cristicretu/diri", "1290", "#1290", "https://github.com/cristicretu/diri/pull/1290"},
		{"https://github.com/cristicretu/diri/issues/88#issuecomment-1", true, .GitHub_Issue, "github.com", "cristicretu/diri", "88", "#88", "https://github.com/cristicretu/diri/issues/88"},

		// Linear Issue
		{"https://linear.app/anara/issue/ENG-412/fix-reconnect-race", true, .Linear_Issue, "linear.app", "ENG", "ENG-412", "ENG-412", "https://linear.app/anara/issue/ENG-412"},
		{"https://linear.app/anara/issue/CORE_2-9", true, .Linear_Issue, "linear.app", "CORE_2", "CORE_2-9", "CORE_2-9", "https://linear.app/anara/issue/CORE_2-9"},
		{"https://linear.app/anara/issue/eng-12", false, .Unknown, "", "", "", "", ""},

		// Jira Cloud Issue
		{"https://acme.atlassian.net/browse/PROJ-123?focusedCommentId=1", true, .Jira_Issue, "acme.atlassian.net", "PROJ", "PROJ-123", "PROJ-123", "https://acme.atlassian.net/browse/PROJ-123"},
		{"https://atlassian.net/browse/PROJ-123", false, .Unknown, "", "", "", "", ""},
	}

	for c in cases {
		ref, ok := forge_parse_url(c.url, context.temp_allocator)
		testing.expectf(t, ok == c.ok, "url %q ok=%v want=%v", c.url, ok, c.ok)
		if !c.ok do continue
		testing.expectf(t, ref.kind == c.kind, "url %q kind=%v want=%v", c.url, ref.kind, c.kind)
		testing.expectf(t, ref.host == c.host, "url %q host=%q want=%q", c.url, ref.host, c.host)
		testing.expectf(t, ref.scope == c.scope, "url %q scope=%q want=%q", c.url, ref.scope, c.scope)
		testing.expectf(t, ref.key == c.key, "url %q key=%q want=%q", c.url, ref.key, c.key)
		testing.expectf(t, ref.display_key == c.display_key, "url %q display=%q want=%q", c.url, ref.display_key, c.display_key)
		testing.expectf(t, ref.url == c.canon_url, "url %q canon=%q want=%q", c.url, ref.url, c.canon_url)
	}

	// Text extraction: bare ENG-123 only when Linear is configured; skips code spans & UTF-8/SHA-256.
	sample := "Check https://gitlab.com/acme/sub/api/-/merge_requests/123 and ENG-412, plus `PROJ-999` and UTF-8 / SHA-256 and https://acme.atlassian.net/browse/PROJ-88."
	refs_no_lin := make([dynamic]Forge_Link_Ref, 0, 4, context.temp_allocator)
	forge_extract_links(sample, false, "", &refs_no_lin, context.temp_allocator)
	testing.expect_value(t, len(refs_no_lin), 2)
	if len(refs_no_lin) == 2 {
		testing.expect_value(t, refs_no_lin[0].kind, Forge_Link_Kind.GitLab_MR)
		testing.expect_value(t, refs_no_lin[1].kind, Forge_Link_Kind.Jira_Issue)
	}

	refs_lin := make([dynamic]Forge_Link_Ref, 0, 4, context.temp_allocator)
	forge_extract_links(sample, true, "anara", &refs_lin, context.temp_allocator)
	testing.expect_value(t, len(refs_lin), 3)
	if len(refs_lin) == 3 {
		testing.expect_value(t, refs_lin[1].kind, Forge_Link_Kind.Linear_Issue)
		testing.expect_value(t, refs_lin[1].key, "ENG-412")
		testing.expect_value(t, refs_lin[1].url, "https://linear.app/anara/issue/ENG-412")
	}

	// Change-request URL extraction from CLI output (gh + glab + bitbucket).
	u1, n1, k1 := forge_extract_change_request_url("Creating merge request...\nhttps://gitlab.corp.io/acme/sub/api/-/merge_requests/321\n")
	testing.expect_value(t, u1, "https://gitlab.corp.io/acme/sub/api/-/merge_requests/321")
	testing.expect_value(t, n1, 321)
	testing.expect_value(t, k1, Forge_Link_Kind.GitLab_MR)

	u2, n2, k2 := forge_extract_change_request_url("PR: https://bitbucket.org/acme/web/pull-requests/14")
	testing.expect_value(t, u2, "https://bitbucket.org/acme/web/pull-requests/14")
	testing.expect_value(t, n2, 14)
	testing.expect_value(t, k2, Forge_Link_Kind.Bitbucket_PR)
}

@(test)
test_forge_metadata_parsers_and_git_actions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// GitLab MR/issue JSON
	gt, gs, gu, gps, gok := forge_parse_glab_item_json(`{"iid":123,"title":"Tighten retry backoff","state":"opened","draft":true,"web_url":"https://gitlab.com/acme/api/-/merge_requests/123"}`)
	testing.expect(t, gok, "parse glab item")
	testing.expect_value(t, gt, "Tighten retry backoff")
	testing.expect_value(t, gs, "Draft")
	testing.expect_value(t, gu, "https://gitlab.com/acme/api/-/merge_requests/123")
	testing.expect_value(t, gps, Pr_State.Draft)

	// Linear GraphQL JSON
	lt, ls, lu, lok := forge_parse_linear_json(`{"data":{"issue":{"identifier":"ENG-412","title":"Fix offline sync","url":"https://linear.app/anara/issue/ENG-412","state":{"name":"In Progress"}}}}`)
	testing.expect(t, lok, "parse linear item")
	testing.expect_value(t, lt, "Fix offline sync")
	testing.expect_value(t, ls, "In Progress")
	testing.expect_value(t, lu, "https://linear.app/anara/issue/ENG-412")

	// Jira REST v3 JSON
	jt, js, jok := forge_parse_jira_json(`{"key":"PROJ-88","fields":{"summary":"Migrate webhook signing","status":{"name":"In Review"}}}`)
	testing.expect(t, jok, "parse jira item")
	testing.expect_value(t, jt, "Migrate webhook signing")
	testing.expect_value(t, js, "In Review")

	// glab mr list parser for composer picker & worktree cleanup
	glab_list := `[
		{"iid":123,"title":"Tighten retry backoff","web_url":"https://gitlab.com/acme/api/-/merge_requests/123","state":"opened","draft":false,"source_branch":"fix/retry","target_branch":"main","sha":"abcdef1234567"},
		{"iid":120,"title":"Drop stale cache","web_url":"https://gitlab.com/acme/api/-/merge_requests/120","state":"merged","draft":false,"source_branch":"chore/cache","target_branch":"main","sha":"9876543210abc"}
	]`
	prs: [4]Prt_PR
	pn := pr_picker_parse_glab_json(glab_list, prs[:])
	testing.expect_value(t, pn, 2)
	testing.expect_value(t, prs[0].number, 123)
	testing.expect_value(t, prs[0].state, Pr_State.Open)
	testing.expect_value(t, prs[1].state, Pr_State.Merged)

	wtc_mrs := wtc_parse_glab_mrs(glab_list)
	testing.expect_value(t, len(wtc_mrs), 2)
	testing.expect(t, !wtc_mrs[0].merged && wtc_mrs[1].merged, "merged MR flag")
	testing.expect_value(t, wtc_mrs[1].head_oid, "9876543210abc")
	testing.expect_value(t, wtc_mrs[1].base, "main")

	// diff_git_derive_actions: GitLab with glab vs compare URL fallback, and Bitbucket compare URL fallback.
	a_gl_cli := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/retry", upstream = "origin/feat/retry",
		has_remote = true, has_base = true, has_commits = true, ahead_base = 1,
		forge_kind = .GitLab, has_glab = true,
		compare_url = "https://gitlab.com/acme/api/-/merge_requests/new?merge_request[source_branch]=feat%2Fretry",
	})
	testing.expect(t, a_gl_cli.show_open_pr && !a_gl_cli.open_pr_uses_url, "GitLab with glab uses CLI")

	a_gl_url := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/retry", upstream = "origin/feat/retry",
		has_remote = true, has_base = true, has_commits = true, ahead_base = 1,
		forge_kind = .GitLab, has_glab = false,
		compare_url = "https://gitlab.com/acme/api/-/merge_requests/new?merge_request[source_branch]=feat%2Fretry",
	})
	testing.expect(t, a_gl_url.show_open_pr && a_gl_url.open_pr_uses_url, "GitLab without glab falls back to compare URL")

	a_bb_url := diff_git_derive_actions(Diff_Git_Status{
		loaded = true, is_repo = true, branch = "feat/retry", upstream = "origin/feat/retry",
		has_remote = true, has_base = true, has_commits = true, ahead_base = 1,
		forge_kind = .Bitbucket,
		compare_url = "https://bitbucket.org/acme/web/pull-requests/new?source=feat%2Fretry&dest=main",
	})
	testing.expect(t, a_bb_url.show_open_pr && a_bb_url.open_pr_uses_url, "Bitbucket falls back to compare URL")

	// glab argv builder keeps shell metacharacters literal.
	evil := `fix: $(whoami); rm -rf /`
	mr_argv := diff_git_open_mr_argv("/opt/homebrew/bin/glab", evil, "desc")
	testing.expect_value(t, len(mr_argv), 8)
	testing.expect_value(t, mr_argv[4], evil)
}

@(test)
test_forge_composer_chips_and_state_roundtrip_zero_leaks :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	// 1. Composer chips: GitLab MR, Bitbucket PR, Linear issue, Jira issue (unauthenticated + enriched).
	composer_context_clear()
	field_clear(&g_app.composer_field)
	defer {
		composer_context_clear()
		field_clear(&g_app.composer_field)
	}

	gl_ref, _ := forge_parse_url("https://gitlab.com/acme/platform/api/-/merge_requests/123", context.temp_allocator)
	bb_ref, _ := forge_parse_url("https://bitbucket.org/acme/web/pull-requests/12", context.temp_allocator)
	lin_ref, _ := forge_parse_url("https://linear.app/anara/issue/ENG-412/fix-sync", context.temp_allocator)
	jira_ref, _ := forge_parse_url("https://acme.atlassian.net/browse/PROJ-88", context.temp_allocator)

	t_gl := composer_context_attach_link(gl_ref, "Tighten retry backoff", "Open", "fix/retry", .Open)
	t_bb := composer_context_attach_link(bb_ref) // unauthenticated fallback: clean identifier + URL
	t_lin := composer_context_attach_link(lin_ref, "Fix offline sync", "In Progress")
	t_jira := composer_context_attach_link(jira_ref) // unauthenticated fallback

	testing.expect_value(t, t_gl, "!123")
	testing.expect_value(t, t_bb, "#12")
	testing.expect_value(t, t_lin, "ENG-412")
	testing.expect_value(t, t_jira, "PROJ-88")

	prompt_raw := fmt.tprintf("Review %s and %s against %s and %s", t_gl, t_bb, t_lin, t_jira)
	_ = field_append_text(&g_app.composer_field, prompt_raw, true)

	// Mention token parser recognizes all 4 inline tokens!
	toks := make([dynamic]Mention_Token, 0, 8, context.temp_allocator)
	mention_tokens_parse(prompt_raw, &toks)
	testing.expect_value(t, len(toks), 4)
	if len(toks) == 4 {
		testing.expect_value(t, toks[0].kind, Mention_Kind.PR)
		testing.expect_value(t, prompt_raw[toks[0].start:toks[0].end], "!123")
		testing.expect_value(t, toks[1].kind, Mention_Kind.PR)
		testing.expect_value(t, prompt_raw[toks[1].start:toks[1].end], "#12")
		testing.expect_value(t, toks[2].kind, Mention_Kind.Issue)
		testing.expect_value(t, prompt_raw[toks[2].start:toks[2].end], "ENG-412")
		testing.expect_value(t, toks[3].kind, Mention_Kind.Issue)
		testing.expect_value(t, prompt_raw[toks[3].start:toks[3].end], "PROJ-88")
	}

	// Send-time expansion includes forge & issue metadata, while user bubble strips it cleanly.
	sent := composer_context_compose(prompt_raw, context.temp_allocator)
	testing.expect(t, strings.contains(sent, `GitLab MR !123 "Tighten retry backoff"`), "GitLab MR serialized")
	testing.expect(t, strings.contains(sent, `Bitbucket PR #12 (url: https://bitbucket.org/acme/web/pull-requests/12)`), "Bitbucket PR unauth fallback serialized")
	testing.expect(t, strings.contains(sent, `Linear ENG-412 "Fix offline sync" (status: In Progress, url: https://linear.app/anara/issue/ENG-412)`), "Linear serialized")
	testing.expect(t, strings.contains(sent, `Jira PROJ-88 (url: https://acme.atlassian.net/browse/PROJ-88)`), "Jira unauth fallback serialized")
	testing.expect_value(t, prompt_strip_context(sent), prompt_raw)

	// Paste auto-chipping of a Jira URL into composer (no LINEAR/JIRA creds required).
	field_clear(&g_app.composer_field)
	composer_context_clear()
	chipped, applied := composer_paste_text(&g_app, "https://acme.atlassian.net/browse/PROJ-88", false)
	testing.expect(t, chipped && applied, "pasted Jira URL becomes inline chip")
	testing.expect_value(t, field_str(&g_app.composer_field), "PROJ-88 ")
	testing.expect(t, composer_context_find_token("PROJ-88") != nil, "PROJ-88 chip registered")

	// 2. Store_Thread.links + state.json round-trip with strict tracking allocator (zero leaks!).
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expectf(t, len(track.allocation_map) == 0, "leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "%d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}
	context.allocator = mem.tracking_allocator(&track)

	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)

	th := Store_Thread{
		id       = strings.clone("t-forge-rt"),
		title    = strings.clone("Tighten retry backoff"),
		model_id = strings.clone(DEFAULT_MODEL_ID),
		group_idx = -1,
	}
	testing.expect(t, thread_links_upsert(&th.links, thread_link_from_ref(gl_ref, "", "")), "initial link")
	testing.expect(t, !thread_links_upsert(&th.links, thread_link_from_ref(gl_ref, "", "")), "duplicate link is no-op")
	testing.expect(t, thread_links_upsert(&th.links, thread_link_from_ref(gl_ref, "Tighten retry backoff", "Open")), "enrich updates existing")
	testing.expect_value(t, len(th.links), 1)
	testing.expect(t, thread_links_upsert(&th.links, thread_link_from_ref(lin_ref, "Fix offline sync", "In Progress")), "link Linear")
	testing.expect(t, thread_links_upsert(&th.links, thread_link_from_ref(jira_ref, "", "")), "link Jira unauth")
	testing.expect_value(t, len(th.links), 3)

	append(&st.threads, th)

	// Serialize to JSON and parse back via BOTH parsers (streaming fast parser + json.Object parser).
	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &st, include_running = true)
	raw := transmute([]u8)strings.to_string(sb)

	st_fast: Store_State
	testing.expect(t, store_state_parse_json(raw, &st_fast), "fast parser round-trip")
	defer store_state_destroy(&st_fast)
	testing.expect_value(t, len(st_fast.threads), 1)
	testing.expect_value(t, len(st_fast.threads[0].links), 3)
	if len(st_fast.threads[0].links) == 3 {
		l0 := st_fast.threads[0].links[0]
		testing.expect_value(t, l0.kind, Forge_Link_Kind.GitLab_MR)
		testing.expect_value(t, l0.scope, "acme/platform/api")
		testing.expect_value(t, l0.display_key, "!123")
		testing.expect_value(t, l0.title, "Tighten retry backoff")
		testing.expect_value(t, l0.status, "Open")
		l2 := st_fast.threads[0].links[2]
		testing.expect_value(t, l2.kind, Forge_Link_Kind.Jira_Issue)
		testing.expect_value(t, l2.display_key, "PROJ-88")
		testing.expect_value(t, l2.title, "")
	}

	obj_val, obj_err := json.parse(raw, allocator = context.temp_allocator)
	testing.expect_value(t, obj_err, json.Error.None)
	st_obj: Store_State
	testing.expect(t, store_state_parse_whole(obj_val.(json.Object), &st_obj), "object parser round-trip")
	defer store_state_destroy(&st_obj)
	testing.expect_value(t, len(st_obj.threads[0].links), 3)
	testing.expect_value(t, st_obj.threads[0].links[1].key, "ENG-412")
	testing.expect_value(t, st_obj.threads[0].links[1].status, "In Progress")

	// Unlink works cleanly.
	testing.expect(t, thread_links_remove(&st_obj.threads[0].links, .Linear_Issue, "linear.app", "ENG", "ENG-412"), "unlink Linear")
	testing.expect_value(t, len(st_obj.threads[0].links), 2)
}

// 2x Retina headless Metal screenshots (dark + light) showing composer inline chips & thread
// header with GitLab MR / Linear / Jira links:
//   odin test src -define:FORGE_LINKS_PNG_OUT=/tmp/diri-forge-shots -define:ODIN_TEST_NAMES=diri.test_forge_links_visual_png
FORGE_LINKS_PNG_OUT :: #config(FORGE_LINKS_PNG_OUT, "")

@(test)
test_forge_links_visual_png :: proc(t: ^testing.T) {
	when FORGE_LINKS_PNG_OUT == "" do return
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)

	old_home := test_home_save()
	tmp_home, derr := os.make_directory_temp("", "diri-forge-shots-*", context.temp_allocator)
	if derr != nil {
		test_home_restore(old_home)
		return
	}
	os.set_env("HOME", tmp_home)
	prev_data_dir := g_test_data_dir
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp_home)

	saved_tier := g_app.size_tier
	saved_active := g_app.active_agent
	saved_groups := g_app.group_count
	saved_ng := g_app.new_chat_group
	defer {
		g_app.size_tier = saved_tier
		g_app.active_agent = saved_active
		g_app.group_count = saved_groups
		g_app.new_chat_group = saved_ng
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		thread_links_header_reset()
		field_clear(&g_app.composer_field)
		mention_popup_close(&g_app.mention_popup)
		g_test_data_dir = prev_data_dir
		test_home_restore(old_home)
		os.remove_all(tmp_home)
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init")
	_ = os.make_directory(FORGE_LINKS_PNG_OUT)
	g_marks_still = true
	g_app.size_tier = .Default
	g_app.active_agent = -1
	g_app.new_chat_group = 0
	g_app.group_count = 0
	g_composer_footer = {}

	gl_ref, _ := forge_parse_url("https://gitlab.com/acme/platform/api/-/merge_requests/123", context.temp_allocator)
	lin_ref, _ := forge_parse_url("https://linear.app/anara/issue/ENG-412/fix-reconnect-race", context.temp_allocator)
	jira_ref, _ := forge_parse_url("https://acme.atlassian.net/browse/PROJ-88", context.temp_allocator)

	live := new(Store_Thread, context.temp_allocator)
	live.id = "t-forge-vis"
	live.title = "Tighten retry backoff on reconnect"
	live.ctx_used_tokens = 36_000
	live.ctx_window_tokens = 200_000
	links := make([dynamic]Thread_Link, 0, 3, context.temp_allocator)
	append(&links, Thread_Link{
		kind = .GitLab_MR, host = "gitlab.com", scope = "acme/platform/api",
		key = "123", display_key = "!123", title = "Tighten retry backoff", status = "Open",
		url = "https://gitlab.com/acme/platform/api/-/merge_requests/123",
	})
	append(&links, Thread_Link{
		kind = .Linear_Issue, host = "linear.app", scope = "ENG",
		key = "ENG-412", display_key = "ENG-412", title = "Fix reconnect race", status = "In Progress",
		url = "https://linear.app/anara/issue/ENG-412",
	})
	append(&links, Thread_Link{
		kind = .Jira_Issue, host = "acme.atlassian.net", scope = "PROJ",
		key = "PROJ-88", display_key = "PROJ-88",
		url = "https://acme.atlassian.net/browse/PROJ-88",
	})
	live.links = links

	spec := model_spec_by_id("claude-opus-5-5")

	render_scene :: proc(t: ^testing.T, w, h: f32, dark: bool, live: ^Store_Thread, spec: Model_Spec, mx, my: f32, path: string) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		dl := Draw_List{quads = quads, cap = qcap}
		th := theme_build(.Neutral, dark, false)

		// Sheet background
		draw_rect(&dl, Rect{0, 0, w, h}, th.surfaces[1], 0)

		// 1. Thread header row: title breadcrumb on left, linked MR/Linear/Jira chips + branch pill on right.
		hdr_h: f32 = 44.0
		hdr_r := Rect{0, 0, w, hdr_h}
		draw_rect(&dl, Rect{0, hdr_h - 1.0, w, 1.0}, th.border)

		// Quiet right-hand branch pill (mirrors toolbar_draw_branch)
		br_lbl := "fix/retry-backoff"
		br_w := measure_text(br_lbl, 12.0, .Regular) + 32.0
		br_r := Rect{w - 16.0 - br_w, (hdr_h - 26.0) * 0.5, br_w, 26.0}
		draw_rect(&dl, br_r, th.hover_fill, 7.0)
		draw_ui_icon(&dl, .Git_Branch_02, br_r.x + 12.0, hdr_h * 0.5, 12.5, th.text_muted)
		draw_text_centered_y(&dl, br_lbl, br_r.x + 22.0, br_r, 12.0, th.text_secondary, .Regular)

		// Linked GitLab MR + Linear + Jira header chips
		bc_right := br_r.x - 10.0
		links_w := thread_links_header_draw(&dl, live.links[:], bc_right, 0, hdr_h, 340.0, &th, mx, my, false)
		bc_right -= links_w

		// Thread title breadcrumb on the left
		draw_agent_logo(&dl, spec.logo_id, 24.0, hdr_h * 0.5, 13.0, th.text_secondary)
		draw_text_ellipsized(&dl, live.title, 38.0, hdr_r, max(60.0, bc_right - 46.0), 13.0, th.text, .Medium)

		// 2. Chat area: clean user message + short assistant reply (shows the linked workflow naturally)
		col_x: f32 = 40.0
		col_w := w - 80.0
		user_txt := "Rebase !123 onto main and verify the reconnect backoff matches ENG-412 and PROJ-88."
		ub_w := min(col_w - 40.0, measure_text(user_txt, 13.5, .Regular) + 32.0)
		ub_r := Rect{col_x + col_w - ub_w, hdr_h + 26.0, ub_w, 38.0}
		draw_rect(&dl, ub_r, th.surfaces[2], 14.0)
		draw_text_centered_y(&dl, user_txt, ub_r.x + 16.0, ub_r, 13.5, th.text, .Regular)

		reply_y := ub_r.y + ub_r.h + 24.0
		draw_text_ellipsized(&dl, "Checked GitLab MR !123 on acme/platform/api and compared the reconnect schedule against ENG-412.", col_x, Rect{col_x, reply_y, col_w, 22.0}, col_w, 13.5, th.text, .Regular)
		draw_text_ellipsized(&dl, "The backoff cap now matches the 30 s limit from PROJ-88, and all retry tests pass.", col_x, Rect{col_x, reply_y + 22.0, col_w, 22.0}, col_w, 13.5, th.text, .Regular)

		// 3. Composer box with inline GitLab MR (!123), Linear (ENG-412), and Jira (PROJ-88) chips
		ch := composer_desired_height(&g_app.composer_field, col_w, false)
		comp_r := Rect{col_x, h - 22.0 - ch, col_w, ch}
		ime: [4]f32
		g_app.mouse_x, g_app.mouse_y = mx, my
		_, _, mode_r, _ := draw_ff_input_message(
			&dl, comp_r, &g_app.composer_field, "Ask anything", "Claude Opus 5.5", spec.logo_id,
			false, true, false, 1.0, &th, .Default, mx, my, false, &ime,
			nil, nil, &g_app.voice, &g_app.composer_voice_hit,
		)
		composer_footer_draw(&dl, &g_app, mode_r, comp_r, live, false, spec.provider, &th, mx, my, false)

		bg := th.surfaces[1]
		bg[3] = 1
		testing.expect(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]), path)
	}

	for dark in ([2]bool{true, false}) {
		composer_context_clear()
		composer_paste_clear()
		composer_quotes_clear()
		field_clear(&g_app.composer_field)

		t_gl := composer_context_attach_link(gl_ref, "Tighten retry backoff", "Open", "fix/retry-backoff", .Open)
		t_lin := composer_context_attach_link(lin_ref, "Fix reconnect race", "In Progress")
		t_jira := composer_context_attach_link(jira_ref)
		_ = field_append_text(&g_app.composer_field, fmt.tprintf("Update %s with the edge case from %s and link %s in the description.", t_gl, t_lin, t_jira), true)

		path := fmt.tprintf("%s/forge-links-%s.png", FORGE_LINKS_PNG_OUT, dark ? "dark" : "light")
		// Pass 1 populates hit rects; pass 2 hovers the first composer chip so both rest & hover-× states appear.
		render_scene(t, 820, 340, dark, live, spec, -100, -100, path)
		if g_mt_hit_n > 0 {
			hx := g_mt_hits[0].x_r.x + g_mt_hits[0].x_r.w * 0.5
			hy := g_mt_hits[0].x_r.y + g_mt_hits[0].x_r.h * 0.5
			render_scene(t, 820, 340, dark, live, spec, hx, hy, path)
		}
	}
}

// Both pills sit inside the strip that drags the window, so main.odin asks them before it drags.
@(test)
test_thread_header_pills_take_clicks :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	defer thread_links_header_reset()
	th := theme_build(.Neutral, true, false)
	quads := make([]Quad, 512)
	defer delete(quads)
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}

	live := Store_Thread{id = "t-pills"}
	defer thread_links_destroy(&live)
	ref, ok := forge_parse_url("https://github.com/acme/api/issues/1855", context.temp_allocator)
	testing.expect(t, ok, "issue URL")
	_ = thread_links_upsert(&live.links, thread_link_from_ref(ref, "Keep work across projects", "Open"))

	_ = thread_links_header_draw(&dl, live.links[:], 600, 0, 44, 320, &th, -1, -1, false)
	testing.expect_value(t, g_thread_hdr_links.count, 1)
	x_r := g_thread_hdr_links.hits[0].x_r
	testing.expect(t, x_r.y + x_r.h <= 44, "the pill is in the window-drag strip")

	testing.expect(t, !thread_header_pills_click(app, &live, 20, 22), "a press beside the pill is not its own")
	testing.expect_value(t, len(live.links), 1)
	testing.expect(t, thread_header_pills_click(app, &live, x_r.x + x_r.w * 0.5, x_r.y + x_r.h * 0.5), "the x takes the press")
	testing.expect_value(t, len(live.links), 0)

	thread_header_pills_reset(app)
	_ = draw_thread_taint_pill(&dl, 600, 0, 44, "slack", &th, -1, -1, false, &app.events_view.taint_hit)
	r := app.events_view.taint_hit.reset_r
	testing.expect(t, thread_header_pills_click(app, &live, r.x + r.w * 0.5, r.y + r.h * 0.5), "Reset trust takes the press")
	thread_header_pills_reset(app)
	testing.expect(t, !thread_header_pills_click(app, &live, r.x + r.w * 0.5, r.y + r.h * 0.5), "a page without pills keeps no click spots")
}
