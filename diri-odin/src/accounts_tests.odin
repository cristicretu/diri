package diri

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Every test here runs on a scratch HOME and a scratch Diri dir: fake credential stores only.

@(private = "file")
at_store :: proc(s: ^Accounts_Store, name: string) -> (dir: string) {
	dir = fmt.tprintf("%s/diri-acc-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), diri_now_unix())
	_ = os.make_directory_all(fmt.tprintf("%s/home", dir))
	s^ = {}
	s.home = strings.clone(fmt.tprintf("%s/home", dir))
	accounts_load(s, fmt.tprintf("%s/diri", dir))
	return
}

@(private = "file")
at_free :: proc(s: ^Accounts_Store, dir: string) {
	accounts_clear(s)
	delete(s.accounts)
	delete(s.dir)
	delete(s.home)
	os.remove_all(dir)
}

@(private = "file")
at_write :: proc(path, text: string) {
	if i := strings.last_index_byte(path, '/'); i > 0 do _ = os.make_directory_all(path[:i])
	_ = os.write_entire_file(path, text)
}

@(private = "file")
at_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

// A fake Codex auth.json: fake tokens, a real-shaped ID token naming `email`.
@(private = "file")
at_codex_auth :: proc(account_id, email, marker: string) -> string {
	payload := fmt.tprintf(`{{"email":"%s"}}`, email)
	enc, _ := base64.encode(transmute([]u8)payload, allocator = context.temp_allocator)
	enc_s, _ := strings.replace_all(string(enc), "=", "", context.temp_allocator)
	return fmt.tprintf(`{{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{{"id_token":"eyJhbGciOiJub25lIn0.%s.sig","access_token":"fake-access-%s","refresh_token":"fake-refresh-%s","account_id":"%s"}},"last_refresh":"2026-12-08T00:00:00Z"}}`, enc_s, marker, marker, account_id)
}

@(private = "file")
at_mode :: proc(path: string) -> u32 {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil do return 0
	return transmute(u32)fi.mode & 0o777
}

@(test)
test_accounts_claude_store_with_fake_home :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "claude")
	defer at_free(&s, dir)
	at_write(fmt.tprintf("%s/.claude.json", s.home), `{"oauthAccount":{"emailAddress":"me@home.test"}}`)

	id, cmd, ok := accounts_add(&s, .Claude)
	testing.expect(t, ok)
	testing.expect_value(t, len(s.accounts), 2) // the login in use + the new one
	def := accounts_find(&s, "claude-default")
	testing.expect(t, def != nil && def.builtin && def.has_login)
	testing.expect_value(t, def.name, "me@home.test")
	testing.expect_value(t, s.active[.Claude], "claude-default")
	acc := accounts_find(&s, id)
	slot := accounts_slot_dir(&s, acc)
	testing.expect(t, !acc.has_login, "waits for its sign-in")
	testing.expect(t, strings.contains(cmd, fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR='%s'", slot)) && strings.has_suffix(cmd, "claude auth login"), cmd)
	testing.expect_value(t, at_mode(slot), u32(0o700))
	testing.expect_value(t, at_mode(accounts_path(&s)), u32(0o600))

	// The sign-in tab leaves the account record in the slot.
	at_write(fmt.tprintf("%s/.claude.json", slot), `{"oauthAccount":{"emailAddress":"work@corp.test"}}`)
	testing.expect(t, accounts_refresh(&s))
	acc = accounts_find(&s, id)
	testing.expect(t, acc.has_login)
	testing.expect_value(t, acc.name, "work@corp.test")

	// The default login adds nothing to argv; a stored account points Claude at its store.
	argv := make([dynamic]cstring, 0, 4, context.temp_allocator)
	append(&argv, cstring("claude"), cstring("-p"), nil)
	testing.expect_value(t, accounts_apply_argv(&s, .Claude, &argv), "claude-default")
	testing.expect_value(t, len(argv), 3)
	testing.expect(t, accounts_activate(&s, acc))
	testing.expect_value(t, accounts_apply_argv(&s, .Claude, &argv), id)
	testing.expect_value(t, string(argv[0]), "/usr/bin/env")
	testing.expect_value(t, string(argv[1]), fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", slot))
	testing.expect_value(t, string(argv[2]), "claude")

	// Saved and read back; the client copy carries no Codex ids and no paths.
	n: Accounts_Store
	n.home = s.home
	accounts_load(&n, s.dir)
	defer {accounts_clear(&n); delete(n.accounts); delete(n.dir)}
	testing.expect_value(t, len(n.accounts), 2)
	testing.expect_value(t, n.active[.Claude], id)
	ev := accounts_build_event(&s)
	testing.expect(t, !strings.contains(ev, slot), ev)
}

@(test)
test_accounts_codex_switch_swaps_auth_file :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "codex")
	defer at_free(&s, dir)
	live := fmt.tprintf("%s/.codex/auth.json", s.home)
	at_write(live, at_codex_auth("acct-A", "a@team.test", "A1"))
	_ = os.write_entire_file(fmt.tprintf("%s/.codex/config.toml", s.home), "model = \"gpt-5\"\n")

	id2, cmd, ok := accounts_add(&s, .Codex)
	testing.expect(t, ok)
	testing.expect_value(t, len(s.accounts), 2)
	a1 := &s.accounts[0]
	testing.expect(t, a1.has_login && a1.ident == "acct-A" && a1.name == "a@team.test")
	testing.expect_value(t, s.active[.Codex], a1.id)
	slot2 := accounts_slot_dir(&s, accounts_find(&s, id2))
	testing.expect_value(t, cmd, fmt.tprintf("env CODEX_HOME='%s' codex login", slot2))

	at_write(fmt.tprintf("%s/auth.json", slot2), at_codex_auth("acct-B", "b@team.test", "B1"))
	_ = accounts_refresh(&s)
	// Codex refreshed A's tokens while it was in use: the switch keeps them.
	at_write(live, at_codex_auth("acct-A", "a@team.test", "A2"))
	testing.expect(t, accounts_activate(&s, accounts_find(&s, id2)))
	testing.expect(t, strings.contains(at_read(live), "fake-access-B1"))
	testing.expect_value(t, at_mode(live), u32(0o600))
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/auth.json", accounts_slot_dir(&s, &s.accounts[0]))), "fake-access-A2"))
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/logins/codex/previous-auth.json", s.dir)), "fake-access-A2"))
	testing.expect_value(t, at_read(fmt.tprintf("%s/.codex/config.toml", s.home)), "model = \"gpt-5\"\n") // nothing else touched

	// A live file that belongs to someone else is never saved over B's slot.
	at_write(live, at_codex_auth("acct-X", "x@else.test", "X1"))
	testing.expect(t, accounts_activate(&s, &s.accounts[0]))
	testing.expect(t, strings.contains(at_read(fmt.tprintf("%s/auth.json", slot2)), "fake-access-B1"))
	testing.expect(t, strings.contains(at_read(live), "fake-access-A2"))

	// A symlinked live file is refused, not followed.
	os.remove(live)
	target := fmt.tprintf("%s/elsewhere.json", dir)
	at_write(target, "{}")
	_ = os.symlink(target, live)
	testing.expect(t, !accounts_activate(&s, accounts_find(&s, id2)))
	testing.expect_value(t, at_read(target), "{}")
}

