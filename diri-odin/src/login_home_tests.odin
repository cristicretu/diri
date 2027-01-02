package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Two accounts of each agent, in a home of their own. The first is the one in use for everything.
@(private = "file")
LHT_LOGIN := [Agent_Provider]string {
	.Claude = "",
	.Codex  = `{{"tokens":{{"account_id":"ws-%s","access_token":"%s"}}}}`,
	.Gemini = `{{"id_token_email":"%s@x.test","access_token":"%s"}}`,
	.Grok   = `{{"https://auth.x.ai::c":{{"key":"%s","user_id":"u-%s","email":"%[0]s@x.test"}}}}`,
	.Acp    = "",
}

@(private = "file")
lht_login :: proc(p: Agent_Provider, who: string) -> string {
	return fmt.tprintf(LHT_LOGIN[p], who, who)
}

@(private = "file")
lht_store :: proc(name: string) -> (s: Accounts_Store) {
	dir := fmt.tprintf("%s/login-home-%s-%d", diri_data_dir(context.temp_allocator), name, os.get_pid())
	_ = os.remove_all(dir)
	s.dir, s.home, s.loaded = strings.clone(dir), strings.clone(fmt.tprintf("%s/person", dir)), true
	for p in Agent_Provider {
		if !login_has_accounts(p) do continue
		for who, i in ([2]string{"one", "two"}) {
			id := fmt.tprintf("%s-%s", provider_name(p), who)
			append(&s.accounts, Account{id = strings.clone(id), name = strings.clone(fmt.tprintf("%s@x.test", who)), provider = p, has_login = true, builtin = p == .Claude && i == 0})
			if i == 0 do s.active[p] = strings.clone(id)
			if p == .Claude do continue
			a := &s.accounts[len(s.accounts) - 1]
			_ = login_slot_write(&s, a, transmute([]u8)lht_login(p, who))
			if i == 0 do lht_file(login_live_path(s.home, p), lht_login(p, who))
		}
	}
	return
}

@(private = "file")
lht_free :: proc(s: ^Accounts_Store) {
	accounts_clear(s)
	delete(s.accounts)
	delete(s.space_assigns)
	delete(s.host_assigns)
	delete(s.diri1_done)
	_ = os.remove_all(s.dir)
	delete(s.home)
	delete(s.dir)
	space_map_reset()
}

@(private = "file")
lht_file :: proc(path, body: string) {
	acc_mkdirs(path[:strings.last_index_byte(path, '/')])
	_ = os.write_entire_file(path, body)
}

@(private = "file")
lht_read :: proc(path: string) -> string {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

@(private = "file")
lht_argv :: proc(s: ^Accounts_Store, p: Agent_Provider, space: string, args: ..cstring) -> (who: string, said: string) {
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, ..args)
	append(&argv, nil)
	who = accounts_apply_argv(s, p, &argv, space)
	sb := strings.builder_make(context.temp_allocator)
	for a in argv do if a != nil do fmt.sbprintf(&sb, "%s%s", strings.builder_len(sb) > 0 ? " " : "", a)
	said = strings.to_string(sb)
	return
}

// Every agent Diri keeps accounts for, not one in particular: a chat in the work space starts on the work
// login, one elsewhere exactly as without accounts.
@(test)
test_login_home_every_agent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("all")
	defer lht_free(&s)
	n := 0
	for p in Agent_Provider {
		if !login_has_accounts(p) do continue
		n += 1
		one, two := fmt.tprintf("%s-one", provider_name(p)), fmt.tprintf("%s-two", provider_name(p))
		testing.expectf(t, accounts_space_set(&s, "work", p, two, one), "%v", p)
		who, said := lht_argv(&s, p, "home", "agent", "go")
		testing.expectf(t, who == one && said == "agent go", "%v: %s", p, said)
		who, said = lht_argv(&s, p, "work", "agent", "go")
		testing.expectf(t, who == two && strings.contains(said, two) && strings.has_suffix(said, " go") && said != "agent go", "%v: %s", p, said)
		// The login it is pointed at is its own.
		if p != .Claude {
			data, _, ok := login_slot_read(&s, accounts_find(&s, two))
			testing.expectf(t, ok && string(data) == lht_login(p, "two"), "%v", p)
			testing.expectf(t, lht_read(login_live_path(s.home, p)) == lht_login(p, "one"), "%v", p)
		}
		// Out: on the other one, which is the shared folder again.
		now := diri_now_unix()
		name, ok := accounts_on_limit(&s, p, two, now + 3600, now, "work")
		testing.expectf(t, ok && name == "one@x.test", "%v: %s", p, name)
		who, said = lht_argv(&s, p, "work", "agent", "go")
		testing.expectf(t, who == one && said == "agent go", "%v: %s", p, said)
	}
	testing.expect_value(t, n, 4)
	testing.expect_value(t, len(accounts_agents(&s)), 4)
}

