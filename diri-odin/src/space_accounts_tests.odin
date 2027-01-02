package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
spt_store :: proc(name: string) -> (s: Accounts_Store) {
	dir := fmt.tprintf("%s/space-acc-%s-%d", diri_data_dir(context.temp_allocator), name, os.get_pid())
	acc_mkdirs(dir)
	s.dir, s.loaded = strings.clone(dir), true
	for id in ([3]string{"claude-default", "claude-2", "claude-3"}) {
		append(&s.accounts, Account{id = strings.clone(id), name = strings.clone(fmt.tprintf("%s@x.test", id)), provider = .Claude, has_login = true, builtin = id == "claude-default"})
	}
	s.active[.Claude] = strings.clone("claude-default")
	return
}

@(private = "file")
spt_free :: proc(s: ^Accounts_Store) {
	accounts_clear(s)
	delete(s.accounts)
	delete(s.space_assigns)
	delete(s.host_assigns)
	delete(s.diri1_done)
	_ = os.remove_all(s.dir)
	delete(s.dir)
	space_map_reset()
}

SPT_SPACES :: `{"version":1,"open":0,"spaces":[{"id":"aaaaaaaa","name":"Personal","color":"blue","projects":["/p/home"]},{"id":"bbbbbbbb","name":"Work","color":"red","projects":["/p/work"]}]}`

@(test)
test_space_account_two_at_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("two")
	defer spt_free(&s)
	now := diri_now_unix()
	testing.expect(t, accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", ""))
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, cstring("claude"), nil)
	testing.expect_value(t, accounts_apply_argv(&s, .Claude, &argv, "aaaaaaaa"), "claude-default")
	testing.expect_value(t, string(argv[0]), "claude")
	testing.expect_value(t, accounts_apply_argv(&s, .Claude, &argv, "bbbbbbbb"), "claude-2")
	testing.expect(t, strings.has_suffix(string(argv[1]), "/logins/claude/claude-2"), string(argv[1]))
	testing.expect_value(t, s.active[.Claude], "claude-default")
	testing.expect(t, !accounts_space_set(&s, "bbbbbbbb", .Codex, "claude-2", "")) // another agent's
	testing.expect(t, !accounts_space_set(&s, "bbbbbbbb", .Claude, "gone", ""))
	testing.expect(t, !accounts_for_space(&s, .Codex, "bbbbbbbb", now).set)
}

@(test)
test_space_account_waits_or_borrows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("borrow")
	defer spt_free(&s)
	now := diri_now_unix()
	s.rotate = true // the switch for everyone else doesn't reach into a space
	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "")

	_, ok := accounts_on_limit(&s, .Claude, "claude-2", now + 3600, now, "bbbbbbbb")
	testing.expect(t, !ok, "no backup: it waits")
	testing.expect_value(t, accounts_for_space(&s, .Claude, "bbbbbbbb", now).use.id, "claude-2")

	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "claude-3")
	name: string
	name, ok = accounts_on_limit(&s, .Claude, "claude-2", now + 3600, now, "bbbbbbbb")
	testing.expect(t, ok && name == "claude-3@x.test", name)
	testing.expect_value(t, s.active[.Claude], "claude-default")
	r := accounts_for_space(&s, .Claude, "bbbbbbbb", now)
	testing.expect_value(t, r.use.id, "claude-3")
	testing.expect_value(t, r.own.id, "claude-2")
	testing.expect_value(t, r.until, now + 3600)
	// Back by itself at the reset.
	r = accounts_for_space(&s, .Claude, "bbbbbbbb", now + 3600)
	testing.expect_value(t, r.use.id, "claude-2")
	testing.expect_value(t, r.until, i64(0))

	// The backup runs out too: wait for whichever is back first, and never a third account.
	_, ok = accounts_on_limit(&s, .Claude, "claude-3", now + 600, now, "bbbbbbbb")
	testing.expect(t, !ok)
	testing.expect_value(t, space_account_next_reset(&s, .Claude, "bbbbbbbb", now), now + 600)
	testing.expect_value(t, accounts_for_space(&s, .Claude, "bbbbbbbb", now + 601).use.id, "claude-3")
}

@(test)
test_space_account_just_this_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("once")
	defer spt_free(&s)
	now := diri_now_unix()
	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "")
	_, _ = accounts_on_limit(&s, .Claude, "claude-2", now + 3600, now, "bbbbbbbb")
	testing.expect_value(t, space_account_offer(&s, .Claude, "bbbbbbbb", now).id, "claude-3")
	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "claude-3", now + 3600)
	testing.expect_value(t, accounts_for_space(&s, .Claude, "bbbbbbbb", now).use.id, "claude-3")
	// The next limit waits again.
	_, ok := accounts_on_limit(&s, .Claude, "claude-2", now + 9000, now + 4000, "bbbbbbbb")
	testing.expect(t, !ok)
	testing.expect_value(t, accounts_for_space(&s, .Claude, "bbbbbbbb", now + 4000).use.id, "claude-2")
}

