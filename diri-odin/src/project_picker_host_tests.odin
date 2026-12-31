package diri

// The project menu with a host picked: the real app_frame, the real helper behind a fake ssh
// (remote_tests.odin), made-up folders on both sides. DIRI_SIDEBAR_PNG=<folder> saves host-folders-*.png.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
ph_repo :: proc(dir, origin, branch: string) {
	_ = os.make_directory_all(fmt.tprintf("%s/.git", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/HEAD", dir), transmute([]u8)fmt.tprintf("ref: refs/heads/%s\n", branch))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/config", dir), transmute([]u8)fmt.tprintf("[remote \"origin\"]\n\turl = git@github.com:%s.git\n", origin))
}

@(private = "file")
ph_labels :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in g_pph.rows {
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, r.label)
	}
	if len(g_pph.note) > 0 do fmt.sbprintf(&b, " | %s", g_pph.note)
	return strings.to_string(b)
}

@(private = "file")
ph_click :: proc(r: Rect) {
	x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(4)
}

@(private = "file")
ph_open :: proc() {
	ph_click(pt_launchpad(1100, 760).project_pill_r)
}

// Frames until the menu lists `want`: its answers come from another process.
@(private = "file")
ph_lists :: proc(t: ^testing.T, want: string, loc := #caller_location) {
	for _ in 0 ..< 500 {
		sc_frame()
		if ph_labels() == want do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, ph_labels(), want, loc)
	sc_settle(10)
}

@(private = "file")
ph_type :: proc(s: string) {
	for g_pp.field.len > 0 do sc_frame(Event{kind = .Key_Down, key = .Backspace})
	if len(s) > 0 do sc_text(s)
}

@(private = "file")
ph_highlight :: proc() -> int {
	top, _ := behavior_top_overlay(&g_app.beh)
	return int(top.roving_index)
}

