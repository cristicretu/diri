package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_obsidian_preset_config_and_vault_discovery :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	p, ok := mcpx_preset("obsidian")
	testing.expect(t, ok, "obsidian preset exists on all platforms")
	testing.expect_value(t, p.name, "Obsidian")
	testing.expect_value(t, p.auth, Mcpx_Auth.None)

	dir := fmt.tprintf("/tmp/diri-obs-cfg-%d", os.get_pid())
	_ = os.remove_all(dir)
	defer _ = os.remove_all(dir)
	vault_dir := fmt.tprintf("%s/MyVault", dir)
	wl_mkdir_all(vault_dir)

	c := Mcpx_Config{}
	defer mcpx_config_destroy(&c)
	srv := Mcpx_Server{
		id      = strings.clone("mobs1"),
		name    = strings.clone("Obsidian"),
		slug    = strings.clone("obsidian"),
		preset  = strings.clone("obsidian"),
		enabled = true,
		auth    = .None,
	}
	append(&srv.args, strings.clone("--vault"), strings.clone(vault_dir))
	append(&c.servers, srv)
	testing.expect(t, mcpx_is_local(&c.servers[0]), "obsidian preset runs locally")
	testing.expect(t, mcpx_config_save(dir, &c))

	back: Mcpx_Config
	defer mcpx_config_destroy(&back)
	testing.expect(t, mcpx_config_load(dir, &back))
	testing.expect_value(t, len(back.servers), 1)
	testing.expect_value(t, back.servers[0].preset, "obsidian")
	testing.expect_value(t, obsidian_vault_path_from_args(back.servers[0].args[:]), vault_dir)
	testing.expect(t, obsidian_vault_valid(vault_dir))

	// Discover first open vault from obsidian.json.
	v_closed := fmt.tprintf("%s/ClosedVault", dir)
	wl_mkdir_all(v_closed)
	cfg_path := fmt.tprintf("%s/obsidian.json", dir)
	cfg_json := fmt.tprintf(`{{"vaults":{{"v1":{{"path":"%s","ts":100,"open":false}},"v2":{{"path":"%s","ts":50,"open":true}}}}}}`, v_closed, vault_dir)
	testing.expect(t, os.write_entire_file(cfg_path, cfg_json) == nil)
	prev := os.get_env("DIRI_OBSIDIAN_CONFIG", context.temp_allocator)
	os.set_env("DIRI_OBSIDIAN_CONFIG", cfg_path)
	defer {
		if len(prev) > 0 do os.set_env("DIRI_OBSIDIAN_CONFIG", prev)
		else do os.unset_env("DIRI_OBSIDIAN_CONFIG")
	}
	dname, dpath, dok := obsidian_discover_first_vault()
	testing.expect(t, dok && dname == "MyVault" && dpath == vault_dir, fmt.tprintf("got ok=%v name=%s path=%s", dok, dname, dpath))
}

