package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// PER-THREAD PULL REQUEST TRACKING
//
// A thread's PRs are found by the branch it worked on, not by whatever PR links its messages
// mention: open PRs matching a thread's branch, and PRs the thread created with `gh pr create`.
//
// 1. Work location: the newest git worktree the agent created or cd'd into, read from the
//    thread's step labels ("Run cd <path> && …", "Run git worktree add -b <br> <path>") and
//    messages. Labels are clipped to ~66 chars, so a path may be cut short: it is resolved by
//    walking up to the nearest existing directory and asking git for its toplevel.
//    The project's main checkout is shared: the branch it happens to be on is the thread's own only
//    when the thread switched to it (`git checkout -b`).
// 2. PRs: `gh pr list --head <branch> --state all` for that branch (open ones only when the branch is
//    not the thread's own: a finished PR there is somebody else's history), plus PRs the thread created
//    (a `gh pr create` step followed by a PR URL), kept only if authored by the gh user.
// 3. Watch: open/draft PRs of threads touched in the last 24 h are re-read every 2 min until they
//    merge or close; those of threads touched in the last 3 days every 30 min.
//
// Results live in ~/.diri-odin/pr-tracking.json (app-side; never the daemon's state.json). All git
// and gh calls, and all file I/O, run off the main thread, one job at a time.
// ═════════════════════════════════════════════════════════════════════════════

PRT_CAP :: 64
PRT_MAX_PRS :: 4
PRT_POLL_SECS :: 120
PRT_RECENT_SECS :: 24 * 60 * 60
PRT_POLL_OLD_SECS :: 30 * 60 // chats untouched for a day, for as long as the sidebar lists them (SBG_AUTO_CLOSE_S)
PRT_GH_FIELDS :: "number,title,url,state,isDraft,headRefName,headRefOid,author,statusCheckRollup,reviewDecision,mergeable,latestReviews"

// A pull request's state, as GitHub names it; an open one still a draft is told apart.
Pr_State :: enum u8 {
	Unknown, // not read, or nothing GitHub says today
	Open,
	Draft,
	Merged,
	Closed,
}

// What gh, pr-tracking.json, the prompt stash and agents read and write.
@(rodata)
PR_STATE_WIRE := [Pr_State]string{.Unknown = "", .Open = "OPEN", .Draft = "DRAFT", .Merged = "MERGED", .Closed = "CLOSED"}

pr_state_wire :: proc(s: Pr_State) -> string {return PR_STATE_WIRE[s]}

pr_state_parse :: proc(wire: string, is_draft := false) -> Pr_State {
	for name, s in PR_STATE_WIRE do if len(name) > 0 && strings.equal_fold(wire, name) do return s == .Open && is_draft ? .Draft : s
	return .Unknown
}

Prt_PR :: struct {
	number:          int,
	url_buf:         [256]u8,
	url_len:         int,
	title_buf:       [120]u8,
	title_len:       int,
	state:           Pr_State,
	head_buf:        [96]u8,
	head_len:        int,
	head_oid_buf:    [48]u8,
	head_oid_len:    int,
	author_buf:      [64]u8,
	author_len:      int,
	checks_failed:   int,
	checks_passed:   int,
	checks_pend:     int,
	review_buf:      [24]u8, // APPROVED / CHANGES_REQUESTED / REVIEW_REQUIRED / ""
	review_len:      int,
	merge_buf:       [16]u8, // MERGEABLE / CONFLICTING / UNKNOWN
	merge_len:       int,
	viewer_approved: bool,   // current gh viewer already submitted APPROVED review
	created:         bool,   // the thread opened it (gh pr create)
}

Prt_Thread :: struct {
	id_buf:      [64]u8,
	id_len:      int,
	wt_buf:      [256]u8, // the thread's own work location (git toplevel), "" when unknown
	wt_len:      int,
	branch_buf:  [96]u8,
	branch_len:  int,
	own:         bool, // the branch is the thread's, not just what the shared checkout is on
	prs:         [PRT_MAX_PRS]Prt_PR, // prs[0] is the one the popover shows
	pr_count:    int,
	msg_count:   int, // thread message count at the last resolve
	resolved_at: i64,
	polled_at:   i64,
	merged_at:   f64, // when its last open pull request merged while the app watched, on the state edges' clock; 0 = not seen (never saved)
}

prt_str :: proc(buf: []u8, n: int) -> string { return string(buf[:n]) }
prt_pr_url :: proc(p: ^Prt_PR) -> string { return string(p.url_buf[:p.url_len]) }
prt_pr_is_active :: proc(p: ^Prt_PR) -> bool { return p.state == .Open || p.state == .Draft }

prt_count_states :: proc(r: ^Prt_Thread) -> (n: [Pr_State]int) {
	for i in 0 ..< r.pr_count do n[r.prs[i].state] += 1
	return
}

// ── Candidate extraction (pure; tested) ──────────────────────────────────────

Prt_Cand_Kind :: enum u8 {
	Path,       // a directory the agent created as a worktree or cd'd into
	Branch,     // a branch it created (worktree add -b, checkout -b, switch -c)
	Created_PR, // URL of a PR it opened
}

Prt_Cand :: struct {
	kind:  Prt_Cand_Kind,
	value: string,
}

PRT_ITEM_SEP :: '\x1e' // separates messages in the extraction text

// Words that announce a PR is being opened. "gh pr create" is the command itself; the rest are the
// tool descriptions and narration agents write around it ("Open the PR", "PR created: …").
@(private = "file")
PRT_CREATE_MARKERS := [?]string{
	"gh pr create", "create_pull_request", "create pull request", "open pull request",
	"open the pr", "opening the pr", "opened the pr", "open a pr", "opened a pr", "open pr",
	"opened pr", "create the pr", "created the pr", "creating the pr", "create pr", "created pr",
	"pr created", "pr opened",
}

@(private = "file")
prt_is_word_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

// End offset of the last create-marker in `low` (lowercased line), -1 when none. `is_cmd` is true
// when it is the `gh pr create` command, whose own arguments are not its output.
@(private = "file")
prt_create_marker :: proc(low: string) -> (end: int, is_cmd: bool) {
	end = -1
	for m in PRT_CREATE_MARKERS {
		from := 0
		for {
			i := strings.index(low[from:], m)
			if i < 0 do break
			s := from + i
			e := s + len(m)
			from = s + 1
			if s > 0 && prt_is_word_byte(low[s - 1]) do continue
			if e < len(low) && prt_is_word_byte(low[e]) do continue
			if e > end {
				end = e
				is_cmd = m == "gh pr create"
			}
		}
	}
	return
}

// Canonical "https://github.com/<owner>/<repo>/pull/<n>" for each PR URL in `line`, with its offset.
@(private = "file")
prt_next_pr_url :: proc(line: string, from: int) -> (url: string, at: int, next: int) {
	i := from
	for i < len(line) {
		k := strings.index(line[i:], "github.com/")
		if k < 0 do return "", -1, len(line)
		s := i + k
		rest := line[s + len("github.com/"):]
		// owner/repo/pull/N
		parts: [3]string
		pi, j, st := 0, 0, 0
		for j < len(rest) && pi < 3 {
			if rest[j] == '/' {
				parts[pi] = rest[st:j]
				pi += 1
				st = j + 1
			} else if !(prt_is_word_byte(rest[j]) || rest[j] == '-' || rest[j] == '.') {
				break
			}
			j += 1
		}
		if pi == 3 && parts[2] == "pull" && len(parts[0]) > 0 && len(parts[1]) > 0 {
			n := j
			for n < len(rest) && rest[n] >= '0' && rest[n] <= '9' do n += 1
			if n > j {
				url = fmt.tprintf("https://github.com/%s/%s/pull/%s", parts[0], parts[1], rest[j:n])
				return url, s, s + len("github.com/") + n
			}
		}
		i = s + len("github.com/")
	}
	return "", -1, len(line)
}

@(private = "file")
prt_is_sep_byte :: proc(b: u8) -> bool {
	switch b {
	case ' ', '\t', '\r', '\n', ';', '&', '|', '(', ')', '`', '"', '\'', '{', '}', '<', '>':
		return true
	}
	return false
}

// Shell-ish tokens; separators and quotes split words (Codex wraps commands in
// `/bin/zsh -lc '…'`, so quoted text is scanned as commands too). "" marks a command boundary.
@(private = "file")
prt_tokens :: proc(line: string, out: ^[dynamic]string) {
	clear(out)
	i := 0
	for i < len(line) {
		b := line[i]
		if prt_is_sep_byte(b) {
			if b != ' ' && b != '\t' && b != '"' && b != '\'' {
				if len(out) == 0 || out[len(out) - 1] != "" do append(out, "")
			}
			i += 1
			continue
		}
		j := i
		for j < len(line) && !prt_is_sep_byte(line[j]) do j += 1
		append(out, line[i:j])
		i = j
	}
}

