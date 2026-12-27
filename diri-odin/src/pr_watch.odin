package diri

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// PULL REQUEST AUTO-LINKING & WATCH REACTOR (PURE CORE)
//
// Additive per-thread linked PR metadata stored on Store_Thread (state.json),
// PR URL extraction from turn assistant/tool outputs, `gh` JSON parsing, and
// the deduplicated check/review transition state machine.
//
// The non-blocking daemon polling worker and wake delivery live in
// pr_watch_daemon.odin.
// ═════════════════════════════════════════════════════════════════════════════

PRW_MAX_WAKES_PER_SHA :: 6
PRW_GH_FIELDS :: "number,title,url,state,isDraft,headRefName,headRefOid,statusCheckRollup,reviewDecision,latestReviews"

Pr_Checks_State :: enum u8 {
	None,
	Passing,
	Failing,
	Pending,
}

@(rodata)
PR_CHECKS_WIRE := [Pr_Checks_State]string{
	.None    = "none",
	.Passing = "passing",
	.Failing = "failing",
	.Pending = "pending",
}

pr_checks_state_wire :: proc(s: Pr_Checks_State) -> string {
	return PR_CHECKS_WIRE[s]
}

pr_checks_state_parse :: proc(s: string) -> Pr_Checks_State {
	switch {
	case strings.equal_fold(s, "passing"): return .Passing
	case strings.equal_fold(s, "failing"): return .Failing
	case strings.equal_fold(s, "pending"): return .Pending
	}
	return .None
}

Pr_Review_State :: enum u8 {
	None,
	Approved,
	Changes_Requested,
}

@(rodata)
PR_REVIEW_WIRE := [Pr_Review_State]string{
	.None              = "none",
	.Approved          = "approved",
	.Changes_Requested = "changes_requested",
}

pr_review_state_wire :: proc(s: Pr_Review_State) -> string {
	return PR_REVIEW_WIRE[s]
}

pr_review_state_parse :: proc(s: string) -> Pr_Review_State {
	switch {
	case strings.equal_fold(s, "approved"):          return .Approved
	case strings.equal_fold(s, "changes_requested"): return .Changes_Requested
	}
	return .None
}

// Additive per-thread PR link + watch state persisted on Store_Thread in state.json.
// All string fields are heap-allocated and freed by pr_link_destroy (called from store_thread_destroy).
Thread_PR_Link :: struct {
	number:                  int,
	url:                     string,
	title:                   string,
	branch:                  string,
	head_sha:                string,
	state:                   Pr_State,
	checks:                  Pr_Checks_State,
	review:                  Pr_Review_State,
	checks_failed:           int,
	checks_passed:           int,
	checks_pending:          int,
	watch:                   bool,   // opt-in per-thread "Watch PR" auto-wake
	watch_handled_sha:       string, // last head SHA evaluated/handled for CI failures
	watch_handled_checks:    string, // newline-delimited check names already woken for watch_handled_sha
	watch_handled_review_id: string, // last CHANGES_REQUESTED review key already woken
	watch_wake_count:        int,    // wakes delivered on watch_handled_sha (reset on new push)
	polled_at:               i64,    // unix seconds of last status poll
}

pr_link_has :: proc(l: ^Thread_PR_Link) -> bool {
	return l != nil && (l.number > 0 || len(l.url) > 0)
}

pr_link_is_active :: proc(l: ^Thread_PR_Link) -> bool {
	return pr_link_has(l) && (l.state == .Open || l.state == .Draft || l.state == .Unknown)
}

pr_link_destroy :: proc(l: ^Thread_PR_Link) {
	if l == nil do return
	delete(l.url)
	delete(l.title)
	delete(l.branch)
	delete(l.head_sha)
	delete(l.watch_handled_sha)
	delete(l.watch_handled_checks)
	delete(l.watch_handled_review_id)
	l^ = {}
}