@(test)
test_login_home_argv :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("argv")
	defer lht_free(&s)
	slot :: proc(s: ^Accounts_Store, p: Agent_Provider) -> string {return fmt.tprintf("%s/logins/%s/%[1]s-two", s.dir, provider_name(p))}
	for p in ([3]Agent_Provider{.Codex, .Gemini, .Grok}) do _ = accounts_space_set(&s, "work", p, fmt.tprintf("%s-two", provider_name(p)), "")
	_, said := lht_argv(&s, .Codex, "work", "codex", "app-server")
	testing.expect_value(t, said, fmt.tprintf("/usr/bin/env CODEX_HOME=%s CODEX_SQLITE_HOME=%s/.codex codex app-server", slot(&s, .Codex), s.home))
	_, said = lht_argv(&s, .Grok, "work", "/usr/bin/env", "PATH=/x", "grok", "agent", "stdio")
	testing.expect_value(t, said, fmt.tprintf("/usr/bin/env GROK_AUTH_PATH=%s/auth.json PATH=/x grok agent stdio", slot(&s, .Grok)))
	// agy takes the flag only before its command.
	flag := fmt.tprintf("--gemini_dir=%s/.gemini", slot(&s, .Gemini))
	_, said = lht_argv(&s, .Gemini, "work", "agy", "acp", "--model", "x")
	testing.expect_value(t, said, fmt.tprintf("/usr/bin/env AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 agy %s acp --model x", flag))
	_, said = lht_argv(&s, .Gemini, "work", "/usr/bin/env", "A=b", "agy", "acp")
	testing.expect_value(t, said, fmt.tprintf("/usr/bin/env AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 A=b agy %s acp", flag))

	run := Login_Run{env = {"CODEX_HOME=/slot"}, flag = "--f"}
	env := login_run_env({"A=1", "CODEX_HOME=/other", "CODEX_HOME_X=2"}, run)
	testing.expect_value(t, strings.join(env, " ", context.temp_allocator), "A=1 CODEX_HOME_X=2 CODEX_HOME=/slot")
	testing.expect_value(t, strings.join(login_run_cmd(run, "agy", "models"), " ", context.temp_allocator), "agy --f models")
}

