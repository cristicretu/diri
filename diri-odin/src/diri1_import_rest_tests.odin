package diri

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Fixture copies of Diri 1.0's files on a scratch HOME. Fake tokens only.

@(private = "file")
d1t_write :: proc(path, text: string) {
	if i := strings.last_index_byte(path, '/'); i > 0 do _ = os.make_directory_all(path[:i])
	_ = os.write_entire_file(path, text)
}

@(private = "file")
d1t_read :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil ? string(data) : ""
}

@(private = "file")
d1t_auth :: proc(account_id, email, marker: string) -> string {
	payload := fmt.tprintf(`{{"email":"%s"}}`, email)
	enc, _ := base64.encode(transmute([]u8)payload, allocator = context.temp_allocator)
	enc_s, _ := strings.replace_all(string(enc), "=", "", context.temp_allocator)
	return fmt.tprintf(`{{"tokens":{{"id_token":"eyJhbGciOiJub25lIn0.%s.sig","access_token":"fake-access-%s","refresh_token":"fake-refresh-%s","account_id":"%s"}}}}`, enc_s, marker, marker, account_id)
}

@(private = "file")
d1t_root :: proc(name: string) -> string {
	return fmt.tprintf("%s/diri1-rest-%s-%d-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid(), diri_now_unix())
}

// A 1.0 install with: a Claude profile on its own login store, two Codex profiles with slots, one
// Codex profile on ~/.codex that never got a slot, one on an SSH host, and Claude's default login.
@(private = "file")
d1t_fixture :: proc(root: string) -> (home, d1: string) {
	home = fmt.tprintf("%s/home", root)
	d1 = fmt.tprintf("%s/Library/Application Support/Dirijor", home)
	store := fmt.tprintf("%s/claude-logins/claude-aa11", d1)
	accounts := fmt.tprintf(`{{"version":1,"profiles":[
 {{"id":"claude-aa11","label":"Work Claude","agent":"claude-code","configHome":"%s/.claude","isDefault":true,"loginStore":"%s"}},
 {{"id":"claude-base","label":"Personal","agent":"claude-code","configHome":"~/.claude","isDefault":false}},
 {{"id":"profile-1","label":"Work Codex","agent":"codex","configHome":"~/.codex","isDefault":false}},
 {{"id":"profile-2","label":"Side project","agent":"codex","configHome":"~/.codex","isDefault":true}},
 {{"id":"profile-3","label":"Old laptop","agent":"codex","configHome":"~/.codex","isDefault":false}},
 {{"id":"profile-4","label":"Forge","agent":"codex","host":"forge","configHome":"~/.codex","isDefault":false}}
]}}`, home, store)
	d1t_write(fmt.tprintf("%s/accounts.json", d1), accounts)
	d1t_write(fmt.tprintf("%s/oauth-account.json", store), `{"emailAddress":"work@example.com","accountUuid":"u1"}`)
	d1t_write(fmt.tprintf("%s/codex-logins/profile-1/auth.json", d1), d1t_auth("acct-work", "work@example.com", "w"))
	d1t_write(fmt.tprintf("%s/codex-logins/profile-2/auth.json", d1), d1t_auth("acct-side", "side@example.com", "s"))
	_ = os.make_directory_all(fmt.tprintf("%s/codex-logins/profile-3", d1)) // a slot with no login
	d1t_write(fmt.tprintf("%s/.codex/auth.json", home), d1t_auth("acct-work", "work@example.com", "live"))
	d1t_write(fmt.tprintf("%s/.claude.json", home), `{"oauthAccount":{"emailAddress":"me@example.com"}}`)
	return
}

@(private = "file")
d1t_acc :: proc(s: ^Accounts_Store, d1_id: string) -> ^Account {
	for &a in s.accounts do if a.diri1_id == d1_id do return &a
	return nil
}

@(test)
test_diri1_accounts_import_references_stores_and_runs_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := d1t_root("acc")
	defer os.remove_all(root)
	home, d1 := d1t_fixture(root)
	before := d1t_read(fmt.tprintf("%s/accounts.json", d1))
	live_before := d1t_read(fmt.tprintf("%s/.codex/auth.json", home))

	s: Accounts_Store
	s.home = strings.clone(home)
	accounts_load(&s, fmt.tprintf("%s/odin", root))
	defer {accounts_clear(&s); delete(s.accounts); delete(s.diri1_done); delete(s.dir); delete(s.home)}

	testing.expect_value(t, diri1_accounts_dir(home), d1)
	testing.expect(t, accounts_import_diri1_home(&s, home) > 0)

	work := d1t_acc(&s, "claude-aa11")
	testing.expect(t, work != nil)
	if work != nil {
		testing.expect_value(t, work.name, "Work Claude") // 1.0's name, not the email
		testing.expect_value(t, work.store, fmt.tprintf("%s/claude-logins/claude-aa11", d1))
		testing.expect(t, work.has_login)
		testing.expect_value(t, s.active[.Claude], work.id) // 1.0's default
		// Launches point Claude at 1.0's store path: the same Keychain item, nothing copied.
		argv := make([dynamic]cstring, context.temp_allocator)
		append(&argv, "claude")
		_ = accounts_apply_argv(&s, .Claude, &argv, "")
		testing.expect_value(t, string(argv[1]), fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", work.store))
	}
	base := d1t_acc(&s, "claude-base")
	testing.expect(t, base != nil && base.builtin && base.name == "Personal" && base.has_login)

	cw := d1t_acc(&s, "profile-1")
	cs := d1t_acc(&s, "profile-2")
	old := d1t_acc(&s, "profile-3")
	testing.expect(t, cw != nil && cs != nil && old != nil)
	testing.expect(t, d1t_acc(&s, "profile-4") == nil) // an SSH host's profile stays behind
	if cw != nil && cs != nil && old != nil {
		testing.expect(t, cw.has_login && cs.has_login && cw.name == "Work Codex" && cs.name == "Side project")
		testing.expect_value(t, cw.ident, "acct-work")
		testing.expect(t, !old.has_login && len(old.store) == 0) // shown as "Sign in again"
		testing.expect_value(t, s.active[.Codex], cw.id) // the login ~/.codex uses now, by account id
	}
	// No secret was copied into Odin's folder, and 1.0's files are byte-for-byte unchanged.
	testing.expect(t, !os.exists(fmt.tprintf("%s/odin/logins", root)))
	saved := d1t_read(fmt.tprintf("%s/odin/accounts.json", root))
	testing.expect(t, !strings.contains(saved, "fake-access") && !strings.contains(saved, "fake-refresh"))
	testing.expect_value(t, d1t_read(fmt.tprintf("%s/accounts.json", d1)), before)
	testing.expect_value(t, d1t_read(fmt.tprintf("%s/.codex/auth.json", home)), live_before)

	// Again: nothing new. Removed in Odin: never brought back.
	n := len(s.accounts)
	testing.expect_value(t, accounts_import_diri1_home(&s, home), 0)
	testing.expect_value(t, len(s.accounts), n)
	if cs != nil {
		rid := strings.clone(cs.id, context.temp_allocator)
		testing.expect(t, accounts_remove(&s, rid))
	}
	testing.expect_value(t, accounts_import_diri1_home(&s, home), 0)
	testing.expect(t, d1t_acc(&s, "profile-2") == nil)

	// Reloaded from disk: the references and the record survive.
	r: Accounts_Store
	r.home = strings.clone(home)
	accounts_load(&r, fmt.tprintf("%s/odin", root))
	defer {accounts_clear(&r); delete(r.accounts); delete(r.diri1_done); delete(r.dir); delete(r.home)}
	rw := d1t_acc(&r, "claude-aa11")
	testing.expect(t, rw != nil && rw.named && rw.store == fmt.tprintf("%s/claude-logins/claude-aa11", d1))
	testing.expect_value(t, len(r.diri1_done), 5)
}

@(test)
test_diri1_accounts_switching_never_writes_into_diri1 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := d1t_root("sw")
	defer os.remove_all(root)
	home, d1 := d1t_fixture(root)
	slot1 := fmt.tprintf("%s/codex-logins/profile-1/auth.json", d1)
	slot2 := fmt.tprintf("%s/codex-logins/profile-2/auth.json", d1)
	slot1_before, slot2_before := d1t_read(slot1), d1t_read(slot2)

	s: Accounts_Store
	s.home = strings.clone(home)
	accounts_load(&s, fmt.tprintf("%s/odin", root))
	defer {accounts_clear(&s); delete(s.accounts); delete(s.diri1_done); delete(s.dir); delete(s.home)}
	_ = accounts_import_diri1_home(&s, home)
	cw, cs := d1t_acc(&s, "profile-1"), d1t_acc(&s, "profile-2")
	testing.expect(t, cw != nil && cs != nil)
	if cw == nil || cs == nil do return

	// Codex refreshed the live login, then the owner switches to the side account.
	d1t_write(fmt.tprintf("%s/.codex/auth.json", home), d1t_auth("acct-work", "work@example.com", "refreshed"))
	testing.expect(t, accounts_activate(&s, cs))
	testing.expect(t, strings.contains(d1t_read(fmt.tprintf("%s/.codex/auth.json", home)), "acct-side"))
	cw = d1t_acc(&s, "profile-1")
	// The refreshed tokens went to Odin's own slot; the work account now uses it.
	testing.expect_value(t, len(cw.store), 0)
	testing.expect(t, strings.contains(d1t_read(fmt.tprintf("%s/auth.json", accounts_own_slot_dir(&s, cw))), "refreshed"))
	testing.expect_value(t, d1t_read(slot1), slot1_before)
	testing.expect_value(t, d1t_read(slot2), slot2_before)

	// "Sign in again" signs in to Odin's own slot.
	old := d1t_acc(&s, "profile-3")
	cmd := accounts_signin_cmd(&s, old)
	testing.expect(t, strings.contains(cmd, fmt.tprintf("CODEX_HOME='%s'", accounts_own_slot_dir(&s, old))))
	testing.expect(t, !strings.contains(cmd, d1))
}

