package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../sysport/posix"

// A message written here while T3 Code's agent is on the chat, with a shell script as the agent.

@(test)
test_t3_message_waits_for_t3_code :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		context.allocator = runtime.default_allocator() // the daemon keeps its list of running turns
		r := new(T3_Rig)
		defer free(r)
		defer free_all(context.temp_allocator)
		t3_rig_begin(r, "t3-send")
		defer t3_rig_end(r)
		script := fmt.aprintf("%s/claude", r.home)
		_ = os.write_entire_file(script, transmute([]u8)fmt.tprintf("#!/bin/sh\necho \"$@\" >'%s/args'\nexec cat >/dev/null\n", r.home))
		_ = os.chmod(script, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
		g_ask_agent_bin_override[.Claude] = script
		defer {delete(script); g_ask_agent_bin_override[.Claude] = ""}

		t3_rig_session(r, t3_at(r, "api"), T3_SID)
		t3_fix_add(r.db, r.kind, {id = "open", title = "Rate limits", project = t3_at(r, "api"), provider = "claudeAgent", sid = T3_SID, model = "claude-opus-5-5", msgs = {"u:Add rate limiting"}})
		t3_rig_import(r)
		t3_rig_running(r, true)
		t3_rig_run(r, "open", "running")

		// Nothing has looked since the turn began: sending does.
		spec := model_spec_by_id("claude-opus-5-5")
		ti := store_find_thread(&r.d.state, t3_tid("open"))
		testing.expect_value(t, daemon_submit(&r.d, ti, spec, "And per user", "", nil), Send_Choice.Queue)
		th := t3_rig_thread(r, "open")
		testing.expect(t, len(th.queued) == 1 && th.elsewhere && len(r.d.jobs) == 0)
		testing.expect(t, !daemon_queue_held(&r.d, th), "it goes by itself")
		testing.expect(t, daemon_rest_busy(&r.d), "the daemon stays for it")
		t3_rig_look(r)
		testing.expect(t, len(t3_rig_thread(r, "open").queued) == 1 && len(r.d.jobs) == 0)

		// The turn ends there: its answer comes over, then the message goes, in the same session.
		t3_fix_say(r.db, r.kind, "open", 5, diri_now_unix(), "a:Done: 100 a minute.")
		_ = sq_exec(r.db, fmt.tprintf("UPDATE orchestration_v2_projection_threads SET updated_at='%s'", t3_fix_iso(diri_now_unix())))
		t3_rig_run(r, "open", "completed")
		t3_rig_look(r)
		th = t3_rig_thread(r, "open")
		testing.expect_value(t, len(th.queued), 0)
		testing.expect_value(t, len(r.d.jobs), 1)
		testing.expect_value(t, len(th.messages), 4)
		if len(th.messages) == 4 {
			testing.expect_value(t, th.messages[1].text, "Done: 100 a minute.")
			testing.expect_value(t, th.messages[2].text, "And per user")
		}
		testing.expect_value(t, th.from_at, -1)
		args := ""
		for _ in 0 ..< 200 {
			if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/args", r.home), context.temp_allocator); err == nil && len(data) > 0 {
				args = string(data)
				break
			}
			time.sleep(20 * time.Millisecond)
		}
		testing.expect(t, strings.contains(args, T3_SID), args)

		// That turn is over and its process is kept ready. T3 Code takes the chat: the process goes.
		job := &r.d.jobs[0]
		th = t3_rig_thread(r, "open")
		th.running = false
		job.live.warm, job.live.idle = true, true
		testing.expect(t, live_choose(&r.d, th, spec, "", false) != .Queue)
		t3_rig_run(r, "open", "running")
		testing.expect_value(t, live_choose(&r.d, th, spec, "", false), Send_Choice.Queue)
		t3_rig_look(r)
		testing.expect(t, t3_rig_thread(r, "open").elsewhere)
		testing.expect(t, daemon_find_job(&r.d, t3_tid("open")) < 0, "no agent with yesterday's news")
	}
}