@(test)
test_obsidian_permission_mode_matrix :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	d := Daemon{}
	d.state.perm_default = .Ask
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-full"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Full,
		group_idx = -1,
	})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-auto-edit"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Auto_Edit,
		group_idx = -1,
	})
	append(&d.state.threads, Store_Thread{
		id           = strings.clone("t-tainted-full"),
		model_id     = strings.clone("claude-opus-5-5"),
		perm_mode    = .Full,
		taint_source = strings.clone("obsidian"),
		group_idx    = -1,
	})
	append(&d.state.threads, Store_Thread{
		id           = strings.clone("t-tainted-edit"),
		model_id     = strings.clone("claude-opus-5-5"),
		perm_mode    = .Auto_Edit,
		taint_source = strings.clone("slack"),
		group_idx    = -1,
	})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-ask"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Ask,
		group_idx = -1,
	})
	append(&d.state.threads, Store_Thread{
		id        = strings.clone("t-auto"),
		model_id  = strings.clone("claude-opus-5-5"),
		perm_mode = .Auto,
		group_idx = -1,
	})
	defer {
		for &th in d.state.threads do store_thread_destroy(&th)
		delete(d.state.threads)
	}

	// Untainted Full: writes AND deletes execute directly.
	testing.expect(t, !obsidian_session_needs_approval(&d, "t-full", false), "Full allows writes")
	testing.expect(t, !obsidian_session_needs_approval(&d, "t-full", true), "Full allows deletes")

	// Untainted Auto_Edit: writes execute directly; deletes STILL prompt.
	testing.expect(t, !obsidian_session_needs_approval(&d, "t-auto-edit", false), "Auto_Edit allows writes")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-auto-edit", true), "Auto_Edit prompts on delete")

	// Ask / Auto / tainted / unknown: ALL writes and deletes prompt.
	testing.expect(t, obsidian_session_needs_approval(&d, "t-ask", false), "Ask prompts on write")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-ask", true), "Ask prompts on delete")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-auto", false), "Auto prompts on write")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-auto", true), "Auto prompts on delete")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-tainted-full", false), "tainted Full prompts on write")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-tainted-full", true), "tainted Full prompts on delete")
	testing.expect(t, obsidian_session_needs_approval(&d, "t-tainted-edit", false), "tainted Auto_Edit prompts on write")
	testing.expect(t, obsidian_session_needs_approval(&d, "unknown-session", false), "unknown session prompts on write")
	testing.expect(t, obsidian_session_needs_approval(&d, "unknown-session", true), "unknown session prompts on delete")

	testing.expect(t, obsidian_is_write_tool("create_note"))
	testing.expect(t, obsidian_is_write_tool("append_note"))
	testing.expect(t, obsidian_is_write_tool("patch_note"))
	testing.expect(t, obsidian_is_delete_tool("delete_note"))
	testing.expect(t, !obsidian_is_gated_tool("read_note"))
	testing.expect(t, !obsidian_is_gated_tool("search_notes"))
	testing.expect(t, !obsidian_is_gated_tool("get_backlinks"))
}

@(test)
test_obsidian_ask_dialog_settings_form_and_events :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for loc in Locale {
		for s in Mcpx_Ask_Str do testing.expect(t, len(MCPX_ASK_STRINGS[loc][s]) > 0)
		for s in Mcpx_Notify_Str do testing.expect(t, len(MCPX_NOTIFY_STRINGS[loc][s]) > 0)
	}

	a_create := Mcpx_Ask_Item{kind = "obsidian_write", name = "Work — Projects/Spec.md", to = "create", target = "# Spec"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a_create), `Create Obsidian note "Work — Projects/Spec.md"?`)
	a_del := Mcpx_Ask_Item{kind = "obsidian_write", name = "Work — Archive/Old.md", to = "delete", target = "Moves this note to the vault's .trash folder."}
	testing.expect_value(t, mcpx_ask_title(.EN, &a_del), `Move Obsidian note "Work — Archive/Old.md" to trash?`)
	a_perm := Mcpx_Ask_Item{kind = "obsidian_write", name = "Work — Archive/Old.md", to = "delete_permanent"}
	testing.expect_value(t, mcpx_ask_title(.EN, &a_perm), `Permanently delete Obsidian note "Work — Archive/Old.md"?`)

	nt, nb := mcpx_ask_notify_text(.EN, "Claude", &a_create)
	testing.expect_value(t, nt, "Claude wants to edit an Obsidian note")
	testing.expect_value(t, nb, "Work — Projects/Spec.md")
	ntd, _ := mcpx_ask_notify_text(.EN, "Claude", &a_del)
	testing.expect_value(t, ntd, "Claude wants to delete an Obsidian note")

	// Vault display name helper: custom server name wins; default "Obsidian" falls back to vault basename.
	testing.expect_value(t, obs_vault_display_name("Obsidian Work", "work-notes", "/Users/a/work-notes"), "Obsidian Work")
	testing.expect_value(t, obs_vault_display_name("Personal", "vault", "/Users/a/vault"), "Personal")
	testing.expect_value(t, obs_vault_display_name("Obsidian", "PersonalVault", "/Users/a/PersonalVault"), "PersonalVault")
	testing.expect_value(t, obs_vault_display_name("Obsidian", "", "/Users/a/FallbackVault"), "FallbackVault")

	// Inline vault form produces server.args = ["--vault", path].
	testing.expect_value(t, mcpx_ui_form_json("obsidian", "Obsidian", "  ", ""), "")
	testing.expect_value(
		t,
		mcpx_ui_form_json("obsidian", "Work Notes", "/Users/alex/Notes", ""),
		`{"op":"mcpx_upsert","server":{"preset":"obsidian","name":"Work Notes","args":["--vault","/Users/alex/Notes"],"auth":"none"}}`,
	)
	obs_srv := Mcpx_Ui_Server{id = "mobs1", preset = "obsidian", enabled = true, status = "idle"}
	w, bad := mcpx_ui_status_words(.EN, &obs_srv, 1_800_000_000)
	testing.expect(t, w == "Choose a vault folder" && bad)
	testing.expect_value(
		t,
		mcpx_ui_key_json(&obs_srv, "/Users/alex/Vault2"),
		`{"op":"mcpx_upsert","server":{"id":"mobs1","args":["--vault","/Users/alex/Vault2"]}}`,
	)

	// Events normalization & trigger words.
	raw := `{"event_type":"note.modified","path":"Projects/Roadmap.md","title":"Roadmap","vault":"Work","tags":["planning"],"snippet":"Updated milestones"}`
	ev := events_normalize_payload(.Obsidian, "obsidian", "x-diri-obsidian-server:mobs1\n", raw, 1700000000000, context.temp_allocator)
	testing.expect_value(t, ev.event_type, "note.modified")
	testing.expect_value(t, ev.channel, "Work")
	testing.expect_value(t, ev.title, "Roadmap")
	testing.expect_value(t, ev.identifier, "Projects/Roadmap.md")
	testing.expect_value(t, ev.text, "Updated milestones")
	testing.expect_value(t, ev.thread_key, "obsidian:mobs1:Projects/Roadmap.md")
	testing.expect_value(t, events_trigger_words(nil, "obsidian", "note.created"), "an Obsidian note is created")
	testing.expect_value(t, events_trigger_words(nil, "obsidian", "note.deleted"), "an Obsidian note is deleted")
}

