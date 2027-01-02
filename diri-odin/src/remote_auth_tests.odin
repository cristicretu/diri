package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "../sysport/posix"
import rp "../rproto"

@(private = "file")
ra_make_temp_dir :: proc(tag: string) -> string {
	dir := fmt.aprintf("/tmp/dra-%s-%d", tag, posix.getpid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
ra_write :: proc(path, body: string) {
	if i := strings.last_index_byte(path, '/'); i > 0 {
		_ = os.make_directory_all(path[:i])
	}
	_ = os.write_entire_file(path, transmute([]u8)body)
}

@(private = "file")
ra_read :: proc(path: string) -> string {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return ""
	return string(data)
}

@(test)
test_gemini_accounts_lifecycle :: proc(t: ^testing.T) {
	root := ra_make_temp_dir("gem")
	defer { _ = os.remove_all(root); delete(root) }
	home := fmt.tprintf("%s/home", root)
	dir := fmt.tprintf("%s/data", root)
	_ = os.make_directory_all(home)
	_ = os.make_directory_all(dir)

	// Existing local agy login before adding any accounts.
	live := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", home)
	ra_write(live, `{"token":"tok-1","auth_method":"oauth","id_token_email":"one@example.com"}`)

	s: Accounts_Store
	s.home = home
	accounts_load(&s, dir)
	defer {
		accounts_clear(&s)
		delete(s.dir)
		delete(s.accounts)
		delete(s.host_assigns)
		delete(s.diri1_done)
	}

	// Adding a second Gemini account snapshots the existing login into slot 1.
	id2, cmd, ok := accounts_add(&s, .Gemini)
	testing.expect(t, ok)
	testing.expect(t, strings.contains(cmd, "agy login"), cmd)
	testing.expect_value(t, accounts_count(&s, .Gemini), 2)
	a1 := accounts_find(&s, s.active[.Gemini])
	testing.expect(t, a1 != nil && a1.has_login)
	testing.expect_value(t, a1.name, "one@example.com")

	// Simulate `env HOME=<slot2> agy login` writing into <slot2>/.gemini/antigravity-cli/antigravity-oauth-token.
	a2 := accounts_find(&s, id2)
	testing.expect(t, a2 != nil && !a2.has_login)
	slot2 := accounts_slot_dir(&s, a2)
	ra_write(fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", slot2),
		`{"token":"tok-2","auth_method":"oauth","id_token_email":"two@example.com"}`)
	testing.expect(t, accounts_refresh(&s))
	testing.expect(t, a2.has_login)
	testing.expect_value(t, a2.name, "two@example.com")

	// Refresh live token of account 1 in place, then switch to account 2: refreshed token is saved back to slot 1.
	ra_write(live, `{"token":"tok-1-refreshed","auth_method":"oauth","id_token_email":"one@example.com"}`)
	testing.expect(t, accounts_activate(&s, a2))
	testing.expect_value(t, s.active[.Gemini], a2.id)
	testing.expect(t, strings.contains(ra_read(live), "tok-2"))
	testing.expect(t, strings.contains(ra_read(fmt.tprintf("%s/antigravity-oauth-token", accounts_slot_dir(&s, a1))), "tok-1-refreshed"))

	// Usage limit rotation works for Gemini too.
	s.rotate = true
	next_name, rok := accounts_on_limit(&s, .Gemini, a2.id, diri_now_unix() + 3600, diri_now_unix())
	testing.expect(t, rok)
	testing.expect_value(t, next_name, "one@example.com")
	testing.expect_value(t, s.active[.Gemini], a1.id)
	testing.expect(t, strings.contains(ra_read(live), "tok-1-refreshed"))
}

// agy 1.6 saves new logins as antigravity-oauth-token-unified: Diri sees them, in the live home
// and in a slot, and switching accounts writes the file agy reads.
@(test)
test_gemini_accounts_unified_token :: proc(t: ^testing.T) {
	root := ra_make_temp_dir("gemu")
	defer { _ = os.remove_all(root); delete(root) }
	home := fmt.tprintf("%s/home", root)
	dir := fmt.tprintf("%s/data", root)
	_ = os.make_directory_all(home)
	_ = os.make_directory_all(dir)

	// Neither: the older name. One: that one. Both: the newer.
	legacy := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", home)
	live := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token-unified", home)
	testing.expect_value(t, gemini_token_path(home), legacy)
	ra_write(legacy, `{"token":"old","id_token_email":"old@example.com"}`)
	testing.expect_value(t, gemini_token_path(home), legacy)
	ra_write(live, `{"token":"tok-1","id_token_email":"one@example.com"}`)
	past := time.time_add(time.now(), -time.Hour)
	_ = os.change_times(legacy, past, past)
	testing.expect_value(t, gemini_token_path(home), live)
	_ = os.change_times(live, time.time_add(past, -time.Hour), time.time_add(past, -time.Hour))
	testing.expect_value(t, gemini_token_path(home), legacy)
	_ = os.remove(legacy)
	testing.expect_value(t, gemini_token_path(home), live)

	s: Accounts_Store
	s.home = home
	accounts_load(&s, dir)
	defer {
		accounts_clear(&s)
		delete(s.dir)
		delete(s.accounts)
		delete(s.host_assigns)
		delete(s.diri1_done)
	}

	id2, _, ok := accounts_add(&s, .Gemini)
	testing.expect(t, ok)
	testing.expect_value(t, accounts_count(&s, .Gemini), 2)
	a1 := accounts_find(&s, s.active[.Gemini])
	testing.expect(t, a1 != nil && a1.has_login)

	a2 := accounts_find(&s, id2)
	slot2 := accounts_slot_dir(&s, a2)
	ra_write(fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token-unified", slot2), `{"token":"tok-2","id_token_email":"two@example.com"}`)
	testing.expect(t, accounts_refresh(&s))
	testing.expect(t, a2.has_login)
	testing.expect_value(t, a2.name, "two@example.com")

	testing.expect(t, accounts_activate(&s, a2))
	testing.expect(t, strings.contains(ra_read(live), "tok-2"))
	testing.expect(t, !os.exists(legacy))
}

@(test)
test_host_account_assign_persistence :: proc(t: ^testing.T) {
	root := ra_make_temp_dir("hassign")
	defer { _ = os.remove_all(root); delete(root) }
	home := fmt.tprintf("%s/home", root)
	dir := fmt.tprintf("%s/data", root)
	_ = os.make_directory_all(home)
	_ = os.make_directory_all(dir)

	s: Accounts_Store
	s.home = home
	accounts_load(&s, dir)
	defer {
		accounts_clear(&s)
		delete(s.dir)
		delete(s.accounts)
		delete(s.host_assigns)
		delete(s.diri1_done)
	}
	a1 := accounts_new_entry(&s, .Claude, "work@co.com")
	a1.has_login = true
	a1_id := strings.clone(a1.id, context.temp_allocator)
	_ = accounts_save(&s)

	// Default summary: Same as this Mac.
	testing.expect_value(t, remote_host_accounts_summary(.EN, &s, "forge"), "Same as this Mac")

	// Assign Claude to a1 and Gemini to host's own login.
	testing.expect(t, accounts_host_set(&s, "forge", .Claude, a1_id))
	testing.expect(t, accounts_host_set(&s, "forge", .Gemini, HOST_ACCOUNT_OWN))
	testing.expect_value(t, accounts_host_get(&s, "forge", .Claude), a1_id)
	testing.expect_value(t, accounts_host_get(&s, "forge", .Gemini), HOST_ACCOUNT_OWN)
	testing.expect_value(t, accounts_host_get(&s, "forge", .Codex), "")

	hosts := accounts_hosts_for_account(&s, a1_id)
	testing.expect_value(t, len(hosts), 1)
	testing.expect_value(t, hosts[0], "forge")
	testing.expect_value(t, remote_host_accounts_summary(.EN, &s, "forge"), "Claude: work@co.com · Gemini: host's own")

	// Reload from disk and confirm host_accounts persisted.
	s2: Accounts_Store
	s2.home = home
	accounts_load(&s2, dir)
	defer {
		accounts_clear(&s2)
		delete(s2.dir)
		delete(s2.accounts)
		delete(s2.host_assigns)
		delete(s2.diri1_done)
	}
	testing.expect_value(t, accounts_host_get(&s2, "forge", .Claude), a1_id)
	testing.expect_value(t, accounts_host_get(&s2, "forge", .Gemini), HOST_ACCOUNT_OWN)

	// Removing the account clears host assignments pointing to it, leaving HOST_ACCOUNT_OWN intact.
	testing.expect(t, accounts_remove(&s2, a1_id))
	testing.expect_value(t, accounts_host_get(&s2, "forge", .Claude), "")
	testing.expect_value(t, accounts_host_get(&s2, "forge", .Gemini), HOST_ACCOUNT_OWN)
}

@(test)
test_remote_auth_claude_extract_and_resolve :: proc(t: ^testing.T) {
	// Exact verbatim extraction preserves 13-digit integer timestamps and drops mcpOAuth.
	raw := `{"mcpOAuth":{"srv":{"token":"local-only"}},"claudeAiOauth":{"accessToken":"at-1","refreshToken":"rt-1","expiresAt":1797512345678,"scopes":["user:inference"]}}`
	out, ok := remote_auth_extract_json_member(transmute([]u8)raw, "claudeAiOauth")
	testing.expect(t, ok)
	testing.expect_value(t, string(out), `{"claudeAiOauth":{"accessToken":"at-1","refreshToken":"rt-1","expiresAt":1797512345678,"scopes":["user:inference"]}}`)
	testing.expect(t, !strings.contains(string(out), "mcpOAuth"))

	// Resolution with Keychain override vs file fallback + HOST_ACCOUNT_OWN.
	root := ra_make_temp_dir("resolve")
	defer { _ = os.remove_all(root); delete(root) }
	home := fmt.tprintf("%s/home", root)
	dir := fmt.tprintf("%s/data", root)
	_ = os.make_directory_all(home)
	_ = os.make_directory_all(dir)

	s: Accounts_Store
	s.home = home
	accounts_load(&s, dir)
	defer {
		accounts_clear(&s)
		delete(s.dir)
		delete(s.accounts)
		delete(s.host_assigns)
		delete(s.diri1_done)
	}

	// Zero-config default: even with empty catalog, local ~/.gemini/antigravity-cli/antigravity-oauth-token resolves.
	ra_write(fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", home), `{"token":"def-gem","id_token_email":"me@g.com"}`)
	res_gem := remote_auth_resolve(&s, "vps1", .Gemini)
	testing.expect_value(t, res_gem.mode, Remote_Auth_Mode.Synced)
	testing.expect_value(t, res_gem.slot, "default")
	testing.expect(t, strings.contains(string(res_gem.data), "def-gem"))

	// Keychain override for a Claude slot.
	a_cl := accounts_new_entry(&s, .Claude, "kc@co.com")
	a_cl.has_login = true
	replace_str(&s.active[.Claude], a_cl.id)
	want_svc := remote_auth_claude_keychain_service(accounts_slot_dir(&s, a_cl))
	@(static) seen_svc: string
	seen_svc = ""
	saved_kc := g_remote_auth_keychain_override
	defer g_remote_auth_keychain_override = saved_kc
	g_remote_auth_keychain_override = proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool) {
		seen_svc = strings.clone(service, context.temp_allocator)
		return transmute([]u8)strings.clone(`{"mcpOAuth":{"x":1},"claudeAiOauth":{"accessToken":"from-kc","expiresAt":1799999999000}}`, allocator), true
	}
	res_cl := remote_auth_resolve(&s, "vps1", .Claude)
	testing.expect_value(t, res_cl.mode, Remote_Auth_Mode.Synced)
	testing.expect_value(t, seen_svc, want_svc)
	testing.expect_value(t, res_cl.env_kv, fmt.tprintf("DIRI_CLAUDE_AUTH_SLOT=%s", a_cl.id))
	testing.expect(t, strings.contains(string(res_cl.data), "from-kc"))
	testing.expect(t, !strings.contains(string(res_cl.data), "mcpOAuth"))

	// Host's own login opt-out skips syncing.
	testing.expect(t, accounts_host_set(&s, "vps1", .Claude, HOST_ACCOUNT_OWN))
	res_own := remote_auth_resolve(&s, "vps1", .Claude)
	testing.expect_value(t, res_own.mode, Remote_Auth_Mode.Host_Own)
}

// Two Keychain items can share Claude's name. The one under the person's name is Claude's.
@(test)
test_claude_keychain_asks_for_the_users_item :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	asks := claude_keychain_asks("Claude Code-credentials", "mara")
	if !testing.expect_value(t, len(asks), 2) do return
	testing.expect_value(t, strings.join(asks[0], " ", context.temp_allocator), "/usr/bin/security find-generic-password -a mara -s Claude Code-credentials -w")
	testing.expect_value(t, strings.join(asks[1], " ", context.temp_allocator), "/usr/bin/security find-generic-password -s Claude Code-credentials -w")
	testing.expect_value(t, len(claude_keychain_asks("Claude Code-credentials", "")), 1)
}

@(test)
test_remote_settings_accounts_popover :: proc(t: ^testing.T) {
	app := new(App_State)
	defer free(app)
	saved_rem, saved_set := g_remote, g_rset
	defer { g_remote = saved_rem; g_rset = saved_set }
	g_remote = {}
	g_rset = {}
	defer {
		delete(g_remote.hosts)
		delete(g_remote.conns)
		delete(g_remote.list_seen)
		delete(g_remote.records)
	}
	append(&g_remote.hosts, Remote_Host_Entry{name = "vps1"})
	append(&g_remote.conns, nil)

	// Prepare accounts view store.
	saved_av := g_accounts_view
	g_accounts_view = {}
	defer {
		accounts_clear(&g_accounts_view.store)
		delete(g_accounts_view.store.accounts)
		delete(g_accounts_view.store.host_assigns)
		delete(g_accounts_view.store.diri1_done)
		g_accounts_view = saved_av
	}
	a := accounts_new_entry(&g_accounts_view.store, .Gemini, "vps@g.com")
	a.has_login = true
	aid := strings.clone(a.id, context.temp_allocator)

	// Click Accounts trigger -> opens popover.
	g_rset.count = 1
	g_rset.acc_r[0] = Rect{200, 150, 140, 22}
	testing.expect(t, remote_settings_click(app, 220, 160))
	testing.expect(t, g_rset.acc_open && g_rset.acc_host == 0)

	// Esc closes popover.
	testing.expect(t, remote_settings_escape())
	testing.expect(t, !g_rset.acc_open)

	// Re-open, place a Gemini item rect, click it -> assigns account to vps1 and closes.
	testing.expect(t, remote_settings_click(app, 220, 160))
	g_rset.acc_count = 1
	g_rset.acc_items[0] = Remote_Acc_Item{r = Rect{200, 200, 200, 26}, provider = .Gemini}
	g_rset.acc_items[0].id_len = copy(g_rset.acc_items[0].id[:], aid)
	testing.expect(t, remote_settings_click(app, 250, 210))
	testing.expect(t, !g_rset.acc_open)
	testing.expect_value(t, accounts_host_get(&g_accounts_view.store, "vps1", .Gemini), aid)
}

@(test)
test_remote_auth_end_to_end_helper :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g_fixture_mu)
	defer sync.mutex_unlock(&g_fixture_mu)

	cwd, _ := os.get_working_directory(context.temp_allocator)
	man_path := ""
	for cand in ([]string{"build/host/manifest.tsv", "../build/host/manifest.tsv", "diri-odin/build/host/manifest.tsv"}) {
		p := strings.concatenate({cwd, "/", cand}, context.temp_allocator)
		if os.exists(p) { man_path = p; break }
	}
	if len(man_path) == 0 {
		testing.fail_now(t, "build/host/manifest.tsv missing: run diri-odin/host/build.sh")
	}
	src_dir := man_path[:strings.last_index_byte(man_path, '/')]
	mdata, _ := os.read_entire_file_from_path(man_path, context.temp_allocator)
	build_id, sha, host_bin := "", "", ""
	rest := string(mdata)
	for line in strings.split_lines_iterator(&rest) {
		fs := strings.split(line, "\t", context.temp_allocator)
		if len(fs) == 4 && fs[0] == "darwin-arm64" {
			build_id = strings.clone(fs[1], context.temp_allocator)
			sha = strings.clone(fs[2], context.temp_allocator)
			host_bin = strings.concatenate({src_dir, "/", fs[3]}, context.temp_allocator)
		}
	}
	if len(host_bin) == 0 do testing.fail_now(t, "no darwin-arm64 helper in manifest")

	root := fmt.aprintf("/tmp/dra-e2e-%d", posix.getpid())
	_ = os.remove_all(root)
	host_home := fmt.tprintf("%s/h", root)
	local_home := fmt.tprintf("%s/l", root)
	local_data := fmt.tprintf("%s/d", root)
	art_dir := fmt.tprintf("%s/a", root)
	_ = os.make_directory_all(host_home)
	_ = os.make_directory_all(local_home)
	_ = os.make_directory_all(local_data)
	_ = os.make_directory_all(art_dir)
	defer {
		sdir := fmt.tprintf("%s/.diri-odin-host/s", host_home)
		if fis, err := os.read_directory_by_path(sdir, -1, context.temp_allocator); err == nil {
			for fi in fis {
				if !strings.has_suffix(fi.name, ".sock") do continue
				fd := diri_uds_connect(strings.clone_to_cstring(fmt.tprintf("%s/%s", sdir, fi.name), context.temp_allocator))
				if fd < 0 do continue
				buf: [dynamic]u8
				rp.write_hello(&buf, build_id)
				rp.write_sid(&buf, .Kill, fi.name[:len(fi.name) - 5])
				diri_fd_write_all(fd, raw_data(buf[:]), i32(len(buf)))
				delete(buf)
				time.sleep(20 * time.Millisecond)
				diri_fd_close(fd)
			}
		}
		time.sleep(50 * time.Millisecond)
		_ = os.remove_all(root)
		delete(root)
	}

	bin, _ := os.read_entire_file_from_path(host_bin, context.temp_allocator)
	_ = os.write_entire_file(fmt.tprintf("%s/diri-odin-host-darwin-arm64", art_dir), bin)
	_ = os.write_entire_file(fmt.tprintf("%s/manifest.tsv", art_dir),
		transmute([]u8)fmt.tprintf("darwin-arm64\t%s\t%s\tdiri-odin-host-darwin-arm64\n", build_id, sha))
	ssh_script := "#!/bin/sh\nwhile [ $# -gt 0 ]; do case \"$1\" in -o|-p|-l|-i|-F|-J) shift 2;; --) shift; break;; -*) shift;; *) break;; esac; done\nshift\nexec sh -c \"$*\"\n"
	ssh_path := fmt.tprintf("%s/ssh", root)
	_ = os.write_entire_file(ssh_path, transmute([]u8)ssh_script)
	posix.chmod(strings.clone_to_cstring(ssh_path, context.temp_allocator), posix.S_IRWXU)

	saved_cfg := g_remote_cfg
	g_remote_cfg = Remote_Config{
		ssh_path     = ssh_path,
		artifact_dir = art_dir,
		extra_env    = []string{fmt.tprintf("HOME=%s", host_home), fmt.tprintf("DIRI_HOST_TEST_OWNER=%d", posix.getpid())},
	}
	defer g_remote_cfg = saved_cfg

	// Pre-populate host with an existing Codex auth.json to verify one-time backup.
	ra_write(fmt.tprintf("%s/.codex/auth.json", host_home), `{"tokens":{"account_id":"orig-host"}}`)

	// Local credentials: default Gemini, default Codex, and two Claude accounts (slot 2 pinned to forge).
	ra_write(fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", local_home), `{"token":"gem-local-ok","id_token_email":"g@ex.com"}`)
	ra_write(fmt.tprintf("%s/.codex/auth.json", local_home), `{"tokens":{"account_id":"codex-local-ok"}}`)

	s: Accounts_Store
	s.home = local_home
	accounts_load(&s, local_data)
	defer {
		accounts_clear(&s)
		delete(s.dir)
		delete(s.accounts)
		delete(s.host_assigns)
		delete(s.diri1_done)
	}
	c1 := accounts_new_entry(&s, .Claude, "personal@ex.com")
	c1.has_login = true
	c1_id := strings.clone(c1.id, context.temp_allocator)
	ra_write(fmt.tprintf("%s/.credentials.json", accounts_slot_dir(&s, c1)), `{"claudeAiOauth":{"accessToken":"tok-personal"}}`)

	c2 := accounts_new_entry(&s, .Claude, "vps@ex.com")
	c2.has_login = true
	c2_id := strings.clone(c2.id, context.temp_allocator)
	ra_write(fmt.tprintf("%s/.credentials.json", accounts_slot_dir(&s, c2)), `{"claudeAiOauth":{"accessToken":"tok-vps-pinned"}}`)

	replace_str(&s.active[.Claude], c1_id)
	testing.expect(t, accounts_host_set(&s, "forge", .Claude, c2_id))

	cn := remote_conn_start("forge")
	defer remote_conn_stop(cn)
	for _ in 0 ..< 250 {
		if remote_conn_state(cn) == .Online do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect_value(t, remote_conn_state(cn), Remote_Host_State.Online)

	// 1. Sync & spawn for Claude: pinned account c2 must arrive at ~/.diri-odin-host/auth/claude/<c2>/.credentials.json
	//    and CLAUDE_SECURESTORAGE_CONFIG_DIR must be set inside the spawned process (with DIRI_CLAUDE_AUTH_SLOT stripped).
	env_cl := make([dynamic]string, context.temp_allocator)
	append(&env_cl, "TERM=dumb")
	remote_auth_prepare_conn(cn, &s, "forge", .Claude, &env_cl)
	out_file := fmt.tprintf("%s/cl-env.txt", root)
	frame_cl := make([dynamic]u8)
	rp.write_spawn(&frame_cl, rp.Spawn_Req{
		sid   = "authcl01",
		agent = "claude",
		title = "t",
		argv  = {"/bin/sh", "-c", fmt.tprintf(`printf 'DIR=%%s|SLOT=%%s|BODY=%%s' "$CLAUDE_SECURESTORAGE_CONFIG_DIR" "$DIRI_CLAUDE_AUTH_SLOT" "$(cat "$CLAUDE_SECURESTORAGE_CONFIG_DIR/.credentials.json")" > '%s'`, out_file)},
		env   = env_cl[:],
		cols  = 80,
		rows  = 24,
	})
	remote_conn_push(cn, Remote_Cmd{kind = .Spawn, sid = strings.clone("authcl01"), frame = frame_cl[:]})
	for _ in 0 ..< 150 {
		if os.exists(out_file) && len(ra_read(out_file)) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	got_cl := ra_read(out_file)
	want_dir := fmt.tprintf("%s/.diri-odin-host/auth/claude/%s", host_home, c2_id)
	testing.expect(t, strings.contains(got_cl, fmt.tprintf("DIR=%s|SLOT=|", want_dir)), got_cl)
	testing.expect(t, strings.contains(got_cl, "tok-vps-pinned"), got_cl)
	testing.expect(t, !strings.contains(got_cl, "tok-personal"), got_cl)
	testing.expect_value(t, cn.stat_auth_syncs, 1)

	// Deduplication: preparing Claude again with unchanged creds does NOT send another Sync_Auth.
	env_cl2 := make([dynamic]string, context.temp_allocator)
	remote_auth_prepare_conn(cn, &s, "forge", .Claude, &env_cl2)
	testing.expect_value(t, len(env_cl2), 1)
	time.sleep(60 * time.Millisecond)
	testing.expect_value(t, cn.stat_auth_syncs, 1)

	// 2. Sync Codex + Gemini and verify files + one-time Codex backup.
	remote_auth_prepare_conn(cn, &s, "forge", .Codex, nil)
	remote_auth_prepare_conn(cn, &s, "forge", .Gemini, nil)
	for _ in 0 ..< 150 {
		if cn.stat_auth_syncs >= 3 do break
		time.sleep(20 * time.Millisecond)
	}
	time.sleep(80 * time.Millisecond)
	testing.expect_value(t, cn.stat_auth_syncs, 3)
	testing.expect(t, strings.contains(ra_read(fmt.tprintf("%s/.codex/auth.json", host_home)), "codex-local-ok"))
	testing.expect(t, strings.contains(ra_read(fmt.tprintf("%s/.diri-odin-host/auth/codex/host-orig-auth.json", host_home)), "orig-host"))
	testing.expect(t, strings.contains(ra_read(fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", host_home)), "gem-local-ok"))
}

// Headless Metal UI verification for Settings › Hosts (Accounts row + picker popover) and
// Settings › Accounts (Claude, Codex, Gemini + "On <host>" status).
// Set DIRI_REMOTE_AUTH_PNG=<dir> to write 2x Retina screenshots for visual inspection.
@(test)
test_remote_host_accounts_ui_frames :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	}
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved_home := test_home_save()
	defer test_home_restore(saved_home)

	home := fmt.aprintf("%s/../build/test-homes/remote-auth-ui-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer { wl_remove_tree(home); delete(home) }
	png, has_png := os.lookup_env("DIRI_REMOTE_AUTH_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png do _ = os.make_directory_all(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)

	saved_rem, saved_set, saved_av := g_remote, g_rset, g_accounts_view
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.dark_mode = true
		delete(g_remote.hosts)
		delete(g_remote.conns)
		delete(g_remote.list_seen)
		delete(g_remote.records)
		accounts_clear(&g_accounts_view.store)
		delete(g_accounts_view.store.accounts)
		delete(g_accounts_view.store.host_assigns)
		delete(g_accounts_view.store.diri1_done)
		g_remote = saved_rem
		g_rset = saved_set
		g_accounts_view = saved_av
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F, n := 16) { for _ in 0 ..< n do _ = frame(f) }
	click :: proc(f: ^F, x, y: f32) {
		_ = frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(f, Event{kind = .Mouse_Up, x = x, y = y})
		settle(f, 6)
	}
	shot :: proc(f: ^F, png: string, has_png: bool, name: string) {
		if !has_png do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", png, name), f.qc, f.w, f.h, &bg[0])
	}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true

	g_remote = {booted = true, no_persist = true}
	g_rset = {}
	g_accounts_view = {version = 1}

	// Populate a host and accounts across Claude, Codex, Gemini.
	cn := new(Remote_Conn)
	defer free(cn)
	cn.name = "forge"
	cn.state = .Online
	cn.host_os = "linux"
	cn.host_arch = "arm64"
	cn.stats = Remote_Stats{
		have   = true,
		rtt_ms = 18.2,
		h      = rp.Host_Stats{
			cores        = 8,
			load_milli   = 420,
			mem_total    = 16 << 30,
			mem_avail    = 11 << 30,
			disk_free    = 120 << 30,
			disk_total   = 250 << 30,
			uptime_s     = 86400 * 12,
			sessions     = 2,
			agents       = "claude 2.1.332\ncodex 0.154.0\nagy 1.5.26",
			agents_ready = true,
		},
	}
	append(&g_remote.hosts, Remote_Host_Entry{name = "forge", last_seen = diri_now_unix()})
	append(&g_remote.conns, cn)
	append(&g_remote.list_seen, 0)

	s := &g_accounts_view.store
	c1 := accounts_new_entry(s, .Claude, "personal@anara.com", true)
	c1.has_login = true
	c1_id := strings.clone(c1.id)
	defer delete(c1_id)
	c2 := accounts_new_entry(s, .Claude, "vps-worker@anara.com")
	c2.has_login = true
	c2_id := strings.clone(c2.id)
	defer delete(c2_id)
	replace_str(&s.active[.Claude], c1_id)

	x1 := accounts_new_entry(s, .Codex, "dev@anara.com")
	x1.has_login = true
	replace_str(&s.active[.Codex], x1.id)

	g1 := accounts_new_entry(s, .Gemini, "crisemcr@gmail.com")
	g1.has_login = true
	g1_id := strings.clone(g1.id)
	defer delete(g1_id)
	g2 := accounts_new_entry(s, .Gemini, "team-vps@anara.com")
	g2.has_login = true
	g2_id := strings.clone(g2.id)
	defer delete(g2_id)
	replace_str(&s.active[.Gemini], g1_id)

	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Hosts
	settle(&f)
	testing.expect(t, g_rset.acc_r[0].w > 0)
	shot(&f, png, has_png, "01-hosts-default-dark")

	// Open the Accounts popover on forge.
	click(&f, g_rset.acc_r[0].x + 20, g_rset.acc_r[0].y + g_rset.acc_r[0].h * 0.5)
	testing.expect(t, g_rset.acc_open)
	shot(&f, png, has_png, "02-hosts-accounts-popover")

	// Assign Claude -> vps-worker@anara.com and Gemini -> team-vps@anara.com.
	_ = accounts_host_set(s, "forge", .Claude, c2_id)
	_ = accounts_host_set(s, "forge", .Gemini, g2_id)
	g_rset.acc_open = false
	settle(&f)
	shot(&f, png, has_png, "03-hosts-assigned-dark")

	// Switch to Settings › Accounts to verify Gemini section, 3 buttons, and "On forge" status.
	g_app.settings_tab = .Accounts
	settle(&f)
	shot(&f, png, has_png, "04-accounts-gemini-dark")

	// Light mode check on Hosts with popover open.
	g_app.dark_mode = false
	g_app.settings_tab = .Hosts
	settle(&f)
	click(&f, g_rset.acc_r[0].x + 20, g_rset.acc_r[0].y + g_rset.acc_r[0].h * 0.5)
	shot(&f, png, has_png, "05-hosts-popover-light")
}
