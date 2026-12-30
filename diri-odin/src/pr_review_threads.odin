package diri

// Inline GitHub PR review threads for the Changes pane.
//
// Fetches open PR `reviewThreads` via `gh api graphql --input -` (paginated over both threads
// and per-thread replies with cycle detection and a bounded output budget), caches results per
// repo+branch with git ref/push invalidation, debounce, and exponential failure backoff, and
// renders threads inline beneath their anchored diff lines with Reply, Resolve/Unresolve, and
// Fix with agent actions.
//
// Strictly anti-slop: renders nothing on branches without an open PR, keeps cards monochrome
// through shared skin primitives (`draw_surface`, `draw_ff_button`, `draw_ff_multiline_input`),
// and never blocks the UI thread with git or gh subprocesses.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

PR_REVIEW_OUTPUT_LIMIT      :: 2 * 1024 * 1024
PR_REVIEW_TOTAL_BUDGET      :: 8 * PR_REVIEW_OUTPUT_LIMIT
PR_REVIEW_CALL_MS           :: 60_000
PR_REVIEW_CACHE_CAP         :: 8
PR_REVIEW_MAX_CURSOR_LEN    :: 256
PR_REVIEW_MAX_SNIPPET_LINES :: 6

PR_REVIEW_WITH_PR_TTL       :: f64(120.0)
PR_REVIEW_WITHOUT_PR_TTL    :: f64(45.0)
PR_REVIEW_DEFAULT_BR_TTL    :: f64(600.0)
PR_REVIEW_FAIL_INIT_BACKOFF :: f64(20.0)
PR_REVIEW_FAIL_MAX_BACKOFF  :: f64(900.0)
PR_REVIEW_GIT_DEBOUNCE      :: f64(0.25)
PR_REVIEW_FP_CHECK_INTERVAL :: f64(2.0)

Pr_Diff_Side :: enum u8 {
	Right, // RIGHT (new side)
	Left,  // LEFT (old side)
}

Pr_Review_Err :: enum u8 {
	None,
	Invalid_Url,
	Not_Installed,
	Auth,
	Rate_Limited,
	Not_Found,
	Network,
	Graphql_Error,
	Decode,
	Budget_Exceeded,
	No_Open_Pr,
}

Pr_Review_Comment :: struct {
	id:                string,
	author:            string,
	body:              string,
	created_at:        string,
	url:               string,
	viewer_did_author: bool,
	reply_to_id:       string,
}

Pr_Review_Thread :: struct {
	id:                  string,
	path:                string,
	line:                i32,
	start_line:          i32,
	original_line:       i32,
	original_start_line: i32,
	diff_side:           Pr_Diff_Side,
	start_diff_side:     Pr_Diff_Side,
	is_resolved:         bool,
	is_outdated:         bool,
	hunk:                string, // the diff up to its line, as the reviewer saw it
	comments:            [dynamic]Pr_Review_Comment,
}

Pr_Review_Timing :: struct {
	with_pr_ttl:        f64,
	without_pr_ttl:     f64,
	default_branch_ttl: f64,
	fail_init_backoff:  f64,
	fail_max_backoff:   f64,
	git_debounce:       f64,
}

pr_review_default_timing :: proc() -> Pr_Review_Timing {
	return Pr_Review_Timing{
		with_pr_ttl        = PR_REVIEW_WITH_PR_TTL,
		without_pr_ttl     = PR_REVIEW_WITHOUT_PR_TTL,
		default_branch_ttl = PR_REVIEW_DEFAULT_BR_TTL,
		fail_init_backoff  = PR_REVIEW_FAIL_INIT_BACKOFF,
		fail_max_backoff   = PR_REVIEW_FAIL_MAX_BACKOFF,
		git_debounce       = PR_REVIEW_GIT_DEBOUNCE,
	}
}

Pr_Review_Cache_Entry :: struct {
	cwd:             string,
	branch:          string,
	pr_url:          string,
	pr_number:       int,
	has_pr:          bool,
	is_default:      bool,
	loaded:          bool,
	stale:           bool,
	in_flight:       bool,
	threads:         [dynamic]Pr_Review_Thread,
	failures:        int,
	last_err:        Pr_Review_Err,
	next_refresh_at: f64,
	debounce_until:  f64,
	git_fp:          u64,
	last_fp_check:   f64,
	used_seq:        u64,
}

Pr_Review_Mut_Kind :: enum u8 {
	None,
	Reply,
	Resolve,
	Unresolve,
}

Pr_Review_Hit_Kind :: enum u8 {
	Toggle_Reply,
	Submit_Reply,
	Cancel_Reply,
	Toggle_Resolve,
	Fix_With_Agent,
	Open_Url,
	Dismiss_Err,
	Focus_Input,
}

Pr_Review_Hit :: struct {
	r:          Rect,
	kind:       Pr_Review_Hit_Kind,
	thread_idx: i32,
}

Pr_Review_Store :: struct {
	entries:        [dynamic]^Pr_Review_Cache_Entry,
	active_cwd:     string,
	active_branch:  string,
	active_pr_url:  string,
	active_pr_num:  int,
	active_is_def:  bool,
	active_entry:   ^Pr_Review_Cache_Entry,
	use_seq:        u64,
	seen_dga_rev:   u64,
	show_resolved:  bool,
	// Inline reply editor state (at most one thread open at a time)
	reply_thread:   string, // heap; thread.id currently being replied to
	reply_field:    Text_Field,
	// Active mutation (reply / resolve / unresolve)
	mut_kind:       Pr_Review_Mut_Kind,
	mut_thread_id:  string, // heap
	mut_err_thread: string, // heap; thread id that errored
	mut_err_msg:    string, // heap
	// Per-frame hit geometry
	toggle_r:       Rect,
	hits:           [dynamic]Pr_Review_Hit,
	// Background job flags
	fetch_busy:     bool,
	fetch_again:    bool,
}

g_pr_rev: Pr_Review_Store

@(private = "file")
pr_rev_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

pr_review_now :: proc() -> f64 {
	return f64(time.to_unix_nanoseconds(time.now())) / 1e9
}

// ── Memory management (zero leaks) ──────────────────────────────────────────

pr_review_comment_free :: proc(c: ^Pr_Review_Comment, allocator := context.allocator) {
	delete(c.id, allocator)
	delete(c.author, allocator)
	delete(c.body, allocator)
	delete(c.created_at, allocator)
	delete(c.url, allocator)
	delete(c.reply_to_id, allocator)
	c^ = {}
}

pr_review_thread_free :: proc(th: ^Pr_Review_Thread, allocator := context.allocator) {
	delete(th.id, allocator)
	delete(th.path, allocator)
	delete(th.hunk, allocator)
	for &c in th.comments do pr_review_comment_free(&c, allocator)
	delete(th.comments)
	th^ = {}
}

pr_review_threads_free :: proc(threads: ^[dynamic]Pr_Review_Thread, allocator := context.allocator) {
	for &th in threads do pr_review_thread_free(&th, allocator)
	delete(threads^)
	threads^ = nil
}

pr_review_entry_free :: proc(e: ^Pr_Review_Cache_Entry, allocator := context.allocator) {
	if e == nil do return
	delete(e.cwd, allocator)
	delete(e.branch, allocator)
	delete(e.pr_url, allocator)
	pr_review_threads_free(&e.threads, allocator)
	free(e, allocator)
}

pr_review_store_reset :: proc(s: ^Pr_Review_Store) {
	a := pr_rev_heap()
	for e in s.entries do pr_review_entry_free(e, a)
	delete(s.entries)
	s.entries = nil
	delete(s.active_cwd, a)
	delete(s.active_branch, a)
	delete(s.active_pr_url, a)
	delete(s.reply_thread, a)
	delete(s.mut_thread_id, a)
	delete(s.mut_err_thread, a)
	delete(s.mut_err_msg, a)
	delete(s.hits)
	field_clear(&s.reply_field)
	s.active_cwd = ""
	s.active_branch = ""
	s.active_pr_url = ""
	s.active_pr_num = 0
	s.active_is_def = false
	s.active_entry = nil
	s.reply_thread = ""
	s.mut_kind = .None
	s.mut_thread_id = ""
	s.mut_err_thread = ""
	s.mut_err_msg = ""
	s.show_resolved = false
	s.toggle_r = {}
	s.hits = nil
	s.fetch_busy = false
	s.fetch_again = false
}

// ── Pure URL, cursor, and GraphQL payload builders ──────────────────────────

pr_rev_safe_slug :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 || s == "." || s == ".." do return false
	for i in 0 ..< len(s) {
		b := s[i]
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.'
		if !ok do return false
	}
	return true
}

// Validates and parses `https://github.com/<owner>/<name>/pull/<number>`.
pr_review_parse_pr_url :: proc(raw: string) -> (owner, name: string, number: int, ok: bool) {
	s := strings.trim_space(raw)
	if !strings.has_prefix(s, "https://github.com/") do return "", "", 0, false
	rest := s[len("https://github.com/"):]
	// Strip optional fragment or query string.
	if q := strings.index_any(rest, "?#"); q >= 0 do rest = rest[:q]
	rest = strings.trim_right(rest, "/")
	s1 := strings.index_byte(rest, '/')
	if s1 <= 0 do return "", "", 0, false
	owner = rest[:s1]
	rest = rest[s1 + 1:]
	s2 := strings.index_byte(rest, '/')
	if s2 <= 0 do return "", "", 0, false
	name = rest[:s2]
	rest = rest[s2 + 1:]
	if !strings.has_prefix(rest, "pull/") do return "", "", 0, false
	num_str := rest[len("pull/"):]
	if sl := strings.index_byte(num_str, '/'); sl >= 0 do num_str = num_str[:sl]
	if len(num_str) == 0 do return "", "", 0, false
	for i in 0 ..< len(num_str) {
		if num_str[i] < '0' || num_str[i] > '9' do return "", "", 0, false
	}
	n, nok := strconv.parse_int(num_str)
	if !nok || n <= 0 do return "", "", 0, false
	if !pr_rev_safe_slug(owner) || !pr_rev_safe_slug(name) do return "", "", 0, false
	return owner, name, n, true
}