@(test)
test_diri1_rest_pure_decisions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Titles: first time 1.0's; then only while untouched in Odin.
	ti, ok := diri1_title_decide("claude", "Metal renderer polish", "", false)
	testing.expect(t, ok && ti == "Metal renderer polish")
	ti, ok = diri1_title_decide("Metal renderer polish", "Metal renderer polish", "Metal renderer polish", true)
	testing.expect(t, ok)
	_, ok = diri1_title_decide("My own name", "Metal renderer polish", "Metal renderer polish", true)
	testing.expect(t, !ok)
	_, ok = diri1_title_decide("x", "", "", false)
	testing.expect(t, !ok)

	// Project order: 1.0's projects first in its order, others keep theirs.
	cur := []string{"/a", "/x", "/b", "/c"}
	moves := diri1_order_moves(cur, []string{"/c", "/a", "/gone", "/b"})
	work := make([dynamic]string, context.temp_allocator)
	for c in cur do append(&work, c)
	for m in moves {
		v := work[m[0]]
		ordered_remove(&work, m[0])
		inject_at(&work, m[1], v)
	}
	testing.expect_value(t, strings.join(work[:], ",", context.temp_allocator), "/c,/a,/b,/x")
	testing.expect_value(t, len(diri1_order_moves(work[:], []string{"/c", "/a", "/b"})), 0)

	// Themes and window frame.
	p, dark, tok := diri1_theme_map("rose-pine")
	testing.expect(t, tok && p == .Rose_Pine && dark)
	p, dark, tok = diri1_theme_map("catppuccin-latte")
	testing.expect(t, tok && p == .Catppuccin && !dark)
	_, _, tok = diri1_theme_map("dracula")
	testing.expect(t, !tok)
	pr := Diri1_Prefs{has_window = true, window_mode = 0, window = {100, 39, 1200, 800}}
	r, zoomed, full := diri1_window_frame(&pr, 1329)
	testing.expect(t, r.x == 100 && r.y == 1329 - 39 - 800 && r.w == 1200 && r.h == 800 && !zoomed && !full)

	// The record round-trips.
	m := diri1_marker_parse(nil)
	m.prefs, m.layout = true, true
	m.applied[strings.clone("r:abc")] = strings.clone("Pelican \"cache\"")
	back := diri1_marker_parse(transmute([]u8)diri1_marker_json(&m))
	testing.expect(t, back.prefs && back.layout && !back.window && back.applied["r:abc"] == "Pelican \"cache\"")
	diri1_marker_destroy(&m)
	diri1_marker_destroy(&back)
}