when ODIN_OS == .Darwin {
@(test)
test_obsidian_end_to_end_gating_resolution_and_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	defer mcpx_shutdown()

	dir := fmt.tprintf("/tmp/diri-obs-e2e-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	vault_dir := fmt.tprintf("%s/Vault", dir)
	wl_mkdir_all(vault_dir)
	defer _ = os.remove_all(dir)

	fake_bin := fmt.tprintf("%s/fake-diri-obsidian", dir)
	fake_py := `#!/usr/bin/env python3
import sys, os, json

sub = sys.argv[1] if len(sys.argv) > 1 else ""
vault = ""
for i, a in enumerate(sys.argv):
    if a == "--vault" and i + 1 < len(sys.argv):
        vault = sys.argv[i + 1]

if sub == "mcp":
    for raw in sys.stdin:
        raw = raw.strip()
        if not raw:
            continue
        req = json.loads(raw)
        mid = req.get("id")
        method = req.get("method", "")
        if method == "initialize":
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-obs", "version": "0.1"}}}), flush=True)
        elif method == "tools/list":
            tools = [
                {"name": "read_note", "description": "Read", "inputSchema": {"type": "object"}},
                {"name": "create_note", "description": "Create", "inputSchema": {"type": "object"}},
                {"name": "append_note", "description": "Append", "inputSchema": {"type": "object"}},
                {"name": "patch_note", "description": "Patch", "inputSchema": {"type": "object"}},
                {"name": "delete_note", "description": "Delete", "inputSchema": {"type": "object"}},
            ]
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}}), flush=True)
        elif method == "diri/resolve_path":
            p = req.get("params") or {}
            path = (p.get("path") or "").strip()
            tool = p.get("tool") or ""
            if ".." in path or path.startswith("/") or ".obsidian" in path.lower() or ".git" in path.lower():
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": f'path escapes vault or targets protected dir: "{path}"'}}), flush=True)
            elif path == "Roadmap":
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"path": "Projects/Roadmap.md", "exists": True, "vault": os.path.basename(vault)}}), flush=True)
            elif tool == "create_note":
                norm = path if path.endswith(".md") else path + ".md"
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"path": norm, "exists": False, "vault": os.path.basename(vault)}}), flush=True)
            else:
                norm = path if path.endswith(".md") else path + ".md"
                print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"path": norm, "exists": True, "vault": os.path.basename(vault)}}), flush=True)
        elif method == "tools/call":
            p = req.get("params", {})
            name = p.get("name", "")
            args = p.get("arguments", {})
            if name == "read_note" and args.get("emit_live"):
                print(json.dumps({"jsonrpc": "2.0", "method": "notifications/diri/obsidian_event", "params": {
                    "event_type": "note.created",
                    "path": "Inbox/Capture.md",
                    "title": "Capture",
                    "vault": os.path.basename(vault),
                    "tags": ["inbox"],
                    "snippet": "Remember to review PR",
                    "timestamp_ms": 1700000000000
                }}), flush=True)
            res = {"ok": True, "vault": os.path.basename(vault), "tool": name, "args": args}
            print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(res)}], "isError": False}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_OBSIDIAN_BIN", context.temp_allocator)
	os.set_env("DIRI_OBSIDIAN_BIN", fake_bin)
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_OBSIDIAN_BIN", prev_env)
		else do os.unset_env("DIRI_OBSIDIAN_BIN")
	}

	d: Daemon
	d.state.perm_default = .Ask
	d.events.disable_spawn_in_tests = true
	h := runtime.heap_allocator()
	d.state.threads = make([dynamic]Store_Thread, h)
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	d.events.log_entries = make([dynamic]Event_Log_Entry, h)
	append(&d.state.threads,
		Store_Thread{id = strings.clone("t-full", h), title = strings.clone("Full chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, group_idx = -1},
		Store_Thread{id = strings.clone("t-edit", h), title = strings.clone("AutoEdit chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Auto_Edit, group_idx = -1},
		Store_Thread{id = strings.clone("t-ask", h), title = strings.clone("Ask chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Ask, group_idx = -1},
		Store_Thread{id = strings.clone("t-taint", h), title = strings.clone("Tainted chat", h), model_id = strings.clone("claude-opus-5-5", h), perm_mode = .Full, taint_source = strings.clone("obsidian", h), group_idx = -1},
	)
	append(&d.events.config.sources, Event_Source{id = strings.clone("src-obs", h), name = strings.clone("obsidian", h), kind = .Obsidian, enabled = true})
	append(&d.events.config.routes, Event_Route{
		id = strings.clone("rt-obs", h), name = strings.clone("Vault notes", h), enabled = true,
		source_name = strings.clone("obsidian", h), event_glob = strings.clone("note.*", h),
		routing_mode = .Thread_Keyed, approval_policy = .Review_Before_Send, group_idx = -1,
		model_id = strings.clone("claude-opus-5-5", h),
	})
	defer {
		context.allocator = h
		for &th in d.state.threads do store_thread_destroy(&th)
		delete(d.state.threads)
		for &s in d.events.config.sources do event_source_destroy(&s)
		delete(d.events.config.sources)
		for &r in d.events.config.routes do event_route_destroy(&r)
		delete(d.events.config.routes)
		for &le in d.events.log_entries do event_log_entry_destroy(&le)
		delete(d.events.log_entries)
		g_mcpx_ask_test_app = false
	}

	g_mcpx_ask_test_app = true
	mcpx_boot(dir)

	op :: proc(d: ^Daemon, line: string) {
		v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		o := v.(json.Object)
		_ = mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o)
	}

	// 1. Add Obsidian preset without vault -> actionable error.
	op(&d, `{"op":"mcpx_upsert","server":{"preset":"obsidian"}}`)
	sync.mutex_lock(&g_mcpx.mu)
	obs_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	_, r_novault := mcpx_rpc("t-full", "obsidian", `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect(t, strings.contains(r_novault, "Choose an Obsidian vault folder"), r_novault)

	// 2. Configure vault folder via server.args (`["--vault", vault_dir]`).
	op(&d, fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"id":"%s","args":["--vault","%s"]}}}}`, obs_id, vault_dir))

	// 3. Read tool runs without prompting even in Ask mode, and live notification reaches Events with server_id.
	_, r_read := mcpx_rpc("t-ask", "obsidian", `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"read_note","arguments":{"path":"Inbox","emit_live":true}}}`)
	testing.expect(t, strings.contains(r_read, `"isError":false`), r_read)

	for _ in 0 ..< 20 {
		mcpx_daemon_tick(&d)
		if len(d.events.log_entries) > 0 do break
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, len(d.events.log_entries) > 0, "live Obsidian event should reach events log")
	if len(d.events.log_entries) > 0 {
		testing.expect_value(t, d.events.log_entries[0].provider, "obsidian")
		testing.expect_value(t, d.events.log_entries[0].event_type, "note.created")
		tidx := store_find_thread(&d.state, d.events.log_entries[0].thread_id)
		testing.expect(t, tidx >= 0, "event created a thread")
		if tidx >= 0 {
			testing.expect_value(t, d.state.threads[tidx].event_thread_key, fmt.tprintf("obsidian:%s:Inbox/Capture.md", obs_id))
		}
	}

	Rpc_Call :: struct {
		session, body, reply: string,
		done:                 bool,
	}
	run_rpc :: proc(rc: ^Rpc_Call) {
		context = runtime.default_context()
		_, r := mcpx_rpc(rc.session, "obsidian", rc.body)
		rc.reply = strings.clone(r)
		sync.atomic_store(&rc.done, true)
		free_all(context.temp_allocator)
	}
	drive :: proc(d: ^Daemon, rc: ^Rpc_Call, expect_prompt: bool, allow := false) -> (asked: bool, kind, name, to: string) {
		th := thread.create_and_start_with_poly_data(rc, run_rpc)
		for _ in 0 ..< 80 {
			mcpx_daemon_tick(d)
			if expect_prompt && len(g_mcpx_asks) > 0 && !asked {
				asked = true
				aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
				kind = strings.clone(g_mcpx_asks[0].kind, context.temp_allocator)
				name = strings.clone(g_mcpx_asks[0].name, context.temp_allocator)
				to = strings.clone(g_mcpx_asks[0].to, context.temp_allocator)
				v, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_answer","id":"%s","allow":%v}}`, aid, allow), allocator = context.temp_allocator)
				mcpx_answer_op(d, -1, v.(json.Object))
			}
			if sync.atomic_load(&rc.done) do break
			time.sleep(15 * time.Millisecond)
		}
		thread.join(th); thread.destroy(th)
		return
	}

	// 4. Path escape & .obsidian write rejected BEFORE prompting (zero asks queued).
	_, r_esc := mcpx_rpc("t-ask", "obsidian", `{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"create_note","arguments":{"path":"../outside.md","content":"x"}}}`)
	testing.expect(t, strings.contains(r_esc, `"isError":true`) && len(g_mcpx_asks) == 0, r_esc)
	_, r_obsdir := mcpx_rpc("t-ask", "obsidian", `{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"patch_note","arguments":{"path":".obsidian/app.json","find_text":"a","replace_text":"b"}}}`)
	testing.expect(t, strings.contains(r_obsdir, `"isError":true`) && len(g_mcpx_asks) == 0, r_obsdir)

	// 5. Untainted Full executes BOTH write and delete directly, bound to exact resolved path.
	rc_full_w := Rpc_Call{session = "t-full", body = `{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"patch_note","arguments":{"path":"Roadmap","find_text":"a","replace_text":"b"}}}`}
	drive(&d, &rc_full_w, false)
	defer delete(rc_full_w.reply, h)
	testing.expect(t, strings.contains(rc_full_w.reply, `"isError":false`) && strings.contains(rc_full_w.reply, "Projects/Roadmap.md") && len(g_mcpx_asks) == 0, rc_full_w.reply)

	rc_full_d := Rpc_Call{session = "t-full", body = `{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"delete_note","arguments":{"path":"Roadmap"}}}`}
	drive(&d, &rc_full_d, false)
	defer delete(rc_full_d.reply, h)
	testing.expect(t, strings.contains(rc_full_d.reply, `"isError":false`) && strings.contains(rc_full_d.reply, "Projects/Roadmap.md") && len(g_mcpx_asks) == 0, rc_full_d.reply)

	// 6. Untainted Auto_Edit executes write directly, but STILL prompts on delete_note!
	rc_edit_w := Rpc_Call{session = "t-edit", body = `{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"append_note","arguments":{"path":"Roadmap","content":"- done"}}}`}
	drive(&d, &rc_edit_w, false)
	defer delete(rc_edit_w.reply, h)
	testing.expect(t, strings.contains(rc_edit_w.reply, `"isError":false`) && strings.contains(rc_edit_w.reply, "Projects/Roadmap.md") && len(g_mcpx_asks) == 0, rc_edit_w.reply)

	rc_edit_d := Rpc_Call{session = "t-edit", body = `{"jsonrpc":"2.0","id":15,"method":"tools/call","params":{"name":"delete_note","arguments":{"path":"Roadmap"}}}`}
	asked_ed, k_ed, n_ed, to_ed := drive(&d, &rc_edit_d, true, allow = false)
	defer delete(rc_edit_d.reply, h)
	testing.expect(t, asked_ed && k_ed == "obsidian_write" && n_ed == "Vault — Projects/Roadmap.md" && to_ed == "delete", fmt.tprintf("asked=%v k=%s n=%s to=%s", asked_ed, k_ed, n_ed, to_ed))
	testing.expect(t, strings.contains(rc_edit_d.reply, `"isError":true`) && strings.contains(rc_edit_d.reply, "Cancelled"), rc_edit_d.reply)

	// 7. Ask mode prompts on create_note; approving forwards the exact resolved path ("Notes/Spec.md")
	//    and shows the vault name alongside the note path in the confirmation dialog.
	rc_ask_w := Rpc_Call{session = "t-ask", body = `{"jsonrpc":"2.0","id":16,"method":"tools/call","params":{"name":"create_note","arguments":{"path":"Notes/Spec","content":"# Spec"}}}`}
	asked_aw, k_aw, n_aw, to_aw := drive(&d, &rc_ask_w, true, allow = true)
	defer delete(rc_ask_w.reply, h)
	testing.expect(t, asked_aw && k_aw == "obsidian_write" && n_aw == "Vault — Notes/Spec.md" && to_aw == "create", fmt.tprintf("asked=%v k=%s n=%s to=%s", asked_aw, k_aw, n_aw, to_aw))
	testing.expect(t, strings.contains(rc_ask_w.reply, `"isError":false`) && strings.contains(rc_ask_w.reply, "Notes/Spec.md"), rc_ask_w.reply)

	// 8. Tainted Full-access session STILL prompts on write and delete.
	rc_taint_w := Rpc_Call{session = "t-taint", body = `{"jsonrpc":"2.0","id":17,"method":"tools/call","params":{"name":"patch_note","arguments":{"path":"Roadmap","find_text":"a","replace_text":"b"}}}`}
	asked_tw, _, _, _ := drive(&d, &rc_taint_w, true, allow = false)
	defer delete(rc_taint_w.reply, h)
	testing.expect(t, asked_tw && strings.contains(rc_taint_w.reply, `"isError":true`), rc_taint_w.reply)

	// 9. Compact call_tool also enforces gating & path binding.
	rc_compact := Rpc_Call{session = "t-ask", body = `{"jsonrpc":"2.0","id":18,"method":"tools/call","params":{"name":"call_tool","arguments":{"server":"obsidian","name":"delete_note","arguments":{"path":"Roadmap","permanent":true}}}}`}
	run_compact :: proc(rc: ^Rpc_Call) {
		context = runtime.default_context()
		_, r := mcpx_rpc(rc.session, "", rc.body)
		rc.reply = strings.clone(r)
		sync.atomic_store(&rc.done, true)
		free_all(context.temp_allocator)
	}
	thc := thread.create_and_start_with_poly_data(&rc_compact, run_compact)
	asked_c := false
	to_c := ""
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if len(g_mcpx_asks) > 0 && !asked_c {
			asked_c = true
			to_c = strings.clone(g_mcpx_asks[0].to, context.temp_allocator)
			aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
			v, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_answer","id":"%s","allow":true}}`, aid), allocator = context.temp_allocator)
			mcpx_answer_op(&d, -1, v.(json.Object))
		}
		if sync.atomic_load(&rc_compact.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(thc); thread.destroy(thc)
	defer delete(rc_compact.reply, h)
	testing.expect(t, asked_c && to_c == "delete_permanent" && strings.contains(rc_compact.reply, "Projects/Roadmap.md"), rc_compact.reply)

	// 10. diri_mcp_server_add(preset="obsidian", args=["--vault", vault_dir]) preserves vault args and target.
	add_json := fmt.tprintf(`{{"op":"mcpx_tool","action":"add","preset":"obsidian","name":"Second Vault","args":["--vault","%s"],"session":"t-ask"}}`, vault_dir)
	av, aerr := json.parse(transmute([]u8)add_json, allocator = context.temp_allocator)
	testing.expect(t, aerr == .None)
	mcpx_tool_op(&d, -1, av.(json.Object))
	testing.expect(t, len(g_mcpx_asks) == 1, "add obsidian preset queues confirmation")
	if len(g_mcpx_asks) == 1 {
		testing.expect_value(t, g_mcpx_asks[0].kind, "add")
		testing.expect_value(t, g_mcpx_asks[0].target, vault_dir)
		aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
		ans, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_answer","id":"%s","allow":true}}`, aid), allocator = context.temp_allocator)
		mcpx_answer_op(&d, -1, ans.(json.Object))
	}
	sync.mutex_lock(&g_mcpx.mu)
	added_ok := len(g_mcpx.cfg.servers) == 2 && obsidian_vault_path_from_args(g_mcpx.cfg.servers[1].args[:]) == vault_dir
	second_slug := len(g_mcpx.cfg.servers) >= 2 ? strings.clone(g_mcpx.cfg.servers[1].slug, context.temp_allocator) : ""
	sync.mutex_unlock(&g_mcpx.mu)
	testing.expect(t, added_ok, "approved diri_mcp_server_add should persist obsidian --vault args")

	// 11. Multi-vault confirmation distinguishes custom server display names on identical note paths.
	rc_second := Rpc_Call{session = "t-ask", body = `{"jsonrpc":"2.0","id":19,"method":"tools/call","params":{"name":"delete_note","arguments":{"path":"Notes/A.md"}}}`}
	run_second :: proc(data: rawptr) {
		Ctx :: struct {
			slug: string,
			rc:   ^Rpc_Call,
		}
		c := (^Ctx)(data)
		context = runtime.default_context()
		_, r := mcpx_rpc(c.rc.session, c.slug, c.rc.body)
		c.rc.reply = strings.clone(r)
		sync.atomic_store(&c.rc.done, true)
		free_all(context.temp_allocator)
	}
	Second_Ctx :: struct {
		slug: string,
		rc:   ^Rpc_Call,
	}
	sctx := Second_Ctx{slug = second_slug, rc = &rc_second}
	th2 := thread.create_and_start_with_poly_data(rawptr(&sctx), run_second)
	asked_s2 := false
	name_s2 := ""
	for _ in 0 ..< 80 {
		mcpx_daemon_tick(&d)
		if len(g_mcpx_asks) > 0 && !asked_s2 {
			asked_s2 = true
			name_s2 = strings.clone(g_mcpx_asks[0].name, context.temp_allocator)
			aid := strings.clone(g_mcpx_asks[0].id, context.temp_allocator)
			v, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_answer","id":"%s","allow":false}}`, aid), allocator = context.temp_allocator)
			mcpx_answer_op(&d, -1, v.(json.Object))
		}
		if sync.atomic_load(&rc_second.done) do break
		time.sleep(15 * time.Millisecond)
	}
	thread.join(th2); thread.destroy(th2)
	defer delete(rc_second.reply, h)
	testing.expect(t, asked_s2, "second vault delete should prompt")
	testing.expect_value(t, name_s2, "Second Vault — Notes/A.md")
}

