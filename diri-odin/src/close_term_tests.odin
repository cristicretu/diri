package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Closing terminals through the real app_frame (headless Metal, the fixture of sidebar_close_tests.odin),
// with the daemon's terminal thread and login shells in a scratch HOME. Programs write to a file five
// times a second, so "still running" is what the file says. DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file")
Ct :: struct {
	home, sock: string,
	old_home:   string,
	old_sock:   string,
	old_shell:  string,
	png:        string,
}

@(private = "file")
ct_open :: proc(t: ^testing.T, r: ^Ct, name: string) -> bool {
	r.old_home = test_home_save()
	r.old_shell, _ = os.lookup_env("SHELL", runtime.heap_allocator())
	r.home = fmt.aprintf("/tmp/diri-ct-%s-%d", name, os.get_pid())
	wl_remove_tree(r.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", r.home))
	for d in ([]string{"parser", "website"}) do _ = os.make_directory(fmt.tprintf("%s/%s", r.home, d))
	png, has := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	r.png = has ? png : ""
	g_sc.png = r.png
	diri_os_wake_owner_only(true)
	os.set_env("HOME", r.home)
	os.set_env("SHELL", "/bin/bash")
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return false
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_dterm_client_watch = false
	g_dterm_quitting = false
	sock := fmt.tprintf("%s/d.sock", r.home)
	if !testing.expect(t, dterm_service_start(sock, ""), "terminal service") do return false
	r.old_sock = g_dterm_sock
	g_dterm_sock = dterm_sock_path(sock)
	return sc_reset(t, r.home)
}

@(private = "file")
ct_end :: proc(r: ^Ct) {
	for i := g_app.agent_count - 1; i >= 0; i -= 1 do if row_kind(&g_app.agents[i]) == .Terminal do close_session_at(&g_app, i, false)
	for &x in g_app.terms do if x != nil {
		term_session_destroy(x)
		x = nil
	}
	g_app.undo_closed_count, g_app.redo_closed_count = 0, 0
	_, _ = behavior_dismiss_top(&g_app.beh)
	dterm_service_stop(true)
	delete(g_dterm_sock)
	g_dterm_sock = r.old_sock
	g_dterm_client_watch = true
	diri_os_wake_owner_only(false)
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	g_app.ui_view = {}
	g_app.splits = {}
	g_app.split_left_n = 0
	os.set_env("SHELL", r.old_shell)
	delete(r.old_shell, runtime.heap_allocator())
	test_home_restore(r.old_home)
	wl_remove_tree(r.home)
	delete(r.home)
	delete(r.png)
}

// Frames for `ms`, so the terminals are read as they are in the app.
@(private = "file")
ct_run :: proc(ms: int) {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) {
		sc_frame()
		time.sleep(5 * time.Millisecond)
	}
}

@(private = "file")
ct_text :: proc(id: string) -> string {
	return dterm_request(g_dterm_sock, fmt.tprintf(`{{"op":"term_text","id":"%s"}}`, id), context.temp_allocator)
}

// A new terminal in project `g`, on screen, at its prompt.
@(private = "file")
ct_term :: proc(t: ^testing.T, g := 0) -> string {
	idx := create_terminal_session(&g_app, g)
	if !testing.expect(t, idx >= 0, "a terminal opens") do return ""
	id := strings.clone(agent_id(&g_app.agents[idx])) // a frame clears the temp allocator
	ct_run(800)
	return id
}

@(private = "file")
ct_type :: proc(id, line: string) {
	term_write_str(row_term(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)]), fmt.tprintf("%s\r", line))
}

@(private = "file")
ct_beats :: proc(r: ^Ct, name: string) -> int {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s", r.home, name), context.temp_allocator)
	return err == nil ? len(data) : 0
}

// Starts a program that writes to `name` five times a second and waits until it does.
@(private = "file")
ct_start :: proc(t: ^testing.T, r: ^Ct, id, name: string, trap := "") {
	script := fmt.tprintf("%s/%s.sh", r.home, name)
	body := fmt.tprintf("#!/bin/sh\n%s\nwhile :; do printf x >> %s/%s; sleep 0.2; done\n", trap, r.home, name)
	_ = os.write_entire_file(script, transmute([]u8)body)
	ct_type(id, fmt.tprintf("sh %s", script))
	for _ in 0 ..< 100 {
		if ct_beats(r, name) > 1 do break
		ct_run(50)
	}
	testing.expect(t, ct_beats(r, name) > 1, "the program runs")
	ct_run(500) // its name reaches the app
}