// The account's folder has its own login and everything else of the shared one, both ways. Runs on Windows
// too, where a link is made differently.
@(test)
test_login_home_links :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("links")
	defer lht_free(&s)
	shared := fmt.tprintf("%s/.codex", s.home)
	lht_file(fmt.tprintf("%s/config.toml", shared), "model = \"a\"\n")
	lht_file(fmt.tprintf("%s/sessions/2027/r1.jsonl", shared), "first")
	lht_file(fmt.tprintf("%s/models_cache.json", shared), "one's models")
	lht_file(fmt.tprintf("%s/.credentials.json", shared), "mcp logins")
	lht_file(fmt.tprintf("%s/some-new-token.json", shared), "secret")
	lht_file(fmt.tprintf("%s/state_5.sqlite", shared), "db")
	a := accounts_find(&s, "codex-two")
	own := accounts_own_slot_dir(&s, a)
	lht_file(fmt.tprintf("%s/config.toml", own), "left by the sign-in") // the sign-in ran in this folder
	lht_file(fmt.tprintf("%s/sessions/x", own), "left too")
	at :: proc(dir, name: string) -> string {return lht_read(fmt.tprintf("%s/%s", dir, name))}

	_, ok := login_run(&s, a)
	testing.expect(t, ok)
	testing.expect_value(t, at(own, "auth.json"), lht_login(.Codex, "two"))
	testing.expect_value(t, at(own, "config.toml"), "model = \"a\"\n")
	testing.expect_value(t, at(own, "sessions/2027/r1.jsonl"), "first")
	testing.expect_value(t, at(own, "sessions.before/x"), "left too") // kept, not lost
	testing.expect_value(t, at(own, ".credentials.json"), "mcp logins")
	for name in ([3]string{"models_cache.json", "some-new-token.json", "state_5.sqlite"}) do testing.expect_value(t, at(own, name), "")

	// A conversation started on one is there for the other.
	lht_file(fmt.tprintf("%s/sessions/2027/r2.jsonl", own), "second")
	testing.expect_value(t, at(shared, "sessions/2027/r2.jsonl"), "second")

	// Settings saved by renaming a new file over the link: kept, and shared again.
	time.sleep(20 * time.Millisecond)
	tmp := fmt.tprintf("%s/config.new", own)
	lht_file(tmp, "model = \"bb\"\n")
	_ = os.remove(fmt.tprintf("%s/config.toml", own))
	testing.expect(t, os.rename(tmp, fmt.tprintf("%s/config.toml", own)) == nil)
	_, _ = login_run(&s, a)
	testing.expect_value(t, at(shared, "config.toml"), "model = \"bb\"\n")
	lht_file(fmt.tprintf("%s/config.toml", shared), "model = \"ccc\"\n")
	_, _ = login_run(&s, a)
	testing.expect_value(t, at(own, "config.toml"), "model = \"ccc\"\n")
	testing.expect_value(t, at(own, "auth.json"), lht_login(.Codex, "two"))

	// A conversation deleted from one is gone for both, and a link to nothing is no trouble.
	_ = os.remove(fmt.tprintf("%s/config.toml", shared))
	_, ok = login_run(&s, a)
	testing.expect(t, ok)
	testing.expect_value(t, at(own, "config.toml"), "")
}

// An agent never run before: nothing to link yet, and its conversations still end up in the shared folder.
@(test)
test_login_home_fresh :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("fresh")
	defer lht_free(&s)
	_ = os.remove_all(fmt.tprintf("%s/.gemini", s.home))
	a := accounts_find(&s, "gemini-two")
	_, ok := login_run(&s, a)
	testing.expect(t, ok)
	own := fmt.tprintf("%s/.gemini/antigravity-cli", accounts_own_slot_dir(&s, a))
	for n in ([2]string{"antigravity-oauth-token", "antigravity-oauth-token-unified"}) do testing.expect_value(t, lht_read(fmt.tprintf("%s/%s", own, n)), lht_login(.Gemini, "two"))
	lht_file(fmt.tprintf("%s/conversations/c.pb", own), "c")
	testing.expect_value(t, lht_read(fmt.tprintf("%s/.gemini/antigravity-cli/conversations/c.pb", s.home)), "c")
	// Renewed by a run in there: that is the account's login from now on.
	time.sleep(20 * time.Millisecond)
	lht_file(fmt.tprintf("%s/antigravity-oauth-token-unified", own), `{"id_token_email":"two@x.test","access_token":"renewed"}`)
	data, _, _ := login_slot_read(&s, a)
	testing.expect(t, strings.contains(string(data), "renewed"))
	_, _ = login_run(&s, a)
	testing.expect(t, strings.contains(lht_read(fmt.tprintf("%s/antigravity-oauth-token-unified", own)), "renewed"))
}