@(test)
test_obsidian_live_emit_events_reload :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_mcpx_test_mu)
	defer free_all(context.temp_allocator)
	mcpx_shutdown()
	obsidian_set_events_listening(false)
	defer {
		obsidian_set_events_listening(false)
		mcpx_shutdown()
	}

	dir := fmt.tprintf("/tmp/diri-obs-reload-%d-%d", os.get_pid(), time.to_unix_nanoseconds(time.now()) % 100000)
	_ = os.remove_all(dir)
	vault_dir := fmt.tprintf("%s/WorkVault", dir)
	wl_mkdir_all(vault_dir)
	defer _ = os.remove_all(dir)

	fake_bin := fmt.tprintf("%s/fake-diri-obsidian-reload", dir)
	fake_py := `#!/usr/bin/env python3
import sys, os, json

emit = "--emit-events" in sys.argv
for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    req = json.loads(raw)
    mid = req.get("id")
    method = req.get("method", "")
    if method == "initialize":
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fake-obs", "version": "0.1"}}}), flush=True)
    elif method == "tools/list":
        tools = [{"name": "vault_info", "description": "Info", "inputSchema": {"type": "object"}}]
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"tools": tools}}), flush=True)
    elif method == "tools/call":
        res = {"pid": os.getpid(), "emit_events": emit}
        print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": json.dumps(res)}], "isError": False}}), flush=True)
`
	testing.expect(t, os.write_entire_file(fake_bin, fake_py) == nil)
	_ = os.chmod(fake_bin, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})

	prev_env := os.get_env("DIRI_OBSIDIAN_BIN", context.temp_allocator)
	os.set_env("DIRI_OBSIDIAN_BIN", fake_bin)
	defer {
		if len(prev_env) > 0 do os.set_env("DIRI_OBSIDIAN_BIN", prev_env)
		else do os.unset_env("DIRI_OBSIDIAN_BIN")
	}

	h := runtime.heap_allocator()
	d: Daemon
	d.events.config.sources = make([dynamic]Event_Source, h)
	d.events.config.routes = make([dynamic]Event_Route, h)
	defer {
		context.allocator = h
		for &s in d.events.config.sources do event_source_destroy(&s)
		delete(d.events.config.sources)
		for &r in d.events.config.routes do event_route_destroy(&r)
		delete(d.events.config.routes)
	}

	mcpx_boot(dir)
	v_up, _ := json.parse(transmute([]u8)fmt.tprintf(`{{"op":"mcpx_upsert","server":{{"preset":"obsidian","name":"Obsidian Work","args":["--vault","%s"]}}}}`, vault_dir), allocator = context.temp_allocator)
	_ = mcpx_daemon_handle_op(&d, -1, "mcpx_upsert", v_up.(json.Object))
	sync.mutex_lock(&g_mcpx.mu)
	obs_id := strings.clone(g_mcpx.cfg.servers[0].id, context.temp_allocator)
	obs_slug := strings.clone(g_mcpx.cfg.servers[0].slug, context.temp_allocator)
	sync.mutex_unlock(&g_mcpx.mu)

	// 1. Before any Obsidian Event source is enabled, helper starts WITHOUT --emit-events.
	_, r1 := mcpx_rpc("t-1", obs_slug, `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"vault_info","arguments":{}}}`)
	testing.expect(t, strings.contains(r1, `\"emit_events\": false`), r1)
	up := mcpx_up_for(obs_id)
	st1, _, _ := mcpx_up_status(up)
	emit1, _ := mcpx_up_emit_events(up)
	testing.expect(t, st1 == .Ready && !emit1, fmt.tprintf("expected Ready without emit_events, got st=%v emit=%v", st1, emit1))

	// 2. Enabling an Obsidian Event source later restarts the running helper WITH --emit-events.
	append(&d.events.config.sources, Event_Source{
		id      = strings.clone("src-obs-live", h),
		name    = strings.clone("obsidian", h),
		kind    = .Obsidian,
		enabled = true,
	})
	events_sync_lazy_transports(&d.events)

	restarted := false
	for _ in 0 ..< 100 {
		st, _, _ := mcpx_up_status(up)
		em, _ := mcpx_up_emit_events(up)
		if st == .Ready && em {
			restarted = true
			break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, restarted, "running Obsidian upstream should restart with --emit-events when Events source is enabled")
	_, r2 := mcpx_rpc("t-1", obs_slug, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"vault_info","arguments":{}}}`)
	testing.expect(t, strings.contains(r2, `\"emit_events\": true`), r2)

	// 3. Disabling the Obsidian Event source resets the polling upstream; next call starts without --emit-events.
	d.events.config.sources[0].enabled = false
	events_sync_lazy_transports(&d.events)
	st3, _, _ := mcpx_up_status(up)
	emit3, _ := mcpx_up_emit_events(up)
	testing.expect(t, st3 == .Idle && !emit3, fmt.tprintf("expected Idle after disabling Events, got st=%v emit=%v", st3, emit3))

	_, r3 := mcpx_rpc("t-1", obs_slug, `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"vault_info","arguments":{}}}`)
	testing.expect(t, strings.contains(r3, `\"emit_events\": false`), r3)
}
}
