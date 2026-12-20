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

@(test)
test_setup_step_from_the_link :: proc(t: ^testing.T) {
	Case :: struct {
		err:   string,
		at:    Remote_Setup_Step,
		stuck: bool,
	}
	for c in ([]Case{
		{"", .Answers, false}, // nothing said yet
		{"ssh: connect to host pc port 22: Connection refused", .Answers, true},
		{"ssh: Could not resolve hostname pc: nodename nor servname provided, or not known", .Answers, true},
		{"Connection closed by 192.0.2.7 port 22", .Answers, true},
		{"kex_exchange_identification: read: Connection reset by peer", .Answers, true},
		{"ssh connection failed", .Answers, true},
		{"Host key verification failed.", .Trusted, true},
		{"@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@", .Trusted, true}, // the first line of a changed key's warning
		{"me@pc: Permission denied (publickey,password,keyboard-interactive).", .Key, true},
		{"Received disconnect from 192.0.2.7 port 22:2: Too many authentication failures", .Key, true},
		{REMOTE_WIN_SHELL_MSG, .Ready, true},
		{"The connection keeps dropping", .Ready, true},
		{"host helper did not answer", .Ready, true},
	}) {
		at, stuck := remote_setup_step(false, {}, c.err)
		testing.expect(t, at == c.at && stuck == c.stuck, c.err)
	}
	s := Remote_Stats{have = true}
	at, stuck := remote_setup_step(true, s, "")
	testing.expect(t, at == .Agents && !stuck) // still looking for them
	s.h.agents_ready = true
	at, stuck = remote_setup_step(true, s, "")
	testing.expect(t, at == .Agents && stuck)
	s.h.agents = "claude 2.1.332"
	at, _ = remote_setup_step(true, s, "")
	testing.expect_value(t, at, Remote_Setup_Step.Done)
}

@(test)
test_setup_finds_the_network_address :: proc(t: ^testing.T) {
	want := Wake_Mac{0x00, 0x1b, 0x2c, 0x3d, 0x4e, 0x5f}
	mac := "? (192.0.2.1) at 11:22:33:44:55:66 on en0 ifscope [ethernet]\n? (192.0.2.17) at 0:1b:2c:3d:4e:5f on en0 ifscope [ethernet]\n? (192.0.2.9) at (incomplete) on en0 ifscope [ethernet]\n"
	win := "\r\nInterface: 192.0.2.3 --- 0xb\r\n  Internet Address      Physical Address      Type\r\n  192.0.2.1             10-22-33-44-55-66     dynamic\r\n  192.0.2.17            00-1b-2c-3d-4e-5f     dynamic\r\n"
	linux := "IP address       HW type     Flags       HW address            Mask     Device\n192.0.2.17       0x1         0x2         00:1b:2c:3d:4e:5f     *        eth0\n192.0.2.9        0x1         0x0         00:00:00:00:00:00     *        eth0\n"
	for table in ([]string{mac, win, linux}) {
		m, ok := remote_neighbour_mac(table, "192.0.2.17")
		testing.expect(t, ok && m == want)
		_, ok = remote_neighbour_mac(table, "192.0.2.9")
		testing.expect(t, !ok) // asked for, never answered
		_, ok = remote_neighbour_mac(table, "192.0.2.3")
		testing.expect(t, !ok)
		_, ok = remote_neighbour_mac(table, "")
		testing.expect(t, !ok)
	}
	testing.expect_value(t, remote_ssh_hostname("user me\nhostname 192.0.2.17\nport 22\n"), "192.0.2.17")
	testing.expect_value(t, remote_ssh_hostname("user me\n"), "")
	buf: [64]u8
	n := diri_host_ip4("127.0.0.1", raw_data(buf[:]), i32(len(buf)))
	testing.expect_value(t, string(buf[:n]), "127.0.0.1")
}