// One chosen for this limit doesn't change what the space does at every other one.
@(test)
test_space_account_keeps_what_it_does :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("keeps")
	defer spt_free(&s)
	append(&s.accounts, Account{id = strings.clone("claude-4"), name = strings.clone("claude-4@x.test"), provider = .Claude, has_login = true})
	now := diri_now_unix()
	back := now + 3600
	on :: proc(s: ^Accounts_Store, at: i64) -> string {return accounts_for_space(s, .Claude, "work", at).use.id}
	x :: proc(s: ^Accounts_Store) -> ^Space_Account {return space_account_find(s, .Claude, "work")}
	for was in ([2]string{BACKUP_ANY, "claude-3"}) {
		for &a in s.accounts do a.limited_until = 0
		_ = accounts_space_set(&s, "work", .Claude, "claude-2", was)
		accounts_find(&s, "claude-2").limited_until = back
		testing.expect_value(t, on(&s, now), "claude-3")
		_ = accounts_space_set(&s, "work", .Claude, "claude-2", "claude-4", back)
		testing.expect_value(t, on(&s, now), "claude-4")
		_ = accounts_space_set(&s, "work", .Claude, "claude-2", "claude-default", back) // and another: the first choice isn't what it was
		testing.expect_value(t, on(&s, now), "claude-default")
		testing.expect_value(t, space_account_lasting(x(&s)), was)

		// It is in the file.
		sb := strings.builder_make(context.temp_allocator)
		accounts_write_json(&sb, &s, false)
		v, err := json.parse_string(strings.to_string(sb), allocator = context.temp_allocator)
		if !testing.expect(t, err == nil, strings.to_string(sb)) do return
		b: Accounts_Store
		accounts_parse_obj(&b, v.(json.Object))
		got := x(&b)
		testing.expect(t, got != nil && got.backup == "claude-default" && got.backup_until == back && got.lasting == was)
		accounts_clear(&b)
		delete(b.accounts)
		delete(b.space_assigns)
		delete(b.host_assigns)
		delete(b.diri1_done)

		// It runs out as well: on with what the space does.
		accounts_find(&s, "claude-default").limited_until = now + 600
		testing.expect_value(t, on(&s, now), "claude-3")
		// After the reset its own, and at the next limit as before.
		testing.expect_value(t, on(&s, back), "claude-2")
		accounts_find(&s, "claude-2").limited_until = back + 9000
		testing.expect_value(t, on(&s, back + 1), "claude-3")
		// The same at a limit that comes before anyone asked in between.
		_ = accounts_space_set(&s, "work", .Claude, "claude-2", "claude-4", back + 9000)
		testing.expect_value(t, space_account_lasting(x(&s)), was)
	}
	// Chosen for good in Edit space: that, and nothing remembered.
	_ = accounts_space_set(&s, "work", .Claude, "claude-2", "")
	testing.expect(t, len(x(&s).lasting) == 0 && len(space_account_lasting(x(&s))) == 0)
	// An account that goes leaves what the space does, or takes only its own part.
	_ = accounts_space_set(&s, "work", .Claude, "claude-2", "claude-3")
	_ = accounts_space_set(&s, "work", .Claude, "claude-2", "claude-4", back)
	_ = accounts_remove(&s, "claude-4")
	testing.expect(t, x(&s).backup == "claude-3" && x(&s).backup_until == 0 && len(x(&s).lasting) == 0)
	_ = accounts_space_set(&s, "work", .Claude, "claude-2", "claude-default", back)
	_ = accounts_remove(&s, "claude-3")
	testing.expect(t, x(&s).backup == "claude-default" && x(&s).backup_until == back && len(x(&s).lasting) == 0)
}

@(test)
test_space_account_stays_its_spaces :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("taken")
	defer spt_free(&s)
	now := diri_now_unix()
	s.rotate = true
	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "")
	// A personal chat runs out: the work account is next in the list, and is passed over.
	name, ok := accounts_on_limit(&s, .Claude, "claude-default", now + 3600, now, "aaaaaaaa")
	testing.expect(t, ok && name == "claude-3@x.test", name)
	_ = accounts_remove(&s, "claude-2")
	testing.expect_value(t, len(s.space_assigns), 0)
}

