package diri

// Runs on: hosts from the SSH config (ssh_config.odin), the machine menu that offers them and the
// cloud (remote_checkout.odin, remote_cloud.odin). Every config here is a made-up one in a scratch
// folder, ssh is /usr/bin/false, and no Claude is run.
// DIRI_SIDEBAR_PNG=<folder> saves runs-on-*.png.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file") RO_W :: f32(1100) // as sidebar_close_tests.odin draws it
@(private = "file") RO_H :: f32(760)

@(private = "file")
ro_home :: proc(name: string) -> string {
	// #directory ends in a slash on Windows only.
	home := fmt.aprintf("%s/../build/test-homes/%s-%d", strings.trim_right(#directory, "/\\"), name, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.ssh/conf.d/deep", home))
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	return home
}

@(private = "file")
ro_write :: proc(home, name, text: string) {
	_ = os.write_entire_file(fmt.tprintf("%s/.ssh/%s", home, name), transmute([]u8)text)
}

@(private = "file")
ro_names :: proc(c: []Remote_Cand) -> string {
	b := strings.builder_make(context.temp_allocator)
	for x, i in c {
		if i > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, x.name)
	}
	return strings.to_string(b)
}

@(private = "file")
ro_click :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(10)
}

@(test)
test_ssh_config_words_comments_and_git :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cfg := `Host forge "kiln" # the two in the closet
  HostName "forge.example.net" # not a name
HOST=quarry
	hostname = 10.0.0.9
Host broken "half
Host github.com
  IdentityFile ~/.ssh/id_work
Host work-git
  HostName git.example.com
  User git
Host mirror
  HostName gitlab.com
Host *
  User sam
Host forge
  HostName second.example.net
`
	out: [dynamic]Remote_Cand
	remote_parse_ssh_config(cfg, &out, nil)
	testing.expect_value(t, ro_names(out[:]), "forge kiln quarry broken github.com work-git mirror")
	testing.expect_value(t, out[0].detail, "forge.example.net") // the first one counts, as in ssh
	testing.expect_value(t, out[2].detail, "10.0.0.9")
	for c in out do testing.expectf(t, c.git == (c.name == "github.com" || c.name == "work-git" || c.name == "mirror"), "%s", c.name)
}

@(test)
test_ssh_config_follows_includes_and_opens_no_keys :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	home := ro_home("ssh-config")
	defer wl_remove_tree(home)
	ro_write(home, "config", "Include conf.d/*.conf\nInclude ~/.ssh/one ~/.ssh/missing\nInclude keys*\nInclude id_* *.pem known_hosts\nHost forge\nHost github.com\n")
	ro_write(home, "conf.d/20-late.conf", "Host late\n")
	ro_write(home, "conf.d/10-early.conf", "Host early\nInclude conf.d/deep/*\n")
	ro_write(home, "conf.d/notes.txt", "Host notes\n")
	ro_write(home, "conf.d/.hidden.conf", "Host hidden\n")
	ro_write(home, "conf.d/deep/a", "Host deep\nInclude config\n") // round again
	ro_write(home, "one", "Host one\nHost forge\n")
	// What would show if one of these were taken for a config.
	ro_write(home, "id_ed25519", "Host key-by-name\n")
	ro_write(home, "work.pem", "Host key-by-ending\n")
	ro_write(home, "known_hosts", "Host known\n")
	ro_write(home, "keys-work", "-----BEGIN OPENSSH PRIVATE KEY-----\nHost key-by-header\n")

	out: [dynamic]Remote_Cand
	ssh_config_hosts(home, &out)
	testing.expect_value(t, ro_names(out[:]), "forge early deep late one") // github.com gives no shell

	clear(&out)
	ssh_config_hosts(fmt.tprintf("%s/nobody", home), &out)
	ssh_config_hosts("", &out)
	testing.expect_value(t, len(out), 0)
	// Without a scratch folder a test finds nothing, whoever runs it.
	testing.expect_value(t, ssh_config_home(), "")
}

