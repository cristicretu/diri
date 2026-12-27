package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "../sysport/posix"

// ═════════════════════════════════════════════════════════════════════════════
// WORKTREE CLEANUP (docs/worktree-cleanup.md)
//
// Removes the git worktrees Diri made (`~/.diri-odin/worktrees/*`, checkout.odin) once they are
// done with: their pull request merged, their session closed, nothing happened in them for N
// days, or they never changed. Only the folder goes, through `git worktree remove` (no force
// unless the rules allow it and every check passed). Branches stay.
//
// Every worktree gets one plain reason it is kept or was removed; removals are logged to
// ~/.diri-odin/worktree-cleanup.log. The daemon sweeps on a worker thread (worktree_cleanup_daemon.odin);
// this file is the pure part: rules, and judging one worktree.
// ═════════════════════════════════════════════════════════════════════════════

Wtc_Keep_When :: enum u8 {
	Uncommitted,     // any change git status shows, untracked files included
	Any_Local_Files, // ... and files git ignores
	Tracked_Only,    // only changes to tracked files
}

Wtc_Rules :: struct {
	on_merge:   bool, // its pull request merged (exactly this HEAD, or all of it is in the base)
	on_close:   bool, // its session was closed
	unchanged:  bool, // never changed, and its session finished
	after_days: int,  // no activity for this many days; 0 = off
	keep_when:  Wtc_Keep_When,
}

WTC_DEFAULT_RULES :: Wtc_Rules{on_merge = true} // only a merged pull request, by default
WTC_DAY_CHOICES :: [5]int{0, 3, 7, 14, 30}
WTC_GRACE_SECS :: 60 * 60 // a worktree this new may still be waiting for its session
WTC_FINISHED_SECS :: 24 * 60 * 60 // an open session idle this long counts as finished

Wtc_Project_Rules :: struct {
	path:  string,
	rules: Wtc_Rules,
}

Wtc_Config :: struct {
	rules:    Wtc_Rules,
	projects: [dynamic]Wtc_Project_Rules, // per-project overrides, by project folder
}

wtc_rules_off :: proc(r: Wtc_Rules) -> bool {
	return !r.on_merge && !r.on_close && !r.unchanged && r.after_days <= 0
}

wtc_keep_name :: proc(k: Wtc_Keep_When) -> string {
	switch k {
	case .Uncommitted:     return "uncommitted"
	case .Any_Local_Files: return "any_local_files"
	case .Tracked_Only:    return "tracked_only"
	}
	return "uncommitted"
}

wtc_path_key :: proc(p: string) -> string {
	return strings.trim_right(strings.trim_space(p), "/")
}

// The rules for a project folder: its override, else the global ones.
wtc_rules_for :: proc(cfg: ^Wtc_Config, project: string) -> (r: Wtc_Rules, own: bool) {
	key := wtc_path_key(project)
	if len(key) > 0 {
		for &p in cfg.projects do if wtc_path_key(p.path) == key do return p.rules, true
	}
	return cfg.rules, false
}

wtc_config_set :: proc(cfg: ^Wtc_Config, project: string, r: Wtc_Rules) {
	key := wtc_path_key(project)
	if len(key) == 0 {
		cfg.rules = r
		return
	}
	for &p in cfg.projects do if wtc_path_key(p.path) == key {
		p.rules = r
		return
	}
	append(&cfg.projects, Wtc_Project_Rules{path = strings.clone(key), rules = r})
}

// The project goes back to the global rules.
wtc_config_reset :: proc(cfg: ^Wtc_Config, project: string) {
	key := wtc_path_key(project)
	for p, i in cfg.projects do if wtc_path_key(p.path) == key {
		delete(p.path)
		ordered_remove(&cfg.projects, i)
		return
	}
}

wtc_config_destroy :: proc(cfg: ^Wtc_Config) {
	for p in cfg.projects do delete(p.path)
	delete(cfg.projects)
	cfg.projects = {}
}

