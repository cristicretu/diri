package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Worktree cleanup against scratch git repositories: a bare "origin", a clone of it as the
// project, and worktrees in a scratch worktrees folder. Pull requests and open programs are fakes.

// Per test thread: tests run side by side.
@(private = "file", thread_local)
g_wtc_t_prs: []Wtc_PR
@(private = "file", thread_local)
g_wtc_t_cwds: []string
@(private = "file", thread_local)
g_wtc_t_cwds_ok: bool

@(private = "file")
wtc_t_lookup :: proc(dir, branch: string) -> ([]Wtc_PR, bool) {return g_wtc_t_prs, true}
@(private = "file")
wtc_t_cwds :: proc() -> ([]string, bool) {return g_wtc_t_cwds, g_wtc_t_cwds_ok}

// The defaults plus "when its session closes", which most cases below exercise.
@(private = "file")
WTC_T_RULES :: Wtc_Rules{on_merge = true, on_close = true}

@(private = "file")
Wtc_T :: struct {
	base, origin, repo, root: string,
	git:  string,
	seq:  int,
}

@(private = "file")
tg :: proc(t: ^testing.T, dir: string, args: ..string) -> string {
	cmd := make([dynamic]string, 0, len(args) + 12, context.temp_allocator)
	append(&cmd, "git", "-C", dir, "-c", "user.name=Diri Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main")
	append(&cmd, ..args)
	st, so, se, err := proc_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
	ok := err == nil && st.exited && st.exit_code == 0
	testing.expectf(t, ok, "git %v failed: %s", args, string(se))
	return strings.trim_space(string(so))
}

@(private = "file")
wtc_t_setup :: proc(t: ^testing.T, name: string) -> (w: Wtc_T) {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	w.base = wtc_realpath(fmt.tprintf("%s", tmp))
	when ODIN_OS == .Windows do w.base = win_path_long(w.base) // as git writes it, so its output can be read back
	w.base = fmt.tprintf("%s/diri-wtc-%s-%d", w.base, name, time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(w.base)
	w.origin = fmt.tprintf("%s/origin.git", w.base)
	w.repo = fmt.tprintf("%s/repo", w.base)
	w.root = fmt.tprintf("%s/worktrees", w.base)
	_ = os.make_directory_all(w.root)
	w.git = workspace_find_bin("git")
	tg(t, w.base, "init", "--bare", "-b", "main", w.origin)
	tg(t, w.base, "clone", "-q", w.origin, w.repo)
	_ = os.write_entire_file(fmt.tprintf("%s/README", w.repo), transmute([]u8)string("hello\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.gitignore", w.repo), transmute([]u8)string("build/\n"))
	tg(t, w.repo, "add", "-A")
	tg(t, w.repo, "commit", "-q", "-m", "first")
	tg(t, w.repo, "push", "-q", "origin", "main")
	return
}

@(private = "file")
wtc_t_add :: proc(t: ^testing.T, w: ^Wtc_T) -> (path, branch: string) {
	w.seq += 1
	branch = fmt.tprintf("diri/test-%d", w.seq)
	path = fmt.tprintf("%s/repo-%d", w.root, w.seq)
	tg(t, w.repo, "worktree", "add", "-q", "-b", branch, path, "main")
	return
}

@(private = "file")
wtc_t_commit :: proc(t: ^testing.T, path, file: string) -> string {
	_ = os.write_entire_file(fmt.tprintf("%s/%s", path, file), transmute([]u8)file)
	tg(t, path, "add", "-A")
	tg(t, path, "commit", "-q", "-m", file)
	return tg(t, path, "rev-parse", "HEAD")
}

@(private = "file")
wtc_t_input :: proc(w: ^Wtc_T, rules: Wtc_Rules, sessions: []Wtc_Session = nil) -> Wtc_Input {
	g_wtc_t_prs = nil
	g_wtc_t_cwds = nil
	g_wtc_t_cwds_ok = true
	roots := make([]string, 1, context.temp_allocator)
	roots[0] = w.root
	projects := make([]string, 1, context.temp_allocator)
	projects[0] = w.repo
	return Wtc_Input{
		roots = roots,
		sessions = sessions,
		sessions_known = true,
		projects = projects,
		config = Wtc_Config{rules = rules},
		now = diri_now_unix() + 2 * 60 * 60, // past the first hour's grace
		git = w.git,
		pr_lookup = wtc_t_lookup,
		cwds = wtc_t_cwds,
		remove = true,
	}
}

// The verdict for one worktree path.
@(private = "file")
wtc_t_judge :: proc(in_: ^Wtc_Input, path: string) -> Wtc_Item {
	s := Wtc_Sweep{in_ = in_}
	return wtc_judge(&s, path)
}

@(private = "file")
wtc_t_branch_exists :: proc(w: ^Wtc_T, branch: string) -> bool {
	st, _, _, err := proc_exec(os.Process_Desc{command = {"git", "-C", w.repo, "rev-parse", "--verify", "-q", fmt.tprintf("refs/heads/%s", branch)}}, context.temp_allocator)
	return err == nil && st.exited && st.exit_code == 0
}

@(test)
test_wtc_closed_session_removes_folder_keeps_branch :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "closed")
	defer os.remove_all(w.base)
	path, branch := wtc_t_add(t, &w)
	in_ := wtc_t_input(&w, WTC_T_RULES)
	in_.log_path = fmt.tprintf("%s/cleanup.log", w.base)
	it := wtc_t_judge(&in_, path)
	testing.expect(t, it.removed, it.reason)
	testing.expect_value(t, it.reason, "its session was closed")
	logged, _ := os.read_entire_file_from_path(in_.log_path, context.temp_allocator)
	testing.expect(t, strings.contains(string(logged), fmt.tprintf("removed %s (branch %s, repository %s): its session was closed", path, branch, w.repo)), string(logged))
	testing.expect_value(t, it.branch, branch)
	testing.expect(t, !os.exists(path), "the folder is gone")
	testing.expect(t, wtc_t_branch_exists(&w, branch), "the branch stays")
	testing.expect(t, !strings.contains(tg(t, w.repo, "worktree", "list", "--porcelain"), path), "git no longer lists it")
	testing.expect(t, os.exists(w.repo), "the main checkout stays")
}