@(private = "file")
ct_running :: proc(r: ^Ct, name: string) -> bool {
	a := ct_beats(r, name)
	ct_run(900)
	return ct_beats(r, name) > a
}

@(private = "file")
ct_has :: proc(id: string) -> bool {return find_agent_idx_by_id(&g_app, id) >= 0}

// Whether the program ends within `ms` of now.
@(private = "file")
ct_ends :: proc(r: ^Ct, name: string, ms := 4000) -> bool {
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < f64(ms) do if !ct_running(r, name) do return true
	return false
}

@(private = "file")
Ct_Way :: enum {
	Key, // ⌘W
	Middle_Click,
	Row_Menu,
	Delete, // ⌫
	Close_All,
	Remove_Project,
}

@(private = "file")
ct_close :: proc(id: string, way: Ct_Way) {
	i := find_agent_idx_by_id(&g_app, id)
	switch way {
	case .Key:
		select_agent(&g_app, i)
		sc_settle(3)
		sc_key(.W, MOD_CMD)
	case .Middle_Click:
		x, y := sc_at(id)
		sc_frame(Event{kind = .Middle_Click, x = x, y = y})
	case .Row_Menu:
		g_app.ctx_menu = Ctx_Menu_State{target_kind = .Agent, target_idx = i}
		execute_ctx_action(&g_app, .Close_Session)
	case .Delete:
		one: [1]Sbsel_Id
		sbsel_id_set(&one[0], id)
		sbc_close_bare(&g_app, one[:]) // what the key calls
	case .Close_All, .Remove_Project:
		g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = g_app.agents[i].group}
		execute_ctx_action(&g_app, way == .Close_All ? .Close_All_Sessions : .Remove_Project)
	}
	sc_settle()
}

@(private = "file")
ct_rig :: proc() {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
}

// Every way to close a terminal with a program in it, with "Ask before closing a session" off: it asks, Esc
// leaves it running, and after Return the program is gone and nothing is kept for ⌘Z.
@(test)
test_close_terminal_with_a_program :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "close") do return
	g_app.sbc.confirm = false

	files := [Ct_Way]string{.Key = "key", .Middle_Click = "middle", .Row_Menu = "menu", .Delete = "delete", .Close_All = "all", .Remove_Project = "project"}
	for file, way in files {
		id := ct_term(t, 1)
		if len(id) == 0 do return
		defer delete(id)
		ct_start(t, &r, id, file)
		ct_close(id, way)
		asked := sbc_confirm_on_top(&g_app)
		testing.expectf(t, asked, "%v asks", way)
		if asked {
			sc_key(.Escape)
			testing.expectf(t, ct_has(id) && ct_running(&r, file), "%v: Esc leaves it running", way)
			ct_close(id, way)
			sc_key(.Enter)
		}
		testing.expectf(t, !ct_has(id), "%v closes", way)
		ended := ct_ends(&r, file)
		kept := false
		for k in 0 ..< g_app.undo_closed_count do if agent_id(&g_app.undo_closed[k].agent) == id do kept = true
		fmt.printfln("close terminal: %v asked=%v ended=%v kept=%v", way, asked, ended, kept)
		testing.expectf(t, ended, "%v ends the program", way)
		testing.expectf(t, !kept, "%v doesn't keep it for ⌘Z", way)
		if way == .Close_All do for chat in ([]string{"s-g", "s-h"}) {
			i := find_agent_idx_by_id(&g_app, chat)
			testing.expect(t, i >= 0 && sbg_closed_now(&g_app, i), "the project's chats go to Closed")
		}
		testing.expectf(t, !strings.contains(dterm_request(g_dterm_sock, `{"op":"term_list"}`, context.temp_allocator), id), "%v: gone from the daemon", way)
	}
}

// A shell at its prompt closes at once and ⌘Z brings the same one back.
@(test)
test_close_idle_terminal_comes_back :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "idle") do return
	g_app.sbc.confirm = false
	id := ct_term(t)
	if len(id) == 0 do return
	defer delete(id)
	ct_start(t, &r, id, "once") // a program that ran and ended leaves a shell at its prompt
	term_write_str(row_term(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)]), "\x03")
	testing.expect(t, ct_ends(&r, "once"))
	ct_type(id, "KEPT=kept-value")
	ct_run(600)
	ct_close(id, .Key)
	testing.expect(t, !sbc_confirm_on_top(&g_app), "no question")
	testing.expect(t, !ct_has(id))
	ct_run(1000)
	sc_key(.Z, MOD_CMD)
	if !testing.expect(t, ct_has(id), "⌘Z brings it back") do return
	ct_type(id, "echo got-$KEPT")
	ct_run(1000)
	testing.expect(t, strings.contains(ct_text(id), "got-kept-value"), "the same shell")
}