pr_review_valid_cursor :: proc(cursor: string) -> bool {
	if len(cursor) == 0 || len(cursor) > PR_REVIEW_MAX_CURSOR_LEN do return false
	for i in 0 ..< len(cursor) {
		b := cursor[i]
		if b < 0x21 || b > 0x7e do return false
	}
	return true
}

PR_REVIEW_COMMENT_FIELDS :: "id url body createdAt author { login } viewerDidAuthor replyTo { id }"
PR_REVIEW_PAGE_INFO      :: "pageInfo { hasNextPage endCursor }"

PR_REVIEW_THREADS_QUERY :: "query($owner:String!,$name:String!,$number:Int!,$after:String) { repository(owner:$owner,name:$name) { pullRequest(number:$number) { reviewThreads(first:100,after:$after) { " + PR_REVIEW_PAGE_INFO + " nodes { id isResolved isOutdated path line startLine originalLine originalStartLine diffSide startDiffSide hunk: comments(first:1) { nodes { diffHunk } } comments(first:100) { " + PR_REVIEW_PAGE_INFO + " nodes { " + PR_REVIEW_COMMENT_FIELDS + " } } } } } } }"

PR_REVIEW_REPLIES_QUERY :: "query($id:ID!,$after:String) { node(id:$id) { ... on PullRequestReviewThread { comments(first:100,after:$after) { " + PR_REVIEW_PAGE_INFO + " nodes { " + PR_REVIEW_COMMENT_FIELDS + " } } } } }"

PR_REVIEW_REPLY_MUTATION :: "mutation($threadId:ID!,$body:String!) { addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$threadId,body:$body}) { comment { " + PR_REVIEW_COMMENT_FIELDS + " } } }"

PR_REVIEW_RESOLVE_MUTATION :: "mutation($threadId:ID!) { resolveReviewThread(input:{threadId:$threadId}) { thread { id isResolved } } }"

PR_REVIEW_UNRESOLVE_MUTATION :: "mutation($threadId:ID!) { unresolveReviewThread(input:{threadId:$threadId}) { thread { id isResolved } } }"