@(test)
test_project_menu_lists_the_hosts_folders :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.heap_allocator()
	f, ok := fixture_make(t)
	if !ok do return
	defer fixture_destroy(&f)
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	home := fmt.aprintf("%s/mac", f.root)
	defer delete(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	ph_repo(fmt.tprintf("%s/parser", home), "acme/parser", "main")
	_ = os.make_directory_all(fmt.tprintf("%s/website", home))
	// The host: three repositories at home, one far from it.
	ph_repo(fmt.tprintf("%s/src/parser", f.home), "acme/parser", "fix/login")
	ph_repo(fmt.tprintf("%s/src/ingest", f.home), "acme/ingest", "main")
	ph_repo(fmt.tprintf("%s/pricing", f.home), "acme/pricing", "main")
	_ = os.make_directory_all(fmt.tprintf("%s/src/notes/2026", f.home))
	_ = os.make_directory_all(fmt.tprintf("%s/src/.cache", f.home))
	srv := fmt.aprintf("%s/srv", f.root) // app_frame empties the temp allocator
	defer delete(srv)
	billing := fmt.aprintf("%s/billing", srv)
	defer delete(billing)
	ph_repo(fmt.tprintf("%s/billing", srv), "acme/billing", "release")
	_ = os.make_directory_all(fmt.tprintf("%s/billing-old", srv))

	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	saved_remote, saved_cloud, saved_dedupe := g_remote, g_cloud, g_dedupe
	g_remote = {booted = true, no_persist = true}
	g_cloud = {}
	g_dedupe = {running = true} // no look for duplicates here
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		remote_folder_drop()
		for len(g_remote.hosts) > 0 do remote_remove_host(g_remote.hosts[0].name)
		delete(g_remote.hosts)
		delete(g_remote.conns)
		delete(g_remote.list_seen)
		remote_origins_destroy()
		g_remote, g_cloud, g_dedupe = saved_remote, saved_cloud, saved_dedupe
		g_pp.host, g_pp.trigger = 0, {}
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
	start_new_chat_home(&g_app, 1)
	sc_settle()
	hi := remote_add_host("forge")
	if !testing.expect_value(t, hi, 0) do return

	// What the menu showed before it knew about hosts.
	if len(g_sc.png) > 0 {
		ph_open()
		g_remote.machine = 1
		sc_settle()
		sc_shot("host-folders-0-before")
		behavior_dismiss_top(&g_app.beh)
	}
	g_remote.machine = 1
	sc_settle()

	// Empty: the host's repositories, by name. Nothing of this Mac's but the project they match.
	ph_open()
	testing.expect(t, pp_is_open(&g_app))
	ph_lists(t, "No project, ingest, parser, pricing")
	testing.expect_value(t, g_pph.rows[1].shown, "~/src/ingest")
	testing.expect_value(t, g_pph.rows[2].root, fmt.tprintf("%s/parser", home))
	testing.expect_value(t, g_pph.rows[1].root, "")
	sc_shot("host-folders-1-list")
	ph_type("ing")
	ph_lists(t, "ingest, pricing") // what starts with it first is not promised, only that both match
	ph_type("src")
	ph_lists(t, "ingest, parser") // by where they are
	ph_type("zzqx")
	ph_lists(t, " | No results")

	// "Choose folder..." goes to the home folder and the menu stays; a click goes deeper, ".." back up.
	ph_type("")
	ph_lists(t, "No project, ingest, parser, pricing")
	ph_click(pp_row_rect(g_pp.row_count))
	testing.expect_value(t, field_str(&g_pp.field), "~/")
	ph_lists(t, ".., pricing, src")
	ph_click(pp_row_rect(2))
	testing.expect_value(t, field_str(&g_pp.field), "~/src/")
	ph_lists(t, ".., ingest, notes, parser") // .cache only when a dot is typed
	label, usable := pph_foot(&g_app)
	testing.expect(t, usable && label == "Use ~/src", label)
	testing.expect_value(t, ph_highlight(), g_pp.row_count)
	sc_shot("host-folders-2-browse")
	ph_click(pp_row_rect(0))
	testing.expect_value(t, field_str(&g_pp.field), "~/")
	ph_type("~/src/.")
	ph_lists(t, ".cache")

	// Half a name: Return completes it, and Return again takes it.
	ph_type("~/src/no")
	ph_lists(t, "notes")
	testing.expect_value(t, ph_highlight(), 0)
	_, usable = pph_foot(&g_app)
	testing.expect(t, !usable, "half a path is not a folder")
	ph_click(pp_row_rect(g_pp.row_count))
	testing.expect(t, pp_is_open(&g_app), "and using it does nothing")
	sc_frame(Event{kind = .Mouse_Move, x = 5, y = 750})
	ph_type("~/src/not")
	ph_lists(t, "notes")
	sc_key(.Enter)
	testing.expect_value(t, field_str(&g_pp.field), "~/src/notes/")
	ph_lists(t, ".., 2026")
	sc_key(.Enter)
	testing.expect(t, !pp_is_open(&g_app))
	testing.expect_value(t, new_session_project_label(&g_app), "notes")
	testing.expect_value(t, g_app.new_chat_group, -1)

	ph_open()
	ph_type("~/gone/really")
	ph_lists(t, " | No such folder")
	sc_shot("host-folders-3-missing")
	sc_key(.Enter)
	testing.expect(t, pp_is_open(&g_app), "nothing to use")

	// A path pasted from anywhere on the host, with Return before the host has answered.
	for g_pp.field.len > 0 do sc_frame(Event{kind = .Key_Down, key = .Backspace})
	ev := Event{kind = .Text, text_len = i32(len(billing))}
	copy(ev.text[:], billing)
	sc_frame(ev, Event{kind = .Key_Down, key = .Enter})
	for _ in 0 ..< 500 {
		if !pp_is_open(&g_app) do break
		sc_frame()
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !pp_is_open(&g_app), "taken once the host said yes")
	testing.expect_value(t, new_session_project_label(&g_app), "billing")
	testing.expect_value(t, remote_machine_label(&g_app), "forge · release")
	to := remote_chat_target_new(&g_app)
	testing.expect(t, to.host == "forge" && to.remote_cwd == billing && to.origin == "github.com/acme/billing", to.remote_cwd)
	sc_settle()
	sc_shot("host-folders-4-picked")

	// It is offered again, above the rest, though no scan finds it.
	ph_open()
	ph_lists(t, "No project, billing, notes, ingest, parser, pricing")
	testing.expect_value(t, ph_highlight(), 1)
	sc_shot("host-folders-5-recent")
	g_app.dark_mode = false
	sc_settle()
	sc_shot("host-folders-6-light")
	g_app.dark_mode = true
	sc_key(.Escape)

	// A terminal starts in it, on the host.
	row := remote_launch(&g_app, Launcher_Item{kind = .Terminal, id = "tool:terminal"}, g_app.new_chat_group)
	if testing.expect(t, row >= 0) {
		sid := strings.clone(remote_agent_sid(&g_app.agents[row]), context.temp_allocator)
		testing.expect_value(t, g_remote.records[remote_record_index(sid)].cwd, billing)
		cwd := ""
		for _ in 0 ..< 500 {
			remote_conn_push(g_remote.conns[0], Remote_Cmd{kind = .List})
			time.sleep(20 * time.Millisecond)
			sync.mutex_lock(&g_remote.conns[0].mu)
			for l in g_remote.conns[0].listed do if l.sid == sid do cwd = strings.clone(l.cwd, context.temp_allocator)
			sync.mutex_unlock(&g_remote.conns[0].mu)
			if len(cwd) > 0 do break
		}
		testing.expect_value(t, cwd, billing)
	}

	// The clone of a project that is here too files the session under it.
	start_new_chat_home(&g_app, -1)
	sc_settle()
	ph_open()
	ph_type("parser")
	ph_lists(t, "parser")
	sc_key(.Enter)
	testing.expect_value(t, g_app.new_chat_group, 0)
	to = remote_chat_target_new(&g_app)
	testing.expect_value(t, to.remote_cwd, fmt.tprintf("%s/src/parser", f.home))
	testing.expect_value(t, remote_machine_label(&g_app), "forge · fix/login")

	// The pick is the host's: this Mac starts where it always did, and "No project" is home again.
	g_remote.machine = 0
	testing.expect(t, remote_folder_now(&g_app) == nil)
	testing.expect_value(t, new_session_project_label(&g_app), "parser")
	ph_open()
	testing.expect_value(t, g_pp.host, 0)
	testing.expect_value(t, pp_row_label(g_pp.rows[1]), "parser")
	sc_key(.Escape)
	g_remote.machine = 1
	sc_settle()
	ph_open()
	ph_lists(t, "No project, parser, billing, notes, ingest, pricing")
	ph_click(pp_row_rect(0))
	testing.expect_value(t, g_app.new_chat_group, -1)
	testing.expect_value(t, remote_chat_target_new(&g_app).remote_cwd, "")

	// A host that can't be reached says so, and opening the menu again tries it again.
	g_remote_cfg.backoff_base_ms = 20
	off := remote_add_host("unreachable")
	g_remote.machine = off + 1
	sc_settle()
	ph_open()
	ph_lists(t, "No project | Can't reach unreachable")
	sc_shot("host-folders-7-offline")
	sc_key(.Escape)
	tries := g_remote.conns[off].stat_connects
	g_remote_cfg.backoff_base_ms = 60_000
	ph_open()
	for _ in 0 ..< 300 {
		if g_remote.conns[off].stat_connects > tries do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, g_remote.conns[off].stat_connects > tries, "tried again at once")
}