pr_link_clone :: proc(l: ^Thread_PR_Link, allocator := context.allocator) -> Thread_PR_Link {
	if l == nil do return {}
	return Thread_PR_Link{
		number                  = l.number,
		url                     = strings.clone(l.url, allocator),
		title                   = strings.clone(l.title, allocator),
		branch                  = strings.clone(l.branch, allocator),
		head_sha                = strings.clone(l.head_sha, allocator),
		state                   = l.state,
		checks                  = l.checks,
		review                  = l.review,
		checks_failed           = l.checks_failed,
		checks_passed           = l.checks_passed,
		checks_pending          = l.checks_pending,
		watch                   = l.watch,
		watch_handled_sha       = strings.clone(l.watch_handled_sha, allocator),
		watch_handled_checks    = strings.clone(l.watch_handled_checks, allocator),
		watch_handled_review_id = strings.clone(l.watch_handled_review_id, allocator),
		watch_wake_count        = l.watch_wake_count,
		polled_at               = l.polled_at,
	}
}

@(private = "file")
pr_link_replace_str :: proc(dst: ^string, val: string) -> bool {
	if dst^ == val do return false
	delete(dst^)
	dst^ = strings.clone(val)
	return true
}

// Links (or refreshes) a PR on a thread from a URL/number/branch without clobbering existing watch state
// if it's the same PR. Switching to a different PR resets per-PR status/dedup state while keeping `watch`.
pr_link_bind :: proc(l: ^Thread_PR_Link, number: int, url: string, branch := "") -> bool {
	if l == nil || number <= 0 || len(url) == 0 do return false
	same := l.number == number && l.url == url
	changed := false
	if !same {
		was_watch := l.watch
		pr_link_destroy(l)
		l.number = number
		l.url = strings.clone(url)
		l.state = .Open
		l.watch = was_watch
		if len(branch) > 0 do l.branch = strings.clone(branch)
		return true
	}
	if len(branch) > 0 && len(l.branch) == 0 {
		l.branch = strings.clone(branch)
		changed = true
	}
	return changed
}

// ── Store_Thread additive JSON persistence (state.json & daemon broadcasts) ──

pr_link_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	l := &t.pr
	if !pr_link_has(l) && !l.watch do return
	if l.number > 0 do fmt.sbprintf(sb, `,"pr_number":%d`, l.number)
	if len(l.url) > 0 {
		strings.write_string(sb, `,"pr_url":`)
		json_write_str(sb, l.url)
	}
	if l.state != .Unknown {
		strings.write_string(sb, `,"pr_state":`)
		json_write_str(sb, pr_state_wire(l.state))
	}
	if l.checks != .None {
		strings.write_string(sb, `,"pr_checks":`)
		json_write_str(sb, pr_checks_state_wire(l.checks))
	}
	if l.review != .None {
		strings.write_string(sb, `,"pr_review":`)
		json_write_str(sb, pr_review_state_wire(l.review))
	}
	if len(l.title) > 0 {
		strings.write_string(sb, `,"pr_title":`)
		json_write_str(sb, l.title)
	}
	if len(l.branch) > 0 {
		strings.write_string(sb, `,"pr_branch":`)
		json_write_str(sb, l.branch)
	}
	if len(l.head_sha) > 0 {
		strings.write_string(sb, `,"pr_head_sha":`)
		json_write_str(sb, l.head_sha)
	}
	if l.checks_failed > 0 do fmt.sbprintf(sb, `,"pr_checks_failed":%d`, l.checks_failed)
	if l.checks_passed > 0 do fmt.sbprintf(sb, `,"pr_checks_passed":%d`, l.checks_passed)
	if l.checks_pending > 0 do fmt.sbprintf(sb, `,"pr_checks_pending":%d`, l.checks_pending)
	if l.watch do strings.write_string(sb, `,"pr_watch":true`)
	if len(l.watch_handled_sha) > 0 {
		strings.write_string(sb, `,"pr_watch_handled_sha":`)
		json_write_str(sb, l.watch_handled_sha)
	}
	if len(l.watch_handled_checks) > 0 {
		strings.write_string(sb, `,"pr_watch_handled_checks":`)
		json_write_str(sb, l.watch_handled_checks)
	}
	if len(l.watch_handled_review_id) > 0 {
		strings.write_string(sb, `,"pr_watch_handled_review_id":`)
		json_write_str(sb, l.watch_handled_review_id)
	}
	if l.watch_wake_count > 0 do fmt.sbprintf(sb, `,"pr_watch_wake_count":%d`, l.watch_wake_count)
	if l.polled_at > 0 do fmt.sbprintf(sb, `,"pr_polled_at":%d`, l.polled_at)
}