// One login is never in use from two places: switching moves it, with what was renewed meanwhile.
@(test)
test_login_home_switching :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("switch")
	defer lht_free(&s)
	for p in ([3]Agent_Provider{.Codex, .Gemini, .Grok}) {
		one, two := accounts_find(&s, fmt.tprintf("%s-one", provider_name(p))), accounts_find(&s, fmt.tprintf("%s-two", provider_name(p)))
		replace_str(&one.ident, "")
		id, _ := login_identity(p, transmute([]u8)lht_login(p, "two"))
		replace_str(&two.ident, id)
		renewed, _ := strings.replace_all(lht_login(p, "two"), "}", ` }`, context.temp_allocator) // the same login, a newer file
		_, _ = login_run(&s, two)
		time.sleep(20 * time.Millisecond)
		_, path, _ := login_slot_read(&s, two)
		lht_file(path, renewed)
		was := s.swaps[p]
		testing.expectf(t, accounts_activate(&s, two), "%v", p)
		testing.expect_value(t, s.swaps[p], was + 1)
		testing.expectf(t, lht_read(login_live_path(s.home, p)) == renewed, "%v: the renewed one is in use", p)
		run, ok := login_run(&s, two)
		testing.expectf(t, ok && len(run.env) == 0 && len(run.flag) == 0, "%v: the shared folder now", p)
		run, ok = login_run(&s, one)
		testing.expectf(t, ok && len(run.env) > 0, "%v", p)
		// A process still running in the slot renews it once more: the live file follows, and only for the same login.
		time.sleep(20 * time.Millisecond)
		again, _ := strings.replace_all(renewed, "}", `  }`, context.temp_allocator)
		_, path, _ = login_slot_read(&s, two)
		lht_file(path, again)
		_, _ = login_run(&s, two)
		testing.expectf(t, lht_read(login_live_path(s.home, p)) == again, "%v", p)
		time.sleep(20 * time.Millisecond)
		lht_file(path, lht_login(p, "three"))
		_, _ = login_run(&s, two)
		testing.expectf(t, lht_read(login_live_path(s.home, p)) == again, "%v: someone else's login never goes there", p)
	}
}

@(test)
test_login_home_private_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c, g := &LOGIN_RULES[.Codex], &LOGIN_RULES[.Gemini]
	for n in ([?]string{"auth.json", "AUTH.json.bak", "refresh-token", "credentials.toml", "state_5.sqlite", "cloud-tasks", "x.tmp", "models_cache.json"}) do testing.expect(t, login_private(c, n), n)
	for n in ([?]string{"config.toml", "sessions", "history.jsonl", ".credentials.json", "mcp-oauth-locks", "AGENTS.md", "skills"}) do testing.expect(t, !login_private(c, n), n)
	for n in ([?]string{"antigravity-oauth-token", "antigravity-oauth-token-unified", "google_accounts.json", "oauth_creds.json", "a.db-wal"}) do testing.expect(t, login_private(g, n), n)
	for n in ([?]string{"settings.json", "GEMINI.md", "conversations", "mcp-oauth-tokens.json"}) do testing.expect(t, !login_private(g, n), n)
}

// Several agents in one space, and "any other with room".
@(test)
test_space_accounts_of_several_agents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("several")
	defer lht_free(&s)
	now := diri_now_unix()
	for p in Agent_Provider do if login_has_accounts(p) do testing.expect(t, accounts_space_set(&s, "work", p, fmt.tprintf("%s-two", provider_name(p)), BACKUP_ANY))
	_ = accounts_space_set(&s, "home", .Grok, "grok-one", "")
	sb := strings.builder_make(context.temp_allocator)
	accounts_write_json(&sb, &s, false)
	v, err := json.parse_string(strings.to_string(sb), allocator = context.temp_allocator)
	if !testing.expect(t, err == nil, strings.to_string(sb)) do return
	b: Accounts_Store
	accounts_parse_obj(&b, v.(json.Object))
	defer {
		accounts_clear(&b)
		delete(b.accounts)
		delete(b.space_assigns)
		delete(b.host_assigns)
		delete(b.diri1_done)
	}
	testing.expect_value(t, len(b.space_assigns), 5)
	for p in Agent_Provider do if login_has_accounts(p) {
		x := space_account_find(&b, p, "work")
		testing.expectf(t, x != nil && x.use == fmt.tprintf("%s-two", provider_name(p)) && x.backup == BACKUP_ANY, "%v", p)
	}

	// Codex runs out: Codex goes on elsewhere, the others stay where they are.
	append(&s.accounts, Account{id = strings.clone("codex-three"), name = strings.clone("three@x.test"), provider = .Codex, has_login = true})
	name, ok := accounts_on_limit(&s, .Codex, "codex-two", now + 3600, now, "work")
	testing.expect(t, ok && name == "three@x.test", name) // the next after it
	testing.expect_value(t, accounts_for_space(&s, .Grok, "work", now).use.id, "grok-two")
	name, ok = accounts_on_limit(&s, .Codex, "codex-three", now + 600, now, "work")
	testing.expect(t, ok && name == "one@x.test", name)
	_, ok = accounts_on_limit(&s, .Codex, "codex-one", now + 60, now, "work")
	testing.expect(t, !ok)
	testing.expect_value(t, space_account_next_reset(&s, .Codex, "work", now), now + 60) // whichever is back first

	// Colleagues share a Codex workspace, not a plan's limit.
	for &a in s.accounts do if a.provider == .Codex do replace_str(&a.ident, "ws")
	accounts_mark_twins(&s)
	testing.expect_value(t, len(accounts_choices(&s, .Codex)), 3)
	replace_str(&accounts_find(&s, "codex-three").name, "two@x.test")
	accounts_mark_twins(&s)
	testing.expect_value(t, len(accounts_choices(&s, .Codex)), 2)
}

