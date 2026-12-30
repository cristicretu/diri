package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// On a scratch HOME with made-up logins. The whole flow against a daemon is t_accounts in
// scripts/phone_e2e.py.

@(private = "file")
pa_store :: proc(s: ^Accounts_Store, name: string) -> (dir: string) {
	dir = fmt.tprintf("%s/diri-pacc-%s-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid())
	os.remove_all(dir)
	_ = os.make_directory_all(fmt.tprintf("%s/home", dir))
	s^ = {}
	s.home = strings.clone(fmt.tprintf("%s/home", dir))
	accounts_load(s, fmt.tprintf("%s/diri", dir))
	return
}

@(private = "file")
pa_free :: proc(s: ^Accounts_Store, dir: string) {
	accounts_clear(s)
	delete(s.accounts)
	delete(s.dir)
	delete(s.home)
	os.remove_all(dir)
}

@(private = "file")
pa_login :: proc(dir, email: string) {
	_ = os.make_directory_all(dir)
	_ = os.write_entire_file(fmt.tprintf("%s/.claude.json", dir), fmt.tprintf(`{{"oauthAccount":{{"emailAddress":"%s","secret":"tok-1"}}}}`, email))
}

@(test)
test_phone_accounts_list_says_what_the_mac_says :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := pa_store(&s, "list")
	defer pa_free(&s, dir)
	pa_login(s.home, "me@home.test")
	id, _, _ := accounts_add(&s, .Claude)
	pa_login(accounts_own_slot_dir(&s, accounts_find(&s, id)), "work@corp.test")
	_ = accounts_refresh(&s)
	accounts_find(&s, id).limited_until = 2000
	testing.expect(t, accounts_host_set(&s, "forge", .Claude, id))
	out :: proc(s: ^Accounts_Store, now: i64) -> string {
		sb := strings.builder_make(context.temp_allocator)
		phone_accounts_json(&sb, s, now)
		return strings.to_string(sb)
	}
	got := out(&s, 1000)
	testing.expect_value(t, got, fmt.tprintf(`{{"rotate":false,"accounts":[{{"id":"claude-default","agent":"claude","name":"me@home.test","active":true,"signedIn":true,"removable":false}},{{"id":"%s","agent":"claude","name":"work@corp.test","active":false,"signedIn":true,"removable":true,"limitedUntil":2000000,"hosts":["forge"]}}]`, id))
	testing.expect(t, !strings.contains(out(&s, 3000), "limitedUntil"), "a limit that is over")
}

@(test)
test_phone_signin_goes_where_the_agent_reads_it :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := pa_store(&s, "cmd")
	defer pa_free(&s, dir)
	testing.expect_value(t, phone_signin_cmd(&s, .Claude, nil), "claude auth login")
	testing.expect_value(t, phone_signin_cmd(&s, .Codex, nil), "codex login")
	testing.expect_value(t, phone_signin_cmd(&s, .Gemini, nil), "agy login")
	testing.expect_value(t, phone_signin_cmd(&s, .Grok, nil), "grok login")
	id, _, _ := accounts_add(&s, .Claude)
	testing.expect_value(t, phone_signin_cmd(&s, .Claude, accounts_find(&s, "claude-default")), "claude auth login")
	// Claude reads the store of the account in use; Codex always its own folder.
	a := accounts_find(&s, id)
	replace_str(&s.active[.Claude], id)
	testing.expect(t, strings.contains(phone_signin_cmd(&s, .Claude, a), accounts_own_slot_dir(&s, a)))
	c := accounts_new_entry(&s, .Codex, "c")
	testing.expect(t, strings.contains(phone_signin_cmd(&s, .Codex, c), accounts_own_slot_dir(&s, c)))
	replace_str(&s.active[.Codex], c.id)
	testing.expect_value(t, phone_signin_cmd(&s, .Codex, c), "codex login")

	testing.expect_value(t, phone_signin_line("codex login", .Posix), "codex login && exit")
	testing.expect_value(t, phone_signin_line("codex login", .PowerShell), "codex login; if ($LASTEXITCODE -eq 0) { exit }")
	testing.expect_value(t, phone_signin_line(""), "")
}

@(test)
test_phone_signin_given_up_changes_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := pa_store(&s, "settle")
	defer pa_free(&s, dir)
	pa_login(s.home, "me@home.test")
	id, _, _ := accounts_add(&s, .Claude)
	gone := strings.clone(id, context.temp_allocator)
	phone_signin_settle(&s, gone, true)
	testing.expect(t, accounts_find(&s, gone) == nil, "added for a sign-in nobody finished")
	testing.expect_value(t, len(s.accounts), 1)

	// An account that reads Diri 1.0's store keeps it until its own login is there.
	a := accounts_new_entry(&s, .Claude, "old")
	kept := strings.clone(a.id, context.temp_allocator)
	store := fmt.tprintf("%s/one-point-oh", dir)
	_ = os.make_directory_all(store)
	replace_str(&a.store, store)
	_ = phone_signin_cmd(&s, .Claude, a)
	phone_signin_settle(&s, kept, false)
	testing.expect_value(t, accounts_find(&s, kept).store, store)
	pa_login(accounts_own_slot_dir(&s, accounts_find(&s, kept)), "new@home.test")
	phone_signin_settle(&s, kept, false)
	a = accounts_find(&s, kept)
	testing.expect(t, a.has_login && len(a.store) == 0 && a.name == "new@home.test")
}

@(test)
test_phone_chat_offers_the_sign_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := Store_Thread{model_id = CLAUDE_DEFAULT_MODEL_ID}
	Case :: struct {err: string, want: bool}
	for c in ([?]Case{
		{"Not logged in · Please run /login", true},
		{"\x1b[31mAPI Error: 401 {\"error\":{\"type\":\"authentication_error\"}}\x1b[0m", true},
		{"", false},
		{"claude: command not found", false},
		{"mcp server linear: unauthorized", false},
		{"API Error: 529 overloaded", false},
	}) {
		th.last_error = c.err
		p, ok := phone_chat_signin(&th)
		testing.expectf(t, ok == c.want && (!ok || p == .Claude), "%q", c.err)
	}
	th.last_error = "Not logged in"
	th.host = "forge"
	_, on_host := phone_chat_signin(&th)
	testing.expect(t, !on_host, "that CLI isn't on this computer")
}