@(test)
test_space_account_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("file")
	defer spt_free(&s)
	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "claude-3", 1900000000)
	_ = accounts_space_set(&s, "aaaaaaaa", .Claude, "claude-3", "")
	for clients in ([2]bool{false, true}) {
		sb := strings.builder_make(context.temp_allocator)
		accounts_write_json(&sb, &s, clients)
		v, err := json.parse_string(strings.to_string(sb), allocator = context.temp_allocator)
		testing.expect(t, err == nil, strings.to_string(sb))
		b: Accounts_Store
		accounts_parse_obj(&b, v.(json.Object))
		defer {
			accounts_clear(&b)
			delete(b.accounts)
			delete(b.space_assigns)
			delete(b.host_assigns)
			delete(b.diri1_done)
		}
		testing.expect_value(t, len(b.space_assigns), 2)
		x := space_account_find(&b, .Claude, "bbbbbbbb")
		testing.expect(t, x != nil && x.use == "claude-2" && x.backup == "claude-3" && x.backup_until == 1900000000)
	}
}

@(test)
test_space_account_of_project :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("proj")
	defer spt_free(&s)
	path := fmt.tprintf("%s/spaces.json", s.dir)
	testing.expect_value(t, space_id_of_project(s.dir, "/p/work"), "") // no spaces
	_ = os.write_entire_file(path, SPT_SPACES)
	testing.expect_value(t, space_id_of_project(s.dir, "/p/work"), "bbbbbbbb")
	testing.expect_value(t, space_id_of_project(s.dir, "/p/new"), "aaaaaaaa")
	testing.expect_value(t, space_id_of_project(s.dir, ""), "aaaaaaaa")
	moved, _ := strings.replace_all(SPT_SPACES, `"/p/home"`, `"/p/home","/p/work"`, context.temp_allocator)
	moved, _ = strings.replace_all(moved, `["/p/work"]`, `["/p/other"]`, context.temp_allocator)
	_ = os.write_entire_file(path, moved)
	testing.expect_value(t, space_id_of_project(s.dir, "/p/work"), "aaaaaaaa")
}

// A turn in the work space hits the limit: the chat goes on, and its reply says where.
@(test)
test_space_account_limit_in_a_chat :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := g_accounts
	g_accounts = spt_store("chat")
	defer {
		spt_free(&g_accounts)
		g_accounts = saved
	}
	_ = os.write_entire_file(fmt.tprintf("%s/spaces.json", g_accounts.dir), SPT_SPACES)
	_ = accounts_space_set(&g_accounts, "bbbbbbbb", .Claude, "claude-2", "claude-3")
	now := diri_now_unix()
	d: Daemon
	defer store_state_destroy(&d.state)
	append(&d.state.groups, Store_Group{name = strings.clone("home"), path = strings.clone("/p/home")}, Store_Group{name = strings.clone("work"), path = strings.clone("/p/work")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-w"), group_idx = 1, model_id = strings.clone("claude-opus-5-5")}, Store_Thread{id = strings.clone("t-h"), group_idx = 0, model_id = strings.clone("claude-opus-5-5")})
	append(&d.state.threads, Store_Thread{id = strings.clone("t-c"), parent_id = strings.clone("t-w"), group_idx = 0})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("go")}, Store_Message{})
	testing.expect_value(t, daemon_thread_space(&d, th), "bbbbbbbb")
	testing.expect_value(t, daemon_thread_space(&d, &d.state.threads[1]), "aaaaaaaa")
	testing.expect_value(t, daemon_thread_space(&d, &d.state.threads[2]), "bbbbbbbb") // where the chat that started it is

	job := Daemon_Job{provider = .Claude, msg_idx = 1}
	job.limit.hit, job.limit.known, job.limit.resets_at = true, true, now + 3600
	limit_job_set_account(&job.limit, "claude-2")
	limit_daemon_on_finish(&d, th, &job)
	testing.expect(t, th.limit.switching && th.limit.resume_at == now)
	testing.expect_value(t, len(th.messages[1].steps), 1)
	if len(th.messages[1].steps) == 1 do testing.expect(t, strings.has_prefix(th.messages[1].steps[0], "Usage limit on claude-2@x.test · continuing on claude-3@x.test until "), th.messages[1].steps[0])

	// Switching everyone's account doesn't wake a chat that isn't on it.
	th.limit.switching, th.limit.resume_at = false, now + 3600
	limit_daemon_resume_provider(&d, .Claude)
	testing.expect_value(t, th.limit.resume_at, now + 3600)
	limit_daemon_resume_space(&d, .Claude, "bbbbbbbb")
	testing.expect(t, th.limit.switching)
}