// Real turns through the daemon for every agent but Claude (space_accounts_tests.odin has its own), with a
// stand-in that notes the login it can read: two spaces at once, two logins.
@(test)
test_login_home_turns_end_to_end :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // a shell script
	diri_posix_ignore_sigpipe()
	defer free_all(context.temp_allocator)
	saved, saved_bin := g_accounts, g_ask_agent_bin_override
	g_accounts = lht_store("e2e")
	dir := g_accounts.dir
	d: Daemon
	d.listen_fd = -1
	d.prewarm = {pid = -1, stdin_fd = -1, stdout_fd = -1, stderr_fd = -1}
	d.state_path = fmt.tprintf("%s/state.json", dir)
	store_state_init(&d.state)
	defer {
		for &j in d.jobs {
			if j.pid > 0 && !j.exited do diri_proc_kill_group(j.pid)
			daemon_job_destroy(&j)
		}
		delete(d.jobs)
		delete(d.reap_pids); delete(d.reap_hard)
		store_state_destroy(&d.state)
		turn_resume_daemon_destroy(&d.turn_resume)
		lht_free(&g_accounts)
		g_accounts, g_ask_agent_bin_override = saved, saved_bin
	}
	bin := fmt.tprintf("%s/agent.sh", dir)
	lht_file(bin, fmt.tprintf(`#!/bin/sh
case "$1" in --gemini_dir=*) g=${{1#--gemini_dir=}};; esac
case "$*" in
*app-server*) n=codex; f="${{CODEX_HOME:-%s/.codex}}/auth.json";;
*gemini_dir*|*acp*) n=gemini; f="${{g:-%[0]s/.gemini}}/antigravity-cli/antigravity-oauth-token";;
*) n=grok; f="${{GROK_AUTH_PATH:-%[0]s/.grok/auth.json}}";;
esac
echo "$n $(basename "$PWD") $(cat "$f")" >> '%s/log'
exit 1
`, g_accounts.home, dir))
	_ = os.chmod(bin, {.Read_User, .Write_User, .Execute_User})
	agents := [3]Agent_Provider{.Codex, .Gemini, .Grok}
	for p in agents do g_ask_agent_bin_override[p] = bin
	lht_file(fmt.tprintf("%s/spaces.json", dir), fmt.tprintf(`{{"version":1,"spaces":[{{"id":"aaaaaaaa","name":"Personal","projects":["%s/home"]}},{{"id":"bbbbbbbb","name":"Work","projects":["%[0]s/work"]}}]}}`, dir))
	for name in ([2]string{"home", "work"}) {
		acc_mkdirs(fmt.tprintf("%s/%s", dir, name))
		append(&d.state.groups, Store_Group{name = strings.clone(name), path = strings.clone(fmt.tprintf("%s/%s", dir, name))})
	}
	models := [3]string{"gpt-5.5", "gemini-3.5-flash-high", "grok-4.5"}
	for id, i in models {
		p := model_spec_by_id(id).provider
		testing.expectf(t, p == agents[i], "%s is %v", id, p)
		_ = accounts_space_set(&g_accounts, "bbbbbbbb", p, fmt.tprintf("%s-two", provider_name(p)), "")
		for k in 0 ..< 2 {
			append(&d.state.threads, Store_Thread{id = strings.clone(fmt.tprintf("t-%d-%d", i, k)), title = strings.clone("Named"), named = true, group_idx = k, model_id = strings.clone(id)})
			g := d.state.groups[k].path
			daemon_launch_thread_turn(&d, len(d.state.threads) - 1, model_spec_by_id(id), "who are you", g, nil, false, defer_sync = true)
		}
	}
	testing.expect_value(t, len(d.jobs), 6)
	for start := time.tick_now(); time.duration_seconds(time.tick_since(start)) < 20 && strings.count(lht_read(fmt.tprintf("%s/log", dir)), "\n") < 6; {
		time.sleep(5 * time.Millisecond)
		daemon_poll_jobs(&d)
	}
	log := lht_read(fmt.tprintf("%s/log", dir))
	for id in models {
		p := model_spec_by_id(id).provider
		for who, k in ([2]string{"one", "two"}) {
			line := fmt.tprintf("%s %s %s\n", provider_name(p), k == 0 ? "home" : "work", lht_login(p, who))
			testing.expectf(t, strings.count(log, line) == 1, "no %q in\n%s", line, log)
		}
	}
}

