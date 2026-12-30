package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "base:runtime"

// Git actions and pull requests from the phone (phone_ship.odin), against a local bare repository
// and scripts/fake_gh.py. No account, network or real gh: only this folder's bin is searched.

when ODIN_OS != .Windows {

@(private = "file")
Ship_T :: struct {
	t:                        ^testing.T,
	dir, origin, repo, state: string,
	d:                        Daemon,
	pump:                     ^Test_Daemon_Pump,
	old:                      [2]string,
	home:                     string,
}

@(private = "file")
SHIP_SID :: "t-ship"

@(private = "file")
sg :: proc(w: ^Ship_T, dir: string, args: ..string) -> string {
	cmd := make([dynamic]string, 0, len(args) + 3, context.temp_allocator)
	append(&cmd, "/usr/bin/git", "-C", dir)
	append(&cmd, ..args)
	st, so, se, err := proc_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
	testing.expectf(w.t, err == nil && st.exited && st.exit_code == 0, "git %v: %s", args, string(se))
	return strings.trim_space(string(so))
}

@(private = "file")
ship_put :: proc(dir, name, text: string, mode := os.Permissions{.Read_User, .Write_User}) {
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, name), transmute([]u8)text, mode)
}

// A repository on `branch`, made from origin/main and tracking it, as a worktree of Diri's is.
@(private = "file")
ship_up :: proc(w: ^Ship_T, t: ^testing.T, name: string, branch := "feat/retry", gh := true) {
	w.t = t
	tmp := wtc_realpath(strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"))
	w.dir = fmt.aprintf("%s/ps-%s-%d", tmp, name, time.to_unix_nanoseconds(time.now()) % 1_000_000_000)
	w.origin, w.repo, w.state = fmt.aprintf("%s/origin.git", w.dir), fmt.aprintf("%s/repo", w.dir), fmt.aprintf("%s/gh.json", w.dir)
	_ = os.make_directory_all(fmt.tprintf("%s/bin", w.dir))
	_ = os.make_directory_all(w.repo)
	if gh {
		script := fmt.tprintf("#!/bin/sh\nexec /usr/bin/python3 '%s/../scripts/fake_gh.py' '%s' \"$@\"\n", #directory, w.state)
		ship_put(w.dir, "bin/gh", script, {.Read_User, .Write_User, .Execute_User})
	}
	ship_put(w.dir, "gh.json", fmt.tprintf(`{{"signed_in":true,"viewer":"dock","origin":"%s","prs":[],"repo":{{"mergeCommitAllowed":false,"squashMergeAllowed":true,"rebaseMergeAllowed":true,"viewerDefaultMergeMethod":"SQUASH","viewerPermission":"WRITE"}}}}`, w.origin))
	sg(w, w.dir, "init", "-q", "--bare", "-b", "main", w.origin)
	sg(w, w.repo, "init", "-q", "-b", "main")
	for kv in ([?][2]string{{"user.name", "Diri Test"}, {"user.email", "test@example.com"}, {"commit.gpgsign", "false"}, {"remote.origin.url", "https://github.com/acme/harbor.git"}, {"remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"}, {fmt.tprintf("url.%s.pushInsteadOf", w.origin), "https://github.com/acme/harbor.git"}}) do sg(w, w.repo, "config", kv[0], kv[1])
	ship_put(w.repo, "a.txt", "one\n")
	sg(w, w.repo, "add", ".")
	sg(w, w.repo, "commit", "-qm", "first")
	sg(w, w.repo, "push", "-q", "-u", "origin", "main")
	if branch != "main" do sg(w, w.repo, "checkout", "-q", "-b", branch, "--track", "origin/main")

	g_shell_env_test_home, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir = w.dir, true, "", true
	if gh {
		g_shell_env_test_own_path = fmt.aprintf("%s/bin:/usr/bin:/bin", w.dir)
	} else { // a Linux machine can have the real gh in /usr/bin, next to git
		for name in ([?]string{"git", "sh"}) {
			for d in ([?]string{"/usr/bin", "/bin"}) {
				if from := fmt.tprintf("%s/%s", d, name); os.exists(from) {
					testing.expect(t, os.symlink(from, fmt.tprintf("%s/bin/%s", w.dir, name)) == nil)
					break
				}
			}
		}
		g_shell_env_test_own_path = fmt.aprintf("%s/bin", w.dir)
	}
	w.home = test_home_save()
	os.set_env("HOME", w.dir)
	g_phone_data_dir = w.dir
	prt_test_set_viewer("", false)
	w.d.state_path = fmt.aprintf("%s/state.json", w.dir)
	append(&w.d.state.threads, Store_Thread{id = strings.clone(SHIP_SID), title = strings.clone("Retry"), model_id = strings.clone(DEFAULT_MODEL_ID), cwd = strings.clone(w.repo), group_idx = -1})
	w.pump = test_pump_start(&w.d)
}

@(private = "file")
ship_down :: proc(w: ^Ship_T) {
	test_pump_stop(w.pump)
	store_state_destroy(&w.d.state)
	g_phone_data_dir = ""
	phone_files_reset()
	test_home_restore(w.home)
	prt_test_set_viewer("", false)
	for k in g_phone.ledger do delete(k)
	delete(g_phone.ledger)
	g_phone.ledger = nil
	delete(g_shell_env_test_own_path)
	g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir = "", "", false, "", false
	os.remove_all(w.dir)
	delete(w.d.state_path)
	delete(w.dir); delete(w.origin); delete(w.repo); delete(w.state)
}

@(private = "file")
ship_call :: proc(w: ^Ship_T, method, path: string, body := "", want := 200, loc := #caller_location) -> json.Object {
	res := phone_test_dispatch(method, fmt.tprintf("/api/session/%s/%s", SHIP_SID, path), body)
	testing.expectf(w.t, res.status == want, "%s %s: %d %s", method, path, res.status, string(res.body[:]), loc = loc)
	v, err := json.parse(res.body[:], allocator = context.temp_allocator)
	testing.expect(w.t, err == .None, loc = loc)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
ship_has :: proc(o: json.Object, action: string) -> bool {
	arr, _ := o["actions"].(json.Array)
	for a in arr do if s, ok := a.(json.String); ok && string(s) == action do return true
	return false
}

// What the phone would send now: the branch and commit it was shown.
@(private = "file")
ship_seen :: proc(o: json.Object, id, more: string) -> string {
	return fmt.tprintf(`{{"id":"%s","branch":"%s","head":"%s"%s}}`, id, json_obj_str(o, "branch", ""), json_obj_str(o, "head", ""), more)
}

@(private = "file")
ship_count :: proc(w: ^Ship_T, dir, rev: string) -> string {return sg(w, dir, "rev-list", "--count", rev)}

@(private = "file")
ship_gh :: proc(w: ^Ship_T) -> json.Object {
	b, _ := os.read_entire_file_from_path(w.state, context.temp_allocator)
	v, _ := json.parse(b, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
ship_gh_edit :: proc(w: ^Ship_T, code: string) {
	st, _, se, err := proc_exec(os.Process_Desc{command = {"/usr/bin/python3", "-c", fmt.tprintf("import json,sys\nS=json.load(open(sys.argv[1]))\n%s\njson.dump(S,open(sys.argv[1],'w'))", code), w.state}}, context.temp_allocator)
	testing.expectf(w.t, err == nil && st.exit_code == 0, "%s", string(se))
}

@(private = "file")
ship_ran :: proc(w: ^Ship_T, what: string) -> (n: int) {
	log, _ := ship_gh(w)["log"].(json.Array)
	for e in log {
		a, _ := e.(json.Array)
		sb := strings.builder_make(context.temp_allocator)
		for x in a do if s, ok := x.(json.String); ok do fmt.sbprintf(&sb, "%s ", string(s))
		if strings.has_prefix(strings.to_string(sb), what) do n += 1
	}
	return
}

@(test)
test_phone_ship_commit_push_open :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "flow")
	defer ship_down(&w)

	o := ship_call(&w, "GET", "git")
	testing.expect_value(t, json_obj_str(o, "branch", ""), "feat/retry")
	testing.expect_value(t, json_obj_str(o, "defaultBranch", ""), "main")
	testing.expect_value(t, json_obj_bool(o, "isDefault", true), false)
	testing.expect_value(t, len(o["actions"].(json.Array)), 0) // nothing applies: no buttons

	ship_put(w.repo, "a.txt", "two\n")
	ship_put(w.repo, "new.txt", "new\n")
	o = ship_call(&w, "GET", "git")
	testing.expect(t, ship_has(o, "commit") && !ship_has(o, "push") && !ship_has(o, "openPR"))
	testing.expect_value(t, json_obj_int(o, "dirty", 0), 2)

	// Tapped twice, and sent again after a lost reply: one commit.
	req := ship_seen(o, "commit-0001", `,"message":"-m sends $(whoami) as written\n\nWith a body.","staged":false`)
	ship_call(&w, "POST", "git/commit", req)
	again := ship_call(&w, "POST", "git/commit", req)
	testing.expect(t, json_obj_bool(again, "once", false))
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "2")
	testing.expect_value(t, sg(&w, w.repo, "log", "-1", "--format=%s"), "-m sends $(whoami) as written")
	// The same page with an id of its own is out of date.
	stale := ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0002", `,"message":"x","staged":false`), 409)
	testing.expect(t, json_obj_bool(stale, "stale", false))

	// It tracked origin/main; its own branch goes up, and main doesn't move.
	o = ship_call(&w, "GET", "git")
	testing.expect(t, ship_has(o, "push") && !ship_has(o, "commit") && !ship_has(o, "openPR"))
	ship_call(&w, "POST", "git/push", ship_seen(o, "push-00001", ""))
	testing.expect_value(t, sg(&w, w.origin, "rev-parse", "feat/retry"), json_obj_str(o, "head", ""))
	testing.expect_value(t, ship_count(&w, w.origin, "main"), "1")

	// Pushed without an upstream of its own (as `git push origin HEAD` does): nothing more to push.
	sg(&w, w.repo, "branch", "--set-upstream-to=origin/main")
	o = ship_call(&w, "GET", "git")
	testing.expect(t, ship_has(o, "openPR") && !ship_has(o, "push"))
	fill, _ := o["fill"].(json.Object)
	testing.expect_value(t, json_obj_str(fill, "title", ""), "-m sends $(whoami) as written")
	testing.expect_value(t, json_obj_str(fill, "body", ""), "With a body.")

	// GitHub opened it, but the answer was lost on the way to the Mac, then on the way to the phone.
	ship_gh_edit(&w, "S['fail']={'pr create':'after'}")
	req = ship_seen(o, "open-00001", `,"title":"--title of it","body":"Why."`)
	lost := ship_call(&w, "POST", "git/pr", req, 409)
	testing.expect_value(t, json_obj_str(lost, "error", ""), "The Mac can't reach GitHub")
	opened := ship_call(&w, "POST", "git/pr", req)
	testing.expect_value(t, json_obj_str(opened, "url", ""), "https://github.com/acme/harbor/pull/42")
	testing.expect(t, json_obj_bool(ship_call(&w, "POST", "git/pr", req), "once", false))
	prs := ship_gh(&w)["prs"].(json.Array)
	testing.expect_value(t, len(prs), 1)
	testing.expect_value(t, json_obj_str(prs[0].(json.Object), "title", ""), "--title of it")
	o = ship_call(&w, "GET", "git")
	testing.expect(t, ship_has(o, "pullRequest") && !ship_has(o, "openPR"))

	// The chat's row knows it.
	link := &w.d.state.threads[0].pr
	testing.expect_value(t, link.number, 42)
	testing.expect_value(t, link.branch, "feat/retry")
	sb := strings.builder_make(context.temp_allocator)
	link.checks = .Failing
	phone_row_pr(&sb, link)
	testing.expect_value(t, strings.to_string(sb), `,"pr":{"number":42,"state":"open","url":"https://github.com/acme/harbor/pull/42","checks":"failing"}`)
}

@(test)
test_phone_ship_commit_at_the_same_moment :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "twice")
	defer ship_down(&w)
	ship_put(w.repo, "a.txt", "two\n")
	ship_put(w.repo, ".git/hooks/pre-commit", "#!/bin/sh\nsleep 0.4\n", {.Read_User, .Write_User, .Execute_User})
	o := ship_call(&w, "GET", "git")
	req := strings.clone(ship_seen(o, "commit-0001", `,"message":"once","staged":false,"push":true`))
	defer delete(req)
	Two :: struct {
		req, path: string,
		status:    [2]int,
		ctx:       runtime.Context,
		env:       [2]string,
	}
	two := Two{req = req, ctx = context, env = {g_shell_env_test_home, g_shell_env_test_own_path}}
	ths: [2]^thread.Thread
	for i in 0 ..< 2 do ths[i] = thread.create_and_start_with_poly_data2(&two, i, proc(w: ^Two, i: int) {
		context = runtime.default_context()
		context.allocator = w.ctx.allocator // what the daemon's loop hands over is freed here
		g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_no_sysdir = w.env[0], w.env[1], true, true
		w.status[i] = phone_test_dispatch("POST", "/api/session/" + SHIP_SID + "/git/commit", w.req).status
		free_all(context.temp_allocator)
	})
	for th in ths {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, two.status, [2]int{200, 200})
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "2")
	testing.expect_value(t, ship_count(&w, w.origin, "feat/retry"), "2")
}