@(private = "file")
at_claude_trio :: proc(s: ^Accounts_Store) -> (a, b, c: string) {
	at_write(fmt.tprintf("%s/.claude.json", s.home), `{"oauthAccount":{"emailAddress":"one@x.test"}}`)
	b, _, _ = accounts_add(s, .Claude)
	c, _, _ = accounts_add(s, .Claude)
	at_write(fmt.tprintf("%s/.claude.json", accounts_slot_dir(s, accounts_find(s, b))), `{"oauthAccount":{"emailAddress":"two@x.test"}}`)
	at_write(fmt.tprintf("%s/.claude.json", accounts_slot_dir(s, accounts_find(s, c))), `{"oauthAccount":{"emailAddress":"three@x.test"}}`)
	_ = accounts_refresh(s)
	return "claude-default", b, c
}

@(test)
test_accounts_rotation_picks_next_free :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "rot")
	defer at_free(&s, dir)
	a, b, c := at_claude_trio(&s)
	now := LT_NOW

	// Off: the limit is recorded, nobody switches.
	name, ok := accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, !ok)
	testing.expect_value(t, accounts_find(&s, a).limited_until, now + 3600)
	testing.expect_value(t, s.active[.Claude], a)

	s.rotate = true
	accounts_find(&s, a).limited_until = 0
	name, ok = accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, ok)
	testing.expect_value(t, name, "two@x.test")
	testing.expect_value(t, s.active[.Claude], b)

	// b runs out too: c, skipping a (still limited).
	name, ok = accounts_on_limit(&s, .Claude, b, now + 7200, now)
	testing.expect(t, ok && name == "three@x.test")
	testing.expect_value(t, s.active[.Claude], c)

	// A second session that was still on a when the first one moved follows to c.
	name, ok = accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, ok && name == "three@x.test")

	// Wrapping: after c, a is free again once its reset has passed.
	name, ok = accounts_on_limit(&s, .Claude, c, now + 9000, now + 4000)
	testing.expect(t, ok && name == "one@x.test")
	testing.expect_value(t, s.active[.Claude], a)
}

@(test)
test_accounts_never_rotate_to_limited :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Accounts_Store
	dir := at_store(&s, "lim")
	defer at_free(&s, dir)
	a, b, c := at_claude_trio(&s)
	now := LT_NOW
	s.rotate = true
	accounts_find(&s, b).limited_until = now + 600
	accounts_find(&s, c).has_login = false // never signed in
	name, ok := accounts_on_limit(&s, .Claude, a, now + 3600, now)
	testing.expect(t, !ok, name)
	testing.expect_value(t, s.active[.Claude], a)
	testing.expect(t, accounts_next_free(&s, .Claude, a, now) == nil)
	// An unknown reset still marks the account for a while.
	_, _ = accounts_on_limit(&s, .Claude, a, 0, now)
	testing.expect_value(t, accounts_find(&s, a).limited_until, now + LIMIT_UNKNOWN_RETRY)
	// Gemini has no accounts to rotate.
	_, ok = accounts_on_limit(&s, .Gemini, "gemini-1", now + 60, now)
	testing.expect(t, !ok)
}