// Signed in twice to one plan, and once to another.
@(test)
test_space_account_same_login_twice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("twin")
	defer spt_free(&s)
	now := diri_now_unix()
	s.rotate = true
	for id, i in ([3]string{"u1/org1", "u1/org1", "u1/org2"}) do s.accounts[i].ident = strings.clone(id) // one email can have a plan in two organizations
	accounts_mark_twins(&s)
	testing.expect_value(t, s.accounts[1].twin, "claude-default")
	testing.expect_value(t, s.accounts[2].twin, "")
	list := accounts_choices(&s, .Claude)
	testing.expect(t, len(list) == 2 && list[0].id == "claude-default" && list[1].id == "claude-3")

	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "claude-default")
	testing.expect_value(t, space_account_find(&s, .Claude, "bbbbbbbb").backup, "") // no way out of its own limit
	_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "", "")

	// It runs out for both, so the switch goes to the other plan at once.
	name, ok := accounts_on_limit(&s, .Claude, "claude-default", now + 3600, now)
	testing.expect(t, ok && name == "claude-3@x.test", name)
	testing.expect_value(t, accounts_find(&s, "claude-2").limited_until, now + 3600)

	// The first of them goes: the other is an account of its own again.
	_ = accounts_remove(&s, "claude-default")
	testing.expect_value(t, accounts_find(&s, "claude-2").twin, "")
}

@(test)
test_account_short_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := spt_store("short")
	defer spt_free(&s)
	for c in ([?][2][3]string{
		{{"mara.ito@gmail.com", "mara@northwind.co", "Default login"}, {"gmail", "northwind", "Default login"}},
		{{"mara@northwind.co", "ops@Northwind.co", "x@harbor.io"}, {"mara", "ops", "harbor"}},
		{{"a@mail.northwind.co.uk", "b@harbor.com.au", "c@dept.harbor.ac.jp"}, {"northwind", "b", "c"}},
		{{"mara@northwind.co", "mara@northwind.com", "x@harbor.io"}, {"mara@northwind.co", "mara@northwind.com", "harbor"}}, // nothing shorter tells them apart
		{{"mara@northwind.co", "ops@northwind.co", "x@ops.io"}, {"mara", "ops@northwind.co", "x@ops.io"}},
		{{"me@localhost", "x@co.uk", "@home"}, {"localhost", "co", "@home"}},
	}) {
		for n, i in c[0] do replace_str(&s.accounts[i].name, n)
		for want, i in c[1] do testing.expect_value(t, account_short_name(&s, &s.accounts[i]), want)
	}
	// A name the person chose stays, and an address never shortens to the same.
	replace_str(&s.accounts[0].name, "Gmail")
	s.accounts[0].named = true
	replace_str(&s.accounts[1].name, "mara.ito@gmail.com")
	replace_str(&s.accounts[2].name, "work@home")
	s.accounts[2].named = true
	testing.expect_value(t, account_short_name(&s, &s.accounts[0]), "Gmail")
	testing.expect_value(t, account_short_name(&s, &s.accounts[1]), "mara.ito@gmail.com")
	testing.expect_value(t, account_short_name(&s, &s.accounts[2]), "work@home")
}

// Two logins at work send their windows side by side.
@(test)
test_space_account_limits_apart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := new_clone(g_limits)
	defer {
		g_limits = saved^
		free(saved)
	}
	g_limits = {}
	line :: proc(pct: string) -> string {
		return fmt.tprintf(`{{"type":"rate_limit_event","rate_limit_info":{{"status":"allowed_warning","rateLimitType":"five_hour","utilization":%s,"resetsAt":%d}}}}`, pct, diri_now_unix() + 3600)
	}
	testing.expect(t, limits_apply_broadcast("claude", line("0.8"), "claude-2"))
	testing.expect(t, limits_apply_broadcast("claude", line("0.9"), "claude-3"))
	a, b := limits_of(.Claude, "claude-2"), limits_of(.Claude, "claude-3")
	testing.expect(t, a != nil && b != nil && a != b && a.count == 1 && b.count == 1)
	testing.expect_value(t, g_limits.claude.count, 0)
	testing.expect(t, limits_of(.Claude, "claude-9") == nil)
}

