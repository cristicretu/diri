package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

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
	// Only Claude can: the others share one login file.
	testing.expect(t, !accounts_space_set(&s, "bbbbbbbb", .Codex, "claude-2", ""))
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
	set :: proc(s: ^Accounts_Store, a, b, c: string) {
		for n, i in ([3]string{a, b, c}) do replace_str(&s.accounts[i].name, n)
	}
	set(&s, "mara@gmail.com", "mara@northwind.co", "Default login")
	testing.expect_value(t, account_short_name(&s, &s.accounts[0]), "gmail")
	testing.expect_value(t, account_short_name(&s, &s.accounts[1]), "northwind")
	testing.expect_value(t, account_short_name(&s, &s.accounts[2]), "Default login")
	set(&s, "mara@northwind.co", "ops@Northwind.co", "x@harbor.io")
	testing.expect_value(t, account_short_name(&s, &s.accounts[0]), "mara")
	testing.expect_value(t, account_short_name(&s, &s.accounts[1]), "ops")
	testing.expect_value(t, account_short_name(&s, &s.accounts[2]), "harbor")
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
	a, b := limits_claude("claude-2"), limits_claude("claude-3")
	testing.expect(t, a != nil && b != nil && a != b && a.count == 1 && b.count == 1)
	testing.expect_value(t, g_limits.claude.count, 0)
	testing.expect(t, limits_claude("claude-9") == nil)
}
