package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// Finishing work from the phone: commit, push and open a pull request in a session's checkout, and
// that pull request's page. git and gh run on the phone's connection thread, never on the daemon loop.
//
// A phone sends twice when a reply is lost, and what it shows can be old. So every action that must
// happen once carries an id (phone_once_begin), git actions name the branch and commit they were
// asked on, and a merge names the commit and the target branch. When those moved, the answer is 409
// with "stale":true and nothing was done.

SHIP_GIT_MS  :: 10 * 60 * 1000 // a commit runs the project's hooks, a push its checks
SHIP_GH_MS   :: 60 * 1000
SHIP_FIND_MS :: 20 * 1000
SHIP_MESSAGE_MAX :: 20_000
SHIP_BODY_MAX    :: 60_000 // GitHub takes 65,536 characters
SHIP_DETAIL_MAX  :: 4_000
SHIP_CHECKS_MAX  :: 200
SHIP_REVIEWS_MAX :: 50
SHIP_PR_FIELDS :: PRT_GH_FIELDS + ",body,baseRefName,mergeStateStatus,reviews,additions,deletions,changedFiles"

// ── Answers ──────────────────────────────────────────────────────────────────

// Nothing happened, and why. `detail` is what git, a hook or gh printed. "stale": what the phone
// showed is out of date. "committed": the commit is in, only the push after it failed.
@(private = "file")
ship_refuse :: proc(res: ^Phone_Response, why: string, detail := "", stale := false, committed := false) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"error":`)
	phone_json_str(&sb, ship_scrub(why))
	if d := strings.trim_space(ship_scrub(detail)); len(d) > 0 && d != why {
		strings.write_string(&sb, `,"detail":`)
		phone_json_str(&sb, ship_tail(d, SHIP_DETAIL_MAX))
	}
	fmt.sbprintf(&sb, `,"stale":%v,"committed":%v}`, stale, committed)
	res.status = 409
	res.body = sb.buf
}

// The end of `s`, from the start of a line: a hook says what failed last.
@(private = "file")
ship_tail :: proc(s: string, n: int) -> string {
	if len(s) <= n do return s
	t := s[len(s) - n:]
	if nl := strings.index_byte(t, '\n'); nl >= 0 && nl + 1 < len(t) do return t[nl + 1:]
	for len(t) > 0 && (t[0] & 0xC0) == 0x80 do t = t[1:]
	return t
}

// Terminal colours out, and the name and password of any "https://name:password@host".
ship_scrub :: proc(s: string) -> string {
	sb := strings.builder_make(0, len(s), context.temp_allocator)
	for i := 0; i < len(s); {
		if s[i] == 0x1b {
			i += 1
			if i < len(s) && s[i] == '[' {
				i += 1
				for i < len(s) && (s[i] < 0x40 || s[i] > 0x7e) do i += 1
			}
			i += 1
			continue
		}
		if strings.has_prefix(s[i:], "://") {
			strings.write_string(&sb, "://")
			i += 3
			end := i
			for end < len(s) && s[end] != '/' && s[end] > ' ' && s[end] != '\'' && s[end] != '"' do end += 1
			if at := strings.last_index_byte(s[i:end], '@'); at >= 0 do i += at + 1
			continue
		}
		if s[i] != '\r' && s[i] != 0 do strings.write_byte(&sb, s[i])
		i += 1
	}
	return strings.to_string(sb)
}

// The login shell's PATH for hooks, and nothing that waits for an answer on a terminal.
@(private = "file")
ship_run :: proc(ms: int) -> Dga_Run {
	base := cli_probe_env("")
	env := make([dynamic]string, 0, len(base) + 6, context.temp_allocator)
	append(&env, ..base)
	append(&env, "GIT_TERMINAL_PROMPT=0", "GH_PROMPT_DISABLED=1", "GH_NO_UPDATE_NOTIFIER=1", "NO_COLOR=1", "SSH_ASKPASS_REQUIRE=never", "GIT_EDITOR=true")
	return {env = env[:], timeout_ms = ms}
}

@(private = "file")
ship_exec :: proc(cwd: string, argv: []string, ms := SHIP_GH_MS) -> (ok: bool, out, err_txt: string) {
	run := ship_run(ms)
	st, o, e, err := proc_exec(os.Process_Desc{working_dir = cwd, command = argv, env = run.env}, context.temp_allocator, run.timeout_ms)
	if err == os.General_Error.Timeout do return false, string(o), "connection timeout"
	return err == nil && st.exited && st.exit_code == 0, string(o), string(e)
}

@(private = "file")
SHIP_NO_GH :: "GitHub CLI (gh) isn't installed on the Mac"

// gh's and glab's own words, put plainly where the fix is on the Mac.
ship_forge_why :: proc(said, fallback: string, gitlab := false) -> string {
	low := strings.to_lower(said, context.temp_allocator)
	has :: proc(s: string, any_of: ..string) -> bool {
		for a in any_of do if strings.contains(s, a) do return true
		return false
	}
	switch {
	case has(low, "auth login", "not logged in", "bad credentials", "http 401", "401 unauthorized"):
		return gitlab ? "GitLab CLI isn't signed in on the Mac. Run glab auth login there." : "GitHub CLI isn't signed in on the Mac. Run gh auth login there."
	case has(low, "rate limit"): return "GitHub is limiting requests right now. Try again in a few minutes."
	case has(low, "error connecting", "dial tcp", "no such host", "connection timeout", "i/o timeout", "connection refused", "connection reset"):
		return gitlab ? "The Mac can't reach GitLab" : "The Mac can't reach GitHub"
	}
	return fallback
}

ship_push_why :: proc(line, said: string) -> string {
	low := strings.to_lower(said, context.temp_allocator)
	switch {
	case strings.contains(low, "[remote rejected]"):
		if i := strings.index_byte(line, '('); i >= 0 do return strings.concatenate({"The remote refused the push: ", strings.trim_right(line[i + 1:], ")")}, context.temp_allocator)
		return "The remote refused the push"
	case strings.contains(low, "(fetch first)"), strings.contains(low, "(non-fast-forward)"), strings.contains(low, "(stale info)"):
		return "The remote has commits this branch doesn't. Pull on the Mac, then push again."
	case strings.contains(low, "could not read username"), strings.contains(low, "authentication failed"), strings.contains(low, "permission denied (publickey"):
		return "git on the Mac can't sign in to the remote"
	case strings.contains(low, "could not resolve host"), strings.contains(low, "connection timed out"), strings.contains(low, "network is unreachable"):
		return "The Mac can't reach the remote"
	}
	return line
}

// ── What applies now ─────────────────────────────────────────────────────────

Ship_Git :: struct {
	top, head, base: string, // base = "origin/main"
	default_branch:  string,
	st:              Diff_Git_Status, // on the temp allocator
	act:             Diff_Git_Actions,
	is_default:      bool,
}

@(private = "file")
ship_top :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) -> (top: string, ok: bool) {
	cwd, host := phone_session_dir(id, surface)
	if len(host) > 0 {
		phone_error(res, 404, "git actions on a host aren't available on the phone yet")
		return
	}
	if len(cwd) > 0 do top, ok = cp_git(cwd, {"rev-parse", "--show-toplevel"})
	if !ok do phone_error(res, 404, "not a git repository")
	return
}

// The Mac's own look at the repository (diff_git_probe_bg), without its question to gh.
ship_look :: proc(top: string) -> (g: Ship_Git) {
	g.top = top
	g.st = diff_git_probe_bg(top, context.temp_allocator, find_pr = false)
	s := &g.st
	g.head, _ = cp_git(top, {"rev-parse", "--verify", "--quiet", "HEAD"})
	if b, ok := diff_resolve_base(top); ok {
		g.base = b
		g.default_branch = strings.has_prefix(b, "origin/") ? b[len("origin/"):] : b
	}
	// No base branch: this may be the only one there is.
	g.is_default = s.is_default || !s.has_base
	if strings.has_prefix(s.branch, "-") do s.branch, s.detached = "", true // git makes no such branch; it would read as an option
	// A worktree made from origin/main tracks origin/main, and an agent's own push often sets nothing.
	// Its place on the remote is the branch of its own name.
	if !s.detached && len(s.branch) > 0 && !s.is_default && (len(s.upstream) == 0 || s.upstream == g.base) {
		s.upstream, s.ahead_upstream = "", 0
		mine := fmt.tprintf("refs/remotes/origin/%s", s.branch)
		if _, there := cp_git(top, {"rev-parse", "--verify", "--quiet", mine}); there {
			s.upstream = mine[len("refs/remotes/"):]
			if n, ok := cp_git(top, {"rev-list", "--count", fmt.tprintf("%s..HEAD", mine)}); ok do s.ahead_upstream, _ = strconv.parse_int(n)
		}
	}
	return
}

// The pull request the store has for this chat.
Ship_Link :: struct {
	id, url, branch: string,
	number:          int,
	state:           Pr_State,
}

@(private = "file")
ship_link :: proc(id: string, surface: Phone_Surface) -> (l: Ship_Link) {
	if surface != .Chat do return
	q := Ship_Link{id = id}
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Ship_Link) {
		ti := store_find_thread(&d.state, q.id)
		if ti < 0 do return
		p := &d.state.threads[ti].pr
		q.url, q.branch, q.number, q.state = strings.clone(p.url), strings.clone(p.branch), p.number, p.state
	})
	defer {delete(q.url); delete(q.branch)}
	return {id = id, url = strings.clone(q.url, context.temp_allocator), branch = strings.clone(q.branch, context.temp_allocator), number = q.number, state = q.state}
}

// Fills in the branch's pull request, asking gh only when the chat's own link doesn't already say.
@(private = "file")
ship_find_pr :: proc(g: ^Ship_Git, id: string, surface: Phone_Surface) {
	s := &g.st
	if !s.detached && len(s.branch) > 0 && !s.is_default {
		l := ship_link(id, surface)
		if len(l.url) > 0 && l.branch == s.branch && (l.state == .Open || l.state == .Draft) {
			s.has_open_pr, s.pr_url, s.pr_number = true, l.url, l.number
		} else if url, number, state := diff_git_branch_pr(g.top, s.forge_kind, ship_run(SHIP_FIND_MS)); state == .Open && len(url) > 0 {
			s.has_open_pr, s.pr_url, s.pr_number = true, url, number
			ship_bind(id, surface, url, number, s.branch)
		}
	}
	g.act = diff_git_derive_actions(s^)
}

@(private = "file")
ship_write_pr :: proc(sb: ^strings.Builder, s: ^Diff_Git_Status) {
	if !s.has_open_pr || len(s.pr_url) == 0 {
		strings.write_string(sb, `,"pullRequest":null`)
		return
	}
	fmt.sbprintf(sb, `,"pullRequest":{{"number":%d,"state":"open","url":`, s.pr_number)
	phone_json_str(sb, s.pr_url)
	strings.write_byte(sb, '}')
}

phone_ship_git :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface) {
	top, ok := ship_top(res, id, surface)
	if !ok do return
	g := ship_look(top)
	ship_find_pr(&g, id, surface)
	s := &g.st
	if s.has_open_pr do ship_serve(id, s.pr_url)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"branch":`)
	phone_json_str(&sb, s.branch)
	phone_row_str(&sb, "head", g.head)
	phone_row_str(&sb, "defaultBranch", g.default_branch)
	phone_row_str(&sb, "forge", FORGE_KIND_WIRE[s.forge_kind])
	fmt.sbprintf(&sb, `,"detached":%v,"isDefault":%v,"remote":%v,"dirty":%d,"staged":%d,"ahead":%d,"actions":[`, s.detached, g.is_default, s.has_remote, s.dirty_count, s.staged_count, s.ahead_upstream)
	n := 0
	for a in ([?]struct {on: bool, name: string}{{g.act.show_commit, "commit"}, {g.act.show_push, "push"}, {g.act.show_open_pr, "openPR"}, {g.act.show_pr_link, "pullRequest"}}) do if a.on {
		fmt.sbprintf(&sb, `%s"%s"`, n > 0 ? "," : "", a.name)
		n += 1
	}
	strings.write_byte(&sb, ']')
	ship_write_pr(&sb, s)
	if g.act.open_pr_uses_url do phone_row_str(&sb, "openURL", s.compare_url)
	if g.act.show_open_pr && !g.act.open_pr_uses_url {
		title, body := ship_fill(top, g.base, s.branch)
		strings.write_string(&sb, `,"fill":{"title":`)
		phone_json_str(&sb, title)
		phone_row_str(&sb, "body", body)
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

// What `gh pr create --fill` would write: one commit's own words, or the branch's name over a list.
ship_fill :: proc(top, base, branch: string) -> (title, body: string) {
	out, ok := cp_git(top, {"log", "--reverse", "-n", "50", "--format=%s%x1f%b%x1e", fmt.tprintf("%s..HEAD", base)})
	if !ok do return
	subjects := make([dynamic]string, 0, 8, context.temp_allocator)
	first_body := ""
	rest := out
	for rec in strings.split_iterator(&rest, "\x1e") {
		cut := strings.index_byte(rec, 0x1f)
		if cut < 0 do continue
		if len(subjects) == 0 do first_body = strings.trim_space(rec[cut + 1:])
		append(&subjects, strings.trim_space(rec[:cut]))
	}
	if len(subjects) == 0 do return
	if len(subjects) == 1 do return subjects[0], phone_clip(first_body, SHIP_BODY_MAX)
	name := branch
	if sl := strings.last_index_byte(name, '/'); sl >= 0 do name = name[sl + 1:]
	name, _ = strings.replace_all(name, "-", " ", context.temp_allocator)
	name, _ = strings.replace_all(name, "_", " ", context.temp_allocator)
	if len(name) > 0 do title = strings.concatenate({strings.to_upper(name[:1], context.temp_allocator), name[1:]}, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	for s, i in subjects do fmt.sbprintf(&sb, "%s- %s", i > 0 ? "\n" : "", s)
	return title, phone_clip(strings.to_string(sb), SHIP_BODY_MAX)
}

// ── Commit, push, open ───────────────────────────────────────────────────────

ship_id_ok :: proc(id: string) -> bool {
	if len(id) < 8 || len(id) > 64 do return false
	for i in 0 ..< len(id) {
		c := id[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_') do return false
	}
	return true
}

ship_text_ok :: proc(s: string, n: int) -> bool {
	return len(s) <= n && strings.index_byte(s, 0) < 0 && utf8.valid_string(s)
}

@(private = "file")
ship_sha_ok :: proc(s: string) -> bool {
	if len(s) != 40 && len(s) != 64 do return false
	for i in 0 ..< len(s) do if !((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f')) do return false
	return true
}

phone_ship_do :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface, what: string) {
	o, ok := phone_body_json(r)
	rid := json_obj_str(o, "id", "")
	if !ok || !ship_id_ok(rid) {
		phone_error(res, 400, "the request needs an id")
		return
	}
	message, title, body := json_obj_str(o, "message", ""), json_obj_str(o, "title", ""), json_obj_str(o, "body", "")
	if what == "commit" && (len(strings.trim_space(message)) == 0 || !ship_text_ok(message, SHIP_MESSAGE_MAX)) {
		phone_error(res, 400, "a commit needs a message of at most 20,000 bytes")
		return
	}
	if what == "pr" && (len(strings.trim_space(title)) == 0 || !ship_text_ok(title, 1000) || strings.index_byte(title, '\n') >= 0 || !ship_text_ok(body, SHIP_BODY_MAX)) {
		phone_error(res, 400, "a pull request needs a title on one line, and a description of at most 60,000 bytes")
		return
	}
	top, tok := ship_top(res, id, surface)
	if !tok do return

	key := fmt.tprintf("%s/ship/%s", id, rid)
	if !phone_once_begin(key) { // done already; the reply was lost
		phone_ok(res, PHONE_ONCE)
		return
	}
	defer phone_once_end(key)
	// One at a time in a checkout: two phones, or two taps with ids of their own.
	lock := fmt.tprintf("ship-repo:%s", phone_clip(top, 400))
	_ = phone_once_begin(lock)
	defer phone_once_end(lock)

	done_commit := fmt.tprintf("%s/c", key)
	committed := what == "commit" && phone_ledger_has(done_commit) // the first try got this far
	g := ship_look(top)
	s := &g.st
	if s.branch != json_obj_str(o, "branch", "") || (!committed && g.head != json_obj_str(o, "head", "")) {
		ship_refuse(res, s.branch == json_obj_str(o, "branch", "") ? "The branch has new commits since this page loaded" : "The session is on another branch now", stale = true)
		return
	}
	push := what == "push" || (what == "commit" && json_obj_bool(o, "push", false))
	if g.is_default && what != "pr" && !json_obj_bool(o, "toDefault", false) {
		phone_error(res, 400, fmt.tprintf("%s is the default branch; confirm it first", len(s.branch) > 0 ? s.branch : "this"))
		return
	}

	if what == "commit" && !committed {
		if (s.staged_count > 0) != json_obj_bool(o, "staged", false) {
			ship_refuse(res, "What is staged changed since this page loaded", stale = true)
			return
		}
		if s.dirty_count == 0 {
			ship_refuse(res, "Nothing to commit", stale = true)
			return
		}
		cok, line, said := diff_git_commit_run(top, message, s.staged_count > 0, ship_run(SHIP_GIT_MS))
		if !cok {
			ship_refuse(res, ship_commit_why(top, line, said), said)
			return
		}
		phone_ledger_add(done_commit)
		committed = true
		// Ahead by one more now: look again, the push needs it.
		g = ship_look(top)
	}
	if push {
		g.act = diff_git_derive_actions(s^)
		if !g.act.show_push {
			why := s.detached ? "There is no branch to push" : !s.has_remote ? "This repository has no remote named origin" : "Nothing to push"
			if !committed || s.detached || !s.has_remote {
				ship_refuse(res, why, stale = !committed, committed = committed)
				return
			}
		} else {
			own := len(s.upstream) == 0 || s.upstream == fmt.tprintf("origin/%s", s.branch)
			pok, line, said := diff_git_push_run(top, s.branch, own, ship_run(SHIP_GIT_MS))
			if !pok {
				ship_refuse(res, ship_push_why(line, said), said, committed = committed)
				return
			}
		}
	}
	url, number := "", 0
	if what == "pr" {
		ship_find_pr(&g, id, surface)
		if s.has_open_pr { // opened on the Mac, by the agent, or by a try whose reply was lost
			url, number = s.pr_url, s.pr_number
		} else {
			mr := s.forge_kind == .GitLab
			if !g.act.show_open_pr || g.act.open_pr_uses_url {
				why := "This branch can't open a pull request right now"
				if !mr && !s.has_gh do why = SHIP_NO_GH
				if mr && !s.has_glab do why = "GitLab CLI (glab) isn't installed on the Mac"
				ship_refuse(res, why, stale = true)
				return
			}
			pok, line, said, u, n := diff_git_open_run(top, s.forge_kind, title, body, ship_run(SHIP_GH_MS))
			if !pok {
				// "a pull request for branch … already exists: <url>"
				if strings.contains(said, "already exists") do u, n = diff_git_extract_pr_url(said)
				if len(u) == 0 {
					ship_refuse(res, ship_forge_why(said, line, mr), said)
					return
				}
			}
			url, number = u, n
			ship_bind(id, surface, url, number, s.branch)
		}
		if len(url) > 0 do ship_serve(id, url)
	} else {
		ship_poll(id, surface) // its checks start over
	}
	phone_ledger_add(key)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ok":true`)
	if len(url) > 0 {
		fmt.sbprintf(&sb, `,"number":%d`, number)
		phone_row_str(&sb, "url", url)
	}
	strings.write_byte(&sb, '}')
	phone_ok(res, strings.to_string(sb))
}

// A hook's first line is seldom its reason: say that a hook stopped it, and show all it printed.
@(private = "file")
ship_commit_why :: proc(top, line, said: string) -> string {
	if strings.contains(said, "nothing to commit") || strings.contains(said, "nothing added to commit") do return "Nothing to commit"
	if strings.contains(said, "index.lock") do return "Another git command is running in this folder. Try again in a moment."
	if strings.contains(said, "tell me who you are") do return "git on the Mac doesn't know your name and email yet"
	if strings.has_prefix(line, "fatal:") || strings.has_prefix(line, "error:") do return line
	for h in ([?]string{"pre-commit", "commit-msg", "prepare-commit-msg"}) {
		p, ok := cp_git(top, {"rev-parse", "--git-path", fmt.tprintf("hooks/%s", h)})
		if !ok do continue
		if !path_abs(p) do p = fmt.tprintf("%s/%s", top, p)
		if os.exists(p) do return fmt.tprintf("The %s hook stopped the commit", h)
	}
	return line
}

// ── The chat's link to it ────────────────────────────────────────────────────

@(private = "file")
Ship_Op :: struct {
	op:  string,
	obj: json.Object,
}

@(private = "file")
ship_op :: proc(op: string, obj: json.Object) {
	q := Ship_Op{op, obj}
	_ = phone_on_main(&q, proc(d: ^Daemon, q: ^Ship_Op) {pr_watch_daemon_op(d, -1, q.op, q.obj)})
}

// As the Mac does when it opens one: the row, the watcher and the chat's header know it at once.
@(private = "file")
ship_bind :: proc(id: string, surface: Phone_Surface, url: string, number: int, branch: string) {
	if surface != .Chat || number <= 0 || len(url) == 0 do return
	o := make(json.Object, 4, context.temp_allocator)
	o["thread_id"], o["pr_url"], o["pr_branch"] = json.String(id), json.String(url), json.String(branch)
	o["pr_number"] = json.Integer(number)
	ship_op("pr_link", o)
}

// Reads its checks, reviews and state again within a couple of seconds.
@(private = "file")
ship_poll :: proc(id: string, surface: Phone_Surface) {
	if surface != .Chat do return
	o := make(json.Object, 1, context.temp_allocator)
	o["thread_id"] = json.String(id)
	ship_op("pr_watch_poll_now", o)
}

// The mark on a session's row.
phone_row_pr :: proc(sb: ^strings.Builder, p: ^Thread_PR_Link) {
	if p.number <= 0 || len(p.url) == 0 do return
	fmt.sbprintf(sb, `,"pr":{{"number":%d,"state":"%s"`, p.number, p.state == .Unknown ? "open" : ship_state(p.state))
	phone_row_str(sb, "url", p.url)
	if p.checks != .None do phone_row_str(sb, "checks", pr_checks_state_wire(p.checks))
	if p.review != .None do phone_row_str(sb, "review", pr_review_state_wire(p.review))
	strings.write_byte(sb, '}')
}

@(private = "file")
ship_state :: proc(s: Pr_State) -> string {
	return strings.to_lower(pr_state_wire(s), context.temp_allocator)
}

// ── The pull request ─────────────────────────────────────────────────────────

// Addresses this Mac named for a session. The phone can only act on one of those.
@(private = "file")
g_ship_served: struct {
	mu:   sync.Mutex,
	keys: [64]u64,
	next: int,
}

@(private = "file")
ship_served_key :: proc(id, url: string) -> u64 {
	h := u64(14695981039346656037)
	for s in ([?]string{id, "\n", url}) do for i in 0 ..< len(s) do h = (h ~ u64(s[i])) * 1099511628211
	return h
}

@(private = "file")
ship_serve :: proc(id, url: string) {
	k := ship_served_key(id, url)
	sync.mutex_guard(&g_ship_served.mu)
	for have in g_ship_served.keys do if have == k do return
	g_ship_served.keys[g_ship_served.next] = k
	g_ship_served.next = (g_ship_served.next + 1) % len(g_ship_served.keys)
}

Ship_Repo :: struct {
	methods:   [dynamic]string, // allowed ways to merge, the viewer's usual one first
	can_write: bool,
}

Ship_PR :: struct {
	gh, url, owner, name: string,
	number:               int,
}

// The pull request the request is about, or an answer that says why there is none.
@(private = "file")
ship_pr :: proc(res: ^Phone_Response, id: string, surface: Phone_Surface, asked: string) -> (p: Ship_PR, ok: bool) {
	url := asked
	l := ship_link(id, surface)
	if len(asked) > 0 {
		if asked != l.url {
			k := ship_served_key(id, asked)
			sync.mutex_guard(&g_ship_served.mu)
			known := false
			for have in g_ship_served.keys do if have == k do known = true
			if !known {
				phone_error(res, 404, "that pull request isn't this session's")
				return
			}
		}
	} else {
		url = l.url
		if len(l.url) == 0 || (l.state != .Open && l.state != .Draft && l.state != .Unknown) {
			if cwd, host := phone_session_dir(id, surface); len(host) == 0 && len(cwd) > 0 {
				if top, tok := cp_git(cwd, {"rev-parse", "--show-toplevel"}); tok {
					g := ship_look(top)
					ship_find_pr(&g, id, surface)
					if g.st.has_open_pr do url = g.st.pr_url
				}
			}
		}
	}
	if len(url) == 0 {
		phone_ok(res, `{"pullRequest":null}`)
		return
	}
	p.owner, p.name, p.number, ok = pr_review_parse_pr_url(url)
	if !ok {
		phone_error(res, 404, "only pull requests on github.com open on the phone")
		return
	}
	p.url = fmt.tprintf("https://github.com/%s/%s/pull/%d", p.owner, p.name, p.number)
	p.gh = workspace_find_bin("gh")
	if len(p.gh) == 0 {
		ship_refuse(res, SHIP_NO_GH)
		return p, false
	}
	ship_serve(id, p.url)
	return p, true
}

// gh gets the whole address and runs outside the checkout, so it can't take the branch for its answer.
@(private = "file")
ship_home :: proc() -> string {
	return os.get_env("HOME", context.temp_allocator)
}

@(private = "file")
ship_gh_json :: proc(argv: []string) -> (o: json.Object, why: string) {
	ok, out, err_txt := ship_exec(ship_home(), argv)
	if !ok do return nil, ship_forge_why(err_txt, len(strings.trim_space(err_txt)) > 0 ? diff_git_first_error_line(err_txt, "") : "gh failed on the Mac")
	v, jerr := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	obj, is_o := v.(json.Object)
	if jerr != .None || !is_o do return nil, "gh's answer couldn't be read"
	return obj, ""
}

@(private = "file")
ship_view :: proc(p: Ship_PR, fields := string(SHIP_PR_FIELDS)) -> (json.Object, string) {
	return ship_gh_json({p.gh, "pr", "view", p.url, "--json", fields})
}

@(private = "file")
ship_repo :: proc(p: Ship_PR) -> (r: Ship_Repo, why: string) {
	o: json.Object
	o, why = ship_gh_json({p.gh, "repo", "view", fmt.tprintf("%s/%s", p.owner, p.name), "--json", "mergeCommitAllowed,squashMergeAllowed,rebaseMergeAllowed,viewerDefaultMergeMethod,viewerPermission"})
	if len(why) > 0 do return
	r.methods = make([dynamic]string, 0, 3, context.temp_allocator)
	usual := strings.to_lower(json_obj_str(o, "viewerDefaultMergeMethod", ""), context.temp_allocator)
	for m in ([?][2]string{{"mergeCommitAllowed", "merge"}, {"squashMergeAllowed", "squash"}, {"rebaseMergeAllowed", "rebase"}}) {
		if !json_obj_bool(o, m[0], false) do continue
		append(&r.methods, m[1])
		if m[1] == usual do r.methods[0], r.methods[len(r.methods) - 1] = r.methods[len(r.methods) - 1], r.methods[0]
	}
	switch strings.to_upper(json_obj_str(o, "viewerPermission", ""), context.temp_allocator) {
	case "ADMIN", "MAINTAIN", "WRITE": r.can_write = true
	}
	return
}

// Who gh is signed in as. A miss is asked again: signing in on the Mac has to count without a restart.
@(private = "file")
ship_viewer :: proc(gh: string) -> string {
	if v := prt_viewer_login(); len(v) > 0 do return v
	ok, out, _ := ship_exec(ship_home(), {gh, "api", "user", "--jq", ".login"}, SHIP_FIND_MS)
	if v := strings.trim_space(out); ok && len(v) > 0 {
		prt_test_set_viewer(v)
		return v
	}
	return ""
}

@(private = "file")
Ship_Check :: struct {
	name, workflow, state, url, at: string,
}

// One line per check: a run that was started again counts once, with its latest result.
@(private = "file")
ship_checks :: proc(o: json.Object) -> []Ship_Check {
	arr, _ := o["statusCheckRollup"].(json.Array)
	out := make([dynamic]Ship_Check, 0, len(arr), context.temp_allocator)
	at := make(map[string]int, len(arr), context.temp_allocator)
	for v in arr {
		c, ok := v.(json.Object)
		if !ok do continue
		one := make(json.Object, 1, context.temp_allocator)
		only := make(json.Array, 1, context.temp_allocator)
		only[0] = v
		one["statusCheckRollup"] = only
		failed, passed, _ := prt_count_checks(one)
		conc := strings.to_upper(json_obj_str(c, "conclusion", ""), context.temp_allocator)
		k := Ship_Check {
			name = json_obj_str(c, "name", json_obj_str(c, "context", "")), workflow = json_obj_str(c, "workflowName", ""),
			url = json_obj_str(c, "detailsUrl", json_obj_str(c, "targetUrl", "")), at = json_obj_str(c, "startedAt", ""),
			state = failed > 0 ? "failed" : conc == "SKIPPED" ? "skipped" : passed > 0 ? "passed" : "running",
		}
		if len(k.name) == 0 do continue
		if !strings.has_prefix(k.url, "https://") do k.url = ""
		id := fmt.tprintf("%s\x1f%s", k.workflow, k.name)
		if i, seen := at[id]; seen {
			if k.at >= out[i].at do out[i] = k
			continue
		}
		at[id] = len(out)
		append(&out, k)
	}
	sorted := make([dynamic]Ship_Check, 0, len(out), context.temp_allocator)
	for want in ([?]string{"failed", "running", "passed", "skipped"}) do for k in out do if k.state == want do append(&sorted, k)
	return sorted[:]
}

phone_ship_pr :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	asked, _ := phone_query(r, "url")
	p, ok := ship_pr(res, id, surface, asked)
	if !ok do return
	viewer := ship_viewer(p.gh)
	o, why := ship_view(p)
	if len(why) > 0 {
		ship_refuse(res, why)
		return
	}
	repo, rwhy := ship_repo(p)
	if len(rwhy) > 0 {
		ship_refuse(res, rwhy)
		return
	}
	state := pr_state_parse(json_obj_str(o, "state", ""), json_obj_bool(o, "isDraft", false))
	author := prt_pr_author_from_json(o)
	low :: proc(s: string) -> string {return strings.to_lower(s, context.temp_allocator)}

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"pullRequest":{{"number":%d`, p.number)
	phone_row_str(&sb, "url", p.url)
	phone_row_str(&sb, "title", json_obj_str(o, "title", ""))
	phone_row_str(&sb, "state", ship_state(state))
	phone_row_str(&sb, "body", phone_clip(json_obj_str(o, "body", ""), 65_536))
	phone_row_str(&sb, "author", author)
	phone_row_str(&sb, "head", json_obj_str(o, "headRefName", ""))
	phone_row_str(&sb, "headOid", json_obj_str(o, "headRefOid", ""))
	phone_row_str(&sb, "base", json_obj_str(o, "baseRefName", ""))
	phone_row_str(&sb, "mergeable", low(json_obj_str(o, "mergeable", "")))
	phone_row_str(&sb, "mergeState", low(json_obj_str(o, "mergeStateStatus", "")))
	phone_row_str(&sb, "review", low(json_obj_str(o, "reviewDecision", "")))
	mine := len(viewer) > 0 && strings.equal_fold(viewer, author)
	fmt.sbprintf(&sb, `,"additions":%d,"deletions":%d,"files":%d,"canMerge":%v,"canReview":%v,"approved":%v,"methods":[`,
		json_obj_int(o, "additions", 0), json_obj_int(o, "deletions", 0), json_obj_int(o, "changedFiles", 0),
		repo.can_write, (state == .Open || state == .Draft) && len(viewer) > 0 && !mine, prt_viewer_approved_from_json(o, viewer))
	for m, i in repo.methods do fmt.sbprintf(&sb, `%s"%s"`, i > 0 ? "," : "", m)

	strings.write_string(&sb, `],"checks":[`)
	checks := ship_checks(o)
	for c, i in checks {
		if i >= SHIP_CHECKS_MAX do break
		strings.write_string(&sb, i > 0 ? `,{"name":` : `{"name":`)
		phone_json_str(&sb, c.name)
		phone_row_str(&sb, "workflow", c.workflow)
		phone_row_str(&sb, "state", c.state)
		phone_row_str(&sb, "url", c.url)
		strings.write_byte(&sb, '}')
	}
	fmt.sbprintf(&sb, `],"checkCount":%d,"reviews":[`, len(checks))
	reviews, _ := o["reviews"].(json.Array)
	n := 0
	#reverse for v in reviews {
		rv, is_o := v.(json.Object)
		body := strings.trim_space(json_obj_str(rv, "body", ""))
		st := low(json_obj_str(rv, "state", ""))
		if !is_o || n >= SHIP_REVIEWS_MAX || st == "pending" || (st == "commented" && len(body) == 0) do continue // its words are in the threads
		strings.write_string(&sb, n > 0 ? `,{"author":` : `{"author":`)
		phone_json_str(&sb, prt_pr_author_from_json(rv))
		phone_row_str(&sb, "state", st)
		phone_row_str(&sb, "body", phone_clip(body, 16_000))
		phone_row_str(&sb, "at", json_obj_str(rv, "submittedAt", ""))
		strings.write_byte(&sb, '}')
		n += 1
	}
	strings.write_string(&sb, "]}}")
	phone_ok(res, strings.to_string(sb))
}

// ── Review threads ───────────────────────────────────────────────────────────

// The last lines of the diff a comment was left on, under a header with their own line numbers.
ship_hunk_tail :: proc(hunk: string, keep: int) -> (tail, plain: string) {
	lines := strings.split_lines(strings.trim_right(hunk, "\r\n"), context.temp_allocator)
	if len(lines) < 2 || !strings.has_prefix(lines[0], "@@ -") do return
	num :: proc(s: string, mark: byte) -> int {
		i := strings.index_byte(s, mark)
		if i < 0 do return 1
		e := i + 1
		for e < len(s) && s[e] >= '0' && s[e] <= '9' do e += 1
		n, _ := strconv.parse_int(s[i + 1:e])
		return n
	}
	old, new := num(lines[0], '-'), num(lines[0][3:], '+')
	body := lines[1:]
	from := max(0, len(body) - max(keep, 1))
	for l in body[:from] {
		if len(l) == 0 || l[0] == ' ' || l[0] == '-' do old += 1
		if len(l) == 0 || l[0] == ' ' || l[0] == '+' do new += 1
	}
	plain = strings.join(body[from:], "\n", context.temp_allocator)
	return fmt.tprintf("@@ -%d +%d @@\n%s", old, new, plain), plain
}

@(private = "file")
ship_threads_of :: proc(p: Ship_PR) -> (threads: [dynamic]Pr_Review_Thread, err: Pr_Review_Err, msg: string) {
	ctx := Pr_Rev_Gh_Ctx{cwd = ship_home(), gh = p.gh}
	return pr_review_fetch_threads_with(p.owner, p.name, p.number, PR_REVIEW_TOTAL_BUDGET, PR_REVIEW_OUTPUT_LIMIT, pr_rev_gh_call, &ctx, context.temp_allocator)
}

@(private = "file")
ship_review_why :: proc(err: Pr_Review_Err, msg: string) -> string {
	#partial switch err {
	case .Not_Installed: return SHIP_NO_GH
	case .Auth: return "GitHub CLI isn't signed in on the Mac. Run gh auth login there."
	case .Network: return "The Mac can't reach GitHub"
	}
	return msg
}

phone_ship_threads :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	asked, _ := phone_query(r, "url")
	p, ok := ship_pr(res, id, surface, asked)
	if !ok do return
	threads, err, msg := ship_threads_of(p)
	if err != .None {
		ship_refuse(res, ship_review_why(err, msg))
		return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threads":[`)
	for &th, i in threads {
		_, from, to, _ := pr_review_thread_anchor(&th)
		span := to > 0 ? int(to - from) + 1 : 1
		shown, _ := ship_hunk_tail(th.hunk, clamp(span + 2, 4, 14))
		_, snippet := ship_hunk_tail(th.hunk, min(span, PR_REVIEW_MAX_SNIPPET_LINES))
		strings.write_string(&sb, i > 0 ? `,{"id":` : `{"id":`)
		phone_json_str(&sb, th.id)
		phone_row_str(&sb, "path", pr_review_norm_path(th.path))
		fmt.sbprintf(&sb, `,"line":%d,"startLine":%d,"outdated":%v,"resolved":%v`, to, from, th.is_outdated, th.is_resolved)
		phone_row_str(&sb, "hunk", phone_clip(shown, 8_000))
		phone_row_str(&sb, "prompt", phone_clip(pr_review_agent_prompt(&th, snippet), 60_000)) // the Mac's own "Fix with agent"
		strings.write_string(&sb, `,"comments":[`)
		for &c, j in th.comments {
			strings.write_string(&sb, j > 0 ? `,{"id":` : `{"id":`)
			phone_json_str(&sb, c.id)
			phone_row_str(&sb, "author", c.author)
			phone_row_str(&sb, "body", phone_clip(c.body, 32_000))
			phone_row_str(&sb, "at", c.created_at)
			fmt.sbprintf(&sb, `,"mine":%v}`, c.viewer_did_author)
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

// ── Reply, resolve, review, merge ────────────────────────────────────────────

@(private = "file")
ship_node_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 200 do return false
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '=' || c == '+' || c == '/') do return false
	}
	return true
}

phone_ship_pr_do :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface, what: string) {
	o, ok := phone_body_json(r)
	url, rid := json_obj_str(o, "url", ""), json_obj_str(o, "id", "")
	if !ok || len(url) == 0 || (what != "resolve" && !ship_id_ok(rid)) {
		phone_error(res, 400, "the request needs an id and a pull request")
		return
	}
	body, thread_id := json_obj_str(o, "body", ""), json_obj_str(o, "thread", "")
	event, method := json_obj_str(o, "event", ""), json_obj_str(o, "method", "")
	head := json_obj_str(o, "head", "")
	bad := ""
	switch what {
	case "reply": if !ship_node_ok(thread_id) || len(strings.trim_space(body)) == 0 do bad = "a reply needs its thread and some words"
	case "resolve": if !ship_node_ok(thread_id) do bad = "which thread?"
	case "review":
		if event != "approve" && event != "request_changes" do bad = "event must be approve or request_changes"
		else if event == "request_changes" && len(strings.trim_space(body)) == 0 do bad = "say what should change"
		else if !ship_sha_ok(head) do bad = "head must be a commit"
	case "merge":
		if method != "merge" && method != "squash" && method != "rebase" do bad = "method must be merge, squash or rebase"
		else if !ship_sha_ok(head) || len(json_obj_str(o, "base", "")) == 0 do bad = "a merge needs the commit and the target branch"
	}
	if !ship_text_ok(body, SHIP_BODY_MAX) do bad = "that text is too long"
	if len(bad) > 0 {
		phone_error(res, 400, bad)
		return
	}
	p, pok := ship_pr(res, id, surface, url)
	if !pok do return

	key := what == "resolve" ? "" : fmt.tprintf("%s/ship/%s", id, rid)
	if !phone_once_begin(key) {
		phone_ok(res, PHONE_ONCE)
		return
	}
	defer phone_once_end(key)
	lock := fmt.tprintf("ship-pr:%s", p.url)
	_ = phone_once_begin(lock)
	defer phone_once_end(lock)

	answer := `{"ok":true}`
	switch what {
	case "reply":
		ctx := Pr_Rev_Gh_Ctx{cwd = ship_home(), gh = p.gh}
		raw, _, err, msg := pr_rev_gh_call(pr_review_build_reply_mutation(thread_id, strings.trim_space(body)), PR_REVIEW_OUTPUT_LIMIT, &ctx, context.temp_allocator)
		if err == .None do _, err, msg = pr_review_parse_reply_resp(raw, context.temp_allocator)
		if err == .Network && ship_reply_landed(p, thread_id, strings.trim_space(body)) do err = .None
		if err != .None {
			ship_refuse(res, ship_review_why(err, msg))
			return
		}
	case "resolve":
		want := json_obj_bool(o, "resolved", true)
		ctx := Pr_Rev_Gh_Ctx{cwd = ship_home(), gh = p.gh}
		raw, _, err, msg := pr_rev_gh_call(pr_review_build_resolve_mutation(thread_id, want), PR_REVIEW_OUTPUT_LIMIT, &ctx, context.temp_allocator)
		if err == .None do _, _, err, msg = pr_review_parse_resolve_resp(raw, want)
		if err != .None {
			ship_refuse(res, ship_review_why(err, msg))
			return
		}
	case "review":
		v, why := ship_view(p, "state,headRefOid")
		if len(why) > 0 {
			ship_refuse(res, why)
			return
		}
		if json_obj_str(v, "headRefOid", "") != head {
			ship_refuse(res, "New commits were pushed since this page loaded. Look again before you review.", stale = true)
			return
		}
		argv := make([dynamic]string, 0, 7, context.temp_allocator)
		append(&argv, p.gh, "pr", "review", p.url, event == "approve" ? "--approve" : "--request-changes")
		if b := strings.trim_space(body); len(b) > 0 do append(&argv, "--body", b)
		if rok, _, said := ship_exec(ship_home(), argv[:]); !rok {
			ship_refuse(res, ship_forge_why(said, diff_git_first_error_line(said, "The review wasn't sent")), said)
			return
		}
	case "merge":
		queued, mok := ship_merge(res, p, method, head, json_obj_str(o, "base", ""))
		if !mok do return
		if queued do answer = `{"ok":true,"queued":true}`
	}
	phone_ledger_add(key)
	ship_poll(id, surface)
	phone_ok(res, answer)
}

// The network dropped: did the reply get there?
@(private = "file")
ship_reply_landed :: proc(p: Ship_PR, thread_id, body: string) -> bool {
	threads, err, _ := ship_threads_of(p)
	if err != .None do return false
	for &th in threads do if th.id == thread_id && len(th.comments) > 0 {
		c := &th.comments[len(th.comments) - 1]
		return c.viewer_did_author && strings.trim_space(c.body) == body
	}
	return false
}

@(private = "file")
ship_merge :: proc(res: ^Phone_Response, p: Ship_PR, method, head, base: string) -> (queued, ok: bool) {
	FIELDS :: "state,isDraft,headRefOid,baseRefName,mergeable,mergeStateStatus"
	v, why := ship_view(p, FIELDS)
	if len(why) > 0 {
		ship_refuse(res, why)
		return
	}
	switch pr_state_parse(json_obj_str(v, "state", ""), json_obj_bool(v, "isDraft", false)) {
	case .Merged: return false, true // a try whose reply was lost, or somebody else
	case .Closed:
		ship_refuse(res, "This pull request is closed", stale = true)
		return
	case .Draft:
		ship_refuse(res, "This pull request is a draft", stale = true)
		return
	case .Open, .Unknown:
	}
	if json_obj_str(v, "headRefOid", "") != head {
		ship_refuse(res, "New commits were pushed since this page loaded. Look again before you merge.", stale = true)
		return
	}
	if b := json_obj_str(v, "baseRefName", ""); b != base {
		ship_refuse(res, fmt.tprintf("It merges into %s now, not %s", b, base), stale = true)
		return
	}
	if strings.equal_fold(json_obj_str(v, "mergeable", ""), "CONFLICTING") {
		ship_refuse(res, fmt.tprintf("It has conflicts with %s", base), stale = true)
		return
	}
	// gh would turn on auto-merge for some of these; nobody asked for that.
	if strings.equal_fold(json_obj_str(v, "mergeStateStatus", ""), "BLOCKED") {
		ship_refuse(res, "GitHub doesn't allow this merge yet: a required check or review is missing", stale = true)
		return
	}
	repo, rwhy := ship_repo(p)
	if len(rwhy) > 0 {
		ship_refuse(res, rwhy)
		return
	}
	allowed := false
	for m in repo.methods do if m == method do allowed = true
	if !allowed {
		ship_refuse(res, "This repository doesn't allow that way to merge", stale = true)
		return
	}
	flag := method == "squash" ? "--squash" : method == "rebase" ? "--rebase" : "--merge"
	mok, _, said := ship_exec(ship_home(), {p.gh, "pr", "merge", p.url, flag, "--match-head-commit", head})
	after, awhy := ship_view(p, FIELDS)
	merged := len(awhy) == 0 && pr_state_parse(json_obj_str(after, "state", "")) == .Merged
	if merged do return false, true
	if mok do return len(awhy) == 0, true // still open: it waits in the branch's merge queue
	if len(awhy) == 0 && json_obj_str(after, "headRefOid", "") != head {
		ship_refuse(res, "New commits were pushed since this page loaded. Look again before you merge.", said, stale = true)
		return
	}
	ship_refuse(res, ship_forge_why(said, diff_git_first_error_line(said, "GitHub didn't merge it")), said)
	return
}