wtc_config_clone :: proc(cfg: ^Wtc_Config, allocator := context.allocator) -> Wtc_Config {
	out := Wtc_Config{rules = cfg.rules}
	out.projects = make([dynamic]Wtc_Project_Rules, 0, len(cfg.projects), allocator)
	for p in cfg.projects do append(&out.projects, Wtc_Project_Rules{path = strings.clone(p.path, allocator), rules = p.rules})
	return out
}

wtc_rules_write :: proc(sb: ^strings.Builder, r: Wtc_Rules) {
	fmt.sbprintf(sb, `{{"on_merge":%v,"on_close":%v,"unchanged":%v,"after_days":%d,"keep_when":"%s"}}`,
		r.on_merge, r.on_close, r.unchanged, max(0, r.after_days), wtc_keep_name(r.keep_when))
}

// Missing keys keep `base`'s values, so older files and partial updates read safely.
wtc_rules_from_json :: proc(o: json.Object, base: Wtc_Rules) -> Wtc_Rules {
	r := base
	r.on_merge = json_obj_bool(o, "on_merge", r.on_merge)
	r.on_close = json_obj_bool(o, "on_close", r.on_close)
	r.unchanged = json_obj_bool(o, "unchanged", r.unchanged)
	r.after_days = clamp(json_obj_int(o, "after_days", r.after_days), 0, 365)
	switch json_obj_str(o, "keep_when", "") {
	case "uncommitted":     r.keep_when = .Uncommitted
	case "any_local_files": r.keep_when = .Any_Local_Files
	case "tracked_only":    r.keep_when = .Tracked_Only
	}
	return r
}