// Someone signs in to another account from a terminal, in the folder everything shares. A chat that is on
// the first one stays on it, and that other login is left as it is.
@(test)
test_login_home_changed_from_a_terminal :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s := lht_store("terminal")
	defer lht_free(&s)
	_ = accounts_refresh(&s)
	for p in ([3]Agent_Provider{.Codex, .Gemini, .Grok}) {
		one := accounts_find(&s, fmt.tprintf("%s-one", provider_name(p)))
		live := login_live_path(s.home, p)
		_ = accounts_space_set(&s, "work", p, one.id, "")
		// Renewed there first: the same login, so the account's own copy gets it.
		time.sleep(20 * time.Millisecond)
		renewed, _ := strings.replace_all(lht_login(p, "one"), "}", " }", context.temp_allocator)
		lht_file(live, renewed)
		who, said := lht_argv(&s, p, "work", "agent", "go")
		testing.expectf(t, who == one.id && said == "agent go", "%v: %s", p, said)
		data, _, _ := login_slot_read(&s, one)
		testing.expectf(t, string(data) == renewed, "%v", p)

		time.sleep(20 * time.Millisecond)
		lht_file(live, lht_login(p, "other"))
		_ = accounts_refresh(&s)
		for space in ([2]string{"work", "home"}) { // one that names it, and one that goes by the account in use
			who, said = lht_argv(&s, p, space, "agent", "go")
			testing.expectf(t, who == one.id && strings.contains(said, one.id) && said != "agent go", "%v %s: %s", p, space, said)
		}
		data, _, _ = login_slot_read(&s, one)
		testing.expectf(t, string(data) == renewed, "%v: the login it runs on", p)
		testing.expectf(t, lht_read(live) == lht_login(p, "other"), "%v: the terminal's own", p)

		// Another account is put in use: the stranger's login isn't taken for the first one's.
		testing.expect(t, accounts_activate(&s, accounts_find(&s, fmt.tprintf("%s-two", provider_name(p)))))
		data, _, _ = login_slot_read(&s, one)
		testing.expectf(t, string(data) == renewed, "%v", p)
		// And the first one again: the shared folder is its own once more.
		testing.expect(t, accounts_activate(&s, one))
		who, said = lht_argv(&s, p, "work", "agent", "go")
		testing.expectf(t, who == one.id && said == "agent go" && lht_read(live) == renewed, "%v: %s", p, said)
	}
	// An API key isn't the account either, nor is a colleague in the same Codex workspace.
	one := accounts_find(&s, "codex-one")
	live := login_live_path(s.home, .Codex)
	testing.expect(t, login_live_holds(&s, one))
	lht_file(live, `{"OPENAI_API_KEY":"k","tokens":null}`)
	testing.expect(t, !login_live_holds(&s, one))
	mara, ben := `{"tokens":{"account_id":"ws","id_token":"h.eyJlbWFpbCI6Im1hcmFAeC50ZXN0In0.s"}}`, `{"tokens":{"account_id":"ws","id_token":"h.eyJlbWFpbCI6ImJlbkB4LnRlc3QifQ.s"}}`
	_ = login_slot_write(&s, one, transmute([]u8)mara)
	lht_file(live, ben)
	testing.expect(t, !login_live_holds(&s, one))
	lht_file(live, mara)
	testing.expect(t, login_live_holds(&s, one))
}