// A path token worth resolving: absolute or home-relative, no shell variables or globs.
@(private = "file")
prt_clean_path_tok :: proc(tok: string) -> string {
	t := tok
	for len(t) > 1 {
		last := t[len(t) - 1]
		if last == '.' || last == ',' || last == ':' || last == '/' {
			t = t[:len(t) - 1]
			continue
		}
		break
	}
	if len(t) == 0 || strings.contains_any(t, "$*?") do return ""
	if path_abs(t) || t == "~" || strings.has_prefix(t, "~/") do return t
	return ""
}

@(private = "file")
prt_is_branch_tok :: proc(t: string) -> bool {
	if len(t) == 0 || len(t) > 90 || t[0] == '-' || strings.contains_any(t, "$*?~^:\\") do return false
	return !strings.contains(t, "..")
}

// Commands in one line: `cd <path>`, `git worktree add [-b <br>] <path>`, `git checkout -b <br>`,
// `git switch -c <br>`. Relative worktree paths join the line's last `cd` target, else `root`.
@(private = "file")
prt_scan_commands :: proc(line, root: string, toks: ^[dynamic]string, out: ^[dynamic]Prt_Cand) {
	if !strings.contains(line, "cd ") && !strings.contains(line, "git") do return
	prt_tokens(line, toks)
	cur_dir := root
	t := toks[:]
	for i := 0; i < len(t); i += 1 {
		switch t[i] {
		case "cd", "pushd":
			if i + 1 < len(t) {
				if p := prt_clean_path_tok(t[i + 1]); len(p) > 0 {
					append(out, Prt_Cand{.Path, p})
					cur_dir = p
				}
			}
		case "git":
			j := i + 1
			for j + 1 < len(t) && (t[j] == "-C" || t[j] == "-c") do j += 2 // global options
			if j >= len(t) do continue
			sub := t[j]
			if sub == "worktree" && j + 1 < len(t) && t[j + 1] == "add" {
				branch, path := "", ""
				k := j + 2
				for k < len(t) && t[k] != "" {
					a := t[k]
					if a == "-b" || a == "-B" || a == "--orphan" {
						if k + 1 < len(t) && prt_is_branch_tok(t[k + 1]) do branch = t[k + 1]
						k += 2
						continue
					}
					if a == "--reason" { k += 2; continue }
					if strings.has_prefix(a, "-") { k += 1; continue }
					path = a // the commit-ish after it is not ours
					k += 1
					break
				}
				if len(branch) > 0 do append(out, Prt_Cand{.Branch, branch})
				if len(path) > 0 && !strings.contains_any(path, "$*?") {
					p := prt_clean_path_tok(path)
					if len(p) == 0 && len(cur_dir) > 0 {
						joined, _ := filepath.join({cur_dir, strings.trim_right(path, "/")}, context.temp_allocator)
						p = joined
					}
					if len(p) > 0 do append(out, Prt_Cand{.Path, p})
				}
				i = k - 1
			} else if (sub == "checkout" || sub == "switch") && j + 2 < len(t) {
				f := t[j + 1]
				if f == "-b" || f == "-B" || f == "-c" || f == "-C" || f == "--create" {
					if prt_is_branch_tok(t[j + 2]) do append(out, Prt_Cand{.Branch, t[j + 2]})
				}
			}
		}
	}
}

// Candidates from the thread text (messages joined by PRT_ITEM_SEP, oldest first; each message is
// its step labels then its text, one per line). Output is in order of occurrence: newest last.
prt_extract :: proc(text, root: string, out: ^[dynamic]Prt_Cand) {
	toks := make([dynamic]string, 0, 64, context.temp_allocator)
	pending_item := -1 // message index of an unanswered "PR is being opened" marker
	item_idx := 0
	items := text
	for item in strings.split_iterator(&items, "\x1e") {
		lines := item
		for line in strings.split_lines_iterator(&lines) {
			if len(line) < 4 do continue
			low := strings.to_lower(line, context.temp_allocator)
			mk, mk_cmd := prt_create_marker(low)
			prt_scan_commands(line, root, &toks, out)
			if pending_item >= 0 && item_idx - pending_item > 1 do pending_item = -1
			from := 0
			for {
				url, at, next := prt_next_pr_url(line, from)
				if at < 0 do break
				from = next
				// The command's own arguments (e.g. a body quoting another PR) are not its output.
				after_prose_marker := mk >= 0 && !mk_cmd && at >= mk
				if after_prose_marker || (pending_item >= 0 && mk < 0) {
					append(out, Prt_Cand{.Created_PR, url})
					pending_item = -1
					if after_prose_marker do mk = -1
				}
			}
			if mk >= 0 do pending_item = item_idx
		}
		item_idx += 1
	}
}

// ── gh JSON parsing (pure; tested) ───────────────────────────────────────────

prt_count_checks :: proc(obj: json.Object) -> (failed, passed, pending: int) {
	cv, has := obj["statusCheckRollup"]
	if !has do return
	arr, is_a := cv.(json.Array)
	if !is_a do return
	for item in arr {
		c, is_o := item.(json.Object)
		if !is_o do continue
		conc := strings.to_upper(json_obj_str(c, "conclusion", ""), context.temp_allocator)
		st := strings.to_upper(json_obj_str(c, "state", ""), context.temp_allocator)
		status := strings.to_upper(json_obj_str(c, "status", ""), context.temp_allocator)
		switch {
		case conc == "FAILURE" || conc == "TIMED_OUT" || conc == "CANCELLED" || conc == "STARTUP_FAILURE" || conc == "ACTION_REQUIRED" || st == "FAILURE" || st == "ERROR":
			failed += 1
		case conc == "SUCCESS" || conc == "NEUTRAL" || conc == "SKIPPED" || st == "SUCCESS":
			passed += 1
		case (len(status) > 0 && status != "COMPLETED") || st == "PENDING" || st == "EXPECTED":
			pending += 1
		}
	}
	return
}

prt_pr_author_from_json :: proc(obj: json.Object) -> string {
	if av, has := obj["author"]; has {
		if ao, is_o := av.(json.Object); is_o do return json_obj_str(ao, "login", "")
	}
	return ""
}

prt_viewer_approved_from_json :: proc(obj: json.Object, viewer: string) -> bool {
	if len(viewer) == 0 do return false
	for key in ([2]string{"latestReviews", "reviews"}) {
		rv, has := obj[key]
		if !has do continue
		arr, is_a := rv.(json.Array)
		if !is_a do continue
		// Walk newest-last; latestReviews has one entry per reviewer, reviews is chronological.
		viewer_state := ""
		for item in arr {
			ro, is_o := item.(json.Object)
			if !is_o do continue
			login := prt_pr_author_from_json(ro)
			if len(login) > 0 && strings.equal_fold(login, viewer) {
				viewer_state = strings.to_upper(json_obj_str(ro, "state", ""), context.temp_allocator)
			}
		}
		if len(viewer_state) > 0 do return viewer_state == "APPROVED"
	}
	return false
}

prt_pr_from_json :: proc(obj: json.Object, created: bool, viewer := "") -> (p: Prt_PR, ok: bool) {
	p.number = json_obj_int(obj, "number", 0)
	url := json_obj_str(obj, "url", "")
	if p.number <= 0 || len(url) == 0 do return {}, false
	ws_set(p.url_buf[:], &p.url_len, url)
	ws_set(p.title_buf[:], &p.title_len, json_obj_str(obj, "title", ""))
	p.state = pr_state_parse(json_obj_str(obj, "state", ""), json_obj_bool(obj, "isDraft", false))
	ws_set(p.head_buf[:], &p.head_len, json_obj_str(obj, "headRefName", ""))
	ws_set(p.head_oid_buf[:], &p.head_oid_len, json_obj_str(obj, "headRefOid", ""))
	ws_set(p.author_buf[:], &p.author_len, prt_pr_author_from_json(obj))
	p.checks_failed, p.checks_passed, p.checks_pend = prt_count_checks(obj)
	ws_set(p.review_buf[:], &p.review_len, strings.to_upper(json_obj_str(obj, "reviewDecision", ""), context.temp_allocator))
	ws_set(p.merge_buf[:], &p.merge_len, strings.to_upper(json_obj_str(obj, "mergeable", ""), context.temp_allocator))
	v := len(viewer) > 0 ? viewer : prt_viewer_login()
	p.viewer_approved = prt_viewer_approved_from_json(obj, v)
	p.created = created
	return p, true
}