// The phone closes a terminal: the phone did the asking, so no question here. A program in it ends and isn't
// kept for ⌘Z; a shell at its prompt is.
@(test)
test_phone_close_ends_the_terminal :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "phone") do return
	close :: proc(id: string) {
		dt := row_dterm_id(&g_app.agents[find_agent_idx_by_id(&g_app, id)])
		append(&g_app.client.phone_rows, fmt.aprintf(`{{"ev":"phone_row","action":"close","dt":"%s"}}`, dt))
		phone_app_tick(&g_app)
	}
	kept :: proc(id: string) -> bool {
		for k in 0 ..< g_app.undo_closed_count do if agent_id(&g_app.undo_closed[k].agent) == id do return true
		return false
	}
	busy, idle := ct_term(t), ct_term(t)
	if len(busy) == 0 || len(idle) == 0 do return
	defer {delete(busy); delete(idle)}
	ct_start(t, &r, busy, "phone")
	close(busy)
	testing.expect(t, !ct_has(busy) && !sbc_confirm_on_top(&g_app), "closes without a question on the Mac")
	testing.expect(t, ct_ends(&r, "phone"), "the program ends")
	testing.expect(t, !kept(busy), "nothing hidden behind ⌘Z")
	close(idle)
	testing.expect(t, !ct_has(idle) && kept(idle), "a shell at its prompt comes back with ⌘Z")
}

// Closing an unattached idle terminal (spawned on the phone or never opened since launch) marks it
// closed in the daemon so the phone stops listing it, ⌘Z brings it back, and an orphan terminal with
// no row in the app still ends when the phone closes it.
@(test)
test_phone_close_unattached_and_orphan_terminal :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "unattached") do return
	listed :: proc(id: string) -> bool {
		return strings.contains(dterm_request(g_dterm_sock, `{"op":"term_list"}`, context.temp_allocator), id)
	}
	phone_close :: proc(dt: string) {
		append(&g_app.client.phone_rows, fmt.aprintf(`{{"ev":"phone_row","action":"close","dt":"%s"}}`, dt))
		phone_app_tick(&g_app)
	}

	// 1. Unattached idle terminal: detach without killing it, as after a phone spawn or relaunch.
	id := ct_term(t)
	if len(id) == 0 do return
	defer delete(id)
	dt := strings.clone(row_dterm_id(&g_app.agents[find_agent_idx_by_id(&g_app, id)]))
	defer delete(dt)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	g_dterm_quitting = true
	row_release(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)])
	g_dterm_quitting = false
	testing.expect(t, row_term(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)]) == nil)
	testing.expect(t, listed(dt), "daemon lists it before close")

	phone_close(dt)
	testing.expect(t, !ct_has(id), "row leaves the Mac sidebar")
	testing.expect(t, !listed(dt), "daemon marks unattached terminal closed so the phone drops it")

	sc_key(.Z, MOD_CMD)
	testing.expect(t, ct_has(id), "⌘Z brings the unattached idle shell back")
	testing.expect(t, listed(dt), "daemon unmarks closed on ⌘Z")

	phone_close(dt)
	ct_run(50) // ⌘Z selected and attached the terminal; let the daemon read the async Meta frame
	testing.expect(t, !ct_has(id) && !listed(dt), "closing again hides it again")

	// 2. Orphan terminal: present in the daemon, absent from the app's sidebar.
	orphan := ct_term(t)
	if len(orphan) == 0 do return
	defer delete(orphan)
	odt := strings.clone(row_dterm_id(&g_app.agents[find_agent_idx_by_id(&g_app, orphan)]))
	defer delete(odt)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	g_dterm_quitting = true
	row_release(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, orphan)])
	g_dterm_quitting = false
	close_session_at(&g_app, find_agent_idx_by_id(&g_app, orphan), false)
	testing.expect(t, !ct_has(orphan) && listed(odt), "daemon still has the orphan")

	phone_close(odt)
	testing.expect(t, !listed(odt), "phone close ends an orphan terminal even with no row in the app")
}