pr_link_parse_thread_json :: proc(tobj: json.Object, t: ^Store_Thread) {
	_, has_num := tobj["pr_number"]
	_, has_url := tobj["pr_url"]
	_, has_watch := tobj["pr_watch"]
	if !has_num && !has_url && !has_watch do return
	pr_link_destroy(&t.pr)
	t.pr = Thread_PR_Link{
		number                  = json_obj_int(tobj, "pr_number", 0),
		url                     = strings.clone(json_obj_str(tobj, "pr_url", "")),
		title                   = strings.clone(json_obj_str(tobj, "pr_title", "")),
		branch                  = strings.clone(json_obj_str(tobj, "pr_branch", "")),
		head_sha                = strings.clone(json_obj_str(tobj, "pr_head_sha", "")),
		state                   = pr_state_parse(json_obj_str(tobj, "pr_state", "")),
		checks                  = pr_checks_state_parse(json_obj_str(tobj, "pr_checks", "")),
		review                  = pr_review_state_parse(json_obj_str(tobj, "pr_review", "")),
		checks_failed           = json_obj_int(tobj, "pr_checks_failed", 0),
		checks_passed           = json_obj_int(tobj, "pr_checks_passed", 0),
		checks_pending          = json_obj_int(tobj, "pr_checks_pending", 0),
		watch                   = json_obj_bool(tobj, "pr_watch", false),
		watch_handled_sha       = strings.clone(json_obj_str(tobj, "pr_watch_handled_sha", "")),
		watch_handled_checks    = strings.clone(json_obj_str(tobj, "pr_watch_handled_checks", "")),
		watch_handled_review_id = strings.clone(json_obj_str(tobj, "pr_watch_handled_review_id", "")),
		watch_wake_count        = json_obj_int(tobj, "pr_watch_wake_count", 0),
		polled_at               = json_obj_i64(tobj, "pr_polled_at", 0),
	}
}

// ── PR URL detection (pure; tested) ──────────────────────────────────────────

Pr_Url_Match :: struct {
	url:     string,
	owner:   string,
	repo:    string,
	number:  int,
	created: bool,
}

@(private = "file")
prw_is_ident_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-' || b == '.'
}

@(private = "file")
prw_is_word_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

@(private = "file")
PRW_CREATE_MARKERS := [?]string{
	"gh pr create", "create_pull_request", "create pull request", "open pull request",
	"open the pr", "opening the pr", "opened the pr", "open a pr", "opened a pr", "open pr",
	"opened pr", "create the pr", "created the pr", "creating the pr", "create pr", "created pr",
	"pr created", "pr opened", "pull request created", "pull request opened",
}

@(private = "file")
prw_line_create_marker :: proc(low: string) -> (end: int, is_cmd: bool) {
	end = -1
	for m in PRW_CREATE_MARKERS {
		from := 0
		for {
			i := strings.index(low[from:], m)
			if i < 0 do break
			s := from + i
			e := s + len(m)
			from = s + 1
			if s > 0 && prw_is_word_byte(low[s - 1]) do continue
			if e < len(low) && prw_is_word_byte(low[e]) do continue
			if e > end {
				end = e
				is_cmd = m == "gh pr create"
			}
		}
	}
	return
}