@(test)
test_wtc_keeps_uncommitted_and_ignored_files :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "dirty")
	defer os.remove_all(w.base)

	// Untracked file: kept by default, removed (with force) when only tracked changes count.
	p1, _ := wtc_t_add(t, &w)
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", p1), transmute([]u8)string("x"))
	in_ := wtc_t_input(&w, WTC_T_RULES)
	it := wtc_t_judge(&in_, p1)
	testing.expect(t, !it.removed)
	testing.expect_value(t, it.reason, "uncommitted changes (1 file)")
	loose := WTC_T_RULES
	loose.keep_when = .Tracked_Only
	in2 := wtc_t_input(&w, loose)
	it = wtc_t_judge(&in2, p1)
	testing.expect(t, it.removed, it.reason)
	testing.expect(t, !os.exists(p1))

	// Tracked change: kept even with the loose rule.
	p2, _ := wtc_t_add(t, &w)
	_ = os.write_entire_file(fmt.tprintf("%s/README", p2), transmute([]u8)string("changed\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.gitignore", p2), transmute([]u8)string("changed\n"))
	it = wtc_t_judge(&in2, p2)
	testing.expect_value(t, it.reason, "uncommitted changes (2 files)")
	testing.expect(t, os.exists(p2))

	// Ignored files: only the strict rule keeps them.
	p3, _ := wtc_t_add(t, &w)
	_ = os.make_directory(fmt.tprintf("%s/build", p3))
	_ = os.write_entire_file(fmt.tprintf("%s/build/out.bin", p3), transmute([]u8)string("x"))
	strict := WTC_T_RULES
	strict.keep_when = .Any_Local_Files
	in3 := wtc_t_input(&w, strict)
	it = wtc_t_judge(&in3, p3)
	testing.expect_value(t, it.reason, "local files git ignores (build)")
	testing.expect(t, os.exists(p3))
	in4 := wtc_t_input(&w, WTC_T_RULES)
	it = wtc_t_judge(&in4, p3)
	testing.expect(t, it.removed, it.reason)
}