// Settings › Hosts as a person goes through it: no link, the setup page, saving, waking.
// DIRI_REMOTE_SETUP_PNG=<dir> keeps 2x pictures.
@(test)
test_setup_page_and_wake_button :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		return
	} else {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	sync.mutex_lock(&g_fixture_mu) // g_remote_cfg
	defer sync.mutex_unlock(&g_fixture_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	home := fmt.aprintf("%s/../build/test-homes/remote-setup-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer { wl_remove_tree(home); delete(home) }
	png, has_png := os.lookup_env("DIRI_REMOTE_SETUP_PNG", context.allocator)
	defer if has_png do delete(png)
	if has_png do _ = os.make_directory_all(png)
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)

	saved_rem := g_remote
	saved_set := g_rset
	saved_setup := g_rsetup
	saved_av := g_accounts_view
	saved_cfg := g_remote_cfg
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.dark_mode = true
		g_remote = saved_rem
		g_rset = saved_set
		g_rsetup = saved_setup
		g_accounts_view = saved_av
		g_remote_cfg = saved_cfg
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) { for _ in 0 ..< 16 do frame(f) }
	click :: proc(f: ^F, r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		frame(f, Event{kind = .Mouse_Up, x = x, y = y})
		settle(f)
	}
	shot :: proc(f: ^F, png, name: string) {
		if len(png) == 0 do return
		frame(f, Event{kind = .Mouse_Move, x = -1, y = -1})
		for dark in ([]bool{false, true}) {
			g_app.dark_mode = dark
			settle(f)
			bg := f.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s-%s.png", png, name, dark ? "dark" : "light"), f.qc, f.w, f.h, &bg[0])
		}
	}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_remote = {booted = true, no_persist = true}
	g_remote.hosts_path = fmt.tprintf("%s/.diri-odin/hosts.json", home)
	g_remote_cfg = {wake_no_broadcast = true} // and no address outside: nothing is sent anywhere
	g_rset, g_rsetup, g_accounts_view = {}, {}, {version = 1}

	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer { posix.close(fds[0]); posix.close(fds[1]) }
	cn := new(Remote_Conn)
	defer free(cn)
	cn.name = "tower"
	cn.wake_r, cn.wake_w = fds[0], fds[1]
	cn.state = .Offline
	cn.err = "Host key verification failed."
	append(&g_remote.hosts, Remote_Host_Entry{name = "tower"})
	append(&g_remote.conns, cn)
	append(&g_remote.list_seen, 0)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Hosts
	settle(&f)
	testing.expect(t, g_rset.connect_r[0].w > 0)

	// ⋯ › Set up…
	click(&f, g_rset.more_r[0])
	testing.expect(t, g_rset.menu_open && g_rset.setup_r.w > 0)
	shot(&f, png, "01-menu")
	click(&f, g_rset.setup_r)
	testing.expect(t, g_rsetup.open && !g_rset.menu_open)
	testing.expect(t, g_rsetup.copy_r[.Ssh].w > 0) // the step it is at offers its command
	testing.expect(t, g_rsetup.save_r.w == 0) // nothing to save yet
	click(&f, g_rsetup.again_r)
	testing.expect(t, sync.atomic_exchange(&cn.kick, false)) // asks the link to try now
	shot(&f, png, "02-trust")

	// Not an address, then one the way ipconfig prints it.
	click(&f, g_rsetup.field_r[.Mac])
	testing.expect(t, g_rsetup.focus == .Mac)
	_ = field_append_text(&g_rsetup_fields[.Mac], "00-1B-2C")
	settle(&f)
	click(&f, g_rsetup.save_r)
	testing.expect(t, g_rsetup.note == .Mac_Bad && len(g_remote.hosts[0].mac) == 0)
	shot(&f, png, "03-bad-address")
	_ = field_append_text(&g_rsetup_fields[.Mac], "-3D-4E-5F")
	frame(&f, Event{kind = .Key_Down, key = .Tab})
	testing.expect(t, g_rsetup.focus == .Addr)
	_ = field_append_text(&g_rsetup_fields[.Addr], "home.example.com")
	frame(&f, Event{kind = .Key_Down, key = .Enter})
	testing.expect_value(t, g_remote.hosts[0].mac, "00:1b:2c:3d:4e:5f")
	testing.expect_value(t, g_remote.hosts[0].wake_addr, "home.example.com")
	testing.expect(t, !remote_setup_changed())

	// An answer that comes late, for another host, changes nothing; this one's is kept at once.
	g_rsetup.finding = true
	remote_setup_found("elsewhere", {0, 1, 2, 3, 4, 5}, true)
	testing.expect(t, g_rsetup.finding)
	remote_setup_found("tower", {}, false)
	testing.expect(t, !g_rsetup.finding && g_rsetup.note == .Mac_None)
	remote_setup_found("tower", {0, 0x1b, 0x2c, 0x3d, 0x4e, 0x60}, true)
	testing.expect_value(t, g_remote.hosts[0].mac, "00:1b:2c:3d:4e:60")

	// Connected, and nothing there to work with: the page and the row offer to install it.
	cn.state = .Online
	cn.host_os, cn.host_arch = "windows", "x86_64"
	defer clear(&g_rinstalls)
	cn.stats = {have = true, rtt_ms = 9, h = rp.Host_Stats{cores = 16, mem_total = 32 << 30, mem_avail = 20 << 30, disk_free = 400 << 30, disk_total = 931 << 30, uptime_s = 7200, agents_ready = true}}
	g_rsetup.focus = nil
	settle(&f)
	testing.expect(t, g_rsetup.picks_r.w > 0)
	shot(&f, png, "11-install-offer")
	frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f)
	testing.expect(t, g_rset.install_r[0].w > 0)
	shot(&f, png, "12-row-offer")

	// The list, from the row: what is there, what can be ticked, what can't and why.
	CLAUDE, CODEX, OPEN, PI, KIRO := host_agent_index("claude"), host_agent_index("codex"), host_agent_index("opencode"), host_agent_index("pi"), host_agent_index("kiro")
	seen :: proc(have: Host_Agent_Set, text := "") {
		a := Remote_Setup_Answer{host = "tower", what = .Agents, ok = len(text) == 0, text = text, windows = true, seen = {have = have, tools = {.Npm}, windows = true}}
		remote_setup_answered(&a)
	}
	click(&f, g_rset.install_r[0])
	testing.expect(t, g_rsetup.open && g_rsetup.pick)
	g_rsetup.seen_is = .Asking
	settle(&f)
	shot(&f, png, "13-pick-looking")
	seen({}, "the connection closed")
	settle(&f)
	testing.expect(t, g_rsetup.look_r.w > 0)
	shot(&f, png, "14-pick-look-failed")
	seen({OPEN})
	settle(&f)
	testing.expect(t, g_rsetup.pick_r[CLAUDE].w > 0 && g_rsetup.pick_r[OPEN].w == 0 && g_rsetup.pick_r[KIRO].w == 0)
	testing.expect(t, g_rsetup.login_r[OPEN].w > 0 && g_rsetup.pick_do_r.w == 0)
	shot(&f, png, "15-pick")
	for i in ([]int{CLAUDE, CODEX, PI}) do click(&f, g_rsetup.pick_r[i])
	testing.expect(t, g_rsetup.ticked == {CLAUDE, CODEX, PI} && g_rsetup.pick_do_r.w > 0)
	click(&f, g_rsetup.pick_r[PI])
	testing.expect(t, remote_pick_wanted() == {CLAUDE, CODEX})
	shot(&f, png, "16-pick-ticked")
	g_rsetup.ticked = {}
	append(&g_rinstalls, Remote_Install{host = "tower", agent = CLAUDE, windows = true, state = .Running}, Remote_Install{host = "tower", agent = CODEX, windows = true}) // as Install leaves them
	settle(&f)
	testing.expect(t, g_rsetup.pick_r[CLAUDE].w == 0 && g_rsetup.pick_r[CODEX].w == 0 && g_rsetup.pick_do_r.w == 0)
	shot(&f, png, "17-pick-installing")
	g_rinstalls[0].state, g_rinstalls[0].err = .Failed, "The remote name could not be resolved: 'claude.ai'"
	ordered_remove(&g_rinstalls, 1)
	remote_pick_installed("tower", CODEX)
	settle(&f)
	testing.expect(t, g_rsetup.pick_r[CLAUDE].w > 0 && g_rsetup.pick_r[CODEX].w == 0) // to try again
	shot(&f, png, "18-pick-one-failed")
	clear(&g_rinstalls)
	remote_pick_installed("tower", CLAUDE)
	settle(&f)
	shot(&f, png, "19-pick-done")
	frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f)
	testing.expect(t, !g_rsetup.open) // back to the list of hosts, where it was opened
	click(&f, g_rset.more_r[0])
	click(&f, g_rset.setup_r)
	click(&f, g_rsetup.picks_r)
	testing.expect(t, g_rsetup.pick)
	frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f)
	testing.expect(t, g_rsetup.open && !g_rsetup.pick) // and to the setup page

	// A Windows PC's wake settings, each put right by its own button.
	facts := Remote_Wake_Facts{have = true, cable = true, admin = true, mac = {0, 0x1b, 0x2c, 0x3d, 0x4e, 0x60}, settings = {.Magic = .Wrong, .Device = .Right, .Fast = .Wrong, .Sleep = .Wrong}}
	answer :: proc(f: Remote_Wake_Facts, set: Maybe(Remote_Wake_Setting) = nil, text := "") {
		a := Remote_Setup_Answer{host = "tower", what = .Settings, set = set, ok = f.have, facts = f, text = text}
		remote_setup_answered(&a)
	}
	cn.stats.h.agents = "claude 2.1.332\ncodex 0.154.0"
	g_rsetup.facts_is = .Asking
	g_app.settings_scroll.offset = 1e6
	settle(&f)
	testing.expect(t, g_rsetup.set_r[.Fast].w == 0)
	shot(&f, png, "20-settings-looking")
	delete(g_remote.hosts[0].mac)
	g_remote.hosts[0].mac = ""
	field_clear(&g_rsetup_fields[.Mac])
	answer(facts)
	testing.expect_value(t, g_remote.hosts[0].mac, "00:1b:2c:3d:4e:60") // filled in by the same look
	settle(&f)
	testing.expect(t, g_rsetup.set_r[.Magic].w > 0 && g_rsetup.set_r[.Device].w == 0 && g_rsetup.set_r[.Fast].w > 0 && g_rsetup.set_r[.Sleep].w > 0)
	shot(&f, png, "21-settings-wrong")
	g_rsetup.setting = .Fast
	settle(&f)
	for r in g_rsetup.set_r do testing.expect(t, r.w == 0) // one at a time
	shot(&f, png, "22-setting-changing")
	answer(facts, .Fast, "Requested registry access is not allowed.")
	settle(&f)
	testing.expect(t, g_rsetup.set_r[.Fast].w > 0 && g_rsetup.set_bad == Maybe(Remote_Wake_Setting)(.Fast))
	shot(&f, png, "23-setting-failed")
	facts.settings = {.Magic = .Right, .Device = .Right, .Fast = .Right, .Sleep = .Right}
	answer(facts, .Magic)
	settle(&f)
	testing.expect(t, g_rsetup.restart && g_rsetup.set_bad == nil && g_rsetup.set_r[.Fast].w == 0)
	shot(&f, png, "24-settings-right")
	facts.settings[.Fast], facts.settings[.Sleep], facts.admin = .Wrong, .Wrong, false
	answer(facts)
	g_app.settings_scroll.offset = 1e6
	settle(&f)
	testing.expect(t, g_rsetup.set_r[.Fast].w == 0 && g_rsetup.copy_r[.Fix].w > 0 && g_rsetup.look_r.w > 0)
	shot(&f, png, "25-not-an-administrator")
	g_app.settings_scroll.offset = 0
	g_rsetup.facts_is, g_rsetup.restart = .No, false

	// Agents found.
	cn.stats = {have = true, rtt_ms = 9, h = rp.Host_Stats{cores = 16, mem_total = 32 << 30, mem_avail = 20 << 30, disk_free = 400 << 30, disk_total = 931 << 30, uptime_s = 7200, agents = "claude 2.1.332\ncodex 0.154.0", agents_ready = true}}
	g_rsetup.focus = nil
	shot(&f, png, "04-done")
	g_app.settings_scroll.offset = 1e6
	shot(&f, png, "05-done-end")

	// Esc goes back to the list, not out of Settings. A Windows computer says no load.
	frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f)
	testing.expect(t, !g_rsetup.open && behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG))
	for fact in remote_settings_facts(&g_app, cn, .Online, cn.stats, "tower") do testing.expect(t, !strings.contains(fact.value, "load"))
	shot(&f, png, "06-online")

	// A PC that isn't a host yet: what will change, then the line.
	say_key :: proc(what: Remote_Setup_Ask, ok: bool, host := "") {
		a := Remote_Setup_Answer{host = host, what = what, ok = ok, text = ok ? WIN_SETUP_KEY : ""}
		remote_setup_answered(&a)
	}
	click(&f, g_rset.new_r)
	testing.expect(t, g_rsetup.open && g_rsetup.host_len == 0)
	testing.expect(t, g_rsetup.key_is == .No && g_rsetup.make_r.w > 0 && g_rsetup.copy_r[.Line].w == 0 && g_rsetup.add_r.w == 0)
	shot(&f, png, "30-no-key")
	say_key(.Make_Key, false)
	settle(&f)
	testing.expect(t, g_rsetup.add_r.w == 0)
	shot(&f, png, "31-no-key-made")
	say_key(.Key, true)
	settle(&f)
	testing.expect(t, g_rsetup.copy_r[.Line].w > 0 && g_rsetup.add_r.w > 0)
	shot(&f, png, "32-one-line")
	g_rsetup.copied, g_rsetup.copied_t = .Line, 1e6 // not clicked: the clipboard is the person's
	shot(&f, png, "33-one-line-copied")
	frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f)
	testing.expect(t, !g_rsetup.open)

	// The same on the page of a host that never answered, and not on one that only has to be on.
	cn.state, cn.host_os = .Offline, ""
	cn.err = "ssh: connect to host tower port 22: Operation timed out"
	was_seen := cn.last_seen
	cn.last_seen, g_remote.hosts[0].last_seen = 0, 0
	click(&f, g_rset.more_r[0])
	click(&f, g_rset.setup_r)
	say_key(.Key, true, "tower")
	settle(&f)
	testing.expect(t, g_rsetup.copy_r[.Line].w > 0)
	shot(&f, png, "34-never-answered")
	cn.last_seen = diri_now_unix() - 7200
	settle(&f)
	testing.expect(t, g_rsetup.copy_r[.Line].w == 0)
	cn.last_seen = was_seen

	// Its host key, on a first meeting; a changed one is left to ssh's own words.
	cn.err = "Host key verification failed."
	hk := Remote_Setup_Answer{host = "tower", what = .Host_Key, ok = true, text = "192.0.2.17 " + WIN_SETUP_KEY}
	remote_setup_answered(&hk)
	settle(&f)
	testing.expect(t, g_rsetup.trust_r.w > 0 && g_rsetup.copy_r[.Ssh].w == 0)
	shot(&f, png, "35-trust")
	cn.err = "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@"
	settle(&f)
	testing.expect(t, g_rsetup.trust_r.w == 0 && g_rsetup.copy_r[.Ssh].w > 0)
	frame(&f, Event{kind = .Key_Down, key = .Escape})
	settle(&f)

	// Off: Wake stands where Connect did.
	delete(g_remote.hosts[0].wake_addr)
	g_remote.hosts[0].wake_addr = "" // nothing leaves this computer
	cn.state = .Offline
	cn.err = "ssh: connect to host tower port 22: Operation timed out"
	settle(&f)
	shot(&f, png, "07-wake")
	click(&f, g_rset.connect_r[0])
	testing.expect(t, remote_conn_waking(cn))
	testing.expect(t, g_rset.connect_r[0].w == 0) // under way
	testing.expect_value(t, remote_host_state_label(&g_app, "tower", .Offline), "Waking…")
	shot(&f, png, "08-waking")
	remote_wake_end(cn, true)
	settle(&f)
	testing.expect_value(t, remote_host_state_label(&g_app, "tower", .Offline), "No answer to Wake")
	testing.expect_value(t, remote_host_state_label(&g_app, "tower", .Idle), "No answer to Wake") // lazy host after wake window expires
	testing.expect_value(t, remote_wake_missed_help(.EN, 0, .Offline), rstr(.EN, .Missed_Home))
	testing.expect_value(t, remote_wake_missed_help(.EN, 0, .Idle), rstr(.EN, .Missed_Home)) // lazy host after wake window expires
	testing.expect_value(t, remote_wake_missed_help(.EN, 0, .Online), "")
	testing.expect(t, g_rset.connect_r[0].w > 0)
	shot(&f, png, "09-missed")
	g_remote.hosts[0].wake_addr = strings.clone("home.example")
	g_remote.hosts[0].wake_port = 4009
	testing.expect(t, strings.contains(remote_wake_missed_help(.EN, 0, .Offline), "port 4009"))
	settle(&f)
	shot(&f, png, "10-missed-away")
	time.sleep(50 * time.Millisecond) // the background send, which had nowhere to go
	}
}