// Finds the next canonical `https://github.com/<owner>/<repo>/pull/<n>` URL in `line` starting at `from`.
pr_extract_url_from_line :: proc(line: string, from := 0, allocator := context.temp_allocator) -> (m: Pr_Url_Match, at: int, next: int) {
	i := from
	for i < len(line) {
		k := strings.index(line[i:], "github.com/")
		if k < 0 do return {}, -1, len(line)
		s := i + k
		// Avoid matching foo-github.com/
		if s > 0 && prw_is_ident_byte(line[s - 1]) && line[s - 1] != '.' {
			i = s + len("github.com/")
			continue
		}
		rest := line[s + len("github.com/"):]
		parts: [3]string
		pi, j, st := 0, 0, 0
		for j < len(rest) && pi < 3 {
			if rest[j] == '/' {
				parts[pi] = rest[st:j]
				pi += 1
				st = j + 1
			} else if !prw_is_ident_byte(rest[j]) {
				break
			}
			j += 1
		}
		if pi == 3 && parts[2] == "pull" && len(parts[0]) > 0 && len(parts[1]) > 0 {
			n := j
			for n < len(rest) && rest[n] >= '0' && rest[n] <= '9' do n += 1
			if n > j {
				if num, ok := strconv.parse_int(rest[j:n]); ok && num > 0 {
					m = Pr_Url_Match{
						url    = fmt.aprintf("https://github.com/%s/%s/pull/%d", parts[0], parts[1], num, allocator = allocator),
						owner  = strings.clone(parts[0], allocator),
						repo   = strings.clone(parts[1], allocator),
						number = num,
					}
					return m, s, s + len("github.com/") + n
				}
			}
		}
		i = s + len("github.com/")
	}
	return {}, -1, len(line)
}

// Scans a finished turn's assistant text, step labels, and tool outputs for a PR URL.
// Prefers URLs associated with PR creation (`gh pr create` output or creation prose); falls back
// to a direct PR URL found in tool output or assistant text when the thread doesn't have one yet.
pr_detect_from_turn_output :: proc(
	assistant_text: string,
	steps: []string,
	tool_outputs: []string,
	allocator := context.temp_allocator,
) -> (best: Pr_Url_Match, found: bool) {
	best_created: Pr_Url_Match
	has_created := false
	best_any: Pr_Url_Match
	has_any := false
	pending_create := false

	scan_block :: proc(
		block: string,
		from_tool: bool,
		pending_create: ^bool,
		best_created: ^Pr_Url_Match,
		has_created: ^bool,
		best_any: ^Pr_Url_Match,
		has_any: ^bool,
	) {
		rest := block
		for line in strings.split_lines_iterator(&rest) {
			if len(line) < 12 do continue
			low := strings.to_lower(line, context.temp_allocator)
			mk, mk_cmd := prw_line_create_marker(low)
			trimmed := strings.trim_space(line)
			// Bare PR URL output on its own line (exact output of `gh pr create`).
			bare_url := from_tool && (strings.has_prefix(trimmed, "https://github.com/") || strings.has_prefix(trimmed, "http://github.com/")) && !strings.contains_any(trimmed, " \t")
			from := 0
			for {
				m, at, next := pr_extract_url_from_line(line, from, context.temp_allocator)
				if at < 0 do break
				from = next
				// Never treat a URL inside a `gh pr create --body "..."` command line as the created PR.
				if mk_cmd && at >= mk do continue
				is_created := bare_url || (mk >= 0 && !mk_cmd && at >= mk) || (pending_create^ && mk < 0)
				if is_created {
					m.created = true
					best_created^ = m
					has_created^ = true
					pending_create^ = false
					if mk >= 0 && !mk_cmd do mk = -1
				}
				best_any^ = m
				has_any^ = true
			}
			if mk >= 0 do pending_create^ = true
		}
	}

	for st in steps do scan_block(st, false, &pending_create, &best_created, &has_created, &best_any, &has_any)
	for out in tool_outputs do scan_block(out, true, &pending_create, &best_created, &has_created, &best_any, &has_any)
	if len(assistant_text) > 0 do scan_block(assistant_text, false, &pending_create, &best_created, &has_created, &best_any, &has_any)

	pick: Pr_Url_Match
	if has_created {
		pick = best_created
		found = true
	} else if has_any {
		pick = best_any
		found = true
	}
	if !found do return {}, false
	return Pr_Url_Match{
		url     = strings.clone(pick.url, allocator),
		owner   = strings.clone(pick.owner, allocator),
		repo    = strings.clone(pick.repo, allocator),
		number  = pick.number,
		created = pick.created,
	}, true
}