// Both spaces at once through the daemon, with a stand-in `claude` that answers with the login it was given.
// The work one runs out on its first turn: the chat goes on by itself on the backup, and is back on its own
// account after the reset.
@(test)
test_space_account_turns_end_to_end :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // a shell script
	diri_posix_ignore_sigpipe()
	defer free_all(context.temp_allocator)
	claude_refresh_cache_clear()
	defer claude_refresh_cache_clear()
	saved, saved_bin, saved_home := g_accounts, g_ask_agent_bin_override[.Claude], g_claude_refresh_home
	g_accounts = spt_store("e2e")
	dir := g_accounts.dir
	bin := fmt.tprintf("%s/fake-claude.sh", dir)
	g_ask_agent_bin_override[.Claude], g_claude_refresh_home = bin, dir
	d: Daemon
	d.listen_fd = -1
	d.prewarm = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	d.state_path = fmt.tprintf("%s/state.json", dir)
	d.refresh_gate.locks_dir = fmt.tprintf("%s/locks", dir)
	store_state_init(&d.state)
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
		claude_refresh_gate_destroy(&d)
		turn_resume_daemon_destroy(&d.turn_resume)
		spt_free(&g_accounts)
		g_accounts, g_ask_agent_bin_override[.Claude], g_claude_refresh_home = saved, saved_bin, saved_home
	}
	reset := diri_now_unix() + 3600
	script := fmt.tprintf("#!/bin/sh\nread -r line\nwho=$(basename \"${{CLAUDE_SECURESTORAGE_CONFIG_DIR:-default}}\")\n" +
		"if [ $who = claude-2 ] && [ ! -e '%s/out' ]; then\n  touch '%s/out'\n" +
		"  echo '{{\"type\":\"rate_limit_event\",\"rate_limit_info\":{{\"status\":\"rejected\",\"rateLimitType\":\"five_hour\",\"resetsAt\":%d}}}}'\n" +
		"  echo '{{\"type\":\"result\",\"is_error\":true,\"result\":\"You have hit your limit\"}}'\n  exit 1\nfi\n" +
		"printf '{{\"type\":\"result\",\"is_error\":false,\"result\":\"%%s\"}}\\n' \"$who\"\n", dir, dir, reset)
	_ = os.write_entire_file(bin, script)
	_ = os.chmod(bin, {.Read_User, .Write_User, .Execute_User})
	home, work := fmt.tprintf("%s/home", dir), fmt.tprintf("%s/work", dir)
	_ = os.make_directory(home)
	_ = os.make_directory(work)
	_ = os.write_entire_file(fmt.tprintf("%s/spaces.json", dir), fmt.tprintf(`{{"version":1,"spaces":[{{"id":"aaaaaaaa","name":"Personal","projects":["%s"]}},{{"id":"bbbbbbbb","name":"Work","projects":["%s"]}}]}}`, home, work))
	_ = accounts_space_set(&g_accounts, "bbbbbbbb", .Claude, "claude-2", "claude-3")
	append(&d.state.groups, Store_Group{name = strings.clone("home"), path = strings.clone(home)}, Store_Group{name = strings.clone("work"), path = strings.clone(work)})
	for id, i in ([2]string{"t-h", "t-w"}) do append(&d.state.threads, Store_Thread{id = strings.clone(id), title = strings.clone("Named"), named = true, group_idx = i, model_id = strings.clone("claude-opus-5-5")})
	spec := model_spec_by_id("claude-opus-5-5")
	last :: proc(d: ^Daemon, i: int) -> string {
		ms := d.state.threads[i].messages[:]
		return len(ms) > 0 ? ms[len(ms) - 1].text : ""
	}
	pump :: proc(d: ^Daemon) -> bool {
		for start := time.tick_now(); time.duration_seconds(time.tick_since(start)) < 20; {
			time.sleep(5 * time.Millisecond)
			daemon_poll_jobs(d)
			claude_refresh_gate_tick(d)
			limit_daemon_tick(d)
			if len(d.jobs) == 0 && len(d.refresh_gate.pending) == 0 && !d.state.threads[1].limit.switching do return true
		}
		return false
	}
	for i in 0 ..< 2 do daemon_launch_thread_turn(&d, i, spec, "who are you", i == 0 ? home : work, nil, false, defer_sync = true)
	testing.expect_value(t, len(d.jobs), 2) // side by side
	testing.expect(t, pump(&d))
	inherited := os.get_env("CLAUDE_SECURESTORAGE_CONFIG_DIR", context.temp_allocator) // run from inside a chat
	testing.expect_value(t, last(&d, 0), len(inherited) > 0 ? filepath.base(inherited) : "default")
	testing.expect_value(t, last(&d, 1), "claude-3")
	testing.expect_value(t, g_accounts.active[.Claude], "claude-default")
	said := false
	for &m in d.state.threads[1].messages do for step in m.steps do said ||= strings.contains(step, "continuing on claude-3@x.test until ")
	testing.expect(t, said, "the chat says where it went on")

	accounts_find(&g_accounts, "claude-2").limited_until = diri_now_unix() - 1
	daemon_launch_thread_turn(&d, 1, spec, "and now", work, nil, false, defer_sync = true)
	testing.expect(t, pump(&d))
	testing.expect_value(t, last(&d, 1), "claude-2")
}