// The switch in Settings, from the app through its daemon and back.
@(test)
test_t3_switch_on_and_off :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		context.allocator = runtime.default_allocator() // the app's own state lives on
		r := new(T3_Rig)
		defer free(r)
		defer free_all(context.temp_allocator)
		t3_rig_begin(r, "t3-switch")
		defer t3_rig_end(r)
		for p, i in ([]string{"api", "site", "docs"}) {
			wl_mkdir_all(t3_at(r, p))
			t3_fix_add(r.db, r.kind, {id = p, title = p, project = t3_at(r, p), provider = "claudeAgent", days_ago = i, msgs = {"u:Hello", "a:Hi."}})
		}
		wl_test_app(r.home)
		app := &g_app
		wl_test_notes_reset()
		defer wl_test_notes_reset()
		// The app reads the ledger in its own data folder: the daemon's is the same one.
		delete(r.d.state_path)
		r.d.state_path = fmt.aprintf("%s/state.json", diri_ensure_data_dir())
		ledger := fmt.aprintf("%s/%s", diri_ensure_data_dir(), T3_LEDGER)
		defer {os.remove(ledger); os.remove(r.d.state_path); delete(ledger)}

		fds: [2]posix.FD
		posix.pipe(&fds)
		posix.fcntl(fds[0], .SETFL, posix.O_NONBLOCK)
		app.client.fd = i32(fds[1])
		defer {app.client.fd = nil; posix.close(fds[0]); posix.close(fds[1])}
		app.prefs_synced_once = true
		// What the app wrote reaches the daemon, and the daemon's state the app.
		pass :: proc(r: ^T3_Rig, app: ^App_State, fd: posix.FD) -> string {
			buf := make([]u8, 64 << 10, context.temp_allocator)
			n := posix.read(fd, raw_data(buf), len(buf))
			sent := string(buf[:max(n, 0)])
			rest := sent
			for line in strings.split_lines_iterator(&rest) do if strings.contains(line, "t3_import") || strings.contains(line, "group") do daemon_handle_client_line(&r.d, -1, line)
			for r.d.t3.job != nil do t3_tick(&r.d)
			daemon_save_state(&r.d)
			store_state_destroy(&app.client.state)
			store_state_init(&app.client.state)
			store_state_load(r.d.state_path, &app.client.state)
			app.client.has_state = true
			sync_app_from_daemon(app)
			return sent
		}
		testing.expect(t, t3_setting_shown() && !g_t3.on, "off until asked for")
		t3_app_set(app, true)
		t3_app_tick(app)
		sent := pass(r, app, fds[0])
		testing.expect(t, strings.contains(sent, `"op":"t3_import","on":true`), sent)
		testing.expect_value(t, app.group_count, 3)
		testing.expect_value(t, app.agent_count, 3)
		t3_app_tick(app)
		testing.expect(t, !strings.contains(pass(r, app, fds[0]), "t3_import"), "asked once")

		// One is written in here, one has a message waiting.
		t3_turn_starts(&r.d, t3_rig_thread(r, "site"))
		docs := t3_rig_thread(r, "docs")
		append(&docs.queued, Queued_Message{id = strings.clone("q-1"), prompt = strings.clone("Wait for me"), model_id = strings.clone(docs.model_id)})
		_ = pass(r, app, fds[0])
		t3_app_set(app, false)
		_ = pass(r, app, fds[0])
		testing.expect_value(t, len(r.d.state.threads), 2)
		testing.expect(t, t3_rig_thread(r, "api") == nil && t3_rig_thread(r, "site") != nil && t3_rig_thread(r, "docs") != nil)
		testing.expect_value(t, len(r.d.state.groups), 2)
		for g in r.d.state.groups do testing.expect(t, g.path != t3_at(r, "api"), g.path)
		testing.expect_value(t, app.group_count, 2)
		testing.expect(t, !g_t3.on && !os.exists(fmt.tprintf("%s/t3_import_on", diri_data_dir(context.temp_allocator))))
	}
}