// ── `gh` JSON parsing & snapshot extraction (pure; tested) ───────────────────

Pr_Watch_Snapshot :: struct {
	number:             int,
	url:                string,
	title:              string,
	branch:             string,
	head_sha:           string,
	state:              Pr_State,
	checks:             Pr_Checks_State,
	checks_failed:      int,
	checks_passed:      int,
	checks_pending:     int,
	failed_check_names: []string,
	review:             Pr_Review_State,
	review_id:          string,
	review_author:      string,
	review_body:        string,
}

pr_watch_parse_gh_pr :: proc(obj: json.Object, allocator := context.temp_allocator) -> (snap: Pr_Watch_Snapshot, ok: bool) {
	num := json_obj_int(obj, "number", 0)
	url := json_obj_str(obj, "url", "")
	if num <= 0 || len(url) == 0 do return {}, false

	snap.number = num
	snap.url = strings.clone(url, allocator)
	snap.title = strings.clone(json_obj_str(obj, "title", ""), allocator)
	snap.branch = strings.clone(json_obj_str(obj, "headRefName", ""), allocator)
	snap.head_sha = strings.clone(json_obj_str(obj, "headRefOid", ""), allocator)
	snap.state = pr_state_parse(json_obj_str(obj, "state", ""), json_obj_bool(obj, "isDraft", false))

	// Parse statusCheckRollup (CheckRun + StatusContext) and collect deduplicated failing check names.
	failed_names := make([dynamic]string, 0, 8, allocator)
	seen_failed := make(map[string]bool, 8, context.temp_allocator)
	if cv, has := obj["statusCheckRollup"]; has {
		if arr, is_a := cv.(json.Array); is_a {
			for item in arr {
				c, is_o := item.(json.Object)
				if !is_o do continue
				conc := strings.to_upper(json_obj_str(c, "conclusion", ""), context.temp_allocator)
				st := strings.to_upper(json_obj_str(c, "state", ""), context.temp_allocator)
				status := strings.to_upper(json_obj_str(c, "status", ""), context.temp_allocator)
				name := json_obj_str(c, "name", "")
				if len(name) == 0 do name = json_obj_str(c, "context", "")
				switch {
				case conc == "FAILURE" || conc == "TIMED_OUT" || conc == "CANCELLED" || conc == "STARTUP_FAILURE" || conc == "ACTION_REQUIRED" || st == "FAILURE" || st == "ERROR":
					snap.checks_failed += 1
					key := len(name) > 0 ? name : fmt.tprintf("check-%d", snap.checks_failed)
					if !(key in seen_failed) {
						seen_failed[key] = true
						append(&failed_names, strings.clone(key, allocator))
					}
				case conc == "SUCCESS" || conc == "NEUTRAL" || conc == "SKIPPED" || st == "SUCCESS":
					snap.checks_passed += 1
				case (len(status) > 0 && status != "COMPLETED") || st == "PENDING" || st == "EXPECTED":
					snap.checks_pending += 1
				}
			}
		}
	}
	slice.sort(failed_names[:])
	snap.failed_check_names = failed_names[:]

	switch {
	case snap.checks_failed > 0:  snap.checks = .Failing
	case snap.checks_pending > 0: snap.checks = .Pending
	case snap.checks_passed > 0:  snap.checks = .Passing
	case:                         snap.checks = .None
	}

	// Parse reviewDecision + latestReviews for reviewer changes_requested identity.
	snap.review = pr_review_state_parse(json_obj_str(obj, "reviewDecision", ""))
	latest_cr_id := ""
	latest_cr_author := ""
	latest_cr_body := ""
	latest_cr_at := ""
	for rkey in ([2]string{"latestReviews", "reviews"}) {
		rv, has := obj[rkey]
		if !has do continue
		arr, is_a := rv.(json.Array)
		if !is_a do continue
		for item in arr {
			ro, is_o := item.(json.Object)
			if !is_o do continue
			rstate := strings.to_upper(json_obj_str(ro, "state", ""), context.temp_allocator)
			if rstate != "CHANGES_REQUESTED" do continue
			author := prt_pr_author_from_json(ro)
			sub_at := json_obj_str(ro, "submittedAt", "")
			rid := json_obj_str(ro, "id", "")
			if len(rid) == 0 {
				if len(author) > 0 && len(sub_at) > 0 do rid = fmt.tprintf("%s@%s", author, sub_at)
				else if len(author) > 0 do rid = author
			}
			// Keep the newest changes_requested review (lexicographical ISO-8601 comparison).
			if len(latest_cr_id) == 0 || (len(sub_at) > 0 && sub_at >= latest_cr_at) {
				latest_cr_id = rid
				latest_cr_author = author
				latest_cr_body = strings.trim_space(json_obj_str(ro, "body", ""))
				latest_cr_at = sub_at
			}
		}
		if len(latest_cr_id) > 0 do break
	}
	if len(latest_cr_id) > 0 {
		if snap.review == .None do snap.review = .Changes_Requested
		snap.review_id = strings.clone(latest_cr_id, allocator)
		snap.review_author = strings.clone(latest_cr_author, allocator)
		snap.review_body = strings.clone(clip_utf8(latest_cr_body, 220), allocator)
	}
	return snap, true
}