@(test)
test_host_paths_and_recent_folders :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for c in ([][2]string{{" /srv/api\n", "/srv/api"}, {"~", "~"}, {"~/x", "~/x"}, {`C:\Users\me`, "C:/Users/me"}, {"C:/", "C:/"}, {"api", ""}, {"~root", ""}, {"C:", ""}, {"", ""}}) {
		testing.expect_value(t, pph_path(c[0]), c[1])
	}
	for c in ([][3]string{{"~", "~", ""}, {"~/", "~", ""}, {"~/src/ap", "~/src", "ap"}, {"/", "/", ""}, {"/srv", "/", "srv"}, {"/srv//", "/srv", ""}, {"C:/", "C:/", ""}, {"C:/Us", "C:/", "Us"}}) {
		dir, rest := pph_split(c[0])
		testing.expectf(t, dir == c[1] && rest == c[2], "%q -> %q %q", c[0], dir, rest)
	}

	context.allocator = context.temp_allocator
	h := Remote_Host_Entry{name = "forge", added = 5}
	for i in 0 ..< REMOTE_RECENTS_MAX + 2 do remote_recents_push(&h, fmt.tprintf("/srv/%d", i))
	remote_recents_push(&h, "/srv/3")
	testing.expect_value(t, len(h.folders), REMOTE_RECENTS_MAX)
	testing.expect_value(t, h.folders[0], "/srv/3")
	back := remote_parse_hosts(transmute([]u8)remote_hosts_json({h}))
	if testing.expect_value(t, len(back), 1) {
		testing.expect_value(t, strings.join(back[0].folders[:], " "), strings.join(h.folders[:], " "))
	}
	// Written by hand, or by nobody: only whole paths count.
	back = remote_parse_hosts(transmute([]u8)string(`{"version":1,"hosts":[{"name":"a","folders":["x",3,"/ok"]},{"name":"b"}]}`))
	testing.expect(t, len(back) == 2 && len(back[0].folders) == 1 && back[0].folders[0] == "/ok" && len(back[1].folders) == 0)
}