@(test)
test_inherited_claude_login_is_ours :: proc(t: ^testing.T) {
	testing.expect(t, accounts_login_is_ours("/Users/x/.diri-odin/logins/claude/claude-4"))
	testing.expect(t, accounts_login_is_ours(`C:\Users\x\.diri-odin\logins\claude\claude-4`))
	testing.expect(t, accounts_login_is_ours("/Users/x/Library/Application Support/Diri/claude-logins/ab"))
	testing.expect(t, !accounts_login_is_ours("/Users/x/.claude-work"))
	testing.expect(t, !accounts_login_is_ours(""))
}

@(test)
test_account_switch_head :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	m: Store_Message
	m.steps = make([dynamic]string, context.temp_allocator)
	m.worked_secs = 74
	testing.expect_value(t, account_switch_head(&m, .EN), "")
	append(&m.steps, "Read session.ts", account_switch_label("w@northwind.test", "nobody@else.test", 2000, 1000))
	testing.expect_value(t, account_switch_head(&m, .EN), "Usage limit after 1m 14s, continued on nobody@else.test")
	testing.expect_value(t, turn_pages_head_words(&m, .EN), "Usage limit after 1m 14s, continued on nobody@else.test")
	m.worked_secs = 0
	testing.expect_value(t, account_switch_head(&m, .EN), "Usage limit, continued on nobody@else.test")
	for loc in Locale do testing.expect(t, strings.contains(account_switch_head(&m, loc), "nobody@else.test"))
	append(&m.steps, "Edit session.ts") // the last step is another one: an ordinary reply
	testing.expect_value(t, account_switch_head(&m, .EN), "")
}

@(test)
test_account_room :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := new_clone(g_limits)
	defer {
		g_limits = saved^
		free(saved)
	}
	g_limits = {}
	now := diri_now_unix()
	a := Account{id = "claude-2", provider = .Claude}
	testing.expect(t, !account_room(nil, now).known)
	testing.expect(t, !account_room(&a, now).known) // never read
	read :: proc(kind, pct: string, at: i64) {
		_ = limits_apply_broadcast("claude", fmt.tprintf(`{{"type":"rate_limit_event","rate_limit_info":{{"status":"allowed_warning","rateLimitType":"%s","utilization":%s,"resetsAt":%d}}}}`, kind, pct, at), "claude-2")
	}
	read("five_hour", "0.38", now + 600)
	read("seven_day", "0.20", now + 90000)
	read("seven_day_opus", "0.99", now + 90000) // one model's, not the account's
	r := account_room(&a, now)
	testing.expect(t, r.known && abs(r.left_pct - 62) < 0.01 && r.resets_at == now + 600 && r.read_at > 0)
	r = account_room(&a, now + 601) // the short one has reset
	testing.expect(t, r.known && abs(r.left_pct - 80) < 0.01 && r.resets_at == now + 90000)
	testing.expect(t, !account_room(&a, now + 90001).known)
	a.limited_until = now + 300000
	r = account_room(&a, now + 90001)
	testing.expect(t, r.known && r.left_pct == 0 && r.resets_at == now + 300000)
	c := Account{id = "codex-9", provider = .Codex}
	testing.expect(t, !account_room(&c, now).known) // not the one in use
}