@(test)
test_diri1_rest_prefs_layout_and_titles :: proc(t: ^testing.T) {
	test_app_wide_lock() // the collapsed list is app-wide state
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	root := d1t_root("prefs")
	defer os.remove_all(root)
	home := fmt.tprintf("%s/home", root)
	d1 := fmt.tprintf("%s/Library/Application Support/Dirijor", home)
	gui := `{"terminalTheme":"rose-pine","terminalFontFamily":"Iosevka","terminalFontSize":17.0,"terminalCursorShape":"bar","terminalLineHeight":1.2,
"sidebarWidth":300.0,"sidebarCollapsedProjects":["p_b"],"sidebarProjectOrder":["p_c","p_a","p_gone"],
"windowPlacement":{"mode":"maximized","x":0.0,"y":39.0,"width":2056.0,"height":1290.0}}`
	d1t_write(fmt.tprintf("%s/Library/Application Support/diri/prefs.json", home), gui)
	d1t_write(fmt.tprintf("%s/state.json", d1), `{"version":1,"projects":[{"id":"p_a","root":"/w/a","name":"a"},{"id":"p_b","root":"/w/b/","name":"b"},{"id":"p_c","root":"/w/c","name":"c"}],
"sessions":[{"id":"s_1","agentSessionID":"conv-1","title":"Fix the login race","titleSource":4},{"id":"s_2","title":"","titleSource":0},{"id":"s_3","title":"Placeholder","titleSource":0}]}`)

	p := diri1_prefs_read(home, d1)
	testing.expect(t, p.has_theme && p.theme == .Rose_Pine && p.has_window && p.window_mode == 1)
	titles := make(map[string]string)
	defer {for k, v in titles {delete(k); delete(v)}; delete(titles)}
	roots := diri1_read_state_titles(d1, &titles)
	testing.expect_value(t, titles["r:conv-1"], "Fix the login race")
	testing.expect_value(t, titles["s:s_1"], "Fix the login race")
	_, has3 := titles["s:s_3"]
	testing.expect(t, !has3) // 1.0's placeholder isn't a title
	collapsed := make([dynamic]string, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	for id in p.collapsed_ids do if r, ok := roots[id]; ok do append(&collapsed, r)
	for id in p.order_ids do if r, ok := roots[id]; ok do append(&order, r)

	app := new(App_State)
	defer free(app)
	app.sidebar_width = 244
	for path, i in ([]string{"/w/a", "/w/b", "/w/c"}) {
		g := &app.groups[i]
		g.path_len = copy(g.path_buf[:], path)
	}
	app.group_count = 3
	m := diri1_marker_parse(nil)
	defer diri1_marker_destroy(&m)
	testing.expect(t, diri1_rest_apply(app, &m, &p, collapsed[:], order[:]) > 0)
	testing.expect(t, app.theme_preset == .Rose_Pine && app.dark_mode)
	testing.expect_value(t, app.sidebar_width, f32(300))
	testing.expect_value(t, string(app.groups[0].path_buf[:app.groups[0].path_len]), "/w/c")
	testing.expect_value(t, string(app.groups[1].path_buf[:app.groups[1].path_len]), "/w/a")
	testing.expect(t, app.groups[2].collapsed) // /w/b
	testing.expect(t, project_collapse_saved("/w/b")) // saved like a click, so it survives a relaunch
	testing.expect_value(t, g_d1r_test_font_pt, f32(17))
	testing.expect_value(t, string(g_d1r_test_font_family_buf[:g_d1r_test_font_family_len]), "Iosevka")
	// Changed in Odin afterwards, then the import runs again: nothing is undone.
	app.theme_preset = .Nord
	app.sidebar_width = 250
	app.groups[2].collapsed = false
	project_collapse_note(app, 2)
	g_d1r_test_font_pt = 15
	g_d1r_test_font_family_len = copy(g_d1r_test_font_family_buf[:], "Menlo")
	testing.expect_value(t, diri1_rest_apply(app, &m, &p, collapsed[:], order[:]), 0)
	testing.expect(t, app.theme_preset == .Nord && app.sidebar_width == 250 && !app.groups[2].collapsed)
	testing.expect(t, !project_collapse_saved("/w/b") && g_d1r_test_font_pt == 15)
	testing.expect_value(t, string(g_d1r_test_font_family_buf[:g_d1r_test_font_family_len]), "Menlo")

	// Titles: a restored row of conversation conv-1 gets 1.0's title and keeps it over the
	// terminal's own; a row renamed in Odin after that keeps the new name.
	saved_titles, saved_marker, saved_ready := g_d1r.titles, g_d1r.marker, g_d1r.ready
	defer {g_d1r.titles, g_d1r.marker, g_d1r.ready = saved_titles, saved_marker, saved_ready}
	g_d1r.titles = titles
	g_d1r.marker = diri1_marker_parse(nil)
	defer diri1_marker_destroy(&g_d1r.marker)
	g_d1r.ready = true
	row := Agent_Thread{data = Terminal_Data{}}
	row_terminal(&row).resume_len = copy(row_terminal(&row).resume_buf[:], "conv-1")
	row.title_len = copy(row.title_buf[:], "✳ Fix login")
	testing.expect(t, diri1_title_hold(&row))
	testing.expect_value(t, string(row.title_buf[:row.title_len]), "Fix the login race")
	testing.expect(t, diri1_title_hold(&row)) // held from now on
	next := Agent_Thread{data = Terminal_Data{}}
	row_terminal(&next).resume_len = copy(row_terminal(&next).resume_buf[:], "conv-1")
	next.title_len = copy(next.title_buf[:], "Login race, take two")
	testing.expect(t, !diri1_title_hold(&next))
	testing.expect_value(t, string(next.title_buf[:next.title_len]), "Login race, take two")
	// An Odin chat continuing that conversation: same rule.
	chat := Store_Thread{id = "t-1", claude_sid = "conv-2", title = "investigate the login race please"}
	g_d1r.titles[strings.clone("r:conv-2")] = strings.clone("Login race in chat")
	ct, cok := diri1_chat_title(&chat)
	testing.expect(t, cok && ct == "Login race in chat")
	chat.title = "Renamed in Odin"
	_, cok = diri1_chat_title(&chat)
	testing.expect(t, !cok)
	other := Agent_Thread{data = Terminal_Data{}}
	row_terminal(&other).resume_len = copy(row_terminal(&other).resume_buf[:], "never-in-1.0")
	testing.expect(t, !diri1_title_hold(&other))
}

// Settings › Accounts after the import, from fixture accounts:
// odin test ... -define:D1_ACC_PNG_OUT=<dir> -define:ODIN_TEST_NAMES=diri.test_diri1_accounts_png
D1_ACC_PNG_OUT :: #config(D1_ACC_PNG_OUT, "")

@(test)
test_diri1_accounts_png :: proc(t: ^testing.T) {
	when D1_ACC_PNG_OUT == "" do return
	defer free_all(context.temp_allocator)
	testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless")
	os.make_directory(D1_ACC_PNG_OUT)
	W, H :: f32(720), f32(470)
	saved := g_accounts_view
	defer g_accounts_view = saved
	g_accounts_view = {}
	s := &g_accounts_view.store
	add :: proc(s: ^Accounts_Store, id: string, p: Agent_Provider, name, d1: string, login: bool, builtin := false) {
		append(&s.accounts, Account{id = id, provider = p, name = name, diri1_id = d1, has_login = login, builtin = builtin, named = true})
	}
	add(s, "claude-1", .Claude, "Personal", "claude-base", true, true)
	add(s, "claude-2", .Claude, "Work Claude", "claude-aa11", true)
	add(s, "codex-3", .Codex, "Work Codex", "profile-1", true)
	add(s, "codex-4", .Codex, "Side project", "profile-2", true)
	add(s, "codex-5", .Codex, "Old laptop", "profile-3", false)
	s.active[.Claude] = "claude-2"
	s.active[.Codex] = "codex-3"
	defer {delete(s.accounts); s.accounts = nil; s.active = {}}
	app := new(App_State)
	defer free(app)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	dl := Draw_List{quads = quads, cap = qcap, count = 0}
	th := theme_build(.Rose_Pine, true, false)
	draw_rect(&dl, Rect{0, 0, W, H}, th.surfaces[1], 0)
	draw_text_ellipsized(&dl, atr(.EN, .Title), 28, Rect{28, 22, 300, 24}, 300, 17, th.text, .Regular)
	_ = accounts_settings_draw(&dl, app, Rect{0, 0, W, H}, &th, 640, 362, true)
	bg := th.surfaces[1]
	bg[3] = 1
	path := fmt.tprintf("%s/accounts-imported.png", D1_ACC_PNG_OUT)
	testing.expectf(t, diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, W, H, &bg[0]), "render %s", path)
}