@(test)
test_wtc_unpushed_commits_and_exact_merge :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "merge")
	defer os.remove_all(w.base)
	merge_only := Wtc_Rules{on_merge = true}

	// A commit nowhere else: kept, even when its session closed.
	p1, b1 := wtc_t_add(t, &w)
	head1 := wtc_t_commit(t, p1, "a.txt")
	in_ := wtc_t_input(&w, WTC_T_RULES)
	it := wtc_t_judge(&in_, p1)
	testing.expect_value(t, it.reason, "1 commit isn't on a remote or another branch")
	testing.expect(t, os.exists(p1))

	// A merged PR with this branch's name but another head: not this work.
	in2 := wtc_t_input(&w, merge_only)
	g_wtc_t_prs = []Wtc_PR{{number = 7, head_oid = "0123456789abcdef0123456789abcdef01234567", base = "main", merged = true}}
	it = wtc_t_judge(&in2, p1)
	testing.expect(t, !it.removed)
	testing.expect_value(t, it.reason, "it has commits after pull request #7 merged")

	// An open (not merged) PR: nothing.
	g_wtc_t_prs = []Wtc_PR{{number = 8, head_oid = head1, base = "main", merged = false}}
	it = wtc_t_judge(&in2, p1)
	testing.expect_value(t, it.reason, "its pull request hasn't merged")

	// The merged PR's head is exactly HEAD: removed, its unpushed commit is on the host.
	g_wtc_t_prs = []Wtc_PR{{number = 9, head_oid = head1, base = "main", merged = true}}
	it = wtc_t_judge(&in2, p1)
	testing.expect(t, it.removed, it.reason)
	testing.expect_value(t, it.reason, "pull request #9 merged")
	testing.expect(t, wtc_t_branch_exists(&w, b1), "the branch stays")

	// Squash/rebase case: HEAD moved past the PR head, and all of it is in origin/main.
	p2, _ := wtc_t_add(t, &w)
	pr_head := wtc_t_commit(t, p2, "b.txt")
	_ = wtc_t_commit(t, p2, "c.txt")
	tg(t, p2, "push", "-q", "origin", "HEAD:main")
	tg(t, w.repo, "fetch", "-q", "origin")
	g_wtc_t_prs = []Wtc_PR{{number = 10, head_oid = pr_head, base = "main", merged = true}}
	it = wtc_t_judge(&in2, p2)
	testing.expect(t, it.removed, it.reason)
	testing.expect_value(t, it.reason, "pull request #10 merged")

	// HEAD moved past the PR head and the new commit isn't in the base: kept.
	p3, _ := wtc_t_add(t, &w)
	h3 := wtc_t_commit(t, p3, "d.txt")
	tg(t, p3, "push", "-q", "origin", fmt.tprintf("HEAD:refs/heads/pr-%d", w.seq))
	_ = wtc_t_commit(t, p3, "e.txt")
	g_wtc_t_prs = []Wtc_PR{{number = 11, head_oid = h3, base = "main", merged = true}}
	it = wtc_t_judge(&in2, p3)
	testing.expect_value(t, it.reason, "it has commits after pull request #11 merged")
	testing.expect(t, os.exists(p3))
}

@(test)
test_wtc_sessions_and_open_programs :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "sessions")
	defer os.remove_all(w.base)
	p, _ := wtc_t_add(t, &w)

	busy := []Wtc_Session{{cwd = fmt.tprintf("%s/src", p), busy = "its agent is working"}}
	in_ := wtc_t_input(&w, WTC_T_RULES, busy)
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "its agent is working")

	two := []Wtc_Session{{cwd = p}, {cwd = p}}
	in_ = wtc_t_input(&w, WTC_T_RULES, two)
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "2 sessions use it")

	one := []Wtc_Session{{cwd = p, active_at = diri_now_unix()}}
	in_ = wtc_t_input(&w, WTC_T_RULES, one)
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "its session is open")

	// Unknown terminals: "session closed" can't be told.
	in_ = wtc_t_input(&w, WTC_T_RULES)
	in_.sessions_known = false
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "its pull request hasn't merged")

	in_ = wtc_t_input(&w, WTC_T_RULES)
	g_wtc_t_cwds = []string{"/", fmt.tprintf("%s/deep/dir", p)}
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "a terminal or program is open in it")
	g_wtc_t_cwds = []string{fmt.tprintf("%s-other", p)} // a sibling folder with the same prefix
	in_.remove = false
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "to remove: its session was closed")
	g_wtc_t_cwds_ok = false
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "can't check for open terminals")
	testing.expect(t, os.exists(p), "nothing removed")
}