// Parses `gh pr view --json ...` stdout into a snapshot.
pr_watch_parse_gh_view :: proc(js: string, allocator := context.temp_allocator) -> (snap: Pr_Watch_Snapshot, ok: bool) {
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return {}, false
	obj, is_o := val.(json.Object)
	if !is_o do return {}, false
	return pr_watch_parse_gh_pr(obj, allocator)
}

// Parses `gh pr list --head <branch> --state all --json ...` and picks the active PR first, else newest.
pr_watch_parse_gh_list :: proc(js: string, allocator := context.temp_allocator) -> (snap: Pr_Watch_Snapshot, ok: bool) {
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return {}, false
	arr, is_a := val.(json.Array)
	if !is_a || len(arr) == 0 do return {}, false
	best_obj: json.Object
	for item in arr {
		o, is_o := item.(json.Object)
		if !is_o do continue
		st := pr_state_parse(json_obj_str(o, "state", ""), json_obj_bool(o, "isDraft", false))
		if best_obj == nil {
			best_obj = o
		}
		if st == .Open || st == .Draft {
			best_obj = o
			break
		}
	}
	if best_obj == nil do return {}, false
	return pr_watch_parse_gh_pr(best_obj, allocator)
}

// Detects GitHub API rate-limit / secondary rate-limit responses in `gh` stderr.
pr_watch_is_rate_limited :: proc(stderr_txt: string) -> bool {
	if len(stderr_txt) == 0 do return false
	low := strings.to_lower(stderr_txt, context.temp_allocator)
	return strings.contains(low, "rate limit") ||
		strings.contains(low, "http 429") ||
		strings.contains(low, "429 too many") ||
		strings.contains(low, "secondary rate") ||
		strings.contains(low, "abuse detection") ||
		(strings.contains(low, "http 403") && strings.contains(low, "api"))
}

// ── Watch transition & deduplicated wake state machine (pure; tested) ────────

Pr_Watch_Wake_Reason :: enum u8 {
	None,
	Checks_Failed,
	Changes_Requested,
	Checks_And_Review,
}