pr_review_build_threads_request :: proc(owner, name: string, number: int, after: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"query":`)
	json_write_str(&sb, PR_REVIEW_THREADS_QUERY)
	strings.write_string(&sb, `,"variables":{"owner":`)
	json_write_str(&sb, owner)
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, name)
	fmt.sbprintf(&sb, `,"number":%d,"after":`, number)
	if len(after) > 0 {
		json_write_str(&sb, after)
	} else {
		strings.write_string(&sb, "null")
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

pr_review_build_replies_request :: proc(thread_id, after: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"query":`)
	json_write_str(&sb, PR_REVIEW_REPLIES_QUERY)
	strings.write_string(&sb, `,"variables":{"id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"after":`)
	if len(after) > 0 {
		json_write_str(&sb, after)
	} else {
		strings.write_string(&sb, "null")
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

pr_review_build_reply_mutation :: proc(thread_id, body: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"query":`)
	json_write_str(&sb, PR_REVIEW_REPLY_MUTATION)
	strings.write_string(&sb, `,"variables":{"threadId":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"body":`)
	json_write_str(&sb, body)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

pr_review_build_resolve_mutation :: proc(thread_id: string, resolve: bool, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"query":`)
	json_write_str(&sb, resolve ? PR_REVIEW_RESOLVE_MUTATION : PR_REVIEW_UNRESOLVE_MUTATION)
	strings.write_string(&sb, `,"variables":{"threadId":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

// ── GraphQL JSON response parsing ───────────────────────────────────────────

@(private = "file")
pr_rev_parse_diff_side :: proc(s: string) -> Pr_Diff_Side {
	return strings.equal_fold(s, "LEFT") ? .Left : .Right
}

@(private = "file")
pr_rev_graphql_errors :: proc(root: json.Object) -> (msg: string, has_err: bool) {
	ev, has := root["errors"]
	if !has do return "", false
	arr, is_arr := ev.(json.Array)
	if !is_arr || len(arr) == 0 do return "", false
	for item in arr {
		if o, ok := item.(json.Object); ok {
			m := strings.trim_space(json_obj_str(o, "message", ""))
			if len(m) > 0 do return m, true
		}
	}
	return "GitHub returned an error", true
}

@(private = "file")
pr_rev_next_cursor :: proc(conn: json.Object, seen: ^map[string]bool) -> (cursor: string, has_next: bool, ok: bool) {
	pi_v, has_pi := conn["pageInfo"]
	if !has_pi do return "", false, false
	pi, is_obj := pi_v.(json.Object)
	if !is_obj do return "", false, false
	hn_v, has_hn := pi["hasNextPage"]
	if !has_hn do return "", false, false
	hn, is_bool := hn_v.(json.Boolean)
	if !is_bool do return "", false, false
	if !bool(hn) do return "", false, true
	ec := json_obj_str(pi, "endCursor", "")
	if !pr_review_valid_cursor(ec) do return "", false, false
	if seen[ec] do return "", false, false
	seen[strings.clone(ec, context.temp_allocator)] = true
	return ec, true, true
}

@(private = "file")
pr_rev_parse_comment :: proc(obj: json.Object, allocator: runtime.Allocator) -> (c: Pr_Review_Comment, ok: bool) {
	id := json_obj_str(obj, "id", "")
	if len(id) == 0 do return {}, false
	author := "ghost"
	if av, has_a := obj["author"]; has_a {
		if ao, is_o := av.(json.Object); is_o {
			login := json_obj_str(ao, "login", "")
			if len(login) > 0 do author = login
		}
	}
	reply_to := ""
	if rv, has_r := obj["replyTo"]; has_r {
		if ro, is_o := rv.(json.Object); is_o {
			reply_to = json_obj_str(ro, "id", "")
		}
	}
	c.id = strings.clone(id, allocator)
	c.author = strings.clone(author, allocator)
	c.body = strings.clone(json_obj_str(obj, "body", ""), allocator)
	c.created_at = strings.clone(json_obj_str(obj, "createdAt", ""), allocator)
	c.url = strings.clone(json_obj_str(obj, "url", ""), allocator)
	c.viewer_did_author = json_obj_bool(obj, "viewerDidAuthor", false)
	c.reply_to_id = strings.clone(reply_to, allocator)
	return c, true
}

@(private = "file")
pr_rev_hunk :: proc(thread: json.Object) -> string {
	conn, _ := thread["hunk"].(json.Object)
	nodes, _ := conn["nodes"].(json.Array)
	if len(nodes) == 0 do return ""
	first, _ := nodes[0].(json.Object)
	return json_obj_str(first, "diffHunk", "")
}

Pr_Review_Page_Item :: struct {
	thread:             Pr_Review_Thread,
	comments_has_next:  bool,
	comments_cursor:    string, // temp
}

Pr_Review_Threads_Page :: struct {
	items:       [dynamic]Pr_Review_Page_Item,
	has_next:    bool,
	next_cursor: string, // temp
}

pr_review_parse_threads_page :: proc(
	raw: string,
	seen_threads: ^map[string]bool,
	allocator: runtime.Allocator,
) -> (
	page: Pr_Review_Threads_Page,
	err: Pr_Review_Err,
	err_msg: string,
) {
	val, jerr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if jerr != .None do return {}, .Decode, "Invalid response from GitHub"
	root, is_root := val.(json.Object)
	if !is_root do return {}, .Decode, "Invalid response from GitHub"
	if gmsg, has_g := pr_rev_graphql_errors(root); has_g {
		return {}, .Graphql_Error, gmsg
	}
	data, dok := root["data"].(json.Object)
	if !dok do return {}, .Decode, "Missing data in response"
	repo, rok := data["repository"].(json.Object)
	if !rok do return {}, .Not_Found, "Repository not found"
	pr, pok := repo["pullRequest"].(json.Object)
	if !pok do return {}, .No_Open_Pr, "Pull request not found"
	conn, cok := pr["reviewThreads"].(json.Object)
	if !cok do return {}, .Decode, "Missing reviewThreads"
	nodes, nok := conn["nodes"].(json.Array)
	if !nok do return {}, .Decode, "Missing reviewThreads nodes"

	next_cur, has_next, cursor_ok := pr_rev_next_cursor(conn, seen_threads)
	if !cursor_ok do return {}, .Decode, "Invalid pagination cursor"

	page.items = make([dynamic]Pr_Review_Page_Item, 0, len(nodes), context.temp_allocator)
	page.has_next = has_next
	page.next_cursor = next_cur

	for nv in nodes {
		no, is_o := nv.(json.Object)
		if !is_o do continue
		tid := json_obj_str(no, "id", "")
		if len(tid) == 0 do continue
		th := Pr_Review_Thread{
			id                  = strings.clone(tid, allocator),
			path                = strings.clone(json_obj_str(no, "path", ""), allocator),
			line                = i32(json_obj_int(no, "line", 0)),
			start_line          = i32(json_obj_int(no, "startLine", 0)),
			original_line       = i32(json_obj_int(no, "originalLine", 0)),
			original_start_line = i32(json_obj_int(no, "originalStartLine", 0)),
			diff_side           = pr_rev_parse_diff_side(json_obj_str(no, "diffSide", "RIGHT")),
			start_diff_side     = pr_rev_parse_diff_side(json_obj_str(no, "startDiffSide", "RIGHT")),
			is_resolved         = json_obj_bool(no, "isResolved", false),
			is_outdated         = json_obj_bool(no, "isOutdated", false),
			hunk                = strings.clone(pr_rev_hunk(no), allocator),
			comments            = make([dynamic]Pr_Review_Comment, 0, 4, allocator),
		}
		item := Pr_Review_Page_Item{thread = th}
		if c_conn, has_cc := no["comments"].(json.Object); has_cc {
			if c_nodes, has_cn := c_conn["nodes"].(json.Array); has_cn {
				for cv in c_nodes {
					co, is_co := cv.(json.Object)
					if !is_co do continue
					if c, ok := pr_rev_parse_comment(co, allocator); ok {
						append(&item.thread.comments, c)
					}
				}
			}
			// Check whether this thread has additional reply pages.
			seen_c := make(map[string]bool, 4, context.temp_allocator)
			c_cur, c_hn, c_ok := pr_rev_next_cursor(c_conn, &seen_c)
			if !c_ok {
				pr_review_thread_free(&item.thread, allocator)
				for &prev in page.items do pr_review_thread_free(&prev.thread, allocator)
				return {}, .Decode, "Invalid comment pagination cursor"
			}
			item.comments_has_next = c_hn
			item.comments_cursor = c_cur
		}
		append(&page.items, item)
	}
	return page, .None, ""
}

pr_review_parse_replies_page :: proc(
	raw: string,
	seen_comments: ^map[string]bool,
	allocator: runtime.Allocator,
) -> (
	comments: [dynamic]Pr_Review_Comment,
	next_cursor: string,
	has_next: bool,
	err: Pr_Review_Err,
	err_msg: string,
) {
	val, jerr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if jerr != .None do return nil, "", false, .Decode, "Invalid response from GitHub"
	root, is_root := val.(json.Object)
	if !is_root do return nil, "", false, .Decode, "Invalid response from GitHub"
	if gmsg, has_g := pr_rev_graphql_errors(root); has_g {
		return nil, "", false, .Graphql_Error, gmsg
	}
	data, dok := root["data"].(json.Object)
	if !dok do return nil, "", false, .Decode, "Missing data"
	node, nok := data["node"].(json.Object)
	if !nok do return nil, "", false, .Decode, "Missing node"
	conn, cok := node["comments"].(json.Object)
	if !cok do return nil, "", false, .Decode, "Missing comments"
	nodes, cnok := conn["nodes"].(json.Array)
	if !cnok do return nil, "", false, .Decode, "Missing comment nodes"

	nc, hn, cur_ok := pr_rev_next_cursor(conn, seen_comments)
	if !cur_ok do return nil, "", false, .Decode, "Invalid comment cursor"

	comments = make([dynamic]Pr_Review_Comment, 0, len(nodes), allocator)
	for cv in nodes {
		co, is_co := cv.(json.Object)
		if !is_co do continue
		if c, ok := pr_rev_parse_comment(co, allocator); ok {
			append(&comments, c)
		}
	}
	return comments, nc, hn, .None, ""
}

pr_review_parse_reply_resp :: proc(
	raw: string,
	allocator: runtime.Allocator,
) -> (
	comment: Pr_Review_Comment,
	err: Pr_Review_Err,
	err_msg: string,
) {
	val, jerr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if jerr != .None do return {}, .Decode, "Invalid response from GitHub"
	root, is_root := val.(json.Object)
	if !is_root do return {}, .Decode, "Invalid response from GitHub"
	if gmsg, has_g := pr_rev_graphql_errors(root); has_g {
		return {}, .Graphql_Error, gmsg
	}
	data, dok := root["data"].(json.Object)
	if !dok do return {}, .Decode, "Missing data"
	mut, mok := data["addPullRequestReviewThreadReply"].(json.Object)
	if !mok do return {}, .Decode, "Missing reply payload"
	co, cok := mut["comment"].(json.Object)
	if !cok do return {}, .Decode, "Missing comment in reply"
	c, ok := pr_rev_parse_comment(co, allocator)
	if !ok do return {}, .Decode, "Malformed comment in reply"
	return c, .None, ""
}

pr_review_parse_resolve_resp :: proc(
	raw: string,
	resolve: bool,
) -> (
	thread_id: string,
	is_resolved: bool,
	err: Pr_Review_Err,
	err_msg: string,
) {
	val, jerr := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
	if jerr != .None do return "", false, .Decode, "Invalid response from GitHub"
	root, is_root := val.(json.Object)
	if !is_root do return "", false, .Decode, "Invalid response from GitHub"
	if gmsg, has_g := pr_rev_graphql_errors(root); has_g {
		return "", false, .Graphql_Error, gmsg
	}
	data, dok := root["data"].(json.Object)
	if !dok do return "", false, .Decode, "Missing data"
	field := resolve ? "resolveReviewThread" : "unresolveReviewThread"
	mut, mok := data[field].(json.Object)
	if !mok do return "", false, .Decode, "Missing resolve payload"
	to, tok := mut["thread"].(json.Object)
	if !tok do return "", false, .Decode, "Missing thread in resolve response"
	tid := json_obj_str(to, "id", "")
	if len(tid) == 0 do return "", false, .Decode, "Missing thread id"
	return tid, json_obj_bool(to, "isResolved", resolve), .None, ""
}

// ── Paginated GraphQL fetcher with bounded output budget ────────────────────

Pr_Review_Graphql_Fn :: #type proc(
	payload: string,
	max_bytes: int,
	ud: rawptr,
	allocator: runtime.Allocator,
) -> (
	stdout: string,
	truncated: bool,
	err: Pr_Review_Err,
	err_msg: string,
)

pr_review_fetch_threads_with :: proc(
	owner, name: string,
	number: int,
	total_budget: int,
	per_call_limit: int,
	call_fn: Pr_Review_Graphql_Fn,
	ud: rawptr,
	allocator: runtime.Allocator,
) -> (
	threads: [dynamic]Pr_Review_Thread,
	err: Pr_Review_Err,
	err_msg: string,
) {
	if !pr_rev_safe_slug(owner) || !pr_rev_safe_slug(name) || number <= 0 {
		return nil, .Invalid_Url, "Invalid pull request URL"
	}
	threads = make([dynamic]Pr_Review_Thread, 0, 8, allocator)
	budget := total_budget > 0 ? total_budget : PR_REVIEW_TOTAL_BUDGET
	call_cap := per_call_limit > 0 ? per_call_limit : PR_REVIEW_OUTPUT_LIMIT

	seen_threads := make(map[string]bool, 8, context.temp_allocator)
	cursor := ""
	for {
		payload := pr_review_build_threads_request(owner, name, number, cursor, context.temp_allocator)
		raw, trunc, cerr, cmsg := call_fn(payload, min(call_cap, budget), ud, context.temp_allocator)
		if cerr != .None {
			pr_review_threads_free(&threads, allocator)
			return nil, cerr, cmsg
		}
		if trunc || len(raw) > budget {
			pr_review_threads_free(&threads, allocator)
			return nil, .Budget_Exceeded, "Review threads response exceeded size limit"
		}
		budget -= len(raw)

		page, perr, pmsg := pr_review_parse_threads_page(raw, &seen_threads, allocator)
		if perr != .None {
			pr_review_threads_free(&threads, allocator)
			return nil, perr, pmsg
		}

		for idx := 0; idx < len(page.items); idx += 1 {
			item := &page.items[idx]
			if item.comments_has_next {
				seen_c := make(map[string]bool, 8, context.temp_allocator)
				seen_c[strings.clone(item.comments_cursor, context.temp_allocator)] = true
				c_cur := item.comments_cursor
				for {
					rpayload := pr_review_build_replies_request(item.thread.id, c_cur, context.temp_allocator)
					rraw, rtrunc, rerr, rmsg := call_fn(rpayload, min(call_cap, budget), ud, context.temp_allocator)
					if rerr != .None {
						for k in idx ..< len(page.items) do pr_review_thread_free(&page.items[k].thread, allocator)
						pr_review_threads_free(&threads, allocator)
						return nil, rerr, rmsg
					}
					if rtrunc || len(rraw) > budget {
						for k in idx ..< len(page.items) do pr_review_thread_free(&page.items[k].thread, allocator)
						pr_review_threads_free(&threads, allocator)
						return nil, .Budget_Exceeded, "Review comments response exceeded size limit"
					}
					budget -= len(rraw)

					more, next_c, has_more, m_err, m_msg := pr_review_parse_replies_page(rraw, &seen_c, allocator)
					if m_err != .None {
						for k in idx ..< len(page.items) do pr_review_thread_free(&page.items[k].thread, allocator)
						pr_review_threads_free(&threads, allocator)
						return nil, m_err, m_msg
					}
					append(&item.thread.comments, ..more[:])
					delete(more)
					if !has_more do break
					c_cur = next_c
				}
			}
			append(&threads, item.thread)
		}
		if !page.has_next do break
		cursor = page.next_cursor
	}
	return threads, .None, ""
}

// ── Real `gh api graphql` subprocess transport (background only) ────────────

pr_rev_classify_gh_err :: proc(stderr_txt: string) -> (err: Pr_Review_Err, msg: string) {
	low := strings.to_lower(stderr_txt, context.temp_allocator)
	switch {
	case strings.contains(low, "rate limit") || strings.contains(low, "403") && strings.contains(low, "secondary"):
		return .Rate_Limited, "GitHub API rate limit reached"
	case strings.contains(low, "auth login") || strings.contains(low, "401") || strings.contains(low, "not logged into") || strings.contains(low, "bad credentials"):
		return .Auth, "GitHub CLI is not authenticated"
	case strings.contains(low, "404") || strings.contains(low, "not found") || strings.contains(low, "could not resolve"):
		return .Not_Found, "Pull request not found"
	case strings.contains(low, "timeout") || strings.contains(low, "connection") || strings.contains(low, "eof") || strings.contains(low, "dns"):
		return .Network, "Could not reach GitHub"
	}
	first := diff_git_first_error_line(stderr_txt, "")
	return .Graphql_Error, len(first) > 0 ? first : "GitHub request failed"
}

Pr_Rev_Gh_Ctx :: struct {
	cwd: string,
	gh:  string,
}

pr_rev_gh_call :: proc(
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
	ctx := (^Pr_Rev_Gh_Ctx)(ud)
	if ctx == nil || len(ctx.gh) == 0 do return "", false, .Not_Installed, "GitHub CLI (gh) not found"

	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(tmp_dir) == 0 do tmp_dir = "/tmp"
	@(static) seq: int
	tmp := fmt.tprintf("%s/diri-pr-gql-%d-%d.json", strings.trim_right(tmp_dir, "/"), os.get_pid(), sync.atomic_add(&seq, 1)) // phones ask from several threads
	if os.write_entire_file(tmp, transmute([]u8)payload, os.Permissions{.Read_User, .Write_User}) != nil {
		return "", false, .Network, "Could not prepare GraphQL request"
	}
	defer os.remove(tmp)
	f, oerr := os.open(tmp)
	if oerr != nil do return "", false, .Network, "Could not open GraphQL request"
	defer os.close(f)

	argv := [5]string{ctx.gh, "api", "graphql", "--input", "-"}
	st, out_b, err_b, perr := proc_exec(os.Process_Desc{working_dir = ctx.cwd, command = argv[:], stdin = f}, allocator, timeout_ms = PR_REVIEW_CALL_MS)
	if perr != nil {
		return "", false, .Network, "Could not start gh"
	}
	if !st.exited || st.exit_code != 0 {
		cerr, cmsg := pr_rev_classify_gh_err(string(err_b))
		return "", false, cerr, cmsg
	}
	if max_bytes > 0 && len(out_b) > max_bytes {
		return "", true, .Budget_Exceeded, "GitHub response exceeded size limit"
	}
	return string(out_b), false, .None, ""
}

// Resolves an open PR URL for `cwd` when not already known from git status.
@(private = "file")
pr_rev_resolve_open_pr_bg :: proc(cwd, gh: string) -> (url: string, number: int, ok: bool) {
	if len(gh) == 0 || len(cwd) == 0 do return "", 0, false
	js, jok := ws_run(cwd, {gh, "pr", "view", "--json", "number,url,state"})
	if !jok || len(js) <= 2 do return "", 0, false
	val, jerr := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if jerr != .None do return "", 0, false
	obj, is_o := val.(json.Object)
	if !is_o do return "", 0, false
	if pr_state_parse(json_obj_str(obj, "state", "")) != .Open do return "", 0, false
	u := json_obj_str(obj, "url", "")
	n := json_obj_int(obj, "number", 0)
	if len(u) == 0 || n <= 0 do return "", 0, false
	return u, n, true
}

// ── Thread-to-diff-line mapping & prompt builder ────────────────────────────

pr_review_norm_path :: proc(raw: string) -> string {
	p := strings.trim_space(raw)
	for strings.has_prefix(p, "./") do p = p[2:]
	if strings.has_prefix(p, "a/") || strings.has_prefix(p, "b/") do p = p[2:]
	return strings.trim_left(p, "/")
}

// Resolves the target diff side and line range for a review thread.
// Outdated threads (where GitHub sets `line` to null / 0) fall back to `originalLine`.
pr_review_thread_anchor :: proc(th: ^Pr_Review_Thread) -> (side: u8, start_line, end_line: i32, used_original: bool) {
	side = th.diff_side == .Left ? DIFF_SIDE_OLD : DIFF_SIDE_NEW
	if th.line > 0 {
		end_line = th.line
		start_line = th.start_line > 0 ? min(th.start_line, th.line) : th.line
		used_original = false
		return
	}
	if th.original_line > 0 {
		end_line = th.original_line
		start_line = th.original_start_line > 0 ? min(th.original_start_line, th.original_line) : th.original_line
		used_original = true
		return
	}
	return side, 0, 0, true
}

pr_review_thread_matches_file :: proc(th: ^Pr_Review_Thread, f: ^Diff_File) -> bool {
	if th == nil || f == nil do return false
	tp := pr_review_norm_path(th.path)
	if len(tp) == 0 do return false
	if len(f.new_path) > 0 && pr_review_norm_path(f.new_path) == tp do return true
	if len(f.old_path) > 0 && pr_review_norm_path(f.old_path) == tp do return true
	return false
}

pr_review_thread_visible :: proc(th: ^Pr_Review_Thread, show_resolved: bool) -> bool {
	if th == nil do return false
	return !th.is_resolved || show_resolved
}

// Returns true when `th` anchors to a visible line inside file `file_idx` of `patch`.
pr_review_thread_has_line_in_file :: proc(patch: ^Diff_Patch, file_idx: int, th: ^Pr_Review_Thread) -> bool {
	if patch == nil || file_idx < 0 || file_idx >= len(patch.files) || th == nil do return false
	f := &patch.files[file_idx]
	if !pr_review_thread_matches_file(th, f) do return false
	side, _, end_line, _ := pr_review_thread_anchor(th)
	if end_line <= 0 do return false
	for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
		h := &patch.hunks[hi]
		for li in h.first_line ..< h.first_line + h.line_count {
			ln := &patch.lines[li]
			no := side == DIFF_SIDE_OLD ? ln.old_no : ln.new_no
			if no > 0 && no == end_line do return true
		}
	}
	return false
}

// Extracts up to PR_REVIEW_MAX_SNIPPET_LINES of code around the thread's anchored lines in `patch`.
pr_review_extract_snippet :: proc(patch: ^Diff_Patch, th: ^Pr_Review_Thread, allocator := context.temp_allocator) -> string {
	if patch == nil || th == nil do return ""
	fi := -1
	for &f, i in patch.files {
		if pr_review_thread_matches_file(th, &f) {
			fi = i
			break
		}
	}
	if fi < 0 do return ""
	side, start_line, end_line, _ := pr_review_thread_anchor(th)
	if end_line <= 0 do return ""
	lo := start_line > 0 ? start_line : end_line
	f := &patch.files[fi]
	sb := strings.builder_make(allocator)
	shown := 0
	for hi in f.first_hunk ..< f.first_hunk + f.hunk_count {
		h := &patch.hunks[hi]
		for li in h.first_line ..< h.first_line + h.line_count {
			ln := &patch.lines[li]
			if ln.kind == .No_Newline do continue
			no := side == DIFF_SIDE_OLD ? ln.old_no : ln.new_no
			if no < lo || no > end_line do continue
			if shown >= PR_REVIEW_MAX_SNIPPET_LINES {
				strings.write_string(&sb, "…\n")
				return strings.to_string(sb)
			}
			sign := " "
			if ln.kind == .Add do sign = "+"
			else if ln.kind == .Del do sign = "-"
			fmt.sbprintf(&sb, "%s%s\n", sign, ln.text)
			shown += 1
		}
	}
	return strings.to_string(sb)
}

// Builds the prompt handed to the active agent composer/terminal for "Fix with agent".
pr_review_agent_prompt :: proc(th: ^Pr_Review_Thread, snippet: string, allocator := context.temp_allocator) -> string {
	if th == nil do return ""
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "Address this pull request review thread:\n\n")
	side, start_line, end_line, used_orig := pr_review_thread_anchor(th)
	path := pr_review_norm_path(th.path)
	side_tag := side == DIFF_SIDE_OLD ? " (old)" : ""
	out_tag := (th.is_outdated || used_orig) ? " (outdated)" : ""
	if end_line > 0 {
		if start_line > 0 && start_line != end_line {
			fmt.sbprintf(&sb, "%s:%d-%d%s%s\n", path, start_line, end_line, side_tag, out_tag)
		} else {
			fmt.sbprintf(&sb, "%s:%d%s%s\n", path, end_line, side_tag, out_tag)
		}
	} else {
		fmt.sbprintf(&sb, "%s%s%s\n", path, side_tag, out_tag)
	}
	if len(snippet) > 0 {
		rest := snippet
		shown := 0
		for ln in strings.split_lines_iterator(&rest) {
			if shown >= PR_REVIEW_MAX_SNIPPET_LINES {
				strings.write_string(&sb, "> …\n")
				break
			}
			fmt.sbprintf(&sb, "> %s\n", ln)
			shown += 1
		}
	}
	for c in th.comments {
		body := strings.trim_space(c.body)
		if len(body) == 0 do continue
		author := len(c.author) > 0 ? c.author : "reviewer"
		fmt.sbprintf(&sb, "\n@%s: %s\n", author, body)
	}
	return strings.to_string(sb)
}

// ── Cache, backoff, debounce, and git ref fingerprinting ────────────────────

pr_review_failure_backoff :: proc(initial, maximum: f64, failures: int) -> f64 {
	if failures <= 0 do return 0
	shift := uint(min(failures - 1, 20))
	delay := initial * f64(u64(1) << shift)
	return min(delay, maximum)
}

pr_review_cache_should_fetch :: proc(e: ^Pr_Review_Cache_Entry, now: f64, force: bool) -> bool {
	if e == nil || e.in_flight do return false
	if force do return true
	if e.debounce_until > 0 && now < e.debounce_until do return false
	if e.stale do return true
	if !e.loaded do return true
	return now >= e.next_refresh_at
}

pr_review_cache_invalidate_git :: proc(e: ^Pr_Review_Cache_Entry, now: f64, timing := Pr_Review_Timing{}) {
	if e == nil do return
	t := timing.git_debounce > 0 ? timing : pr_review_default_timing()
	e.stale = true
	e.debounce_until = now + t.git_debounce
	e.next_refresh_at = 0
}

pr_review_cache_apply_success :: proc(
	e: ^Pr_Review_Cache_Entry,
	has_pr: bool,
	pr_url: string,
	pr_number: int,
	threads: [dynamic]Pr_Review_Thread,
	now: f64,
	timing := Pr_Review_Timing{},
	allocator := context.allocator,
) {
	if e == nil do return
	t := timing.with_pr_ttl > 0 ? timing : pr_review_default_timing()
	delete(e.pr_url, allocator)
	e.pr_url = strings.clone(pr_url, allocator)
	e.pr_number = pr_number
	e.has_pr = has_pr
	pr_review_threads_free(&e.threads, allocator)
	e.threads = threads
	e.loaded = true
	e.stale = false
	e.in_flight = false
	e.debounce_until = 0
	e.failures = 0
	e.last_err = .None
	ttl := t.without_pr_ttl
	if e.is_default {
		ttl = t.default_branch_ttl
	} else if has_pr {
		ttl = t.with_pr_ttl
	}
	e.next_refresh_at = now + ttl
}

// Retains previously loaded threads on transient failures (rate limit, auth, network).
pr_review_cache_apply_failure :: proc(
	e: ^Pr_Review_Cache_Entry,
	err: Pr_Review_Err,
	now: f64,
	timing := Pr_Review_Timing{},
) {
	if e == nil do return
	t := timing.fail_init_backoff > 0 ? timing : pr_review_default_timing()
	e.in_flight = false
	e.stale = false
	e.debounce_until = 0
	e.failures += 1
	e.last_err = err
	delay := pr_review_failure_backoff(t.fail_init_backoff, t.fail_max_backoff, e.failures)
	if err == .Not_Installed || err == .Invalid_Url do delay = t.fail_max_backoff
	e.next_refresh_at = now + delay
}

@(private = "file")
pr_rev_fnv_u64 :: proc(h: u64, v: u64) -> u64 {
	x := h
	for shift in 0 ..< 8 {
		x ~= (v >> uint(shift * 8)) & 0xff
		x *= 0x100000001b3
	}
	return x
}

@(private = "file")
pr_rev_fnv_bytes :: proc(h: u64, data: []u8) -> u64 {
	x := h
	for b in data {
		x ~= u64(b)
		x *= 0x100000001b3
	}
	return x
}

@(private = "file")
pr_rev_stat_hash :: proc(h: u64, path: string) -> u64 {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil do return pr_rev_fnv_u64(h, 0)
	x := pr_rev_fnv_u64(h, u64(info.size))
	return pr_rev_fnv_u64(x, u64(time.to_unix_nanoseconds(info.modification_time)))
}

// Lightweight git ref fingerprint (HEAD + packed-refs + local & remote branch refs).
// Resolves worktrees (`.git` file + `commondir`) with zero subprocesses.
pr_review_git_fingerprint :: proc(cwd, branch: string) -> u64 {
	if len(cwd) == 0 do return 0
	dotgit := fmt.tprintf("%s/.git", strings.trim_right(cwd, "/"))
	git_dir := dotgit
	if os.is_file(dotgit) {
		if data, rerr := os.read_entire_file(dotgit, context.temp_allocator); rerr == nil {
			txt := strings.trim_space(string(data))
			if strings.has_prefix(txt, "gitdir:") {
				gd := strings.trim_space(txt[len("gitdir:"):])
				if len(gd) > 0 {
					git_dir = path_abs(gd) ? gd : fmt.tprintf("%s/%s", strings.trim_right(cwd, "/"), gd)
				}
			}
		}
	} else if !os.is_dir(dotgit) {
		return 0
	}
	common := git_dir
	if cdata, cerr := os.read_entire_file(fmt.tprintf("%s/commondir", git_dir), context.temp_allocator); cerr == nil {
		cd := strings.trim_space(string(cdata))
		if len(cd) > 0 {
			common = path_abs(cd) ? cd : fmt.tprintf("%s/%s", strings.trim_right(git_dir, "/"), cd)
		}
	}
	h: u64 = 0xcbf29ce484222325
	head_path := fmt.tprintf("%s/HEAD", git_dir)
	if hdata, herr := os.read_entire_file(head_path, context.temp_allocator); herr == nil {
		h = pr_rev_fnv_bytes(h, hdata)
	}
	h = pr_rev_stat_hash(h, head_path)
	h = pr_rev_stat_hash(h, fmt.tprintf("%s/packed-refs", common))
	if len(branch) > 0 {
		h = pr_rev_stat_hash(h, fmt.tprintf("%s/refs/heads/%s", common, branch))
		h = pr_rev_stat_hash(h, fmt.tprintf("%s/refs/remotes/origin/%s", common, branch))
	}
	return h
}

// ── Cache lookup & background worker orchestration ──────────────────────────

@(private = "file")
pr_rev_find_or_create_entry :: proc(s: ^Pr_Review_Store, cwd, branch: string, is_default: bool) -> ^Pr_Review_Cache_Entry {
	for e in s.entries {
		if e.cwd == cwd && e.branch == branch {
			s.use_seq += 1
			e.used_seq = s.use_seq
			e.is_default = is_default
			return e
		}
	}
	a := pr_rev_heap()
	if len(s.entries) >= PR_REVIEW_CACHE_CAP {
		// Evict oldest unused non-in-flight entry.
		victim := -1
		for e, i in s.entries {
			if e.in_flight || e == s.active_entry do continue
			if victim < 0 || e.used_seq < s.entries[victim].used_seq do victim = i
		}
		if victim >= 0 {
			pr_review_entry_free(s.entries[victim], a)
			ordered_remove(&s.entries, victim)
		}
	}
	if s.entries == nil do s.entries = make([dynamic]^Pr_Review_Cache_Entry, 0, PR_REVIEW_CACHE_CAP, a)
	e := new(Pr_Review_Cache_Entry, a)
	e.cwd = strings.clone(cwd, a)
	e.branch = strings.clone(branch, a)
	e.is_default = is_default
	s.use_seq += 1
	e.used_seq = s.use_seq
	append(&s.entries, e)
	return e
}

@(private = "file")
Pr_Rev_Fetch_Job :: struct {
	cwd:       string,
	branch:    string,
	pr_url:    string,
	pr_number: int,
	is_def:    bool,
	// Outputs (heap)
	has_pr:    bool,
	out_url:   string,
	out_num:   int,
	threads:   [dynamic]Pr_Review_Thread,
	err:       Pr_Review_Err,
}

@(private = "file") g_pr_fetch_job: Pr_Rev_Fetch_Job

@(private = "file")
pr_rev_fetch_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_fetch_job
	h := pr_rev_heap()
	gh := workspace_find_bin("gh")
	if len(gh) == 0 {
		j.err = .Not_Installed
		return
	}
	url := j.pr_url
	num := j.pr_number
	if len(url) == 0 {
		if j.is_def {
			j.has_pr = false
			j.err = .None
			return
		}
		u, n, ok := pr_rev_resolve_open_pr_bg(j.cwd, gh)
		if !ok {
			j.has_pr = false
			j.err = .None
			return
		}
		url = u
		num = n
	}
	owner, name, parsed_num, uok := pr_review_parse_pr_url(url)
	if !uok {
		j.err = .Invalid_Url
		return
	}
	if num <= 0 do num = parsed_num
	ctx := Pr_Rev_Gh_Ctx{cwd = j.cwd, gh = gh}
	threads, err, _ := pr_review_fetch_threads_with(owner, name, num, PR_REVIEW_TOTAL_BUDGET, PR_REVIEW_OUTPUT_LIMIT, pr_rev_gh_call, &ctx, h)
	if err != .None {
		j.err = err
		return
	}
	j.has_pr = true
	j.out_url = strings.clone(url, h)
	j.out_num = num
	j.threads = threads
	j.err = .None
}

@(private = "file")
pr_rev_fetch_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_fetch_job
	h := pr_rev_heap()
	now := pr_review_now()

	target: ^Pr_Review_Cache_Entry
	for e in g_pr_rev.entries {
		if e.cwd == j.cwd && e.branch == j.branch {
			target = e
			break
		}
	}
	if target != nil {
		if j.err == .None {
			pr_review_cache_apply_success(target, j.has_pr, j.out_url, j.out_num, j.threads, now, pr_review_default_timing(), h)
			j.threads = nil // ownership moved to cache entry
		} else {
			pr_review_cache_apply_failure(target, j.err, now, pr_review_default_timing())
			pr_review_threads_free(&j.threads, h)
		}
		if target == g_pr_rev.active_entry {
			g_dv.dirty = true
		}
	} else {
		pr_review_threads_free(&j.threads, h)
	}

	delete(j.cwd, h)
	delete(j.branch, h)
	delete(j.pr_url, h)
	delete(j.out_url, h)
	j^ = {}
	g_pr_rev.fetch_busy = false

	if g_pr_rev.fetch_again {
		g_pr_rev.fetch_again = false
		pr_rev_maybe_dispatch(force = false)
	}
	diri_os_request_render()
}

@(private = "file")
pr_rev_maybe_dispatch :: proc(force: bool) {
	s := &g_pr_rev
	e := s.active_entry
	if e == nil || len(e.cwd) == 0 || len(e.branch) == 0 do return
	now := pr_review_now()
	if !pr_review_cache_should_fetch(e, now, force) do return
	if s.fetch_busy {
		s.fetch_again = true
		return
	}
	h := pr_rev_heap()
	e.in_flight = true
	s.fetch_busy = true
	s.fetch_again = false
	g_pr_fetch_job = Pr_Rev_Fetch_Job{
		cwd       = strings.clone(e.cwd, h),
		branch    = strings.clone(e.branch, h),
		pr_url    = strings.clone(len(s.active_pr_url) > 0 ? s.active_pr_url : e.pr_url, h),
		pr_number = s.active_pr_num > 0 ? s.active_pr_num : e.pr_number,
		is_def    = e.is_default,
	}
	diri_os_dispatch_async_bg(pr_rev_fetch_work, pr_rev_fetch_done, nil)
}

// ── Background mutation worker (reply / resolve / unresolve) ────────────────

@(private = "file")
Pr_Rev_Mut_Job :: struct {
	kind:        Pr_Review_Mut_Kind,
	cwd:         string,
	branch:      string,
	thread_id:   string,
	body:        string,
	// Outputs (heap)
	ok:          bool,
	err_msg:     string,
	comment:     Pr_Review_Comment,
	is_resolved: bool,
}

@(private = "file") g_pr_mut_job: Pr_Rev_Mut_Job

@(private = "file")
pr_rev_mut_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_mut_job
	h := pr_rev_heap()
	gh := workspace_find_bin("gh")
	if len(gh) == 0 {
		j.err_msg = strings.clone("GitHub CLI (gh) not found", h)
		return
	}
	ctx := Pr_Rev_Gh_Ctx{cwd = j.cwd, gh = gh}
	switch j.kind {
	case .Reply:
		payload := pr_review_build_reply_mutation(j.thread_id, j.body, context.temp_allocator)
		raw, _, cerr, cmsg := pr_rev_gh_call(payload, PR_REVIEW_OUTPUT_LIMIT, &ctx, context.temp_allocator)
		if cerr != .None {
			j.err_msg = strings.clone(len(cmsg) > 0 ? cmsg : "Could not post reply", h)
			return
		}
		comment, perr, pmsg := pr_review_parse_reply_resp(raw, h)
		if perr != .None {
			j.err_msg = strings.clone(len(pmsg) > 0 ? pmsg : "Could not parse reply", h)
			return
		}
		j.comment = comment
		j.ok = true
	case .Resolve, .Unresolve:
		want := j.kind == .Resolve
		payload := pr_review_build_resolve_mutation(j.thread_id, want, context.temp_allocator)
		raw, _, cerr, cmsg := pr_rev_gh_call(payload, PR_REVIEW_OUTPUT_LIMIT, &ctx, context.temp_allocator)
		if cerr != .None {
			j.err_msg = strings.clone(len(cmsg) > 0 ? cmsg : (want ? "Could not resolve thread" : "Could not unresolve thread"), h)
			return
		}
		_, is_res, perr, pmsg := pr_review_parse_resolve_resp(raw, want)
		if perr != .None {
			j.err_msg = strings.clone(len(pmsg) > 0 ? pmsg : "Could not update thread", h)
			return
		}
		j.is_resolved = is_res
		j.ok = true
	case .None:
	}
}

@(private = "file")
pr_rev_mut_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_mut_job
	h := pr_rev_heap()
	s := &g_pr_rev

	delete(s.mut_thread_id, h)
	s.mut_thread_id = ""
	s.mut_kind = .None

	if !j.ok {
		delete(s.mut_err_thread, h)
		delete(s.mut_err_msg, h)
		s.mut_err_thread = strings.clone(j.thread_id, h)
		s.mut_err_msg = strings.clone(len(j.err_msg) > 0 ? j.err_msg : "Action failed", h)
		pr_review_comment_free(&j.comment, h)
	} else {
		if s.mut_err_thread == j.thread_id {
			delete(s.mut_err_thread, h)
			delete(s.mut_err_msg, h)
			s.mut_err_thread = ""
			s.mut_err_msg = ""
		}
		// Apply optimistic/confirmed update to the matching cached entry.
		for e in s.entries {
			if e.cwd != j.cwd || e.branch != j.branch do continue
			for &th in e.threads {
				if th.id != j.thread_id do continue
				switch j.kind {
				case .Reply:
					append(&th.comments, j.comment)
					j.comment = {}
					if s.reply_thread == j.thread_id {
						delete(s.reply_thread, h)
						s.reply_thread = ""
						field_clear(&s.reply_field)
					}
				case .Resolve, .Unresolve:
					th.is_resolved = j.is_resolved
					if j.is_resolved && s.reply_thread == j.thread_id {
						delete(s.reply_thread, h)
						s.reply_thread = ""
						field_clear(&s.reply_field)
					}
				case .None:
				}
				break
			}
		}
		if len(j.comment.id) > 0 do pr_review_comment_free(&j.comment, h)
		g_dv.dirty = true
	}

	delete(j.cwd, h)
	delete(j.branch, h)
	delete(j.thread_id, h)
	delete(j.body, h)
	delete(j.err_msg, h)
	j^ = {}
	diri_os_request_render()
}

@(private = "file")
pr_rev_start_mut :: proc(kind: Pr_Review_Mut_Kind, thread_id, body: string) {
	s := &g_pr_rev
	if s.mut_kind != .None || s.active_entry == nil || len(thread_id) == 0 do return
	h := pr_rev_heap()
	s.mut_kind = kind
	delete(s.mut_thread_id, h)
	s.mut_thread_id = strings.clone(thread_id, h)
	if s.mut_err_thread == thread_id {
		delete(s.mut_err_thread, h)
		delete(s.mut_err_msg, h)
		s.mut_err_thread = ""
		s.mut_err_msg = ""
	}
	g_pr_mut_job = Pr_Rev_Mut_Job{
		kind      = kind,
		cwd       = strings.clone(s.active_entry.cwd, h),
		branch    = strings.clone(s.active_entry.branch, h),
		thread_id = strings.clone(thread_id, h),
		body      = strings.clone(body, h),
	}
	diri_os_dispatch_async_bg(pr_rev_mut_work, pr_rev_mut_done, nil)
}

// ── Public lifecycle hooks (called minimally from diff_view.odin) ───────────

pr_review_on_git_status :: proc(cwd, tid: string) {
	if len(cwd) == 0 do return
	st := diff_git_effective_status(tid)
	if !st.loaded || !st.is_repo || st.detached || len(st.branch) == 0 {
		if g_pr_rev.active_entry != nil {
			g_pr_rev.active_entry = nil
			g_dv.dirty = true
		}
		return
	}
	s := &g_pr_rev
	h := pr_rev_heap()
	pr_changed := s.active_pr_url != st.pr_url || s.active_cwd != cwd || s.active_branch != st.branch
	delete(s.active_cwd, h)
	delete(s.active_branch, h)
	delete(s.active_pr_url, h)
	s.active_cwd = strings.clone(cwd, h)
	s.active_branch = strings.clone(st.branch, h)
	s.active_pr_url = strings.clone(st.has_open_pr ? st.pr_url : "", h)
	s.active_pr_num = st.has_open_pr ? st.pr_number : 0
	s.active_is_def = st.is_default

	prev := s.active_entry
	e := pr_rev_find_or_create_entry(s, cwd, st.branch, st.is_default)
	s.active_entry = e
	if prev != e {
		delete(s.reply_thread, h)
		s.reply_thread = ""
		field_clear(&s.reply_field)
		g_dv.dirty = true
	}

	now := pr_review_now()
	if g_dga.done_rev != s.seen_dga_rev {
		s.seen_dga_rev = g_dga.done_rev
		pr_review_cache_invalidate_git(e, now)
	} else if pr_changed && st.has_open_pr {
		e.stale = true
		e.next_refresh_at = 0
	}
	if !st.has_open_pr && st.is_default {
		// Default branch with no PR: never spam GraphQL.
		e.has_pr = false
		e.loaded = true
		e.next_refresh_at = now + PR_REVIEW_DEFAULT_BR_TTL
		return
	}
	if st.has_open_pr || (!st.is_default && len(st.upstream) > 0) {
		pr_rev_maybe_dispatch(force = false)
	}
}

pr_review_refresh :: proc(cwd, tid: string) {
	pr_review_on_git_status(cwd, tid)
	if g_pr_rev.active_entry != nil {
		g_pr_rev.active_entry.stale = true
		g_pr_rev.active_entry.debounce_until = 0
		pr_rev_maybe_dispatch(force = true)
	}
}

// Lightweight per-frame tick (called from diff_view_draw). Checks git ref fingerprint at most once
// every PR_REVIEW_FP_CHECK_INTERVAL seconds and fires debounced refreshes when due.
pr_review_tick :: proc(cwd, tid: string) {
	s := &g_pr_rev
	e := s.active_entry
	if e == nil || e.cwd != cwd do return
	now := pr_review_now()
	if g_dga.done_rev != s.seen_dga_rev {
		s.seen_dga_rev = g_dga.done_rev
		pr_review_cache_invalidate_git(e, now)
	}
	if now - e.last_fp_check >= PR_REVIEW_FP_CHECK_INTERVAL {
		e.last_fp_check = now
		fp := pr_review_git_fingerprint(e.cwd, e.branch)
		if e.git_fp != 0 && fp != 0 && fp != e.git_fp {
			pr_review_cache_invalidate_git(e, now)
		}
		if fp != 0 do e.git_fp = fp
	}
	if pr_review_cache_should_fetch(e, now, false) {
		st := diff_git_effective_status(tid)
		if st.has_open_pr || e.has_pr || (!e.is_default && len(st.upstream) > 0) {
			pr_rev_maybe_dispatch(force = false)
		}
	}
}

pr_review_active_threads :: proc() -> []Pr_Review_Thread {
	e := g_pr_rev.active_entry
	if e == nil || !e.has_pr do return nil
	return e.threads[:]
}

pr_review_counts :: proc() -> (unresolved, resolved: int) {
	for &th in pr_review_active_threads() {
		if th.is_resolved do resolved += 1
		else do unresolved += 1
	}
	return
}

pr_review_has_reply_focus :: proc() -> bool {
	return len(g_pr_rev.reply_thread) > 0
}

pr_review_reply_field :: proc() -> (f: ^Text_Field, ctx_key: i64, allow_newlines: bool) {
	return &g_pr_rev.reply_field, -6, true
}

pr_review_close_reply :: proc() {
	if len(g_pr_rev.reply_thread) == 0 do return
	delete(g_pr_rev.reply_thread, pr_rev_heap())
	g_pr_rev.reply_thread = ""
	field_clear(&g_pr_rev.reply_field)
	g_dv.dirty = true
}

// ── Row emission helpers (called from diff_view_build_rows) ─────────────────

// Emits review threads that belong at the top of `file_idx` (outdated/file-level threads whose
// anchored line does not appear in any hunk of this file).
pr_review_emit_file_top :: proc(v: ^Diff_View, fi: i32, pane_w: f32) {
	threads := pr_review_active_threads()
	if len(threads) == 0 || v.res == nil do return
	p := &v.res.patch
	f := &p.files[fi]
	cw := pr_review_card_w(v, pane_w)
	for &th, ti in threads {
		if !pr_review_thread_visible(&th, g_pr_rev.show_resolved) do continue
		if !pr_review_thread_matches_file(&th, f) do continue
		if pr_review_thread_has_line_in_file(p, int(fi), &th) do continue
		h := pr_review_row_height(&th, cw, g_pr_rev.reply_thread == th.id, g_pr_rev.mut_err_thread == th.id ? g_pr_rev.mut_err_msg : "")
		append(&v.rows, Diff_Row{kind = .PR_Thread, file = fi, a = i32(ti), h = h})
	}
}

// Emits review threads anchored to `(old_no, new_no)` on file `fi`.
pr_review_emit_after_line :: proc(v: ^Diff_View, fi: i32, old_no, new_no: i32, pane_w: f32) {
	threads := pr_review_active_threads()
	if len(threads) == 0 || v.res == nil do return
	f := &v.res.patch.files[fi]
	cw := pr_review_card_w(v, pane_w)
	for &th, ti in threads {
		if !pr_review_thread_visible(&th, g_pr_rev.show_resolved) do continue
		if !pr_review_thread_matches_file(&th, f) do continue
		side, _, end_line, _ := pr_review_thread_anchor(&th)
		if end_line <= 0 do continue
		no := side == DIFF_SIDE_OLD ? old_no : new_no
		if no > 0 && no == end_line {
			h := pr_review_row_height(&th, cw, g_pr_rev.reply_thread == th.id, g_pr_rev.mut_err_thread == th.id ? g_pr_rev.mut_err_msg : "")
			append(&v.rows, Diff_Row{kind = .PR_Thread, file = fi, a = i32(ti), h = h})
		}
	}
}

// ── Inline card layout, drawing, and events ─────────────────────────────────

PR_CARD_PAD_X    :: f32(12)
PR_CARD_HEADER_H :: f32(28)
PR_CARD_ACT_H    :: f32(36)
PR_CARD_REPLY_H  :: f32(102)
PR_CARD_ERR_H    :: f32(22)
PR_CARD_BODY_PT  :: f32(12.5)
PR_CARD_BODY_LH  :: f32(18.0)

// Exact card width used in both height calculation (build_rows) and drawing so wrapped text height
// never drifts from the rendered box.
pr_review_card_w :: proc(v: ^Diff_View, pane_w: f32) -> f32 {
	num_w := measure_text("0", DIFF_NUM_PT, .Mono)
	nw := num_w * f32(max(2, v.num_cols))
	gutter := v.layout == .Split ? nw + 16 : nw * 2 + 26
	return clamp(pane_w - gutter - 24, 180, 680)
}

// Short date/timestamp display from ISO-8601 "2026-12-27T18:10:00Z" -> "Dec 27" or "".
pr_review_short_time :: proc(iso: string, buf: []u8) -> string {
	if len(iso) < 10 || iso[4] != '-' || iso[7] != '-' do return ""
	m, mok := strconv.parse_int(iso[5:7])
	d, dok := strconv.parse_int(iso[8:10])
	if !mok || !dok || m < 1 || m > 12 || d < 1 || d > 31 do return ""
	months := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	return fmt.bprintf(buf, "%s %d", months[m - 1], d)
}

pr_review_row_height :: proc(th: ^Pr_Review_Thread, card_w: f32, replying: bool, err_msg: string) -> f32 {
	if th == nil do return DIFF_ROW_LINE_H
	text_w := max(f32(100), card_w - PR_CARD_PAD_X * 2)
	h := f32(12) + PR_CARD_HEADER_H + 8 // outer margin (6+6) + header + top body padding
	if len(th.comments) == 0 {
		h += 24
	} else {
		for c, idx in th.comments {
			if idx > 0 do h += 12 // hairline + breathing room between comments
			h += 18 // author + date line
			body := strings.trim_space(c.body)
			if len(body) > 0 {
				_, bh := measure_text_wrapped(body, text_w, PR_CARD_BODY_PT, PR_CARD_BODY_LH, .Regular)
				h += bh + 6
			}
		}
	}
	if len(err_msg) > 0 do h += PR_CARD_ERR_H
	if replying {
		h += PR_CARD_REPLY_H
	} else {
		h += PR_CARD_ACT_H
	}
	return h
}

pr_review_begin_frame :: proc() {
	clear(&g_pr_rev.hits)
	g_pr_rev.toggle_r = {}
}

@(private = "file")
pr_rev_record_hit :: proc(r: Rect, kind: Pr_Review_Hit_Kind, thread_idx: i32) {
	if g_pr_rev.hits == nil do g_pr_rev.hits = make([dynamic]Pr_Review_Hit, 0, 32, pr_rev_heap())
	append(&g_pr_rev.hits, Pr_Review_Hit{r = r, kind = kind, thread_idx = thread_idx})
}

// Toolbar toggle for resolved threads. Draws nothing unless the open PR has at least one resolved
// thread. Returns the new right edge `rx`.
pr_review_draw_toolbar_toggle :: proc(dl: ^Draw_List, th: ^Theme, rx, tb_y, tb_h, mx, my: f32, blocked: bool) -> f32 {
	_, resolved := pr_review_counts()
	if resolved <= 0 do return rx
	lb: [32]u8
	lbl := fmt.bprintf(lb[:], "%d resolved", resolved)
	w := measure_text(lbl, 12.0, .Regular) + 20
	r := Rect{rx - w, tb_y + (tb_h - 26) * 0.5, w, 26}
	g_pr_rev.toggle_r = r
	hov := !blocked && rect_contains(r, mx, my)
	on := g_pr_rev.show_resolved
	if theme_skin(th).button_style != .Flat {
		draw_ff_button(dl, r, lbl, on ? .Primary : .Outline, th, .Compact, hov, false, false)
	} else if on {
		draw_rect(dl, r, hov ? th.pressed_fill : th.active_fill, r.h * 0.5, th.border_strong, 1.0)
		draw_text_center(dl, lbl, r, 11.5, th.text, .Regular)
	} else {
		draw_ff_button(dl, r, lbl, .Outline, th, .Compact, hov, false, false)
	}
	tip(r, on ? "Hide resolved PR threads" : "Show resolved PR threads", "", 9420, blocked)
	return r.x - 8
}

pr_review_draw_row :: proc(
	dl: ^Draw_List,
	th: ^Theme,
	app: ^App_State,
	v: ^Diff_View,
	thread_idx: int,
	row_r: Rect,
	gutter: f32,
	mx, my: f32,
	focused, blocked: bool,
	out_ime_rect: ^[4]f32,
) -> bool {
	threads := pr_review_active_threads()
	if thread_idx < 0 || thread_idx >= len(threads) do return false
	t := &threads[thread_idx]
	cw := pr_review_card_w(v, v.body_r.w)
	cr := Rect{v.body_r.x + gutter + 8, row_r.y + 6, cw, max(28, row_r.h - 12)}

	// Grounded monochrome card matching diff_comments.odin & skin system.
	draw_surface(dl, cr, th.dark ? 2 : 1, 10.0, th, 0)
	if !th.dark && theme_skin(th).id == .Default {
		// Ensure crisp 1px hairline in light default theme (surface level 1 omits border for skins).
		draw_rect(dl, cr, Color{}, skin_surface_radius(th, 1, 10.0), th.border, 1.0)
	}

	// Header row: anchor line (+ quiet non-default state only: Outdated / Resolved) + optional external link.
	hdr_r := Rect{cr.x, cr.y, cr.w, PR_CARD_HEADER_H}
	draw_rect(dl, Rect{cr.x + 1, cr.y + PR_CARD_HEADER_H - 1, cr.w - 2, 1}, th.border)

	side, start_line, end_line, used_orig := pr_review_thread_anchor(t)
	lb: [96]u8
	loc := "File comment"
	if end_line > 0 {
		side_s := side == DIFF_SIDE_OLD ? " (old)" : ""
		if start_line > 0 && start_line != end_line {
			loc = fmt.bprintf(lb[:], "Lines %d–%d%s", start_line, end_line, side_s)
		} else {
			loc = fmt.bprintf(lb[:], "Line %d%s", end_line, side_s)
		}
	}
	hx := cr.x + PR_CARD_PAD_X
	right_x := cr.x + cr.w - PR_CARD_PAD_X

	// External GitHub link icon (first comment URL) on right of header.
	first_url := len(t.comments) > 0 ? t.comments[0].url : ""
	if len(first_url) > 0 {
		ur := Rect{right_x - 20, cr.y + 4, 20, 20}
		pr_rev_record_hit(ur, .Open_Url, i32(thread_idx))
		uh := !blocked && rect_contains(ur, mx, my)
		if uh do draw_rect(dl, ur, th.hover_fill, 5)
		draw_ui_icon(dl, .Link_External_01, ur.x + 10, ur.y + 10, 11.5, uh ? th.text : th.text_muted)
		tip_hov(uh, ur, "Open on GitHub")
		right_x = ur.x - 6
	}

	// Non-default states only (anti-slop: no "Open" or "Unresolved" badge).
	state_txt := ""
	if t.is_resolved && (t.is_outdated || used_orig) {
		state_txt = "Resolved · Outdated"
	} else if t.is_resolved {
		state_txt = "Resolved"
	} else if t.is_outdated || used_orig {
		state_txt = "Outdated"
	}
	if len(state_txt) > 0 {
		sw := measure_text(state_txt, 11.0, .Regular)
		draw_text_centered_y(dl, state_txt, right_x - sw, hdr_r, 11.0, th.text_muted, .Regular)
		right_x -= sw + 10
	}
	draw_text_ellipsized(dl, loc, hx, hdr_r, max(20, right_x - hx), 11.0, th.text_muted, .Regular)

	// Comments list (separated by hairlines, never nested cards).
	cy := cr.y + PR_CARD_HEADER_H + 8
	text_w := max(f32(100), cr.w - PR_CARD_PAD_X * 2)
	body_col := t.is_resolved ? th.text_secondary : th.text
	for c, ci in t.comments {
		if ci > 0 {
			draw_rect(dl, Rect{cr.x + PR_CARD_PAD_X, cy - 4, cr.w - PR_CARD_PAD_X * 2, 1}, th.border)
			cy += 6
		}
		author := len(c.author) > 0 ? c.author : "reviewer"
		aw := draw_text_ellipsized(dl, author, hx, Rect{hx, cy, text_w - 60, 16}, text_w - 60, 12.0, th.text, .Medium)
		db: [24]u8
		if dt_str := pr_review_short_time(c.created_at, db[:]); len(dt_str) > 0 {
			draw_text_centered_y(dl, dt_str, hx + aw + 8, Rect{hx, cy, text_w, 16}, 11.0, th.text_muted, .Regular)
		}
		cy += 18
		body := strings.trim_space(c.body)
		if len(body) > 0 {
			_, bh := measure_text_wrapped(body, text_w, PR_CARD_BODY_PT, PR_CARD_BODY_LH, .Regular)
			draw_text_wrapped(dl, body, hx, cy, text_w, PR_CARD_BODY_PT, PR_CARD_BODY_LH, body_col, .Regular)
			cy += bh + 6
		}
	}

	// Inline error line (only when a mutation on this thread failed).
	if g_pr_rev.mut_err_thread == t.id && len(g_pr_rev.mut_err_msg) > 0 {
		er := Rect{hx, cy, text_w, PR_CARD_ERR_H}
		xr := Rect{er.x + er.w - 18, er.y + 2, 18, 18}
		pr_rev_record_hit(xr, .Dismiss_Err, i32(thread_idx))
		xh := !blocked && rect_contains(xr, mx, my)
		if xh do draw_rect(dl, xr, th.hover_fill, 5)
		draw_close_icon(dl, xr.x + 9, xr.y + 9, xh ? th.text : th.text_muted)
		draw_text_ellipsized(dl, g_pr_rev.mut_err_msg, er.x, er, max(20, er.w - 24), 11.5, rgba_hex(0xEF4444), .Regular)
		cy += PR_CARD_ERR_H
	}

	anim := false
	busy_here := g_pr_rev.mut_kind != .None && g_pr_rev.mut_thread_id == t.id
	replying := g_pr_rev.reply_thread == t.id

	if replying {
		draw_rect(dl, Rect{cr.x + 1, cy, cr.w - 2, 1}, th.border)
		in_r := Rect{hx, cy + 8, text_w, 48}
		pr_rev_record_hit(in_r, .Focus_Input, i32(thread_idx))
		prev_f, prev_r := g_edit.hit_field, g_edit.hit_r
		draw_ff_multiline_input(dl, in_r, &g_pr_rev.reply_field, "Write a reply", focused && !blocked && !busy_here, th, focused ? out_ime_rect : nil)
		g_edit.hit_field, g_edit.hit_r = prev_f, prev_r

		by := in_r.y + in_r.h + 8
		bh := f32(24)
		send_lbl := busy_here && g_pr_rev.mut_kind == .Reply ? "Sending…" : "Reply"
		sw := measure_text(send_lbl, 11.5, .Regular) + 22
		sr := Rect{cr.x + cr.w - PR_CARD_PAD_X - sw, by, sw, bh}
		can_send := !busy_here && len(strings.trim_space(field_str(&g_pr_rev.reply_field))) > 0
		if can_send do pr_rev_record_hit(sr, .Submit_Reply, i32(thread_idx))
		sh := can_send && !blocked && rect_contains(sr, mx, my)
		draw_ff_button(dl, sr, send_lbl, can_send ? .Primary : .Secondary, th, .Compact, sh, false, false)

		cw_btn := measure_text("Cancel", 11.5, .Regular) + 20
		car := Rect{sr.x - 6 - cw_btn, by, cw_btn, bh}
		if !busy_here do pr_rev_record_hit(car, .Cancel_Reply, i32(thread_idx))
		ch := !busy_here && !blocked && rect_contains(car, mx, my)
		draw_ff_button(dl, car, "Cancel", .Ghost, th, .Compact, ch, false, false)
		if busy_here {
			draw_matrix_loader(dl, hx + 8, by + bh * 0.5, app.elapsed_sec, th.text_muted)
			anim = true
		}
		return anim
	}

	// Action bar: Reply, Resolve/Unresolve on the left; Fix with agent on the right.
	bar_y := cr.y + cr.h - PR_CARD_ACT_H
	draw_rect(dl, Rect{cr.x + 1, bar_y, cr.w - 2, 1}, th.border)
	bh := f32(24)
	by := bar_y + (PR_CARD_ACT_H - bh) * 0.5
	ax := hx

	// Reply button
	rep_w := measure_text("Reply", 11.5, .Regular) + 20
	rep_r := Rect{ax, by, rep_w, bh}
	if !busy_here do pr_rev_record_hit(rep_r, .Toggle_Reply, i32(thread_idx))
	rh := !busy_here && !blocked && rect_contains(rep_r, mx, my)
	draw_ff_button(dl, rep_r, "Reply", .Outline, th, .Compact, rh, false, false)
	ax += rep_w + 6

	// Resolve / Unresolve button
	res_lbl := t.is_resolved ? "Unresolve" : "Resolve"
	if busy_here && (g_pr_rev.mut_kind == .Resolve || g_pr_rev.mut_kind == .Unresolve) {
		res_lbl = g_pr_rev.mut_kind == .Resolve ? "Resolving…" : "Unresolving…"
		anim = true
	}
	res_w := measure_text(res_lbl, 11.5, .Regular) + 20
	res_r := Rect{ax, by, res_w, bh}
	if !busy_here do pr_rev_record_hit(res_r, .Toggle_Resolve, i32(thread_idx))
	resh := !busy_here && !blocked && rect_contains(res_r, mx, my)
	draw_ff_button(dl, res_r, res_lbl, .Outline, th, .Compact, resh, false, false)

	// Fix with agent button (right-aligned)
	fix_lbl := "Fix with agent"
	fix_w := measure_text(fix_lbl, 11.5, .Regular) + 22
	fix_r := Rect{cr.x + cr.w - PR_CARD_PAD_X - fix_w, by, fix_w, bh}
	if fix_r.x > res_r.x + res_r.w + 8 {
		pr_rev_record_hit(fix_r, .Fix_With_Agent, i32(thread_idx))
		fh := !blocked && rect_contains(fix_r, mx, my)
		fix_var: Button_Variant = t.is_resolved ? .Secondary : .Primary
		draw_ff_button(dl, fix_r, fix_lbl, fix_var, th, .Compact, fh, false, false)
	}
	return anim
}

// Sends a review thread (file path, line range, code snippet, and reviewer comments) to the
// active chat composer or terminal agent prompt.
pr_review_send_to_agent :: proc(app: ^App_State, v: ^Diff_View, thread_idx: int) -> bool {
	threads := pr_review_active_threads()
	if thread_idx < 0 || thread_idx >= len(threads) do return false
	th := &threads[thread_idx]
	snippet := v.res != nil ? pr_review_extract_snippet(&v.res.patch, th) : ""
	prompt := pr_review_agent_prompt(th, snippet)
	if len(prompt) == 0 do return false
	src := diff_view_show_source(app)
	if src >= 0 && row_kind(&app.agents[src]) == .Terminal {
		return diff_comments_to_terminal(app_term_for_agent(app, src), prompt)
	}
	f := &app.composer_field
	if f.len > 0 && f.buf[f.len - 1] != '\n' do _ = field_append_text(f, "\n\n", true)
	_ = field_append_text(f, prompt, true)
	app.beh.focused_id = ID_COMPOSER_INPUT
	return true
}

pr_review_mouse_down :: proc(app: ^App_State, v: ^Diff_View, x, y: f32) -> bool {
	if g_pr_rev.toggle_r.w > 0 && rect_contains(g_pr_rev.toggle_r, x, y) {
		g_pr_rev.show_resolved = !g_pr_rev.show_resolved
		v.dirty = true
		return true
	}
	threads := pr_review_active_threads()
	if len(threads) == 0 do return false
	for hi := len(g_pr_rev.hits) - 1; hi >= 0; hi -= 1 {
		hit := g_pr_rev.hits[hi]
		if !rect_contains(hit.r, x, y) do continue
		ti := int(hit.thread_idx)
		if ti < 0 || ti >= len(threads) do return true
		th := &threads[ti]
		switch hit.kind {
		case .Toggle_Reply:
			h := pr_rev_heap()
			if g_pr_rev.reply_thread == th.id {
				pr_review_close_reply()
			} else {
				delete(g_pr_rev.reply_thread, h)
				g_pr_rev.reply_thread = strings.clone(th.id, h)
				field_clear(&g_pr_rev.reply_field)
				if v.editing do dv_cancel_comment(v)
				v.dirty = true
			}
		case .Submit_Reply:
			txt := strings.trim_space(field_str(&g_pr_rev.reply_field))
			if len(txt) > 0 {
				pr_rev_start_mut(.Reply, th.id, txt)
			}
		case .Cancel_Reply:
			pr_review_close_reply()
		case .Toggle_Resolve:
			pr_rev_start_mut(th.is_resolved ? .Unresolve : .Resolve, th.id, "")
		case .Fix_With_Agent:
			_ = pr_review_send_to_agent(app, v, ti)
		case .Open_Url:
			if len(th.comments) > 0 && len(th.comments[0].url) > 0 {
				diri_os_open_url(strings.clone_to_cstring(th.comments[0].url, context.temp_allocator))
			}
		case .Dismiss_Err:
			h := pr_rev_heap()
			delete(g_pr_rev.mut_err_thread, h)
			delete(g_pr_rev.mut_err_msg, h)
			g_pr_rev.mut_err_thread = ""
			g_pr_rev.mut_err_msg = ""
			v.dirty = true
		case .Focus_Input:
			return true
		}
		return true
	}
	return false
}

pr_review_handle_key :: proc(v: ^Diff_View, ev: Event) -> bool {
	if len(g_pr_rev.reply_thread) == 0 do return false
	if g_pr_rev.mut_kind != .None && g_pr_rev.mut_thread_id == g_pr_rev.reply_thread do return true
	cmd := (ev.mods & MOD_CMD) != 0
	shift := (ev.mods & MOD_SHIFT) != 0
	if ev.kind == .Key_Down && ev.key == .Escape {
		pr_review_close_reply()
		return true
	}
	if ev.kind == .Key_Down && ev.key == .Enter && !shift && g_pr_rev.reply_field.marked_len == 0 {
		txt := strings.trim_space(field_str(&g_pr_rev.reply_field))
		if len(txt) > 0 {
			pr_rev_start_mut(.Reply, g_pr_rev.reply_thread, txt)
		}
		return true
	}
	if ev.kind == .Key_Down && ev.key == .Enter && shift {
		_ = field_append_text(&g_pr_rev.reply_field, "\n", true)
		return true
	}
	if cmd && ev.kind == .Key_Down {
		#partial switch ev.key {
		case .Left, .Right, .Up, .Down, .Backspace, .Delete, .Home, .End:
			_ = field_handle_event(&g_pr_rev.reply_field, ev)
			return true
		}
		return false // ⌘C/⌘V/⌘A/⌘Z route through edit_commands.odin
	}
	_ = field_handle_event(&g_pr_rev.reply_field, ev)
	return true
}