// A message never goes into a process that runs on another account than its chat is on now. With something
// still at work in it, it waits for that instead of ending it.
@(test)
test_space_account_running_process :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := g_accounts
	g_accounts = spt_store("live")
	defer {
		spt_free(&g_accounts)
		g_accounts = saved
	}
	s := &g_accounts
	for id in ([3]string{"codex-1", "codex-2", "codex-3"}) do append(&s.accounts, Account{id = strings.clone(id), name = strings.clone(id), provider = .Codex, has_login = true})
	s.active[.Codex] = strings.clone("codex-1")
	_ = os.write_entire_file(fmt.tprintf("%s/spaces.json", s.dir), SPT_SPACES)
	d: Daemon
	append(&d.state.groups, Store_Group{name = "work", path = "/p/work"})
	append(&d.state.threads, Store_Thread{id = "t", group_idx = 0, model_id = "claude-opus-5-5"})
	defer {
		delete(d.jobs)
		delete(d.state.groups)
		delete(d.state.threads)
	}
	th := &d.state.threads[0]
	spec := model_spec_by_id(th.model_id)
	append(&d.jobs, Daemon_Job{thread_id = th.id, model_id = th.model_id, provider = .Claude, stdin_fd = 1, extra_args = agent_defaults_effective_extra_key(.Claude, "")})
	j := &d.jobs[0]
	j.live.way, j.live.ready, j.live.idle = .Claude_Stdin, true, true
	says :: proc(t: ^testing.T, d: ^Daemon, spec: Model_Spec, free, busy: Send_Choice, loc := #caller_location) {
		j := &d.jobs[0]
		j.live.bg = 0
		testing.expect_value(t, live_choose(d, &d.state.threads[0], spec, "", false), free, loc)
		j.live.bg = 1 // its turn is over, a background task of it isn't
		testing.expect_value(t, live_choose(d, &d.state.threads[0], spec, "", false), busy, loc)
		j.live.bg = 0
	}
	limit_job_set_account(&j.limit, "claude-default")
	says(t, &d, spec, .Live, .Live)
	// The space gets one of its own, and has it taken away again.
	_ = accounts_space_set(s, "bbbbbbbb", .Claude, "claude-2", "")
	says(t, &d, spec, .Restart, .Queue)
	j.live.idle, j.live.bg = false, 1 // in its turn a steer still reaches it: a turn ends where it began
	testing.expect_value(t, live_choose(&d, th, spec, "", true), Send_Choice.Live)
	j.live.idle, j.live.bg = true, 0
	_ = accounts_space_set(s, "bbbbbbbb", .Claude, "", "")
	says(t, &d, spec, .Live, .Live)

	// Started before there were accounts: on the computer's own login, which is the first of them.
	limit_job_set_account(&j.limit, "")
	says(t, &d, spec, .Live, .Live)
	replace_str(&s.active[.Claude], "claude-2")
	says(t, &d, spec, .Restart, .Queue)
	replace_str(&s.active[.Claude], "claude-default")

	// On a host: the account chosen for it goes before the space's.
	j.remote_host, th.host = "box", "box"
	says(t, &d, spec, .Live, .Live) // not noted: an older build started it
	j.live.host_acct = live_host_account(&d, th, .Claude)
	testing.expect_value(t, j.live.host_acct, "claude-default")
	_ = accounts_space_set(s, "bbbbbbbb", .Claude, "claude-2", "")
	says(t, &d, spec, .Restart, .Queue)
	_ = accounts_host_set(s, "box", .Claude, "claude-default")
	says(t, &d, spec, .Live, .Live)
	_ = accounts_host_set(s, "box", .Claude, HOST_ACCOUNT_OWN)
	says(t, &d, spec, .Restart, .Queue)
	j.remote_host, th.host = "", ""

	// Codex's login moves between its folder and the shared one. Others moving beside it are nothing to it.
	l := &j.limit
	limit_job_set_account(l, "codex-3")
	s.swaps[.Codex] += 1 // from 1 to 2
	replace_str(&s.active[.Codex], "codex-2")
	testing.expect(t, !limit_job_moved(l, .Codex))
	s.swaps[.Codex] += 1
	replace_str(&s.active[.Codex], "codex-3")
	testing.expect(t, limit_job_moved(l, .Codex))
	limit_job_set_account(l, "codex-3")
	testing.expect(t, !limit_job_moved(l, .Codex))
	s.swaps[.Codex] += 1
	replace_str(&s.active[.Codex], "codex-1")
	testing.expect(t, limit_job_moved(l, .Codex))
	limit_job_set_account(l, "", .Codex)
	testing.expect(t, !limit_job_moved(l, .Codex))
	s.swaps[.Codex] += 1
	testing.expect(t, limit_job_moved(l, .Codex))
}

// What a process runs on is still known after an update of Diri takes it over, here and on a host.
@(test)
test_space_account_kept_over_an_update :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved := g_accounts
	g_accounts = spt_store("update")
	defer {
		spt_free(&g_accounts)
		g_accounts = saved
	}
	append(&g_accounts.accounts, Account{id = strings.clone("codex-1"), name = strings.clone("codex-1"), provider = .Codex, has_login = true})
	g_accounts.active[.Codex] = strings.clone("codex-1")
	for moved in ([2]bool{false, true}) {
		d, n: Daemon
		for x in ([2]^Daemon{&d, &n}) {
			x.listen_fd = -1
			store_state_init(&x.state)
			append(&x.state.threads, Store_Thread{id = strings.clone("t-u"), model_id = strings.clone("gpt-6.2-sol")})
			append(&x.state.threads[0].messages, Store_Message{from_user = true, text = strings.clone("hi")}, Store_Message{})
		}
		defer for x in ([2]^Daemon{&d, &n}) {
			for &j in x.jobs do daemon_job_destroy(&j)
			delete(x.jobs)
			delete(x.clients)
			delete(x.title_jobs)
			delete(x.reap_pids); delete(x.reap_hard)
			store_state_destroy(&x.state)
		}
		append(&d.jobs, Daemon_Job{thread_id = strings.clone("t-u"), msg_idx = 1, provider = .Codex, model_id = strings.clone("gpt-6.2-sol"), pid = 4242, stdout_fd = -1, stderr_fd = -1, stdin_fd = -1})
		limit_job_set_account(&d.jobs[0].limit, "codex-1")
		if moved do g_accounts.swaps[.Codex] += 1
		sb := strings.builder_make(context.temp_allocator)
		daemon_handoff_write_json(&d, &sb)
		g_accounts.swaps[.Codex] = 0 // the new process counts from the start
		if !testing.expect_value(t, daemon_handoff_adopt(&n, transmute([]u8)strings.to_string(sb)), 1) do return
		testing.expect_value(t, limit_job_account(&n.jobs[0].limit), "codex-1")
		testing.expect_value(t, limit_job_moved(&n.jobs[0].limit, .Codex), moved)

		j := &d.jobs[0]
		j.remote_host, j.remote_sid = strings.clone("box"), remote_new_sid()
		j.live.host_acct = strings.clone("codex-1")
		recs := remote_turns_parse(transmute([]u8)remote_turns_json(&d))
		if testing.expect_value(t, len(recs), 1) do testing.expect_value(t, json_obj_str(recs[0].live, "account", ""), "codex-1")
	}
}