@(test)
test_wtc_never_touches_what_it_shouldnt :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "guards")
	defer os.remove_all(w.base)
	in_ := wtc_t_input(&w, WTC_T_RULES)

	// A main checkout dropped into the folder
	main_co := fmt.tprintf("%s/clone", w.root)
	tg(t, w.base, "clone", "-q", w.origin, main_co)
	testing.expect_value(t, wtc_t_judge(&in_, main_co).reason, "it's a main checkout")

	// A link to a worktree
	p, _ := wtc_t_add(t, &w)
	link := fmt.tprintf("%s/link", w.root)
	_ = os.symlink(p, link)
	testing.expect_value(t, wtc_t_judge(&in_, link).reason, "it's a link, not a folder")

	// A project folder inside it
	projects := []string{w.repo, fmt.tprintf("%s/sub", p)}
	in_.projects = projects
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "a project folder is inside it")
	in_.projects = projects[:1]

	// Locked
	tg(t, w.repo, "worktree", "lock", p)
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "it's locked")
	tg(t, w.repo, "worktree", "unlock", p)

	// Just made
	in_.now = diri_now_unix()
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "made less than an hour ago")

	// Rules off, globally and for this project only
	in_ = wtc_t_input(&w, Wtc_Rules{})
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "cleanup is off")
	per := wtc_t_input(&w, WTC_T_RULES)
	wtc_config_set(&per.config, w.repo, Wtc_Rules{})
	defer wtc_config_destroy(&per.config)
	testing.expect_value(t, wtc_t_judge(&per, p).reason, "cleanup is off")

	// The sweep lists every folder and removes only what it may
	in_ = wtc_t_input(&w, WTC_T_RULES)
	items := wtc_sweep(&in_, context.temp_allocator)
	removed := 0
	for it in items do if it.removed do removed += 1
	testing.expect_value(t, len(items), 3)
	testing.expect_value(t, removed, 1)
	_, lerr := os.lstat(link, context.temp_allocator)
	testing.expect(t, os.exists(main_co) && os.exists(w.repo) && lerr == nil, "only the worktree went")
}

@(test)
test_wtc_inactive_and_unchanged :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "idle")
	defer os.remove_all(w.base)
	p, _ := wtc_t_add(t, &w)
	open := []Wtc_Session{{cwd = p, active_at = diri_now_unix()}}

	days := Wtc_Rules{after_days = 3}
	in_ := wtc_t_input(&w, days, open)
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "inactive for 0 of 3 days")
	in_.now = diri_now_unix() + 5 * 86400
	testing.expect_value(t, wtc_t_judge(&in_, p).reason, "inactive for 5 days")
	testing.expect(t, !os.exists(p))

	// Never changed, its terminal ended: removed. Changed (a commit): not this rule.
	p2, _ := wtc_t_add(t, &w)
	ended := []Wtc_Session{{cwd = p2, ended = true, active_at = diri_now_unix()}}
	in2 := wtc_t_input(&w, Wtc_Rules{unchanged = true}, ended)
	in2.remove = false
	testing.expect_value(t, wtc_t_judge(&in2, p2).reason, "to remove: it never changed")
	_ = os.write_entire_file(fmt.tprintf("%s/new.txt", p2), transmute([]u8)string("x"))
	testing.expect_value(t, wtc_t_judge(&in2, p2).reason, "its session is open")
	_ = os.remove(fmt.tprintf("%s/new.txt", p2))
	_ = wtc_t_commit(t, p2, "f.txt")
	testing.expect_value(t, wtc_t_judge(&in2, p2).reason, "its session is open")
	live := []Wtc_Session{{cwd = p2, active_at = diri_now_unix()}}
	in3 := wtc_t_input(&w, Wtc_Rules{unchanged = true}, live)
	p3, _ := wtc_t_add(t, &w)
	live[0].cwd = p3
	testing.expect_value(t, wtc_t_judge(&in3, p3).reason, "its session is open") // still in use today
}