@(test)
test_phone_ship_hook_and_staged :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "hook")
	defer ship_down(&w)
	ship_put(w.repo, "a.txt", "two\n")
	ship_put(w.repo, "b.txt", "b\n")
	ship_put(w.repo, ".git/hooks/pre-commit", "#!/bin/sh\necho 'Running checks'\necho 'src/a.ts: missing semicolon' >&2\necho 'see https://me:hunter2@ci.example/1' >&2\nexit 1\n", {.Read_User, .Write_User, .Execute_User})
	o := ship_call(&w, "GET", "git")
	no := ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"x","staged":false,"push":true`), 409)
	testing.expect_value(t, json_obj_str(no, "error", ""), "The pre-commit hook stopped the commit")
	said := json_obj_str(no, "detail", "")
	testing.expect(t, strings.contains(said, "missing semicolon") && strings.contains(said, "https://ci.example/1") && !strings.contains(said, "hunter2"), said)
	testing.expect(t, !json_obj_bool(no, "stale", true) && !json_obj_bool(no, "committed", true))
	// Nothing was staged before, so nothing is now: the next commit takes the fix too.
	testing.expect_value(t, sg(&w, w.repo, "diff", "--cached", "--name-only"), "")

	// The same id works once the hook lets it through.
	_ = os.remove(fmt.tprintf("%s/.git/hooks/pre-commit", w.repo))
	sg(&w, w.repo, "add", "b.txt")
	o = ship_call(&w, "GET", "git")
	testing.expect_value(t, json_obj_int(o, "staged", 0), 1)
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"x","staged":false`), 409) // the phone said "all of it"
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"only b","staged":true`))
	testing.expect_value(t, sg(&w, w.repo, "show", "--format=", "--name-only", "HEAD"), "b.txt")
}

@(test)
test_phone_ship_rejected_push_keeps_the_commit :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "reject")
	defer ship_down(&w)
	// Somebody else's commit sits on the same branch there.
	sg(&w, w.repo, "commit", "-q", "--allow-empty", "-m", "theirs")
	sg(&w, w.repo, "push", "-q", "origin", "HEAD:refs/heads/feat/retry")
	sg(&w, w.repo, "reset", "-q", "--hard", "HEAD~1")
	sg(&w, w.repo, "update-ref", "-d", "refs/remotes/origin/feat/retry")
	ship_put(w.repo, "a.txt", "two\n")
	o := ship_call(&w, "GET", "git")
	req := ship_seen(o, "commit-0001", `,"message":"mine","staged":false,"push":true`)
	no := ship_call(&w, "POST", "git/commit", req, 409)
	testing.expect(t, json_obj_bool(no, "committed", false))
	testing.expect(t, strings.has_prefix(json_obj_str(no, "error", ""), "The remote has commits this branch doesn't."), json_obj_str(no, "error", ""))
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "2")
	// Sent again: only the push is tried again.
	ship_call(&w, "POST", "git/commit", req, 409)
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "2")
	sg(&w, w.origin, "update-ref", "-d", "refs/heads/feat/retry")
	ship_call(&w, "POST", "git/commit", req)
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "2")
	testing.expect_value(t, sg(&w, w.origin, "rev-parse", "feat/retry"), sg(&w, w.repo, "rev-parse", "HEAD"))
}

@(test)
test_phone_ship_default_branch_asks :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "main", branch = "main")
	defer ship_down(&w)
	ship_put(w.repo, "a.txt", "two\n")
	o := ship_call(&w, "GET", "git")
	testing.expect(t, json_obj_bool(o, "isDefault", false))
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"x","staged":false`), 400)
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "1")
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"x","staged":false,"toDefault":true`))
	o = ship_call(&w, "GET", "git")
	testing.expect(t, ship_has(o, "push") && !ship_has(o, "openPR"))
	ship_call(&w, "POST", "git/push", ship_seen(o, "push-00001", ""), 400)
	ship_call(&w, "POST", "git/push", ship_seen(o, "push-00001", `,"toDefault":true`))
	testing.expect_value(t, ship_count(&w, w.origin, "main"), "2")
}

@(test)
test_phone_ship_without_gh :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "nogh", gh = false)
	defer ship_down(&w)
	sg(&w, w.repo, "commit", "-q", "--allow-empty", "-m", "work")
	sg(&w, w.repo, "push", "-q", "-u", "origin", "feat/retry")
	o := ship_call(&w, "GET", "git") // as on the Mac: GitHub's own page
	testing.expect(t, ship_has(o, "openPR"))
	testing.expect(t, strings.has_prefix(json_obj_str(o, "openURL", ""), "https://github.com/acme/harbor/compare/"), json_obj_str(o, "openURL", ""))
	no := ship_call(&w, "POST", "git/pr", ship_seen(o, "open-00001", `,"title":"x"`), 409)
	testing.expect_value(t, json_obj_str(no, "error", ""), "GitHub CLI (gh) isn't installed on the Mac")
	_ = pr_link_bind(&w.d.state.threads[0].pr, 7, "https://github.com/acme/harbor/pull/7", "feat/retry")
	no = ship_call(&w, "GET", "pr", want = 409)
	testing.expect_value(t, json_obj_str(no, "error", ""), "GitHub CLI (gh) isn't installed on the Mac")
}

@(test)
test_phone_ship_signed_out_and_gitlab :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "out")
	defer ship_down(&w)
	sg(&w, w.repo, "commit", "-q", "--allow-empty", "-m", "work")
	sg(&w, w.repo, "push", "-q", "-u", "origin", "feat/retry")
	ship_gh_edit(&w, "S['signed_in']=False")
	o := ship_call(&w, "GET", "git")
	no := ship_call(&w, "POST", "git/pr", ship_seen(o, "open-00001", `,"title":"x"`), 409)
	testing.expect_value(t, json_obj_str(no, "error", ""), "GitHub CLI isn't signed in on the Mac. Run gh auth login there.")

	// GitLab opens its merge request with glab.
	sg(&w, w.repo, "config", "remote.origin.url", "https://gitlab.com/acme/harbor.git")
	ship_put(w.dir, "bin/glab", fmt.tprintf("#!/bin/sh\necho \"$@\" >> '%s/glab.log'\n[ \"$2\" = view ] && exit 1\necho 'https://gitlab.com/acme/harbor/-/merge_requests/9'\n", w.dir), {.Read_User, .Write_User, .Execute_User})
	o = ship_call(&w, "GET", "git")
	testing.expect_value(t, json_obj_str(o, "forge", ""), "gitlab")
	mr := ship_call(&w, "POST", "git/pr", ship_seen(o, "open-00002", `,"title":"Retry","body":"Why"`))
	testing.expect_value(t, json_obj_int(mr, "number", 0), 9)
	log, _ := os.read_entire_file_from_path(fmt.tprintf("%s/glab.log", w.dir), context.temp_allocator)
	testing.expect(t, strings.contains(string(log), "mr create --title Retry --description Why --yes"), string(log))
	ship_call(&w, "GET", "pr?url=https%3A%2F%2Fgitlab.com%2Facme%2Fharbor%2F-%2Fmerge_requests%2F9", want = 404)
}

@(private = "file")
SHIP_PR_EDIT :: `S['prs']=[{"number":42,"url":"https://github.com/acme/harbor/pull/42","title":"Retry in the client","body":"Why","state":"OPEN","isDraft":False,"author":{"login":"someone"},"headRefName":"feat/retry","baseRefName":"main","mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","reviewDecision":"REVIEW_REQUIRED","statusCheckRollup":[{"name":"test","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-30T09:00:00Z","detailsUrl":"https://github.com/x/1"},{"name":"test","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-12-30T09:30:00Z","detailsUrl":"https://github.com/x/2"},{"name":"lint","workflowName":"CI","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-12-30T09:00:00Z","detailsUrl":"javascript:alert(1)"},{"context":"deploy","state":"PENDING"}],"latestReviews":[],"reviews":[{"author":{"login":"ana"},"state":"COMMENTED","body":"","submittedAt":""},{"author":{"login":"ana"},"state":"CHANGES_REQUESTED","body":"Not yet","submittedAt":"2026-12-30T09:00:00Z"}],"additions":3,"deletions":1,"changedFiles":2,"threads":[{"id":"PRRT_1","path":"src/a.ts","line":12,"startLine":11,"hunk":"@@ -8,6 +8,7 @@ fn\n a\n b\n-c\n+d\n+e","comments":[{"id":"c1","body":"Why e?","createdAt":"2026-12-30T09:00:00Z","author":{"login":"ana"},"viewerDidAuthor":False,"replyTo":None}]}]}]`

@(test)
test_phone_ship_pull_request_page :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "page")
	defer ship_down(&w)
	none := ship_call(&w, "GET", "pr")
	_, some := none["pullRequest"].(json.Object)
	testing.expect(t, !some)
	sg(&w, w.repo, "commit", "-q", "--allow-empty", "-m", "work")
	sg(&w, w.repo, "push", "-q", "-u", "origin", "feat/retry")
	head := sg(&w, w.repo, "rev-parse", "HEAD")
	ship_gh_edit(&w, SHIP_PR_EDIT)

	URL :: `"url":"https://github.com/acme/harbor/pull/42"`
	// Not one this Mac named: refused before gh hears of it.
	ship_call(&w, "POST", "pr/merge", fmt.tprintf(`{{"id":"merge-0000","url":"https://github.com/acme/other/pull/1","method":"squash","head":"%s","base":"main"}}`, head), 404)

	o := ship_call(&w, "GET", "pr")
	p, _ := o["pullRequest"].(json.Object)
	testing.expect_value(t, json_obj_int(p, "number", 0), 42)
	testing.expect_value(t, json_obj_str(p, "headOid", ""), head)
	testing.expect_value(t, json_obj_str(p, "base", ""), "main")
	testing.expect(t, json_obj_bool(p, "canMerge", false) && json_obj_bool(p, "canReview", false))
	methods, _ := p["methods"].(json.Array)
	testing.expect_value(t, len(methods), 2)
	testing.expect_value(t, methods[0].(json.String), "squash")
	checks, _ := p["checks"].(json.Array) // the second run of "test" stands; what failed comes first
	testing.expect_value(t, len(checks), 3)
	for want, i in ([3][3]string{{"lint", "failed", ""}, {"deploy", "running", ""}, {"test", "passed", "https://github.com/x/2"}}) {
		c := checks[i].(json.Object)
		testing.expect_value(t, [3]string{json_obj_str(c, "name", ""), json_obj_str(c, "state", ""), json_obj_str(c, "url", "")}, want)
	}
	reviews, _ := p["reviews"].(json.Array)
	testing.expect_value(t, len(reviews), 1)

	o = ship_call(&w, "GET", "pr/threads?url=https://github.com/acme/harbor/pull/42")
	th := o["threads"].(json.Array)[0].(json.Object)
	testing.expect_value(t, json_obj_str(th, "hunk", ""), "@@ -9 +9 @@\n b\n-c\n+d\n+e")
	testing.expect_value(t, json_obj_str(th, "prompt", ""), "Address this pull request review thread:\n\nsrc/a.ts:11-12\n> +d\n> +e\n\n@ana: Why e?\n")

	// A reply that got there although gh lost the connection is not written again.
	ship_gh_edit(&w, "S['fail']={'graphql reply':'after'}")
	reply := `{"id":"reply-0001",` + URL + `,"thread":"PRRT_1","body":"Because \"d\""}`
	ship_call(&w, "POST", "pr/reply", reply)
	ship_call(&w, "POST", "pr/reply", reply)
	testing.expect_value(t, ship_ran(&w, "graphql reply"), 1)
	ship_call(&w, "POST", "pr/resolve", `{` + URL + `,"thread":"PRRT_1","resolved":true}`)
	o = ship_call(&w, "GET", "pr/threads?url=https://github.com/acme/harbor/pull/42")
	th = o["threads"].(json.Array)[0].(json.Object)
	testing.expect(t, json_obj_bool(th, "resolved", false))
	testing.expect_value(t, len(th["comments"].(json.Array)), 2)
	ship_call(&w, "POST", "pr/resolve", `{` + URL + `,"thread":"--x y","resolved":true}`, 400)

	ship_call(&w, "POST", "pr/review", fmt.tprintf(`{{"id":"review-001",%s,"event":"request_changes","head":"%s","body":" "}}`, URL, head), 400)
	ship_call(&w, "POST", "pr/review", fmt.tprintf(`{{"id":"review-001",%s,"event":"approve","head":"%s"}}`, URL, head))
	p, _ = ship_call(&w, "GET", "pr")["pullRequest"].(json.Object)
	testing.expect(t, json_obj_bool(p, "approved", false))
}

@(test)
test_phone_ship_merge :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "merge")
	defer ship_down(&w)
	sg(&w, w.repo, "commit", "-q", "--allow-empty", "-m", "work")
	sg(&w, w.repo, "push", "-q", "-u", "origin", "feat/retry")
	head := sg(&w, w.repo, "rev-parse", "HEAD")
	ship_gh_edit(&w, SHIP_PR_EDIT)
	ship_call(&w, "GET", "pr")
	req :: proc(id, method, head, base: string) -> string {
		return fmt.tprintf(`{{"id":"%s","url":"https://github.com/acme/harbor/pull/42","method":"%s","head":"%s","base":"%s"}}`, id, method, head, base)
	}
	ship_call(&w, "POST", "pr/merge", req("merge-0001", "--admin", head, "main"), 400)
	ship_call(&w, "POST", "pr/merge", req("merge-0001", "squash", "--admin", "main"), 400)
	ship_call(&w, "POST", "pr/merge", req("merge-0001", "merge", head, "main"), 409) // not allowed here
	no := ship_call(&w, "POST", "pr/merge", req("merge-0001", "squash", head, "release"), 409)
	testing.expect_value(t, json_obj_str(no, "error", ""), "It merges into main now, not release")
	ship_gh_edit(&w, "S['prs'][0]['mergeStateStatus']='BLOCKED'")
	ship_call(&w, "POST", "pr/merge", req("merge-0001", "squash", head, "main"), 409)
	ship_gh_edit(&w, "S['prs'][0]['mergeStateStatus']='CLEAN'")

	// Somebody pushed since the phone loaded the page.
	sg(&w, w.repo, "commit", "-q", "--allow-empty", "-m", "more")
	sg(&w, w.repo, "push", "-q")
	no = ship_call(&w, "POST", "pr/merge", req("merge-0001", "squash", head, "main"), 409)
	testing.expect(t, json_obj_bool(no, "stale", false))
	testing.expect_value(t, ship_ran(&w, "pr merge"), 0)

	// The merge happened and the connection dropped: done, and not done again.
	head = sg(&w, w.repo, "rev-parse", "HEAD")
	ship_gh_edit(&w, "S['fail']={'pr merge':'after'}")
	ship_call(&w, "POST", "pr/merge", req("merge-0001", "squash", head, "main"))
	ship_call(&w, "POST", "pr/merge", req("merge-0001", "squash", head, "main"))
	ship_call(&w, "POST", "pr/merge", req("merge-0002", "squash", head, "main"))
	testing.expect_value(t, ship_ran(&w, "pr merge"), 1)
	testing.expect_value(t, ship_ran(&w, fmt.tprintf("pr merge https://github.com/acme/harbor/pull/42 --squash --match-head-commit %s ", head)), 1)

	ship_gh_edit(&w, "S['prs'][0]['state']='OPEN'; S['queue']=True")
	q := ship_call(&w, "POST", "pr/merge", req("merge-0003", "rebase", head, "main"))
	testing.expect(t, json_obj_bool(q, "queued", false))
}

@(test)
test_phone_ship_refuses_odd_input :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	w: Ship_T
	ship_up(&w, t, "odd")
	defer ship_down(&w)
	ship_put(w.repo, "a.txt", "two\n")
	o := ship_call(&w, "GET", "git")
	ship_call(&w, "POST", "git/commit", ship_seen(o, "short", `,"message":"x"`), 400)
	ship_call(&w, "POST", "git/commit", ship_seen(o, "a/b/c/d/e/f", `,"message":"x"`), 400)
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"  \n "`), 400)
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", `,"message":"a\u0000b"`), 400)
	big := strings.repeat("x", SHIP_MESSAGE_MAX + 1, context.temp_allocator)
	ship_call(&w, "POST", "git/commit", ship_seen(o, "commit-0001", fmt.tprintf(`,"message":"%s"`, big)), 400)
	ship_call(&w, "POST", "git/pr", ship_seen(o, "open-00001", `,"title":"a\nb"`), 400)
	ship_call(&w, "POST", "git/push", fmt.tprintf(`{{"id":"push-00001","branch":"--force","head":"%s"}}`, json_obj_str(o, "head", "")), 409)
	ship_call(&w, "POST", "git/push", ship_seen(o, "push-00001", ""), 409) // nothing to push
	ship_call(&w, "POST", "pr/review", `[]`, 400)
	testing.expect_value(t, ship_count(&w, w.repo, "HEAD"), "1")
}

} // !Windows