wtc_config_write :: proc(sb: ^strings.Builder, cfg: ^Wtc_Config) {
	fmt.sbprintf(sb, `{{"version":%d,"rules":`, STORE_VERSION[.Worktree_Cleanup])
	wtc_rules_write(sb, cfg.rules)
	strings.write_string(sb, `,"projects":[`)
	for p, i in cfg.projects {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"path":`)
		json_write_str(sb, p.path)
		strings.write_string(sb, `,"rules":`)
		wtc_rules_write(sb, p.rules)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]}")
}

wtc_config_from_json :: proc(o: json.Object, cfg: ^Wtc_Config) {
	cfg.rules = WTC_DEFAULT_RULES
	if rv, ok := o["rules"].(json.Object); ok do cfg.rules = wtc_rules_from_json(rv, WTC_DEFAULT_RULES)
	if arr, ok := o["projects"].(json.Array); ok {
		for item in arr {
			po := item.(json.Object) or_continue
			path := wtc_path_key(json_obj_str(po, "path", ""))
			if len(path) == 0 do continue
			r := cfg.rules
			if rv, rok := po["rules"].(json.Object); rok do r = wtc_rules_from_json(rv, cfg.rules)
			wtc_config_set(cfg, path, r)
		}
	}
}

wtc_config_parse :: proc(data: string, cfg: ^Wtc_Config) {
	cfg.rules = WTC_DEFAULT_RULES
	if root, _ := store_parse(.Worktree_Cleanup, transmute([]u8)data); root != nil do wtc_config_from_json(root, cfg)
}

// ── One sweep's view of the world ────────────────────────────────────────────

// A session as the sweep sees it: open in the sidebar (or still working after it closed).
Wtc_Session :: struct {
	cwd:       string,
	busy:      string, // why its folder can't go now ("its agent is working"); "" = it can
	ended:     bool,   // a terminal whose program ended
	active_at: i64,
}

Wtc_PR :: struct {
	number:   int,
	head_oid: string,
	base:     string,
	merged:   bool,
}

// Merged pull requests whose head is `branch`, asked from `dir`. ok = false: couldn't ask.
Wtc_PR_Lookup :: #type proc(dir, branch: string) -> (prs: []Wtc_PR, ok: bool)
// Working directories of every process this user runs. ok = false: couldn't look.
Wtc_Cwds_Proc :: #type proc() -> (cwds: []string, ok: bool)

Wtc_Input :: struct {
	roots:          []string, // folders Diri makes worktrees in
	sessions:       []Wtc_Session,
	sessions_known: bool,     // every session is listed (terminals too): "session closed" can be told
	projects:       []string, // project folders
	config:         Wtc_Config,
	now:            i64,
	git:            string,
	pr_lookup:      Wtc_PR_Lookup,
	cwds:           Wtc_Cwds_Proc,
	remove:         bool,     // false: only say what would happen
	log_path:       string,   // each removal gets a line here; "" = none
	stop:           ^bool,    // atomic: the daemon is quitting, start nothing new
}

Wtc_Item :: struct {
	path:    string,
	project: string, // the repository's folder
	branch:  string,
	reason:  string, // why it is kept, or why it was removed
	removed: bool,
	at:      i64,
}

wtc_item_destroy :: proc(it: ^Wtc_Item) {
	delete(it.path)
	delete(it.project)
	delete(it.branch)
	delete(it.reason)
	it^ = {}
}

wtc_inside :: proc(p, dir: string) -> bool {
	a, b := wtc_path_key(p), wtc_path_key(dir)
	if len(a) == 0 || len(b) == 0 do return false
	return a == b || (len(a) > len(b) && strings.has_prefix(a, b) && a[len(b)] == '/')
}

wtc_realpath :: proc(p: string) -> string {
	when ODIN_OS == .Windows {
		return p
	} else {
		buf: [4096]u8
		r := posix.realpath(strings.clone_to_cstring(p, context.temp_allocator), raw_data(buf[:]))
		if r == nil do return p
		return strings.clone(string(r), context.temp_allocator)
	}
}

// Git for Windows writes `C:/x/y` where Diri has `C:\x/y` or `c:/X/y`: the same folder. Elsewhere the
// two compares in wtc_judge are the whole answer.
wtc_same_dir :: proc(a, b: string) -> bool {
	when ODIN_OS == .Windows {
		return win_path_same(a, b)
	} else {
		return false
	}
}

wtc_git :: proc(git, dir: string, args: ..string) -> (out: string, ok: bool, errs: string) {
	cmd := make([dynamic]string, 0, len(args) + 4, context.temp_allocator)
	append(&cmd, git, "--no-optional-locks", "-C", dir)
	append(&cmd, ..args)
	st, so, se, err := proc_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
	if err != nil do return "", false, "git didn't start"
	return string(so), st.exited && st.exit_code == 0, strings.trim_space(string(se))
}

@(private = "file")
wtc_mtime :: proc(path: string) -> i64 {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return 0
	return time.to_unix_seconds(fi.modification_time)
}

@(private = "file")
wtc_files :: proc(n: int) -> string {
	return n == 1 ? "1 file" : fmt.tprintf("%d files", n)
}

// HEAD's reflog only ever names `head` (`worktree add` writes the creation and a reset to it).
wtc_head_never_moved :: proc(reflog, head: string) -> bool {
	rest := reflog
	n := 0
	for line in strings.split_lines_iterator(&rest) {
		if len(line) == 0 do continue
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 2 || f[1] != head do return false
		n += 1
	}
	return n > 0
}

// Entries in `git status --porcelain=v1 -z` (a rename or copy carries its old name after it).
wtc_count_status :: proc(out: string) -> int {
	n := 0
	rest := out
	skip := false
	for rec in strings.split_iterator(&rest, "\x00") {
		if len(rec) == 0 do continue
		if skip {
			skip = false
			continue
		}
		n += 1
		if len(rec) >= 2 && (rec[0] == 'R' || rec[0] == 'C' || rec[1] == 'R' || rec[1] == 'C') do skip = true
	}
	return n
}

// A gh `pr list --json number,headRefOid,baseRefName,state` answer.
wtc_parse_prs :: proc(js: string, allocator := context.temp_allocator) -> []Wtc_PR {
	v, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return nil
	arr, ok := v.(json.Array)
	if !ok do return nil
	out := make([dynamic]Wtc_PR, 0, len(arr), allocator)
	for item in arr {
		o := item.(json.Object) or_continue
		n := json_obj_int(o, "number", 0)
		oid := json_obj_str(o, "headRefOid", "")
		if n <= 0 || len(oid) < 7 do continue
		append(&out, Wtc_PR{
			number = n,
			head_oid = strings.clone(oid, allocator),
			base = strings.clone(json_obj_str(o, "baseRefName", ""), allocator),
			merged = pr_state_parse(json_obj_str(o, "state", "")) == .Merged,
		})
	}
	return out[:]
}

// A glab `mr list --output json` answer for merged merge requests.
wtc_parse_glab_mrs :: proc(js: string, allocator := context.temp_allocator) -> []Wtc_PR {
	v, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return nil
	arr, ok := v.(json.Array)
	if !ok do return nil
	out := make([dynamic]Wtc_PR, 0, len(arr), allocator)
	for item in arr {
		o := item.(json.Object) or_continue
		n := json_obj_int(o, "iid", 0)
		oid := json_obj_str(o, "sha", "")
		if len(oid) < 7 {
			if dr, dok := o["diff_refs"].(json.Object); dok {
				oid = json_obj_str(dr, "head_sha", "")
			}
		}
		if n <= 0 || len(oid) < 7 do continue
		st_raw := strings.to_lower(json_obj_str(o, "state", ""), context.temp_allocator)
		append(&out, Wtc_PR{
			number   = n,
			head_oid = strings.clone(oid, allocator),
			base     = strings.clone(json_obj_str(o, "target_branch", ""), allocator),
			merged   = st_raw == "merged",
		})
	}
	return out[:]
}

// The real lookup: gh (GitHub) or glab (GitLab), from the worktree, for merged PRs/MRs on `branch`.
wtc_gh_lookup :: proc(dir, branch: string) -> ([]Wtc_PR, bool) {
	git := workspace_find_bin("git")
	fk := Forge_Kind.Unknown
	if len(git) > 0 {
		if orig, ok, _ := wtc_git(git, dir, "remote", "get-url", "origin"); ok {
			if rem, rok := forge_parse_remote(orig, context.temp_allocator); rok do fk = rem.kind
		}
	}
	if fk == .GitLab {
		glab := workspace_find_bin("glab")
		if len(glab) == 0 do return nil, false
		st, so, _, err := proc_exec(os.Process_Desc{
			working_dir = dir,
			command = {glab, "mr", "list", "--source-branch", branch, "--merged", "--per-page", "5", "--output", "json"},
		}, context.temp_allocator)
		if err != nil || !st.exited || st.exit_code != 0 do return nil, false
		return wtc_parse_glab_mrs(string(so)), true
	}
	if fk == .Bitbucket do return nil, false
	gh := workspace_find_bin("gh")
	if len(gh) == 0 do return nil, false
	st, so, _, err := proc_exec(os.Process_Desc{
		working_dir = dir,
		command = {gh, "pr", "list", "--head", branch, "--state", "merged", "--limit", "5", "--json", "number,headRefOid,baseRefName,state"},
	}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return nil, false
	return wtc_parse_prs(string(so)), true
}

// The sweep's state shared by every worktree in it.
Wtc_Sweep :: struct {
	in_:      ^Wtc_Input,
	cwds:     []string,
	cwds_ok:  bool,
	cwds_got: bool,
}

@(private = "file")
wtc_open_program :: proc(s: ^Wtc_Sweep, path, real: string) -> (open: bool, known: bool) {
	if !s.cwds_got {
		s.cwds_got = true
		if s.in_.cwds != nil do s.cwds, s.cwds_ok = s.in_.cwds()
	}
	if !s.cwds_ok do return false, false
	for c in s.cwds do if wtc_inside(c, path) || wtc_inside(c, real) do return true, true
	return false, true
}

// The merged pull request that holds exactly this worktree's work: its head is HEAD, or its head
// is in HEAD and HEAD is in the base it merged into. The branch name alone proves nothing.
wtc_merged_pr :: proc(git, dir, head: string, prs: []Wtc_PR) -> (exact: int, later: int) {
	for p in prs {
		if !p.merged do continue
		if p.head_oid == head do return p.number, 0
		if len(p.base) > 0 && checkout_is_safe_branch_name(p.base) {
			_, has_pr, _ := wtc_git(git, dir, "merge-base", "--is-ancestor", p.head_oid, "HEAD")
			_, in_base, _ := wtc_git(git, dir, "merge-base", "--is-ancestor", "HEAD", fmt.tprintf("refs/remotes/origin/%s", p.base))
			if has_pr && in_base do return p.number, 0
		}
		if later == 0 do later = p.number
	}
	return 0, later
}

// One worktree: removed (when `in_.remove`), or kept, with the reason. Strings in the temp allocator.
wtc_judge :: proc(s: ^Wtc_Sweep, path: string) -> (it: Wtc_Item) {
	in_ := s.in_
	git := in_.git
	it.path = path
	it.at = in_.now

	// Only a linked worktree, never a link to one or a main checkout.
	if fi, err := os.lstat(path, context.temp_allocator); err != nil || fi.type == .Symlink {
		it.reason = err != nil ? "it's gone" : "it's a link, not a folder"
		return
	}
	if fi, err := os.lstat(fmt.tprintf("%s/.git", path), context.temp_allocator); err != nil || fi.type != .Regular {
		it.reason = err == nil && fi.type == .Directory ? "it's a main checkout" : "it isn't a git worktree"
		return
	}
	admin, common, ok := checkout_resolve_git_dirs(path, context.temp_allocator)
	if !ok || admin == common || !strings.contains(admin, "/worktrees/") {
		it.reason = "it isn't a git worktree"
		return
	}
	// git's own record must point back here (a copied folder points at someone else's)
	back, _ := os.read_entire_file_from_path(fmt.tprintf("%s/gitdir", admin), context.temp_allocator)
	real := wtc_realpath(path)
	back_dir := strings.trim_suffix(strings.trim_space(string(back)), "/.git")
	if len(back) == 0 || (wtc_path_key(back_dir) != wtc_path_key(path) && wtc_realpath(back_dir) != real && !wtc_same_dir(back_dir, path)) {
		it.reason = "git doesn't list it as a worktree"
		return
	}
	repo := strings.has_suffix(common, "/.git") ? common[:len(common) - len("/.git")] : common
	it.project = repo
	if !os.exists(repo) {
		it.reason = "its repository is gone"
		return
	}
	if hraw, herr := os.read_entire_file_from_path(fmt.tprintf("%s/HEAD", admin), context.temp_allocator); herr == nil {
		hl := strings.trim_space(string(hraw))
		if strings.has_prefix(hl, "ref: refs/heads/") do it.branch = hl[len("ref: refs/heads/"):]
	}

	rules, _ := wtc_rules_for(&in_.config, repo)
	if wtc_rules_off(rules) {
		it.reason = "cleanup is off"
		return
	}
	if os.exists(fmt.tprintf("%s/locked", admin)) {
		it.reason = "it's locked"
		return
	}
	for p in in_.projects {
		if wtc_inside(p, path) || wtc_inside(p, real) {
			it.reason = "a project folder is inside it"
			return
		}
	}
	made := wtc_mtime(fmt.tprintf("%s/gitdir", admin))
	if made > 0 && in_.now - made < WTC_GRACE_SECS {
		it.reason = "made less than an hour ago"
		return
	}

	// Sessions working in it
	using_n, ended_n := 0, 0
	activity := made
	for &ss in in_.sessions {
		if !wtc_inside(ss.cwd, path) && !wtc_inside(ss.cwd, real) do continue
		if len(ss.busy) > 0 {
			it.reason = ss.busy
			return
		}
		using_n += 1
		if ss.ended do ended_n += 1
		activity = max(activity, ss.active_at)
	}
	if using_n > 1 {
		it.reason = fmt.tprintf("%d sessions use it", using_n)
		return
	}
	for f in ([?]string{"logs/HEAD", "HEAD", "index"}) do activity = max(activity, wtc_mtime(fmt.tprintf("%s/%s", admin, f)))
	activity = max(activity, wtc_mtime(path))
	idle_days := activity > 0 ? int((in_.now - activity) / 86400) : 0

	head_out, head_ok, _ := wtc_git(git, path, "rev-parse", "--verify", "HEAD")
	head := strings.trim_space(head_out)
	if !head_ok || len(head) < 7 {
		it.reason = "git couldn't read it"
		return
	}

	// What would remove it
	trigger := ""
	merged, merged_later := 0, 0
	pr_asked := false
	ask_prs :: proc(s: ^Wtc_Sweep, it: ^Wtc_Item, path, head: string, merged, later: ^int) {
		if len(it.branch) == 0 || s.in_.pr_lookup == nil do return
		prs, ok := s.in_.pr_lookup(path, it.branch)
		if !ok do return
		merged^, later^ = wtc_merged_pr(s.in_.git, path, head, prs)
	}
	if rules.on_close && in_.sessions_known && using_n == 0 do trigger = "its session was closed"
	if len(trigger) == 0 && rules.after_days > 0 && idle_days >= rules.after_days {
		trigger = fmt.tprintf("inactive for %d days", idle_days)
	}
	if len(trigger) == 0 && rules.unchanged {
		finished := using_n == 0 || ended_n == using_n || in_.now - activity >= WTC_FINISHED_SECS
		reflog, _ := os.read_entire_file_from_path(fmt.tprintf("%s/logs/HEAD", admin), context.temp_allocator)
		if finished && wtc_head_never_moved(string(reflog), head) {
			st, sok, _ := wtc_git(git, path, "status", "--porcelain=v1", "-z", "--ignore-submodules=none", "--untracked-files=all")
			if sok && wtc_count_status(st) == 0 do trigger = "it never changed"
		}
	}
	if len(trigger) == 0 && rules.on_merge { // last: it asks the host
		ask_prs(s, &it, path, head, &merged, &merged_later)
		pr_asked = true
		if merged > 0 do trigger = fmt.tprintf("pull request #%d merged", merged)
	}
	if len(trigger) == 0 {
		switch {
		case merged_later > 0:
			it.reason = fmt.tprintf("it has commits after pull request #%d merged", merged_later)
		case rules.after_days > 0:
			it.reason = fmt.tprintf("inactive for %d of %d days", idle_days, rules.after_days)
		case using_n > 0:
			it.reason = "its session is open"
		case rules.on_merge:
			it.reason = "its pull request hasn't merged"
		case:
			it.reason = "no rule applies yet"
		}
		return
	}

	// What keeps it anyway
	if open, known := wtc_open_program(s, path, real); !known {
		it.reason = "can't check for open terminals"
		return
	} else if open {
		it.reason = "a terminal or program is open in it"
		return
	}
	untracked := rules.keep_when == .Tracked_Only ? "--untracked-files=no" : "--untracked-files=all"
	st, sok, _ := wtc_git(git, path, "status", "--porcelain=v1", "-z", "--ignore-submodules=none", untracked)
	if !sok {
		it.reason = "git couldn't read its changes"
		return
	}
	if n := wtc_count_status(st); n > 0 {
		it.reason = fmt.tprintf("uncommitted changes (%s)", wtc_files(n))
		return
	}
	if rules.keep_when == .Any_Local_Files {
		ign, iok, _ := wtc_git(git, path, "ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z")
		if !iok {
			it.reason = "git couldn't read its changes"
			return
		}
		if first := strings.trim_right(strings.split_n(ign, "\x00", 2, context.temp_allocator)[0], "/"); len(first) > 0 {
			it.reason = fmt.tprintf("local files git ignores (%s)", first)
			return
		}
	}
	// Commits only this branch has. A pull request that merged exactly them keeps them on the host.
	// (--exclude applies to the --branches after it, and names a branch without refs/heads/)
	excl := len(it.branch) > 0 ? fmt.tprintf("--exclude=%s", it.branch) : "--exclude=diri-no-branch/*"
	cnt_out, cok, _ := wtc_git(git, path, "rev-list", "--count", "HEAD", "--not", excl, "--branches", "--remotes")
	if !cok {
		it.reason = "git couldn't read its commits"
		return
	}
	if cnt, _ := strconv.parse_int(strings.trim_space(cnt_out)); cnt > 0 {
		if !pr_asked do ask_prs(s, &it, path, head, &merged, &merged_later)
		if merged == 0 {
			it.reason = cnt == 1 ? "1 commit isn't on a remote or another branch" : fmt.tprintf("%d commits aren't on a remote or another branch", cnt)
			return
		}
	}

	if !in_.remove || (in_.stop != nil && sync.atomic_load(in_.stop)) {
		it.reason = fmt.tprintf("to remove: %s", trigger)
		return
	}
	// Checks passed: git removes it. Force only clears untracked files the rules let go.
	_, rok, rerr := wtc_git(git, repo, "worktree", "remove", path)
	if !rok && rules.keep_when == .Tracked_Only {
		_, rok, rerr = wtc_git(git, repo, "worktree", "remove", "--force", path)
	}
	if !rok {
		line := rerr
		if i := strings.index_byte(line, '\n'); i >= 0 do line = line[:i]
		line = strings.trim_prefix(line, "fatal: ")
		it.reason = len(line) > 0 ? fmt.tprintf("git didn't remove it: %s", line) : "git didn't remove it"
		return
	}
	// No `git worktree prune` after: remove already forgot this one, and prune would also forget any
	// other worktree whose folder is away for now (a drive that isn't plugged in), for good.
	it.removed = true
	it.reason = trigger
	wtc_log(in_.log_path, it)
	return
}

// One line per removal: when, which folder and branch, why.
wtc_log :: proc(path: string, it: Wtc_Item) {
	if len(path) == 0 do return
	f, err := os.open(path, {.Write, .Create, .Append}, {.Read_User, .Write_User})
	if err != nil do return
	defer os.close(f)
	line := fmt.tprintf("%d removed %s (branch %s, repository %s): %s\n", it.at, it.path, len(it.branch) > 0 ? it.branch : "none", it.project, it.reason)
	_, _ = os.write(f, transmute([]u8)line)
}

// Every worktree under the roots, judged. Items and their strings in `allocator`.
wtc_sweep :: proc(in_: ^Wtc_Input, allocator := context.allocator) -> [dynamic]Wtc_Item {
	out := make([dynamic]Wtc_Item, 0, 16, allocator)
	s := Wtc_Sweep{in_ = in_}
	seen := make(map[string]bool, 16, context.temp_allocator)
	for root in in_.roots {
		r := wtc_path_key(root)
		if len(r) == 0 || seen[r] do continue
		seen[r] = true
		fis, err := os.read_all_directory_by_path(r, context.temp_allocator)
		if err != nil do continue
		for fi in fis {
			if in_.stop != nil && sync.atomic_load(in_.stop) do break
			if len(fi.name) == 0 || fi.name[0] == '.' do continue
			if lfi, lerr := os.lstat(fi.fullpath, context.temp_allocator); lerr != nil || (lfi.type != .Directory && lfi.type != .Symlink) do continue
			it := wtc_judge(&s, fmt.tprintf("%s/%s", r, fi.name))
			append(&out, Wtc_Item{
				path = strings.clone(it.path, allocator),
				project = strings.clone(it.project, allocator),
				branch = strings.clone(it.branch, allocator),
				reason = strings.clone(it.reason, allocator),
				removed = it.removed,
				at = it.at,
			})
		}
	}
	return out
}

// ── Process working directories ──────────────────────────────────────────────

wtc_process_cwds :: proc() -> ([]string, bool) {
	when ODIN_OS == .Darwin {
		return wtc_process_cwds_darwin()
	} else when ODIN_OS == .Linux {
		fis, err := os.read_all_directory_by_path("/proc", context.temp_allocator)
		if err != nil do return nil, false
		out := make([dynamic]string, 0, 256, context.temp_allocator)
		for fi in fis {
			if len(fi.name) == 0 || fi.name[0] < '0' || fi.name[0] > '9' do continue
			if c, lerr := os.read_link(fmt.tprintf("/proc/%s/cwd", fi.name), context.temp_allocator); lerr == nil && len(c) > 0 do append(&out, c)
		}
		return out[:], true
	} else {
		return nil, false
	}
}