// Both ends of closing a terminal the app isn't attached to. While the app runs ⌘Z keeps it, also when the
// phone says close twice. When the app is gone (⌘Q on a Mac, a crash: nothing is sent and no connection
// ends) the daemon ends it, instead of running it where nobody can see it.
@(test)
test_closed_unattached_terminal_lives_as_long_as_its_app :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	g_dterm_closed_look_override = 100
	defer g_dterm_closed_look_override = 0
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "appgone") do return
	id := ct_term(t)
	if len(id) == 0 do return
	defer delete(id)
	dt := strings.clone(row_dterm_id(&g_app.agents[find_agent_idx_by_id(&g_app, id)]))
	defer delete(dt)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	g_dterm_quitting = true // detach without ending it, as after a relaunch
	row_release(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)])
	g_dterm_quitting = false
	lives :: proc(dt: string) -> bool {
		return !strings.contains(ct_text(dt), `"cols":0,`) // no size: the daemon doesn't have it
	}
	phone_close :: proc(dt: string) {
		append(&g_app.client.phone_rows, fmt.aprintf(`{{"ev":"phone_row","action":"close","dt":"%s"}}`, dt))
		phone_app_tick(&g_app)
	}

	phone_close(dt)
	phone_close(dt)
	testing.expect(t, !ct_has(id), "closed")
	time.sleep(500 * time.Millisecond) // the daemon looked a few times
	testing.expect(t, lives(dt), "kept for ⌘Z while the app runs, after a second close too")
	sc_key(.Z, MOD_CMD)
	testing.expect(t, ct_has(id) && lives(dt), "⌘Z brings it back")

	// Closed by an app whose process is gone (no Mac or Linux pid is this high).
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	g_dterm_quitting = true
	row_release(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)])
	g_dterm_quitting = false
	ct_run(200)
	_ = dterm_request(g_dterm_sock, fmt.tprintf(`{{"op":"term_meta","id":"%s","closed":true,"pid":2147483000}}`, dt), context.temp_allocator)
	for _ in 0 ..< 40 {
		if !lives(dt) do break
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, !lives(dt), "ends once its app is gone")
}

// A program that ignores being asked is killed a few seconds later, and a row not opened since launch is
// asked about and ended like any other.
@(test)
test_close_terminal_that_ignores_it_and_unopened :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "stubborn") do return
	g_app.sbc.confirm = false
	id := ct_term(t)
	if len(id) == 0 do return
	defer delete(id)
	ct_start(t, &r, id, "stubborn", "trap '' TERM HUP INT")
	ct_close(id, .Key)
	if testing.expect(t, sbc_confirm_on_top(&g_app)) do sc_key(.Enter)
	testing.expect(t, !ct_has(id))
	testing.expect(t, ct_running(&r, "stubborn"), "it ignores being asked")
	testing.expect(t, ct_ends(&r, "stubborn", 12_000), "killed")

	// The app quits and comes back: the daemon runs the terminal, the row is there, nothing is attached.
	other := ct_term(t)
	if len(other) == 0 do return
	defer delete(other)
	ct_start(t, &r, other, "unopened")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	g_dterm_quitting = true
	row_release(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, other)])
	g_dterm_quitting = false
	testing.expect(t, ct_running(&r, "unopened"))
	ct_close(other, .Middle_Click)
	if testing.expect(t, sbc_confirm_on_top(&g_app), "asks about a row not opened yet") do sc_key(.Enter)
	testing.expect(t, !ct_has(other))
	testing.expect(t, ct_ends(&r, "unopened"), "ended")
}