@(test)
test_ship_words :: proc(t: ^testing.T) {
	testing.expect_value(t, ship_scrub("to https://x-access-token:ghs_abc@github.com/a/b.git \x1b[31mno\x1b[0m"), "to https://github.com/a/b.git no")
	testing.expect_value(t, ship_scrub("git@github.com:a/b and http://h/@x"), "git@github.com:a/b and http://h/@x")
	testing.expect_value(t, ship_push_why("! [remote rejected] main -> main (protected branch hook declined)", " ! [remote rejected] main -> main (protected branch hook declined)"), "The remote refused the push: protected branch hook declined")
	testing.expect_value(t, ship_push_why("fatal: could not read Username", "fatal: could not read Username for 'https://github.com'"), "git on the Mac can't sign in to the remote")
	testing.expect_value(t, diff_git_push_error_line("To github.com:a/b\n ! [rejected]  x -> x (fetch first)\nerror: failed", ""), "! [rejected]  x -> x (fetch first)")
	testing.expect_value(t, diff_git_push_error_line("lint failed\nerror: failed to push some refs", ""), "lint failed")
	tail, plain := ship_hunk_tail("@@ -1,2 +1,3 @@\n a\n-b\n+c\n+d", 2)
	testing.expect_value(t, tail, "@@ -3 +2 @@\n+c\n+d")
	testing.expect_value(t, plain, "+c\n+d")
	tail, plain = ship_hunk_tail("", 4)
	testing.expect_value(t, tail, "")
}