// `gh pr list --json` output: an array of PR objects, newest first.
prt_parse_pr_list :: proc(js: string, out: ^[PRT_MAX_PRS]Prt_PR, count: ^int) {
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return
	arr, is_a := val.(json.Array)
	if !is_a do return
	for item in arr {
		obj, is_o := item.(json.Object)
		if !is_o do continue
		if p, ok := prt_pr_from_json(obj, false); ok do prt_add_pr(out, count, p)
	}
}

// Adds or refreshes a PR (by URL); a PR known as created stays created.
prt_add_pr :: proc(prs: ^[PRT_MAX_PRS]Prt_PR, count: ^int, p_in: Prt_PR) {
	p := p_in
	for i in 0 ..< count^ {
		if prt_pr_url(&prs[i]) == prt_pr_url(&p) {
			was := prs[i].created
			prs[i] = p
			prs[i].created = was || p.created
			return
		}
	}
	if count^ < PRT_MAX_PRS {
		prs[count^] = p
		count^ += 1
	}
}

// Open and draft PRs first, then created ones; otherwise keep the given (newest-first) order.
prt_order_prs :: proc(prs: []Prt_PR) {
	rank :: proc(p: ^Prt_PR) -> int {
		r := 0
		if !prt_pr_is_active(p) do r += 2
		if !p.created do r += 1
		return r
	}
	for i in 1 ..< len(prs) {
		j := i
		for j > 0 && rank(&prs[j]) < rank(&prs[j - 1]) {
			swap_big(&prs[j], &prs[j - 1])
			j -= 1
		}
	}
}

// ── Location + PR resolution (background thread) ─────────────────────────────

@(private = "file")
prt_expand_home :: proc(p: string) -> string {
	if p == "~" || strings.has_prefix(p, "~/") {
		home := os.get_env("HOME", context.temp_allocator)
		return fmt.tprintf("%s%s", home, p[1:])
	}
	return p
}

// Nearest existing directory at or above `p` (a clipped label may cut the last component short).
@(private = "file")
prt_existing_dir :: proc(p: string) -> string {
	cur := strings.trim_right(p, "/")
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	for len(cur) > 1 {
		if os.is_dir(cur) do return cur
		sl := strings.last_index_byte(cur, '/')
		if sl <= 0 do return ""
		cur = cur[:sl]
		if cur == home do return ""
	}
	return ""
}

Prt_Git_Info :: struct {
	top:    string,
	common: string,
	branch: string, // "" when detached
	linked: bool,   // a `git worktree add` checkout, not the repository's main one
}