@(test)
test_project_collapse_and_font_prefs_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	m := make(map[string]bool)
	defer {for k in m do delete(k); delete(m)}
	m[strings.clone("/w/a")] = true
	m[strings.clone("/w/\"q\"")] = true
	back := make(map[string]bool)
	defer {for k in back do delete(k); delete(back)}
	project_collapse_parse(transmute([]u8)project_collapse_json(&m), &back)
	testing.expect(t, len(back) == 2 && back["/w/a"] && back["/w/\"q\""])
	project_collapse_parse(transmute([]u8)string(`{"collapsed":[1,"",null]}`), &back)
	testing.expect_value(t, len(back), 2)

	p := store_prefs_default()
	defer store_prefs_destroy(&p)
	p.term_font_pt = 17
	sb := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb, &p)
	testing.expect(t, strings.contains(strings.to_string(sb), `"term_font_pt":17.0`))
	q := store_prefs_default()
	defer store_prefs_destroy(&q)
	v, _ := json.parse(sb.buf[:], allocator = context.temp_allocator)
	store_prefs_from_json(v.(json.Object), &q)
	testing.expect_value(t, q.term_font_pt, f32(17))
	testing.expect_value(t, term_font_clamp(200), f32(32))
	testing.expect_value(t, term_font_clamp(0), f32(0))
}