@(test)
test_wtc_config_and_parsers :: proc(t: ^testing.T) {
	cfg: Wtc_Config
	wtc_config_parse(`{"version":1,"rules":{"on_merge":false,"after_days":7,"keep_when":"any_local_files"},"projects":[{"path":"/p/a/","rules":{"on_close":true}}]}`, &cfg)
	defer wtc_config_destroy(&cfg)
	testing.expect(t, !cfg.rules.on_merge && !cfg.rules.on_close, "missing keys keep the defaults")
	testing.expect_value(t, cfg.rules.after_days, 7)
	testing.expect_value(t, cfg.rules.keep_when, Wtc_Keep_When.Any_Local_Files)
	r, own := wtc_rules_for(&cfg, "/p/a")
	testing.expect(t, own && r.on_close && r.after_days == 7, "a project override starts from the global rules")
	_, own = wtc_rules_for(&cfg, "/p/b")
	testing.expect(t, !own)

	sb := strings.builder_make(context.temp_allocator)
	wtc_config_write(&sb, &cfg)
	back: Wtc_Config
	wtc_config_parse(strings.to_string(sb), &back)
	defer wtc_config_destroy(&back)
	testing.expect_value(t, back.rules, cfg.rules)
	testing.expect_value(t, len(back.projects), 1)
	wtc_config_reset(&back, "/p/a")
	testing.expect_value(t, len(back.projects), 0)

	def: Wtc_Config
	wtc_config_parse("not json", &def)
	testing.expect_value(t, def.rules, WTC_DEFAULT_RULES)

	testing.expect_value(t, wtc_count_status("R  new\x00old\x00 M a\x00?? b\x00"), 3)
	testing.expect_value(t, wtc_count_status(""), 0)
	prs := wtc_parse_prs(`[{"number":12,"headRefOid":"abcdef1234567","baseRefName":"main","state":"MERGED"},{"number":0}]`)
	testing.expect_value(t, len(prs), 1)
	testing.expect(t, prs[0].merged && prs[0].number == 12 && prs[0].base == "main")
	testing.expect(t, wtc_head_never_moved("000 abc A <a> 1 +0\nabc abc A <a> 2 +0\treset: moving to HEAD\n", "abc"))
	testing.expect(t, !wtc_head_never_moved("000 abc A <a> 1 +0\nabc def A <a> 2 +0\tcommit: x\n", "def"))
	testing.expect(t, !wtc_head_never_moved("", "abc"))
	testing.expect(t, wtc_inside("/a/b/c", "/a/b") && wtc_inside("/a/b/", "/a/b") && !wtc_inside("/a/bc", "/a/b"))
}

@(test)
test_wtc_daemon_sessions_say_why_busy :: proc(t: ^testing.T) {
	d: Daemon
	defer delete(d.state.threads)
	append(&d.state.threads, Store_Thread{id = "a", cwd = "/w/a", running = true})
	append(&d.state.threads, Store_Thread{id = "b", cwd = "/w/b", updated_at = 42})
	append(&d.state.threads, Store_Thread{id = "c", cwd = "/w/c", tool_approvals = make([dynamic]Tool_Approval, 1, context.temp_allocator)})
	append(&d.state.threads, Store_Thread{id = "d"}) // no folder of its own
	sessions, _ := wtc_daemon_sessions(&d, context.temp_allocator)
	testing.expect(t, len(sessions) >= 3)
	testing.expect_value(t, sessions[0].busy, "its agent is working")
	testing.expect_value(t, sessions[1].busy, "")
	testing.expect_value(t, sessions[1].active_at, 42)
	testing.expect_value(t, sessions[2].busy, "its agent is waiting for an approval")
}

@(test)
test_wtc_defaults_wait_for_the_merge :: proc(t: ^testing.T) {
	def := WTC_DEFAULT_RULES
	testing.expect(t, def.on_merge && !def.on_close && !def.unchanged && def.after_days == 0 && def.keep_when == .Uncommitted)
	w := wtc_t_setup(t, "defaults")
	defer os.remove_all(w.base)
	p, _ := wtc_t_add(t, &w)
	in_ := wtc_t_input(&w, WTC_DEFAULT_RULES) // no session uses it: closed
	it := wtc_t_judge(&in_, p)
	testing.expect(t, !it.removed)
	testing.expect_value(t, it.reason, "its pull request hasn't merged")
	testing.expect(t, os.exists(p))
}

// A worktree of the same repository on a drive that isn't plugged in: removing another one leaves
// git's record of it alone, so it works again when the drive is back.
@(test)
test_wtc_removal_keeps_a_worktree_that_is_away :: proc(t: ^testing.T) {
	w := wtc_t_setup(t, "away")
	defer os.remove_all(w.base)
	away := fmt.tprintf("%s/external/repo-mine", w.base)
	unplugged := fmt.tprintf("%s/unplugged", w.base)
	tg(t, w.repo, "worktree", "add", "-q", "-b", "mine", away, "main")
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", away), transmute([]u8)string("not committed yet\n"))
	testing.expect(t, os.rename(fmt.tprintf("%s/external", w.base), unplugged) == nil, "unplug")

	path, _ := wtc_t_add(t, &w)
	in_ := wtc_t_input(&w, WTC_T_RULES)
	it := wtc_t_judge(&in_, path)
	testing.expect(t, it.removed, it.reason)

	testing.expect(t, os.rename(unplugged, fmt.tprintf("%s/external", w.base)) == nil, "plug back in")
	testing.expect_value(t, tg(t, away, "status", "--porcelain"), "?? notes.txt")
	testing.expect(t, strings.contains(tg(t, w.repo, "worktree", "list", "--porcelain"), away), "git still lists it")
}