// A shell at its prompt with background jobs, one of them under nohup and one a pipeline, and a paused
// one: it asks, counting jobs and not processes, and "End and close" ends them all for good. Without
// jobs again it closes as an idle shell.
@(test)
test_close_terminal_with_background_jobs :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "jobs") do return
	g_app.sbc.confirm = false
	runs :: proc(id: string) -> Term_Run {
		one: [1]Sbsel_Id
		sbsel_id_set(&one[0], id)
		return term_rows_running(&g_app, one[:])[0]
	}
	id := ct_term(t)
	if len(id) == 0 do return
	defer delete(id)
	testing.expect(t, !term_runs(runs(id)), "a shell at its prompt runs nothing")
	beat :: proc(r: ^Ct, name: string) -> string {return fmt.tprintf("(while :; do printf x >> %s/%s; sleep 0.2; done)", r.home, name)}
	ct_type(id, fmt.tprintf("%s &", beat(&r, "plain")))
	ct_run(600)
	testing.expect_value(t, runs(id).jobs, 1)
	ct_close(id, .Key)
	title, _, _, ok := sbc_facts(&g_app)
	testing.expect(t, sbc_confirm_on_top(&g_app) && title == "Still running 1 background job. End it and close?" && ok == "End and close", title)
	sc_key(.Escape)
	script := fmt.tprintf("%s/quiet.sh", r.home)
	_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("%s\n", beat(&r, "quiet")))
	ct_type(id, fmt.tprintf("nohup sh %s >/dev/null 2>&1 &", script))
	ct_run(400)
	ct_type(id, "sleep 611 | sleep 612 &")
	ct_run(400)
	ct_type(id, "sleep 613")
	ct_run(600)
	testing.expect_value(t, runs(id).name, "sleep") // a program in front is the one named
	term_write_str(row_term(&g_app, &g_app.agents[find_agent_idx_by_id(&g_app, id)]), "\x1a")
	ct_run(600)
	testing.expect_value(t, runs(id), Term_Run{"", 4})
	testing.expect(t, ct_running(&r, "plain") && ct_running(&r, "quiet"))
	ct_close(id, .Key)
	title, _, _, _ = sbc_facts(&g_app)
	testing.expect(t, sbc_confirm_on_top(&g_app) && title == "Still running 4 background jobs. End them and close?", title)
	sc_key(.Enter)
	testing.expect(t, !ct_has(id))
	testing.expect(t, ct_ends(&r, "plain", 12_000) && ct_ends(&r, "quiet", 12_000), "the jobs end, nohup or not")
	for k in 0 ..< g_app.undo_closed_count do testing.expect(t, agent_id(&g_app.undo_closed[k].agent) != id, "nothing kept for ⌘Z")

	other := ct_term(t)
	if len(other) == 0 do return
	defer delete(other)
	ct_type(other, "sleep 0.5 &")
	ct_run(1500)
	testing.expect(t, !term_runs(runs(other)), "a job that ended doesn't count")
	ct_close(other, .Key)
	testing.expect(t, !ct_has(other) && !sbc_confirm_on_top(&g_app), "an idle shell closes at once")
	sc_key(.Z, MOD_CMD)
	testing.expect(t, ct_has(other), "⌘Z brings it back")
}

// The question, light and dark: one terminal, one with a long program name, several, with a working chat,
// and a project.
@(test)
test_close_terminal_question_frames :: proc(t: ^testing.T) {
	ct_rig()
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	r: Ct
	defer ct_end(&r)
	if !ct_open(t, &r, "frames") do return
	g_app.sbc.confirm = false
	a, b := ct_term(t), ct_term(t, 1)
	if len(a) == 0 || len(b) == 0 do return
	defer {delete(a); delete(b)}
	ct_type(a, "sleep 600")
	ct_type(b, "ln -s /bin/sleep ~/rebuild-search-index && ~/rebuild-search-index 600")
	ct_run(1200)
	c := ct_term(t)
	if len(c) == 0 do return
	defer delete(c)
	ct_type(c, "sleep 621 & sleep 622 &")
	ct_run(800)
	for dark in ([2]bool{true, false}) {
		g_app.dark_mode = dark
		shot :: proc(name: string, dark: bool) {
			sc_settle()
			sc_shot(fmt.tprintf("%s-%s", name, dark ? "dark" : "light"))
			testing_esc()
		}
		testing_esc :: proc() {sc_key(.Escape); sc_settle()}
		ct_close(a, .Key)
		testing.expect(t, sbc_confirm_on_top(&g_app))
		shot("term-1-one", dark)
		ct_close(c, .Key)
		testing.expect(t, sbc_confirm_on_top(&g_app))
		shot("term-6-jobs", dark)
		ids: [3]Sbsel_Id
		for id, k in ([3]string{a, b, "s-b"}) do sbsel_id_set(&ids[k], id)
		sbc_close(&g_app, ids[:])
		testing.expect(t, sbc_confirm_on_top(&g_app))
		shot("term-2-several", dark)
		g_app.agents[find_agent_idx_by_id(&g_app, "s-b")].turn = .Working
		sbc_close(&g_app, ids[:])
		_, _, line, _ := sbc_facts(&g_app)
		testing.expect(t, line == "2 still running and will end.", "a working chat isn't one that ends")
		shot("term-3-with-a-chat", dark)
		g_app.agents[find_agent_idx_by_id(&g_app, "s-b")].turn = .Idle
		ct_close(b, .Key)
		shot("term-4-long-name", dark)
		ct_close(b, .Remove_Project)
		testing.expect(t, sbc_confirm_on_top(&g_app))
		shot("term-5-remove-project", dark)
	}
	testing.expect(t, ct_has(a) && ct_has(b), "Esc leaves them")
	g_app.dark_mode = true
}