Pr_Watch_Decision :: struct {
	changed:            bool,
	stopped_watch:      bool,
	merged_now:         bool,
	should_wake:        bool,
	wake_reason:        Pr_Watch_Wake_Reason,
	wake_prompt:        string,
	newly_failed_count: int,
}

@(private = "file")
prw_handled_has_check :: proc(handled: string, key: string) -> bool {
	if len(handled) == 0 || len(key) == 0 do return false
	rest := handled
	for line in strings.split_lines_iterator(&rest) {
		if line == key do return true
	}
	return false
}

@(private = "file")
prw_handled_add_checks :: proc(handled: ^string, keys: []string) {
	if len(keys) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	if len(handled^) > 0 do strings.write_string(&sb, handled^)
	added := false
	for k in keys {
		if len(k) == 0 || prw_handled_has_check(strings.to_string(sb), k) do continue
		if sb.buf != nil && len(sb.buf) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, k)
		added = true
	}
	if added {
		delete(handled^)
		handled^ = strings.clone(strings.to_string(sb))
	}
}

pr_watch_format_wake_prompt :: proc(
	number: int,
	url: string,
	head_sha: string,
	failed_checks: []string,
	changes_requested: bool,
	review_author: string,
	review_body: string,
	allocator := context.temp_allocator,
) -> string {
	sb := strings.builder_make(allocator)
	short_sha := len(head_sha) >= 7 ? head_sha[:7] : head_sha
	if len(short_sha) > 0 {
		fmt.sbprintf(&sb, "PR #%d (%s) update on commit %s:\n", number, url, short_sha)
	} else {
		fmt.sbprintf(&sb, "PR #%d (%s) update:\n", number, url)
	}
	if len(failed_checks) > 0 {
		if len(failed_checks) == 1 && failed_checks[0] == "__ci_failed__" {
			strings.write_string(&sb, "- CI checks failed.\n")
		} else {
			strings.write_string(&sb, "- CI checks failed: ")
			limit := min(len(failed_checks), 8)
			for i in 0 ..< limit {
				if i > 0 do strings.write_string(&sb, ", ")
				strings.write_string(&sb, failed_checks[i])
			}
			if len(failed_checks) > limit {
				fmt.sbprintf(&sb, " (+%d more)", len(failed_checks) - limit)
			}
			strings.write_byte(&sb, '\n')
		}
	}
	if changes_requested {
		if len(review_author) > 0 {
			fmt.sbprintf(&sb, "- Reviewer @%s requested changes", review_author)
		} else {
			strings.write_string(&sb, "- A reviewer requested changes")
		}
		if len(review_body) > 0 {
			fmt.sbprintf(&sb, ": %s\n", review_body)
		} else {
			strings.write_string(&sb, ".\n")
		}
	}
	strings.write_string(&sb, "\nInspect the failures or review feedback, fix the root cause, and push an update.")
	return strings.to_string(sb)
}