@(test)
test_cloud_command_and_sign_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	join :: proc(a: []string) -> string {return strings.join(a, "|", context.temp_allocator)}
	testing.expect_value(t, join(cloud_argv("/bin/claude", "claude-opus-5-5", .Plan, " Fix the \"login\" race; $(x)\n")), `/bin/claude|--model|claude-opus-5-5|--permission-mode|plan|--cloud|Fix the "login" race; $(x)`)
	testing.expect_value(t, join(cloud_argv("claude", "", .Auto, "--print is broken")), "claude|--permission-mode|auto|--cloud| --print is broken") // words, not an option

	testing.expect(t, cloud_help_has("  --cloud [description|session_id|url]  Create\n  --teleport [session]  Resume\n"))
	testing.expect(t, !cloud_help_has("  --remote [description]  Create\n  --teleport [session]  Resume\n"), "an older Claude Code")
	testing.expect(t, cloud_auth_ok(`{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}`))
	testing.expect(t, !cloud_auth_ok(`{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty"}`))
	testing.expect(t, !cloud_auth_ok(`{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"bedrock"}`))
	testing.expect(t, !cloud_auth_ok(`{"loggedIn":false}`))
	testing.expect(t, !cloud_auth_ok("Not logged in"))
}

@(test)
test_runs_on_menu_connects_and_starts_in_the_cloud :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	home := ro_home("runs-on")
	defer {wl_remove_tree(home); delete(home)}
	ro_write(home, "config", "Host github.com\n  User git\nHost forge\n  HostName 100.64.0.7\nHost kiln\nHost quarry\nHost *\n  User sam\n")
	_ = os.make_directory_all(fmt.tprintf("%s/parser/.git", home))
	_ = os.write_entire_file(fmt.tprintf("%s/parser/.git/HEAD", home), transmute([]u8)string("ref: refs/heads/main\n"))
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	saved_remote, saved_cfg, saved_cloud, saved_dedupe := g_remote, g_remote_cfg, g_cloud, g_dedupe
	g_remote = {booted = true, no_persist = true}
	g_remote_cfg.ssh_path = "/usr/bin/false"
	g_dedupe = {running = true} // adding a host looks for duplicates in the background: not here
	g_cloud = {}
	g_ssh_config_home_test = home
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		for len(g_remote.hosts) > 0 do remote_remove_host(g_remote.hosts[0].name)
		delete(g_remote.hosts)
		delete(g_remote.conns)
		delete(g_remote.list_seen)
		g_remote, g_remote_cfg, g_cloud, g_dedupe = saved_remote, saved_cfg, saved_cloud, saved_dedupe
		g_ssh_config_home_test = ""
		ssh_found_clear()
		g_ckm.menu = .Branch
		field_clear(&g_app.composer_field)
		for a in g_cloud_started.argv do delete(a)
		delete(g_cloud_started.argv)
		delete(g_cloud_started.cwd)
		g_cloud_started = {}
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return
	pill :: proc() -> Rect {return pt_launchpad(RO_W, RO_H).machine_pill_r}
	open :: proc() {
		r := pill()
		ro_click(r.x + 20, r.y + 12)
		sc_settle()
	}
	// The labels down the open menu.
	rows :: proc() -> string {
		b := strings.builder_make(context.temp_allocator)
		_, L := ckm_popup_rect(&g_app, pill(), RO_W, RO_H)
		for i in 0 ..< L.count {
			if i > 0 do strings.write_string(&b, ", ")
			lbl, _ := ckm_row_text(&g_app, ckm_row(&L, i))
			strings.write_string(&b, lbl)
		}
		return strings.to_string(b)
	}
	pick :: proc(kind: Ckm_Kind, nth := 0) {
		open()
		popup, L := ckm_popup_rect(&g_app, pill(), RO_W, RO_H)
		n := 0
		for i in 0 ..< L.count do if ckm_row(&L, i).kind == kind {
			if n == nth {
				r := ckm_item_rect(popup, &L, i)
				ro_click(r.x + r.w * 0.5, r.y + r.h * 0.5)
				sc_settle()
				return
			}
			n += 1
		}
	}

	// Coming to the new-session page reads the config: with hosts to connect, the pill is there.
	start_new_chat_home(&g_app, 0)
	sc_settle()
	testing.expect_value(t, remote_machine_label(&g_app), "This Mac")
	open()
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CHECKOUT_MENU), "the pill opens its menu")
	testing.expect_value(t, rows(), "This Mac, Connect to forge, Connect to kiln, Connect to quarry, Connect a host…")
	sc_shot("runs-on-1-found")
	behavior_dismiss_top(&g_app.beh)

	// One click adds the host and picks it; the menu then lists it with the machines.
	pick(.Found, 1)
	testing.expect_value(t, len(g_remote.hosts), 1)
	testing.expect_value(t, remote_machine_label(&g_app), "kiln")
	testing.expect(t, !pt_launchpad(RO_W, RO_H).has_checkout, "no branch pill on a host")
	open()
	testing.expect_value(t, rows(), "This Mac, kiln, Connect to forge, Connect to quarry, Connect a host…")
	sc_shot("runs-on-2-connected")
	behavior_dismiss_top(&g_app.beh)

	// The cloud: only with a Claude Code that can, a git project and a Claude model.
	testing.expect(t, !cloud_offered(&g_app))
	g_cloud.ok = true
	testing.expect(t, cloud_offered(&g_app))
	pick(.Cloud)
	testing.expect_value(t, remote_machine_label(&g_app), "Cloud · main")
	testing.expect_value(t, g_remote.machine, 0)
	testing.expect(t, !pt_launchpad(RO_W, RO_H).has_checkout, "the cloud makes its own checkout")
	open()
	testing.expect_value(t, rows(), "This Mac, kiln, Cloud, Connect to forge, Connect to quarry, Connect a host…")
	sc_shot("runs-on-3-cloud")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("runs-on-4-cloud-light")
	g_app.dark_mode = true
	behavior_dismiss_top(&g_app.beh)
	sc_settle()
	sc_shot("runs-on-5-cloud-pill")

	// Sent: Claude is asked for a cloud session in the project's folder, and the box is empty.
	_ = field_append_text(&g_app.composer_field, "Fix the login race")
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	testing.expect_value(t, g_cloud_started.n, 1)
	testing.expect_value(t, g_cloud_started.cwd, fmt.tprintf("%s/parser", home))
	if na := len(g_cloud_started.argv); testing.expect(t, na >= 2) {
		testing.expect_value(t, g_cloud_started.argv[na - 2], "--cloud")
		testing.expect_value(t, g_cloud_started.argv[na - 1], "Fix the login race")
	}
	testing.expect_value(t, g_app.composer_field.len, 0)

	// Too long for a command: nothing starts and the words stay.
	_ = field_append_text(&g_app.composer_field, strings.repeat("word ", CLOUD_PROMPT_MAX / 5 + 10, context.temp_allocator))
	had := g_app.composer_field.len
	submit_prompt(&g_app, field_str(&g_app.composer_field))
	testing.expect_value(t, g_cloud_started.n, 1)
	testing.expect_value(t, g_app.composer_field.len, had)
	field_clear(&g_app.composer_field)

	// Another agent's model, or no git project: it runs here, and the pill says so.
	g_app.checkout.is_git_repo = false
	testing.expect(t, !cloud_chosen(&g_app))
	testing.expect_value(t, remote_machine_label(&g_app), "This Mac")
	g_app.checkout.is_git_repo = true
	testing.expect(t, cloud_chosen(&g_app))
	pick(.Machine, 0)
	testing.expect(t, !g_remote.cloud && !cloud_chosen(&g_app))
	testing.expect_value(t, remote_machine_label(&g_app), "This Mac")
}