// The account of a space that is gone is anyone's again, whether other spaces are left or not.
@(test)
test_space_account_of_a_space_that_is_gone :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	now := diri_now_unix()
	for left, i in ([4]string{
		`{"version":1,"spaces":[]}`,
		`{"version":1,"spaces":[{"id":"aaaaaaaa","name":"Personal","projects":["/p/home","/p/work"]}]}`,
		`{"version":1,"spaces":[{"id":"aaaaaaaa","name":"Personal","projects":["/p/home"]},{"id":"cccccccc","name":"Side","projects":["/p/work"]}]}`,
		SPT_SPACES, // still there
	}) {
		s := spt_store(fmt.tprintf("gone-%d", i))
		defer spt_free(&s)
		s.rotate = true
		path := fmt.tprintf("%s/spaces.json", s.dir)
		_ = os.write_entire_file(path, SPT_SPACES)
		_ = accounts_space_set(&s, "bbbbbbbb", .Claude, "claude-2", "")
		s.accounts[2].limited_until = now + 1000
		testing.expect_value(t, space_id_of_project(s.dir, "/p/work"), "bbbbbbbb")
		testing.expect(t, space_account_taken(&s, "claude-2"))
		_ = os.remove(path)
		_ = os.write_entire_file(path, left)
		name, ok := accounts_on_limit(&s, .Claude, "claude-default", now + 1000, now, space_id_of_project(s.dir, "/p/home"))
		testing.expectf(t, ok == (left != SPT_SPACES), "%s: %s", left, name)
		testing.expect_value(t, s.active[.Claude], ok ? "claude-2" : "claude-default")
	}
}

// A change to a space only wakes chats that can actually use the new account.
@(test)
test_space_account_resume_scope :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	saved, due := g_accounts, g_limit_next_due
	g_accounts = spt_store("resume-scope")
	defer {
		spt_free(&g_accounts)
		g_accounts = saved
		g_limit_next_due = due
	}
	s := &g_accounts
	_ = os.write_entire_file(fmt.tprintf("%s/spaces.json", s.dir), SPT_SPACES)
	_ = accounts_space_set(s, "bbbbbbbb", .Claude, "claude-2", "")
	_ = accounts_host_set(s, "box", .Claude, HOST_ACCOUNT_OWN)
	d: Daemon
	defer store_state_destroy(&d.state)
	for path in ([2]string{"/p/home", "/p/work"}) do append(&d.state.groups, Store_Group{path = strings.clone(path)})
	at := diri_now_unix() + 3600
	for id, i in ([4]string{"home", "work", "helper", "fixed"}) {
		append(&d.state.threads, Store_Thread{
			id = strings.clone(id), model_id = strings.clone("claude-opus-5-5"),
			group_idx = i % 2, limit = {resume_at = at},
		})
	}
	ts := d.state.threads[:]
	ts[2].parent_id = strings.clone("work")
	ts[3].host = strings.clone("box")
	limit_daemon_resume_space(&d, .Claude, "bbbbbbbb")
	testing.expect_value(t, ts[3].limit.resume_at, at)
	for &th in ts do th.limit = {resume_at = at}
	// The last assignment goes away. Work and its helper now follow the app.
	_ = accounts_space_set(s, "bbbbbbbb", .Claude, "", "")
	limit_daemon_resume_space(&d, .Claude, "bbbbbbbb")
	testing.expect(t, ts[1].limit.switching && ts[2].limit.switching, "both work chats should resume")
	testing.expect_value(t, ts[0].limit.resume_at, at)
	limit_daemon_resume_provider(&d, .Claude)
	testing.expect_value(t, ts[3].limit.resume_at, at)
}