@(private = "file")
prt_git_info :: proc(git, dir: string) -> (info: Prt_Git_Info, ok: bool) {
	out, rok := ws_run(dir, {git, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--absolute-git-dir", "--abbrev-ref", "HEAD"})
	if !rok do return {}, false
	lines := strings.split_lines(out, context.temp_allocator)
	if len(lines) < 4 do return {}, false
	info.top, info.common = lines[0], lines[1]
	info.linked = lines[2] != lines[1]
	if lines[3] != "HEAD" do info.branch = lines[3]
	return info, len(info.top) > 0
}

// The thread's work location: the newest candidate that is a live git worktree, preferring the
// thread's own repository and a named branch over a detached scratch checkout. A branch-only
// candidate maps to its worktree when one exists, else stands alone (pushed, worktree removed).
// `own` is false when the location is a main checkout whose branch the thread never switched to: a
// `cd` there says where commands ran, not whose branch it is. Any own location beats that one.
prt_resolve_location :: proc(cands: []Prt_Cand, root: string) -> (wt: string, branch: string, own: bool) {
	is_own :: proc(cands: []Prt_Cand, info: Prt_Git_Info) -> bool {
		if info.linked do return true
		if len(info.branch) == 0 do return false
		for c in cands do if c.kind == .Branch && c.value == info.branch do return true
		return false
	}
	git := workspace_find_bin("git")
	if len(git) == 0 do return "", "", false
	root_info: Prt_Git_Info
	root_ok := false
	if len(root) > 0 && os.is_dir(root) do root_info, root_ok = prt_git_info(git, root)
	wt_list := ""
	if root_ok {
		wt_list, _ = ws_run(root_info.top, {git, "worktree", "list", "--porcelain"})
	}

	best_same_named, best_same_detached, best_other, branch_only: Prt_Git_Info
	have_sn, have_sd, have_o := false, false, false
	seen := make(map[string]bool, 16, context.temp_allocator)
	checked := 0
	for ci := len(cands) - 1; ci >= 0 && checked < 24; ci -= 1 {
		c := cands[ci]
		if c.kind == .Created_PR do continue
		if c.value in seen do continue
		seen[c.value] = true
		info: Prt_Git_Info
		ok := false
		switch c.kind {
		case .Path:
			dir := prt_existing_dir(prt_expand_home(c.value))
			if len(dir) == 0 do continue
			checked += 1
			info, ok = prt_git_info(git, dir)
			// Walking up from a clipped or removed path into the project root says nothing new.
			asked := strings.trim_right(prt_expand_home(c.value), "/")
			if ok && root_ok && info.top == root_info.top && dir != asked && asked != root_info.top do ok = false
		case .Branch:
			if !root_ok do continue
			path := ""
			rest := wt_list
			for line in strings.split_lines_iterator(&rest) {
				if strings.has_prefix(line, "worktree ") do path = line[len("worktree "):]
				if line == fmt.tprintf("branch refs/heads/%s", c.value) && len(path) > 0 && os.is_dir(path) {
					checked += 1
					info, ok = prt_git_info(git, path)
					break
				}
			}
			if !ok && len(branch_only.branch) == 0 do branch_only.branch = c.value
		case .Created_PR:
		}
		if !ok do continue
		same := !root_ok || info.common == root_info.common
		if same && !info.linked && !is_own(cands, info) {
			continue // the shared checkout: what the root fallback below says anyway
		} else if same && len(info.branch) > 0 {
			if !have_sn { best_same_named = info; have_sn = true }
			break // newest named worktree of this repo wins
		} else if same {
			if !have_sd { best_same_detached = info; have_sd = true }
		} else if !have_o && len(info.branch) > 0 {
			best_other = info
			have_o = true
		}
	}
	switch {
	case have_sn:
		return best_same_named.top, best_same_named.branch, true
	case len(branch_only.branch) > 0 && root_ok:
		return "", branch_only.branch, true
	case have_sd:
		return best_same_detached.top, "", true
	case have_o:
		return best_other.top, best_other.branch, is_own(cands, best_other)
	case root_ok:
		return root_info.top, root_info.branch, is_own(cands, root_info)
	}
	return "", "", false
}

@(private = "file")
prt_default_branch :: proc(git, dir: string) -> string {
	if sym, ok := ws_run(dir, {git, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"}); ok {
		if sl := strings.index_byte(sym, '/'); sl >= 0 do return sym[sl + 1:]
	}
	return ""
}

g_prt_viewer_mu: sync.Mutex
g_prt_viewer: [64]u8 // gh login, read once (cached across threads)
g_prt_viewer_len: int
g_prt_viewer_tried: bool

// Cached current `gh` viewer login ("" if unknown or not yet queried).
prt_viewer_login :: proc(allocator := context.temp_allocator) -> string {
	sync.mutex_guard(&g_prt_viewer_mu)
	if g_prt_viewer_len <= 0 do return ""
	return strings.clone(string(g_prt_viewer[:g_prt_viewer_len]), allocator)
}

// Background-only: ensures `gh` viewer login has been queried once and returns it.
prt_viewer_ensure_bg :: proc(gh: string) -> string {
	{
		sync.mutex_guard(&g_prt_viewer_mu)
		if g_prt_viewer_tried {
			return g_prt_viewer_len > 0 ? strings.clone(string(g_prt_viewer[:g_prt_viewer_len]), context.temp_allocator) : ""
		}
	}
	login := ""
	if len(gh) > 0 {
		if out, ok := ws_run("", {gh, "api", "user", "--jq", ".login"}); ok {
			login = strings.trim_space(out)
		}
	}
	sync.mutex_guard(&g_prt_viewer_mu)
	g_prt_viewer_tried = true
	if len(login) > 0 do ws_set(g_prt_viewer[:], &g_prt_viewer_len, login)
	return g_prt_viewer_len > 0 ? strings.clone(string(g_prt_viewer[:g_prt_viewer_len]), context.temp_allocator) : ""
}

// Sets or clears the cached viewer login (tests, and phone_ship.odin once gh is signed in).
prt_test_set_viewer :: proc(login: string, tried := true) {
	sync.mutex_guard(&g_prt_viewer_mu)
	g_prt_viewer_tried = tried
	ws_set(g_prt_viewer[:], &g_prt_viewer_len, login)
}

@(private = "file")
prt_gh_view :: proc(gh, dir, url: string, extra := "") -> (obj: json.Object, ok: bool) {
	fields := len(extra) > 0 ? fmt.tprintf("%s,%s", PRT_GH_FIELDS, extra) : PRT_GH_FIELDS
	js, rok := ws_run(dir, {gh, "pr", "view", url, "--json", fields})
	if !rok do return nil, false
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return nil, false
	o, is_o := val.(json.Object)
	return o, is_o
}

// Full resolve of one thread: location, branch PRs, created PRs.
prt_resolve_bg :: proc(text, root: string, prev: ^Prt_Thread, out: ^Prt_Thread) {
	cands := make([dynamic]Prt_Cand, 0, 64, context.temp_allocator)
	prt_extract(text, root, &cands)
	wt, branch, own := prt_resolve_location(cands[:], root)
	ws_set(out.wt_buf[:], &out.wt_len, wt)
	ws_set(out.branch_buf[:], &out.branch_len, branch)
	out.own = own

	gh := workspace_find_bin("gh")
	git := workspace_find_bin("git")
	dir := len(wt) > 0 ? wt : root
	if len(gh) == 0 || len(dir) == 0 || !os.is_dir(dir) {
		out.prs = prev.prs // nothing new to say; keep what we knew
		out.pr_count = prev.pr_count
		return
	}
	gh_ok := false
	prs: [PRT_MAX_PRS]Prt_PR
	n := 0

	// PRs this thread opened, newest first; kept only when the gh user wrote them.
	viewer := prt_viewer_ensure_bg(gh)
	seen := make(map[string]bool, 8, context.temp_allocator)
	for ci := len(cands) - 1; ci >= 0 && n < PRT_MAX_PRS; ci -= 1 {
		if cands[ci].kind != .Created_PR || cands[ci].value in seen do continue
		seen[cands[ci].value] = true
		obj, ok := prt_gh_view(gh, dir, cands[ci].value)
		if !ok do continue
		gh_ok = true
		if len(viewer) > 0 {
			login := prt_pr_author_from_json(obj)
			if !strings.equal_fold(login, viewer) do continue
		}
		if p, pok := prt_pr_from_json(obj, true, viewer); pok do prt_add_pr(&prs, &n, p)
	}

	// PRs whose head is the thread's branch (never the default branch: every fork PR has head "main").
	default_br := len(git) > 0 ? prt_default_branch(git, dir) : ""
	if len(branch) > 0 && branch != default_br && branch != "main" && branch != "master" {
		if js, ok := ws_run(dir, {gh, "pr", "list", "--head", branch, "--state", own ? "all" : "open", "--limit", "5", "--json", PRT_GH_FIELDS}); ok {
			gh_ok = true
			prt_parse_pr_list(js, &prs, &n)
		}
	}
	if !gh_ok && prev.pr_count > 0 {
		out.prs = prev.prs
		out.pr_count = prev.pr_count
		return
	}
	prt_order_prs(prs[:n])
	// One at a time: both at once moves every PR as one value (scripts/big_copies.py).
	out.prs = prs
	out.pr_count = n
}

// A finished PR the thread neither opened nor has the branch of is somebody else's history.
prt_drop_not_own :: proc(rec: ^Prt_Thread) {
	if rec.own do return
	n := 0
	for i in 0 ..< rec.pr_count {
		p := rec.prs[i]
		if !p.created && !prt_pr_is_active(&p) do continue
		rec.prs[n] = p
		n += 1
	}
	for i in n ..< rec.pr_count do rec.prs[i] = {}
	rec.pr_count = n
}

// Re-read the open/draft PRs of a record (the 2-minute watch).
prt_poll_bg :: proc(rec: ^Prt_Thread) {
	gh := workspace_find_bin("gh")
	if len(gh) == 0 do return
	dir := prt_str(rec.wt_buf[:], rec.wt_len)
	if len(dir) > 0 && !os.is_dir(dir) do dir = ""
	viewer := prt_viewer_ensure_bg(gh)
	for i in 0 ..< rec.pr_count {
		p := &rec.prs[i]
		if !prt_pr_is_active(p) do continue
		obj, ok := prt_gh_view(gh, dir, prt_pr_url(p))
		if !ok do continue
		if np, pok := prt_pr_from_json(obj, p.created, viewer); pok do p^ = np
	}
	prt_drop_not_own(rec)
	prt_order_prs(rec.prs[:rec.pr_count])
}

// ── Persistence (~/.diri-odin/pr-tracking.json) ──────────────────────────────

prt_file_path :: proc() -> string {
	return fmt.tprintf("%s/pr-tracking.json", diri_ensure_data_dir())
}

prt_serialize :: proc(recs: []Prt_Thread, allocator := context.allocator) -> string {
	sb := strings.builder_make(0, 4096, allocator)
	strings.write_string(&sb, "{\"version\":1,\"rule\":2,\"threads\":[")
	for &r, ri in recs {
		if ri > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, "{\"id\":")
		json_write_str(&sb, prt_str(r.id_buf[:], r.id_len))
		strings.write_string(&sb, ",\"worktree\":")
		json_write_str(&sb, prt_str(r.wt_buf[:], r.wt_len))
		strings.write_string(&sb, ",\"branch\":")
		json_write_str(&sb, prt_str(r.branch_buf[:], r.branch_len))
		fmt.sbprintf(&sb, ",\"own\":%v,\"msg_count\":%d,\"resolved_at\":%d,\"polled_at\":%d,\"prs\":[", r.own, r.msg_count, r.resolved_at, r.polled_at)
		for pi in 0 ..< r.pr_count {
			p := &r.prs[pi]
			if pi > 0 do strings.write_byte(&sb, ',')
			strings.write_byte(&sb, '{')
			fmt.sbprintf(&sb, "\"number\":%d,\"url\":", p.number)
			json_write_str(&sb, prt_pr_url(p))
			strings.write_string(&sb, ",\"title\":")
			json_write_str(&sb, prt_str(p.title_buf[:], p.title_len))
			strings.write_string(&sb, ",\"state\":")
			json_write_str(&sb, pr_state_wire(p.state))
			strings.write_string(&sb, ",\"head\":")
			json_write_str(&sb, prt_str(p.head_buf[:], p.head_len))
			if p.head_oid_len > 0 {
				strings.write_string(&sb, ",\"head_oid\":")
				json_write_str(&sb, prt_str(p.head_oid_buf[:], p.head_oid_len))
			}
			if p.author_len > 0 {
				strings.write_string(&sb, ",\"author\":")
				json_write_str(&sb, prt_str(p.author_buf[:], p.author_len))
			}
			if p.viewer_approved {
				strings.write_string(&sb, ",\"viewer_approved\":true")
			}
			strings.write_string(&sb, ",\"review\":")
			json_write_str(&sb, prt_str(p.review_buf[:], p.review_len))
			strings.write_string(&sb, ",\"mergeable\":")
			json_write_str(&sb, prt_str(p.merge_buf[:], p.merge_len))
			fmt.sbprintf(&sb, ",\"checks_failed\":%d,\"checks_passed\":%d,\"checks_pending\":%d,\"created\":%v", p.checks_failed, p.checks_passed, p.checks_pend, p.created)
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

prt_parse_file :: proc(data: string, out: []Prt_Thread) -> int {
	val, err := json.parse(transmute([]u8)data, allocator = context.temp_allocator)
	if err != .None do return 0
	root, is_o := val.(json.Object)
	if !is_o do return 0
	tv, has := root["threads"]
	if !has do return 0
	arr, is_a := tv.(json.Array)
	if !is_a do return 0
	// Before rule 2, a thread in the shared checkout was given whatever finished PR its branch once
	// had. Drop those and resolve those threads again.
	old_rule := json_obj_int(root, "rule", 1) < 2
	n := 0
	for item in arr {
		if n >= len(out) do break
		o, ok := item.(json.Object)
		if !ok do continue
		r := &out[n]
		r^ = {}
		ws_set(r.id_buf[:], &r.id_len, json_obj_str(o, "id", ""))
		if r.id_len == 0 do continue
		ws_set(r.wt_buf[:], &r.wt_len, json_obj_str(o, "worktree", ""))
		ws_set(r.branch_buf[:], &r.branch_len, json_obj_str(o, "branch", ""))
		r.own = json_obj_bool(o, "own", false)
		r.msg_count = old_rule ? -1 : json_obj_int(o, "msg_count", 0)
		r.resolved_at = json_obj_i64(o, "resolved_at", 0)
		r.polled_at = json_obj_i64(o, "polled_at", 0)
		if pv, hp := o["prs"]; hp {
			if parr, pa := pv.(json.Array); pa {
				for pit in parr {
					po, pok := pit.(json.Object)
					if !pok || r.pr_count >= PRT_MAX_PRS do continue
					p := &r.prs[r.pr_count]
					p.number = json_obj_int(po, "number", 0)
					ws_set(p.url_buf[:], &p.url_len, json_obj_str(po, "url", ""))
					if p.number <= 0 || p.url_len == 0 { p^ = {}; continue }
					ws_set(p.title_buf[:], &p.title_len, json_obj_str(po, "title", ""))
					p.state = pr_state_parse(json_obj_str(po, "state", ""))
					ws_set(p.head_buf[:], &p.head_len, json_obj_str(po, "head", ""))
					ws_set(p.head_oid_buf[:], &p.head_oid_len, json_obj_str(po, "head_oid", ""))
					ws_set(p.author_buf[:], &p.author_len, json_obj_str(po, "author", ""))
					p.viewer_approved = json_obj_bool(po, "viewer_approved", false)
					ws_set(p.review_buf[:], &p.review_len, json_obj_str(po, "review", ""))
					ws_set(p.merge_buf[:], &p.merge_len, json_obj_str(po, "mergeable", ""))
					p.checks_failed = json_obj_int(po, "checks_failed", 0)
					p.checks_passed = json_obj_int(po, "checks_passed", 0)
					p.checks_pend = json_obj_int(po, "checks_pending", 0)
					p.created = json_obj_bool(po, "created", false)
					r.pr_count += 1
				}
			}
		}
		if old_rule do prt_drop_not_own(r)
		n += 1
	}
	return n
}

// ── Table + background jobs (main thread owns the table) ─────────────────────

g_prt:         [PRT_CAP]Prt_Thread
g_prt_count:   int
g_prt_gen:     int = 1 // bumped whenever a record changes; Workspace_Inspect_State.prt_gen follows it
g_prt_loaded:  bool
g_prt_dirty:   bool
g_prt_last_tick: f64 = -10

Prt_Job_Kind :: enum u8 { Load, Save, Resolve, Poll }

Prt_Job :: struct {
	kind:       Prt_Job_Kind,
	in_flight:  bool,
	text:       string, // heap; Resolve input
	root:       string, // heap
	save:       string, // heap; Save input
	rec:        Prt_Thread, // Resolve: previous record (id set); Poll: record to refresh
	out:        Prt_Thread,
	loaded:     [PRT_CAP]Prt_Thread,
	loaded_n:   int,
}

g_prt_job: Prt_Job

prt_find :: proc(id: string) -> ^Prt_Thread {
	if len(id) == 0 do return nil
	for i in 0 ..< g_prt_count {
		if prt_str(g_prt[i].id_buf[:], g_prt[i].id_len) == id do return &g_prt[i]
	}
	return nil
}

@(private = "file")
prt_slot :: proc(id: string) -> ^Prt_Thread {
	if r := prt_find(id); r != nil do return r
	if g_prt_count < PRT_CAP {
		g_prt_count += 1
		return &g_prt[g_prt_count - 1]
	}
	oldest := 0
	for i in 1 ..< g_prt_count {
		if g_prt[i].resolved_at < g_prt[oldest].resolved_at do oldest = i
	}
	return &g_prt[oldest]
}

prt_job_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_prt_job
	switch j.kind {
	case .Load:
		if raw, err := os.read_entire_file_from_path(prt_file_path(), context.temp_allocator); err == nil {
			j.loaded_n = prt_parse_file(string(raw), j.loaded[:])
		}
	case .Save:
		path := prt_file_path()
		tmp := fmt.tprintf("%s.tmp", path)
		if os.write_entire_file(tmp, j.save, os.Permissions{.Read_User, .Write_User}) == nil {
			_ = os.rename(tmp, path)
		}
	case .Resolve:
		j.out = {}
		j.out.id_buf, j.out.id_len = j.rec.id_buf, j.rec.id_len
		prt_resolve_bg(j.text, j.root, &j.rec, &j.out)
	case .Poll:
		j.out = j.rec
		prt_poll_bg(&j.out)
	}
}

prt_job_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_prt_job
	now := diri_now_unix()
	switch j.kind {
	case .Load:
		g_prt_loaded = true
		g_prt_count = min(j.loaded_n, PRT_CAP)
		for i in 0 ..< g_prt_count do g_prt[i] = j.loaded[i]
		g_prt_gen += 1
	case .Save:
	case .Resolve, .Poll:
		id := prt_str(j.out.id_buf[:], j.out.id_len)
		old := prt_find(id)
		changed := old == nil || prt_str(old.wt_buf[:], old.wt_len) != prt_str(j.out.wt_buf[:], j.out.wt_len) ||
			(old.pr_count > 0) != (j.out.pr_count > 0) ||
			(old.pr_count > 0 && prt_pr_url(&old.prs[0]) != prt_pr_url(&j.out.prs[0]))
		// A pull request just merged: the daemon looks at worktrees soon (worktree_cleanup_daemon.odin).
		merged_now := j.out.pr_count > 0 && j.out.prs[0].state == .Merged &&
			(old == nil || old.pr_count == 0 || old.prs[0].state != .Merged)
		if merged_now && daemon_client_connected(&g_app.client) do _ = daemon_client_write_line(&g_app.client, `{"op":"wtc_sweep"}`)
		merged_at := old != nil ? old.merged_at : 0
		if old != nil && row_pr_just_merged(old, &j.out) do merged_at = g_edge.t // row_pr.odin
		r := prt_slot(id)
		j.out.merged_at = merged_at
		if j.kind == .Resolve {
			j.out.msg_count = j.rec.msg_count
			j.out.resolved_at = now
		}
		j.out.polled_at = now
		r^ = j.out
		g_prt_gen += 1
		g_prt_dirty = true
		// The workspace card follows the thread's location: re-run its prefetch on a new one.
		if changed && prt_is_active_thread(id) do g_ws_pf_agent_len = 0
	}
	delete(j.text)
	delete(j.root)
	delete(j.save)
	j.text, j.root, j.save = "", "", ""
	j.in_flight = false
	diri_os_request_render()
}

@(private = "file")
prt_dispatch :: proc(kind: Prt_Job_Kind) {
	g_prt_job.kind = kind
	g_prt_job.in_flight = true
	diri_os_dispatch_async_bg(prt_job_work, prt_job_done, nil)
}

prt_is_active_thread :: proc(id: string) -> bool {
	if g_app.active_agent < 0 || g_app.active_agent >= g_app.agent_count do return false
	st := app_store_thread_for_agent(&g_app, g_app.active_agent)
	return st != nil && st.id == id
}

@(private = "file")
prt_thread_root :: proc(app: ^App_State, st: ^Store_Thread) -> string {
	if len(st.cwd) > 0 do return st.cwd
	if st.group_idx >= 0 && st.group_idx < len(app.client.state.groups) do return app.client.state.groups[st.group_idx].path
	return ""
}

@(private = "file")
prt_needs_resolve :: proc(st: ^Store_Thread) -> bool {
	if thread_working(st) || len(st.id) == 0 || st.load_from > 0 do return false
	r := prt_find(st.id)
	return r == nil || r.msg_count != len(st.messages)
}

// Copies the thread's text for the worker (the store is main-thread only).
@(private = "file")
prt_dispatch_resolve :: proc(app: ^App_State, st: ^Store_Thread) {
	sb := strings.builder_make(0, 8192)
	for &m in st.messages {
		for s in m.steps {
			strings.write_string(&sb, s)
			strings.write_byte(&sb, '\n')
		}
		strings.write_string(&sb, m.text)
		strings.write_byte(&sb, PRT_ITEM_SEP)
	}
	j := &g_prt_job
	j.text = strings.to_string(sb)
	j.root = strings.clone(prt_thread_root(app, st))
	j.rec = {}
	if old := prt_find(st.id); old != nil do j.rec = old^
	ws_set(j.rec.id_buf[:], &j.rec.id_len, st.id)
	j.rec.msg_count = len(st.messages)
	prt_dispatch(.Resolve)
}

// Something else just read this PR from GitHub. Records that say otherwise are polled on the next
// tick, so the sidebar and the card do not disagree with it for up to PRT_POLL_SECS.
prt_note_state :: proc(url: string, state: Pr_State) {
	for i in 0 ..< g_prt_count {
		r := &g_prt[i]
		for pi in 0 ..< r.pr_count {
			p := &r.prs[pi]
			if prt_pr_is_active(p) && p.state != state && prt_pr_url(p) == url do r.polled_at = 0
		}
	}
}

// Whether a chat last touched at `touched`, its pull request last read at `polled`, is due another look.
prt_poll_due :: proc(now, touched, polled: i64) -> bool {
	age := now - touched
	if age > SBG_AUTO_CLOSE_S do return false
	return now - polled >= (age > PRT_RECENT_SECS ? PRT_POLL_OLD_SECS : PRT_POLL_SECS)
}

// Once a second at most: load, save, resolve threads whose messages changed (the focused one
// first, then any touched in the last 24 h), and poll open PRs (prt_poll_due).
prt_tick :: proc(app: ^App_State, is_home: bool) {
	if !is_home do prt_apply_active(app)
	if app.elapsed_sec - g_prt_last_tick < 1.0 do return
	g_prt_last_tick = app.elapsed_sec
	if g_prt_job.in_flight do return
	if !g_prt_loaded {
		prt_dispatch(.Load)
		return
	}
	if g_prt_dirty {
		g_prt_dirty = false
		g_prt_job.save = prt_serialize(g_prt[:g_prt_count])
		prt_dispatch(.Save)
		return
	}
	if !app.client.has_state do return
	now := diri_now_unix()
	if !is_home {
		if st := app_store_thread_for_agent(app, app.active_agent); st != nil && prt_needs_resolve(st) {
			prt_dispatch_resolve(app, st)
			return
		}
	}
	for &st in app.client.state.threads {
		if now - st.updated_at > PRT_RECENT_SECS do continue
		if prt_needs_resolve(&st) {
			prt_dispatch_resolve(app, &st)
			return
		}
	}
	for i in 0 ..< g_prt_count {
		r := &g_prt[i]
		has_open := false
		for pi in 0 ..< r.pr_count do has_open = has_open || prt_pr_is_active(&r.prs[pi])
		if !has_open do continue // merged or closed: stop watching
		ti := store_find_thread(&app.client.state, prt_str(r.id_buf[:], r.id_len))
		if ti < 0 || !prt_poll_due(now, app.client.state.threads[ti].updated_at, r.polled_at) do continue
		g_prt_job.rec = r^
		prt_dispatch(.Poll)
		return
	}
}

// Where the workspace card should look for the active thread, and that thread's PR (used when
// the location is the shared root). Replaces "newest PR link in the thread".
prt_thread_location :: proc(app: ^App_State) -> (cwd: string, pr_url: string) {
	cwd = active_session_cwd(app)
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return
	st := app_store_thread_for_agent(app, app.active_agent)
	if st == nil do return
	r := prt_find(st.id)
	if r == nil do return
	if wt := prt_str(r.wt_buf[:], r.wt_len); len(wt) > 0 && os.is_dir(wt) do cwd = wt
	if r.pr_count > 0 do pr_url = prt_pr_url(&r.prs[0])
	return
}

@(private = "file")
prt_hash :: proc(s: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 0x100000001b3
	}
	return h | 1
}

// Puts the tracked PR on the workspace card. Cheap: a no-op unless the card or the record changed.
prt_apply_active :: proc(app: ^App_State) {
	if app.active_agent < 0 || app.active_agent >= app.agent_count do return
	st := app_store_thread_for_agent(app, app.active_agent)
	if st == nil do return
	defer pr_watch_sync_inspect(app)
	w := &app.ws_inspect
	tid := prt_hash(st.id)
	if w.prt_gen == g_prt_gen && w.prt_tid == tid do return
	w.prt_gen, w.prt_tid = g_prt_gen, tid
	r := prt_find(st.id)
	if r == nil || r.pr_count == 0 do return
	prt_apply_pr(w, &r.prs[0])
}

prt_apply_pr :: proc(w: ^Workspace_Inspect_State, p: ^Prt_PR) {
	w.has_pr = true
	w.pr_number = p.number
	ws_set(w.pr_title_buf[:], &w.pr_title_len, prt_str(p.title_buf[:], p.title_len))
	ws_set(w.pr_url_buf[:], &w.pr_url_len, prt_pr_url(p))
	w.pr_state = p.state
	ws_set(w.pr_author_buf[:], &w.pr_author_len, prt_str(p.author_buf[:], p.author_len))
	ws_set(w.pr_head_oid_buf[:], &w.pr_head_oid_len, prt_str(p.head_oid_buf[:], p.head_oid_len))
	w.pr_viewer_approved = p.viewer_approved
	w.pr_checks_failed, w.pr_checks_passed, w.pr_checks_pend = p.checks_failed, p.checks_passed, p.checks_pend
	ws_set(w.pr_review_buf[:], &w.pr_review_len, prt_str(p.review_buf[:], p.review_len))
	ws_set(w.pr_merge_buf[:], &w.pr_merge_len, prt_str(p.merge_buf[:], p.merge_len))
	if prt_pr_is_active(p) do w.can_create_pr = false
}

// ── Two-click PR Approve ─────────────────────────────────────────────────────
// Eligible only for an open, non-draft PR authored by someone other than the current `gh` viewer
// who has not already approved it. First click arms in place ("Confirm approve?"), auto-disarms
// after PR_APPROVE_ARM_SECS; second click runs `gh pr review <num> --approve` off the main thread.

PR_APPROVE_ARM_SECS :: f64(3.0)

Pr_Approve_Stage :: enum u8 {
	Idle,
	Armed,
	Submitting,
	Approved,
	Failed,
}

Pr_Approve_State :: struct {
	stage:      Pr_Approve_Stage,
	pr_url_buf: [256]u8,
	pr_url_len: int,
	pr_number:  int,
	armed_at:   f64,
	err_buf:    [120]u8,
	err_len:    int,
}

g_pr_approve: Pr_Approve_State

@(private = "file")
Pr_Approve_Job :: struct {
	pr_url:    string, // heap
	cwd:       string, // heap
	pr_number: int,
	ok:        bool,
	err_msg:   string, // heap
}

@(private = "file")
g_pr_approve_job: Pr_Approve_Job
@(private = "file")
g_pr_approve_in_flight: bool

// Pure eligibility rule (tested): open, non-draft, authored by someone else, not already approved.
prt_pr_can_approve :: proc(state: Pr_State, author_login, viewer_login: string, viewer_approved: bool) -> bool {
	if state != .Open do return false
	if len(author_login) == 0 || len(viewer_login) == 0 do return false
	if strings.equal_fold(author_login, viewer_login) do return false
	if viewer_approved do return false
	return true
}

// Convenience wrapper for Workspace_Inspect_State.
ws_pr_can_approve :: proc(wi: ^Workspace_Inspect_State) -> bool {
	if !wi.has_pr do return false
	author := string(wi.pr_author_buf[:wi.pr_author_len])
	viewer := prt_viewer_login()
	return prt_pr_can_approve(wi.pr_state, author, viewer, wi.pr_viewer_approved)
}

pr_approve_url :: proc(st: ^Pr_Approve_State) -> string {
	return string(st.pr_url_buf[:st.pr_url_len])
}

// Keeps the state machine aligned to the currently displayed PR.
pr_approve_sync_pr :: proc(st: ^Pr_Approve_State, pr_url: string, pr_number: int) {
	if pr_approve_url(st) == pr_url && st.pr_number == pr_number do return
	if st.stage == .Submitting do return // let in-flight request finish
	st^ = {}
	ws_set(st.pr_url_buf[:], &st.pr_url_len, pr_url)
	st.pr_number = pr_number
}

pr_approve_disarm :: proc(st: ^Pr_Approve_State) {
	if st.stage == .Armed {
		st.stage = .Idle
		st.armed_at = 0
	}
}

// Auto-disarms an armed confirmation after PR_APPROVE_ARM_SECS. Returns true if state changed.
pr_approve_tick :: proc(st: ^Pr_Approve_State, now: f64) -> bool {
	if st.stage != .Armed do return false
	if now - st.armed_at >= PR_APPROVE_ARM_SECS {
		st.stage = .Idle
		st.armed_at = 0
		return true
	}
	return false
}

// Pure click transition for the two-click Approve button.
// Returns `should_submit = true` on the second click (caller dispatches `gh pr review`).
pr_approve_click :: proc(st: ^Pr_Approve_State, pr_url: string, pr_number: int, now: f64) -> (should_submit: bool) {
	pr_approve_sync_pr(st, pr_url, pr_number)
	switch st.stage {
	case .Idle, .Failed:
		st.stage = .Armed
		st.armed_at = now
		st.err_len = 0
		return false
	case .Armed:
		if now - st.armed_at >= PR_APPROVE_ARM_SECS {
			// Expired right before the click: re-arm cleanly instead of firing unexpectedly.
			st.armed_at = now
			return false
		}
		st.stage = .Submitting
		st.err_len = 0
		return true
	case .Submitting, .Approved:
		return false
	}
	return false
}

// Dispatches `gh pr review <num> --approve` off the main thread.
pr_approve_start_bg :: proc(pr_url: string, pr_number: int, cwd: string) {
	if g_pr_approve_in_flight || pr_number <= 0 do return
	h := runtime.heap_allocator()
	delete(g_pr_approve_job.pr_url, h)
	delete(g_pr_approve_job.cwd, h)
	delete(g_pr_approve_job.err_msg, h)
	g_pr_approve_job = Pr_Approve_Job{
		pr_url    = strings.clone(pr_url, h),
		cwd       = strings.clone(cwd, h),
		pr_number = pr_number,
	}
	g_pr_approve_in_flight = true
	diri_os_dispatch_async_bg(pr_approve_work, pr_approve_done, nil)
}

@(private = "file")
pr_approve_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_approve_job
	gh := workspace_find_bin("gh")
	if len(gh) == 0 {
		j.ok = false
		j.err_msg = strings.clone("GitHub CLI not found", runtime.heap_allocator())
		return
	}
	target := (len(j.cwd) > 0 && os.is_dir(j.cwd)) ? fmt.tprintf("%d", j.pr_number) : j.pr_url
	dir := (len(j.cwd) > 0 && os.is_dir(j.cwd)) ? j.cwd : ""
	st, _, stderr, err := proc_exec(os.Process_Desc{working_dir = dir, command = {gh, "pr", "review", target, "--approve"}}, context.temp_allocator)
	if err == nil && st.exited && st.exit_code == 0 {
		j.ok = true
		return
	}
	j.ok = false
	msg := strings.trim_space(string(stderr))
	if nl := strings.index_byte(msg, '\n'); nl >= 0 do msg = msg[:nl]
	if len(msg) == 0 do msg = "Couldn't approve pull request"
	j.err_msg = strings.clone(msg, runtime.heap_allocator())
}

@(private = "file")
pr_approve_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_pr_approve_job
	g_pr_approve_in_flight = false
	if j.ok {
		g_pr_approve.stage = .Approved
		g_pr_approve.err_len = 0
		// Update active workspace inspect state and cached PR tracking records immediately.
		wi := &g_app.ws_inspect
		if wi.has_pr && wi.pr_number == j.pr_number && string(wi.pr_url_buf[:wi.pr_url_len]) == j.pr_url {
			wi.pr_viewer_approved = true
			ws_set(wi.pr_review_buf[:], &wi.pr_review_len, "APPROVED")
		}
		for i in 0 ..< g_prt_count {
			for pi in 0 ..< g_prt[i].pr_count {
				p := &g_prt[i].prs[pi]
				if prt_pr_url(p) == j.pr_url {
					p.viewer_approved = true
					ws_set(p.review_buf[:], &p.review_len, "APPROVED")
					g_prt_gen += 1
					g_prt_dirty = true
				}
			}
		}
	} else {
		g_pr_approve.stage = .Failed
		ws_set(g_pr_approve.err_buf[:], &g_pr_approve.err_len, j.err_msg)
	}
	h := runtime.heap_allocator()
	delete(j.pr_url, h); delete(j.cwd, h); delete(j.err_msg, h)
	j^ = {}
	diri_os_request_render()
}