// Applies a freshly polled PR snapshot to `link` and decides whether to auto-wake the thread.
// Always syncs status fields; only wakes when `link.watch` is enabled, PR is open/draft, and the
// failing check or review-changes-requested event has not already been handled for this head SHA.
pr_watch_evaluate :: proc(
	link: ^Thread_PR_Link,
	snap: Pr_Watch_Snapshot,
	now: i64,
	can_wake := true,
	allocator := context.temp_allocator,
) -> (dec: Pr_Watch_Decision) {
	if link == nil || snap.number <= 0 || len(snap.url) == 0 do return {}

	prev_state := link.state
	if link.number != snap.number {
		link.number = snap.number
		dec.changed = true
	}
	if pr_link_replace_str(&link.url, snap.url) do dec.changed = true
	if len(snap.title) > 0 && pr_link_replace_str(&link.title, snap.title) do dec.changed = true
	if len(snap.branch) > 0 && pr_link_replace_str(&link.branch, snap.branch) do dec.changed = true
	if len(snap.head_sha) > 0 && pr_link_replace_str(&link.head_sha, snap.head_sha) do dec.changed = true
	if snap.state != .Unknown && link.state != snap.state {
		link.state = snap.state
		dec.changed = true
	}
	if link.checks != snap.checks {
		link.checks = snap.checks
		dec.changed = true
	}
	if link.checks_failed != snap.checks_failed || link.checks_passed != snap.checks_passed || link.checks_pending != snap.checks_pending {
		link.checks_failed = snap.checks_failed
		link.checks_passed = snap.checks_passed
		link.checks_pending = snap.checks_pending
		dec.changed = true
	}
	if link.review != snap.review {
		link.review = snap.review
		dec.changed = true
	}
	link.polled_at = now

	// Terminal state: stop watching and stop polling; never wake on merged/closed PRs.
	if link.state == .Merged || link.state == .Closed {
		if link.state == .Merged && prev_state != .Merged do dec.merged_now = true
		if link.watch {
			link.watch = false
			dec.stopped_watch = true
			dec.changed = true
		}
		return dec
	}

	// Light status sync only when Watch PR is off.
	if !link.watch do return dec

	// New commit pushed: reset per-SHA check failure dedup + circuit breaker.
	eff_sha := len(snap.head_sha) > 0 ? snap.head_sha : link.head_sha
	if len(eff_sha) > 0 && eff_sha != link.watch_handled_sha {
		if pr_link_replace_str(&link.watch_handled_sha, eff_sha) do dec.changed = true
		if pr_link_replace_str(&link.watch_handled_checks, "") do dec.changed = true
		if link.watch_wake_count != 0 {
			link.watch_wake_count = 0
			dec.changed = true
		}
	}

	// Detect newly failing checks not yet woken for on this head SHA.
	newly_failed := make([dynamic]string, 0, len(snap.failed_check_names) + 1, context.temp_allocator)
	if snap.checks == .Failing {
		if len(snap.failed_check_names) > 0 {
			for cname in snap.failed_check_names {
				if !prw_handled_has_check(link.watch_handled_checks, cname) {
					append(&newly_failed, cname)
				}
			}
		} else if !prw_handled_has_check(link.watch_handled_checks, "__ci_failed__") {
			append(&newly_failed, "__ci_failed__")
		}
	}

	// Detect newly requested changes (deduped by review ID, or head SHA fallback when ID absent).
	new_review_req := false
	rev_key := ""
	if snap.review == .Changes_Requested {
		if len(snap.review_id) > 0 {
			rev_key = snap.review_id
		} else if len(eff_sha) > 0 {
			rev_key = fmt.tprintf("%s:changes_requested", eff_sha)
		} else {
			rev_key = fmt.tprintf("pr-%d:changes_requested", snap.number)
		}
		new_review_req = rev_key != link.watch_handled_review_id
	}

	has_trigger := len(newly_failed) > 0 || new_review_req
	if !has_trigger || !can_wake do return dec
	if link.watch_wake_count >= PRW_MAX_WAKES_PER_SHA do return dec

	// Commit deduplication markers before returning wake decision so repeated polls never loop.
	if len(newly_failed) > 0 {
		prw_handled_add_checks(&link.watch_handled_checks, newly_failed[:])
	}
	if new_review_req {
		_ = pr_link_replace_str(&link.watch_handled_review_id, rev_key)
	}
	link.watch_wake_count += 1
	dec.changed = true
	dec.should_wake = true
	dec.newly_failed_count = len(newly_failed)
	switch {
	case len(newly_failed) > 0 && new_review_req: dec.wake_reason = .Checks_And_Review
	case len(newly_failed) > 0:                   dec.wake_reason = .Checks_Failed
	case new_review_req:                          dec.wake_reason = .Changes_Requested
	}
	dec.wake_prompt = pr_watch_format_wake_prompt(
		link.number,
		link.url,
		eff_sha,
		newly_failed[:],
		new_review_req,
		snap.review_author,
		snap.review_body,
		allocator,
	)
	return dec
}