// Review decision and mergeability for the PR row's right side; "" for merged/closed PRs.
prt_pr_extra :: proc(w: ^Workspace_Inspect_State, th: ^Theme, buf: []u8) -> (string, Color) {
	if w.pr_state != .Open && w.pr_state != .Draft do return "", th.text_muted
	rev := ""
	switch string(w.pr_review_buf[:w.pr_review_len]) {
	case "APPROVED":          rev = "Approved"
	case "CHANGES_REQUESTED": rev = "Changes requested"
	case "REVIEW_REQUIRED":   rev = "Review required"
	}
	mrg := ""
	col := th.text_muted
	switch string(w.pr_merge_buf[:w.pr_merge_len]) {
	case "CONFLICTING":
		mrg = "Conflicts"
		col = skin_danger()
	case "MERGEABLE":
		mrg = "Mergeable"
	}
	switch {
	case len(rev) > 0 && len(mrg) > 0: return fmt.bprintf(buf, "%s · %s", rev, mrg), col
	case len(rev) > 0:                 return fmt.bprintf(buf, "%s", rev), col
	case len(mrg) > 0:                 return fmt.bprintf(buf, "%s", mrg), col
	}
	return "", col
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_prt_extract_step_labels :: proc(t: ^testing.T) {
	cands := make([dynamic]Prt_Cand, 0, 32, context.temp_allocator)
	// Real step labels (Claude descriptions, clipped "Run <cmd>" labels, Codex zsh wrappers).
	text := strings.concatenate({
		"Read visual-pr skill\n",
		"Run cd /Users/giga/fun/anara; for n in 13988 13979 13920 13919 13918 1\n",
		"Run git worktree add -q --detach /tmp/anaralint HEAD 2>&1 | tail -1; l\n",
		"Run git worktree add -b fix/math-seed ../anara-math origin/main\n",
		"Look at https://github.com/anaralabs/anara/pull/13976 first.\x1e",
		"Run cd /Users/giga/.diri-odin/worktrees/anara-2fa41-7/packages/app/src\n",
		"Run /bin/zsh -lc 'cd /Users/giga/wt/feat-x && git status'\n",
		"Run git switch -c feat/voice-mode\n",
		"Run cd \"$WT\" && pnpm test\n",
		"I'll open previews next: cd ~/fun/surface.\x1e",
	}, context.temp_allocator)
	prt_extract(text, "/Users/giga/fun/anara", &cands)
	want := [?]Prt_Cand{
		{.Path, "/Users/giga/fun/anara"},
		{.Path, "/tmp/anaralint"},
		{.Branch, "fix/math-seed"},
		{.Path, "/Users/giga/fun/anara-math"},
		{.Path, "/Users/giga/.diri-odin/worktrees/anara-2fa41-7/packages/app/src"},
		{.Path, "/Users/giga/wt/feat-x"},
		{.Branch, "feat/voice-mode"},
		{.Path, "~/fun/surface"},
	}
	testing.expect_value(t, len(cands), len(want))
	for w, i in want {
		if i >= len(cands) do break
		testing.expect_value(t, cands[i].kind, w.kind)
		testing.expect_value(t, cands[i].value, w.value)
	}
}

@(test)
test_prt_extract_created_prs :: proc(t: ^testing.T) {
	cands := make([dynamic]Prt_Cand, 0, 16, context.temp_allocator)
	text := strings.concatenate({
		// A mentioned PR is not a created one, and the command's own --body links are not output.
		"Someone already has PR #13976 open: https://github.com/anaralabs/anara/pull/13976\n",
		"Run gh pr create --base main --title \"fix(math)\" --body \"see https://github.com/anaralabs/anara/pull/1\"\n",
		"Opened https://github.com/anaralabs/anara/pull/14001.\x1e",
		// Narrated creation followed by its URL in the next message.
		"Writing the PR body and opening the PR with the images attached.\x1e",
		"#14002 is up: https://github.com/anaralabs/anara/pull/14002 and it builds on github.com/anaralabs/anara/pull/14001\x1e",
		// "open preview" is not "open pr".
		"Run open preview https://github.com/anaralabs/anara/pull/9\x1e",
	}, context.temp_allocator)
	prt_extract(text, "", &cands)
	created := make([dynamic]string, 0, 4, context.temp_allocator)
	for c in cands do if c.kind == .Created_PR do append(&created, c.value)
	testing.expect_value(t, len(created), 2)
	if len(created) == 2 {
		testing.expect_value(t, created[0], "https://github.com/anaralabs/anara/pull/14001")
		testing.expect_value(t, created[1], "https://github.com/anaralabs/anara/pull/14002")
	}
}

@(test)
test_prt_gh_json_parsing :: proc(t: ^testing.T) {
	js := `[
	{"number":14002,"title":"fix(math): keep equations","url":"https://github.com/anaralabs/anara/pull/14002","state":"OPEN","isDraft":true,"headRefName":"fix/math-seed","reviewDecision":"REVIEW_REQUIRED","mergeable":"CONFLICTING",
	 "statusCheckRollup":[
	  {"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},
	  {"__typename":"CheckRun","name":"test","status":"IN_PROGRESS","conclusion":""},
	  {"__typename":"CheckRun","name":"e2e","status":"COMPLETED","conclusion":"FAILURE"},
	  {"__typename":"StatusContext","context":"vercel","state":"PENDING"},
	  {"__typename":"StatusContext","context":"ci/legacy","state":"SUCCESS"}]},
	{"number":13950,"title":"perf: overscan","url":"https://github.com/anaralabs/anara/pull/13950","state":"MERGED","isDraft":false,"headRefName":"fix/math-seed","reviewDecision":"APPROVED","mergeable":"UNKNOWN","statusCheckRollup":[]}
	]`
	prs: [PRT_MAX_PRS]Prt_PR
	n := 0
	prt_parse_pr_list(js, &prs, &n)
	testing.expect_value(t, n, 2)
	p := &prs[0]
	testing.expect_value(t, p.number, 14002)
	testing.expect_value(t, p.state, Pr_State.Draft)
	testing.expect_value(t, prt_str(p.head_buf[:], p.head_len), "fix/math-seed")
	testing.expect_value(t, p.checks_passed, 2)
	testing.expect_value(t, p.checks_failed, 1)
	testing.expect_value(t, p.checks_pend, 2)
	testing.expect_value(t, prt_str(p.review_buf[:], p.review_len), "REVIEW_REQUIRED")
	testing.expect_value(t, prt_str(p.merge_buf[:], p.merge_len), "CONFLICTING")
	testing.expect_value(t, prs[1].state, Pr_State.Merged)

	// Malformed output yields nothing rather than a made-up PR.
	n2 := 0
	prs2: [PRT_MAX_PRS]Prt_PR
	prt_parse_pr_list("gh: not a git repository", &prs2, &n2)
	testing.expect_value(t, n2, 0)
	prt_parse_pr_list(`[{"title":"no number"}]`, &prs2, &n2)
	testing.expect_value(t, n2, 0)

	// Ordering: open before merged; a created PR keeps its flag when the branch list repeats it.
	created := prs[1]
	created.created = true
	all: [PRT_MAX_PRS]Prt_PR
	c := 0
	prt_add_pr(&all, &c, created)
	prt_parse_pr_list(js, &all, &c)
	prt_order_prs(all[:c])
	testing.expect_value(t, c, 2)
	testing.expect_value(t, all[0].number, 14002)
	testing.expect(t, all[1].created, "created flag survives the branch listing")

	// Persistence round trip.
	rec: Prt_Thread
	ws_set(rec.id_buf[:], &rec.id_len, "t-1796339435-19")
	ws_set(rec.wt_buf[:], &rec.wt_len, "/Users/giga/.diri-odin/worktrees/anara-2fa41-7")
	ws_set(rec.branch_buf[:], &rec.branch_len, "fix/math-seed")
	rec.prs, rec.pr_count, rec.msg_count, rec.polled_at = all, c, 18, 1796411004
	data := prt_serialize({rec}, context.temp_allocator)
	back: [2]Prt_Thread
	testing.expect_value(t, prt_parse_file(data, back[:]), 1)
	testing.expect_value(t, prt_str(back[0].wt_buf[:], back[0].wt_len), "/Users/giga/.diri-odin/worktrees/anara-2fa41-7")
	testing.expect_value(t, back[0].pr_count, 2)
	testing.expect_value(t, back[0].prs[0].state, Pr_State.Draft)
	testing.expect_value(t, back[0].prs[0].checks_pend, 2)
	testing.expect(t, back[0].prs[1].created, "created persists")
	testing.expect_value(t, back[0].msg_count, 18)

	// A file from before rule 2 keeps the open PRs and those the thread opened, and is resolved again.
	old_file, _ := strings.replace_all(data, `"rule":2,`, "", context.temp_allocator)
	testing.expect_value(t, prt_parse_file(old_file, back[:]), 1)
	testing.expect_value(t, back[0].pr_count, 2) // the draft is still live, the merged one was created
	back[0].prs[0].state, back[0].prs[1].created = .Merged, false
	prt_drop_not_own(&back[0])
	testing.expect_value(t, back[0].pr_count, 0)
	testing.expect_value(t, back[0].msg_count, -1)
}

@(test)
test_prt_resolve_location_real_repo :: proc(t: ^testing.T) {
	git := workspace_find_bin("git")
	if len(git) == 0 do return
	base := fmt.tprintf("%s/diri-prt-test-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid(), diri_now_unix())
	defer os.remove_all(base)
	root := fmt.tprintf("%s/repo", base)
	_ = os.make_directory_all(root)
	run :: proc(cwd: string, cmd: []string) { _, _ = ws_run(cwd, cmd) }
	run(root, {git, "init", "-q", "-b", "main"})
	run(root, {git, "config", "user.email", "t@t"})
	run(root, {git, "config", "user.name", "t"})
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", root), transmute([]u8)string("one\n"))
	run(root, {git, "add", "."})
	run(root, {git, "commit", "-q", "-m", "init"})
	wt := fmt.tprintf("%s/repo-feat", base)
	run(root, {git, "worktree", "add", "-q", "-b", "feat/x", wt})
	_ = os.make_directory_all(fmt.tprintf("%s/packages/app", wt))
	scratch := fmt.tprintf("%s/scratch", base)
	run(root, {git, "worktree", "add", "-q", "--detach", scratch, "HEAD"})
	wt_top, _ := ws_run(wt, {git, "rev-parse", "--path-format=absolute", "--show-toplevel"})
	root_top, _ := ws_run(root, {git, "rev-parse", "--path-format=absolute", "--show-toplevel"})

	cands := make([dynamic]Prt_Cand, 0, 16, context.temp_allocator)
	// The label was clipped mid-component ("packages/ap"), and a detached scratch worktree came last.
	text := fmt.tprintf("Run git worktree add -b feat/x ../repo-feat\nRun cd %s/packages/ap\x1eRun git worktree add -q --detach %s HEAD\nRun cd %s && pnpm lint\x1e", wt, scratch, scratch)
	prt_extract(text, root, &cands)
	got_wt, got_br, got_own := prt_resolve_location(cands[:], root)
	testing.expect_value(t, got_wt, wt_top)
	testing.expect_value(t, got_br, "feat/x")
	testing.expect(t, got_own, "the thread's own worktree")

	// Branch-only evidence maps to the worktree that has it checked out.
	clear(&cands)
	prt_extract("Run git checkout -b feat/x\x1e", root, &cands)
	got_wt, got_br, got_own = prt_resolve_location(cands[:], root)
	testing.expect_value(t, got_wt, wt_top)
	testing.expect_value(t, got_br, "feat/x")
	testing.expect(t, got_own, "the thread's own worktree")

	// Removed worktree: walking up into the project root is not evidence; fall back to the root.
	clear(&cands)
	prt_extract(fmt.tprintf("Run cd %s/gone-worktree\x1e", root), root, &cands)
	got_wt, got_br, got_own = prt_resolve_location(cands[:], root)
	testing.expect_value(t, got_wt, root_top)
	testing.expect_value(t, got_br, "main")
	testing.expect(t, !got_own, "nothing ties the thread to the root's branch")

	// The root parked on someone's branch: a `cd` there does not make it the thread's...
	run(root, {git, "checkout", "-q", "-b", "polish/old"})
	clear(&cands)
	prt_extract(fmt.tprintf("Run cd %s && git status\x1e", root), root, &cands)
	got_wt, got_br, got_own = prt_resolve_location(cands[:], root)
	testing.expect_value(t, got_wt, root_top)
	testing.expect(t, !got_own, "cd is not evidence of whose branch it is")

	// ...and it does not outrank the worktree the thread worked in before.
	clear(&cands)
	prt_extract(fmt.tprintf("Run cd %s\x1eRun cd %s && git status\x1e", wt, root), root, &cands)
	got_wt, got_br, got_own = prt_resolve_location(cands[:], root)
	testing.expect_value(t, got_wt, wt_top)
	testing.expect(t, got_own, "own worktree wins")

	// Switching to it does.
	clear(&cands)
	prt_extract("Run git checkout -b polish/old\x1e", root, &cands)
	got_wt, got_br, got_own = prt_resolve_location(cands[:], root)
	testing.expect_value(t, got_br, "polish/old")
	testing.expect(t, got_own, "the thread created this branch")
}
