package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// HEADLESS TESTS FOR P1 DELIVERABLES:
//   1. Unified local CLI & safe local socket auth
//   2. Team workflow (roles, runs, handoff memory, worktree ownership, MCP)
//   3. Worktree scripts, review status + diff comments, artifacts, automations
//   4. Parked-chat restore without switching worktree/focus, caches, lazy search
//   5. Extension/hook seams & agent wrappers
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
p1_scratch_dir :: proc(tag: string) -> string {
	tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
	if len(tmp) == 0 do tmp = "/tmp"
	dir := fmt.aprintf("%s/diri-p1-%s-%d-%d", tmp, tag, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	return dir
}

@(test)
test_p1_cli_dispatch_and_socket_auth :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Unified subcommands dispatch cleanly; legacy flags and --orchestrate are never claimed.
	testing.expect(t, cli_should_dispatch({"version"}))
	testing.expect(t, cli_should_dispatch({"--json", "session", "list"}))
	testing.expect(t, cli_should_dispatch({"--sock", "/tmp/a.sock", "team", "list"}))
	testing.expect(t, cli_should_dispatch({"cli", "worktree", "status"}))
	testing.expect(t, !cli_should_dispatch({"--orchestrate", "fix bugs"}))
	testing.expect(t, !cli_should_dispatch({"orchestrate"}))
	testing.expect(t, !cli_should_dispatch({"--daemon", "--sock", "/tmp/a.sock"}))
	testing.expect(t, !cli_should_dispatch({"--agent-defaults"}))
	testing.expect(t, !cli_should_dispatch({"--schedule", "--list"}))
	testing.expect(t, !cli_should_dispatch({"--open-session"}))
	testing.expect(t, !cli_should_dispatch({"-psn_0_12345"}))

	// Version command produces both human text and versioned JSON envelope.
	v_txt, v_err := cli_unified_run({"version"})
	testing.expect(t, !v_err)
	testing.expect(t, strings.contains(v_txt, "cli v1"))

	v_json, vj_err := cli_unified_run({"--json", "version"})
	testing.expect(t, !vj_err)
	testing.expect(t, strings.contains(v_json, `"cli_version":1`))
	testing.expect(t, strings.contains(v_json, `"ok":true`))

	// Safe local socket auth: real UDS listen (0600) passes owner verification & peer-UID accept.
	dir := p1_scratch_dir("sock")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	reg_file := fmt.tprintf("%s/not-a-sock", dir)
	_ = os.write_entire_file(reg_file, transmute([]u8)string("hi"))
	ok_reg, _ := cli_verify_local_socket(reg_file)
	testing.expect(t, !ok_reg, "regular file must be rejected as socket")

	sock := fmt.tprintf("/tmp/diri-p1-%d.sock", os.get_pid())
	diri_unlink_file(strings.clone_to_cstring(sock, context.temp_allocator))
	lfd := diri_uds_listen(strings.clone_to_cstring(sock, context.temp_allocator))
	if !testing.expect(t, lfd >= 0, "listen on scratch socket") do return
	defer {
		diri_fd_close(lfd)
		diri_unlink_file(strings.clone_to_cstring(sock, context.temp_allocator))
	}

	ok_sock, verr := cli_verify_local_socket(sock)
	testing.expect(t, ok_sock, verr)

	// Same-user connect + accept passes peer-UID check.
	cfd := diri_uds_connect(strings.clone_to_cstring(sock, context.temp_allocator))
	testing.expect(t, cfd >= 0, "client connects to scratch socket")
	if cfd >= 0 {
		defer diri_fd_close(cfd)
		afd := diri_uds_accept(lfd)
		testing.expect(t, afd >= 0, "same-UID peer accepted")
		if afd >= 0 do diri_fd_close(afd)
	}

	// Overly permissive socket permissions (0644) must be rejected by CLI client verifier on POSIX.
	when ODIN_OS != .Windows {
		_ = os.chmod(sock, {.Read_User, .Write_User, .Read_Group, .Read_Other})
		ok_perm, _ := cli_verify_local_socket(sock)
		testing.expect(t, !ok_perm, "group/world-readable socket must be rejected")
	}
}

@(test)
test_p1_team_workflow_roles_memory_worktree_ownership :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := p1_scratch_dir("team")
	prev_dir := g_test_data_dir
	g_test_data_dir = dir
	defer {
		g_test_data_dir = prev_dir
		_ = os.remove_all(dir)
		delete(dir)
	}

	d: Daemon
	store_state_init(&d.state)
	defer {
		team_store_destroy(&d.teams)
		artifact_store_destroy(&d.artifacts)
		store_state_destroy(&d.state)
	}
	d.teams.path = strings.clone(fmt.tprintf("%s/teams.json", dir))

	// Seed a lead thread in daemon state.
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-lead-1"),
		kind     = .Chat,
		title    = strings.clone("Lead planner"),
		cwd      = strings.clone("/tmp/repo"),
		model_id = strings.clone(DEFAULT_MODEL_ID),
	})

	// 1. Create team via unified CLI (direct daemon).
	c_out, c_err := cli_unified_run({"--json", "team", "create", "alpha", "--lead", "t-lead-1", "--goal", "Ship P1", "--cwd", "/tmp/repo"}, &d)
	testing.expect(t, !c_err, c_out)
	testing.expect(t, strings.contains(c_out, `"cli_version":1`))
	testing.expect_value(t, len(d.teams.runs), 1)
	tid := strings.clone(d.teams.runs[0].id, context.temp_allocator)
	testing.expect_value(t, d.state.threads[0].team_id, tid)
	testing.expect_value(t, d.state.threads[0].team_role, "lead")

	// 2. Assign worker with exclusive child worktree ownership; collision is rejected.
	append(&d.state.threads, Store_Thread{
		id       = strings.clone("t-worker-1"),
		parent_id = strings.clone("t-lead-1"),
		kind     = .Chat,
		title    = strings.clone("Worker 1"),
		cwd      = strings.clone("/tmp/repo-wt-1"),
		model_id = strings.clone(DEFAULT_MODEL_ID),
		running  = true,
	})
	a1, a1_err := cli_unified_run({"--json", "team", "assign", tid, "--session", "t-worker-1", "--role", "worker", "--worktree", "/tmp/repo-wt-1", "--branch", "feat/wt1", "--task", "Build CLI"}, &d)
	testing.expect(t, !a1_err, a1)
	testing.expect_value(t, d.state.threads[1].team_id, tid)
	testing.expect_value(t, d.state.threads[1].owned_worktree, "/tmp/repo-wt-1")

	_, col_err := cli_unified_run({"--json", "team", "assign", tid, "--session", "t-worker-2", "--role", "reviewer", "--worktree", "/tmp/repo-wt-1"}, &d)
	testing.expect(t, col_err, "duplicate worktree ownership must be rejected")

	// 3. Shared handoff memory + prompt formatting + MCP diri_team tool parity.
	h_out, h_err := cli_unified_run({"--json", "team", "handoff", tid, "--key", "api_contract", "--value", "cli_version=1", "--from", "t-lead-1"}, &d)
	testing.expect(t, !h_err, h_out)
	m_out, m_err := cli_unified_run({"--json", "team", "memory", tid}, &d)
	testing.expect(t, !m_err, m_out)
	testing.expect(t, strings.contains(m_out, "api_contract"))
	testing.expect(t, strings.contains(m_out, "cli_version=1"))

	// Visible team status from threads (used by subagent_dock without disk/socket I/O).
	vline, working, total := team_visible_status_from_threads(d.state.threads[:], tid)
	testing.expect_value(t, total, 2)
	testing.expect_value(t, working, 1)
	testing.expect(t, strings.contains(vline, "Team (2)"))
	testing.expect(t, strings.contains(vline, "1 working"))

	// MCP diri_team tool works directly against daemon.
	srv := Mcp_Server{direct_daemon = &d, caller_session_id = "t-lead-1"}
	v_mcp, _ := json.parse_string(`{"action":"status"}`, allocator = context.temp_allocator)
	mcp_out, mcp_err := mcp_tool_team(&srv, v_mcp.(json.Object), context.temp_allocator)
	testing.expect(t, !mcp_err, mcp_out)
	testing.expect(t, strings.contains(mcp_out, `"summary_line"`))

	// 4. Reload persisted teams.json from disk and verify additive Store_State JSON round-trip.
	reloaded: Team_Store
	defer team_store_destroy(&reloaded)
	team_store_load(&reloaded, d.teams.path)
	testing.expect_value(t, len(reloaded.runs), 1)
	testing.expect_value(t, len(reloaded.runs[0].members), 2)
	testing.expect_value(t, len(reloaded.runs[0].handoff), 1)
	testing.expect_value(t, reloaded.runs[0].handoff[0].key, "api_contract")

	sb := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb, &d.state)
	st_val, st_perr := json.parse_string(strings.to_string(sb), allocator = context.temp_allocator)
	testing.expect_value(t, st_perr, json.Error.None)
	parsed: Store_State
	defer store_state_destroy(&parsed)
	testing.expect(t, store_state_parse_obj(st_val.(json.Object), &parsed))
	testing.expect_value(t, parsed.threads[1].team_id, tid)
	testing.expect_value(t, parsed.threads[1].team_role, "worker")
	testing.expect_value(t, parsed.threads[1].owned_worktree, "/tmp/repo-wt-1")

	// 5. Complete team run.
	fin_out, fin_err := cli_unified_run({"--json", "team", "complete", tid, "--status", "done", "--summary", "All tasks merged"}, &d)
	testing.expect(t, !fin_err, fin_out)
	testing.expect_value(t, d.teams.runs[0].status, Team_Status.Done)
}

@(test)
test_p1_worktree_scripts_review_artifacts_and_presets :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := p1_scratch_dir("wf")
	prev_dir := g_test_data_dir
	g_test_data_dir = dir
	defer {
		g_test_data_dir = prev_dir
		_ = os.remove_all(dir)
		delete(dir)
	}

	// 1. Per-worktree scripts: repo `.diri/worktree.json`, user override, and headless sync execution.
	wt := fmt.tprintf("%s/repo", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri", wt))
	_ = os.write_entire_file(
		fmt.tprintf("%s/.diri/worktree.json", wt),
		transmute([]u8)string(`{"version":1,"setup":"echo setup-from-repo","test":"echo kind=$DIRI_SCRIPT_KIND"}`),
	)

	cfg := worktree_scripts_load(wt)
	testing.expect_value(t, cfg.source, "repo")
	testing.expect_value(t, cfg.setup, "echo setup-from-repo")

	run_res := worktree_script_run_sync(wt, "test")
	testing.expect(t, run_res.ok, run_res.stderr)
	testing.expect(t, strings.contains(run_res.stdout, "kind=test"))

	// CLI set + show + run works cleanly.
	set_out, set_err := cli_unified_run({"--json", "worktree", "scripts", "set", "--cwd", wt, "--run", "echo run-override"}, nil)
	testing.expect(t, !set_err, set_out)
	r_out, r_err := cli_unified_run({"worktree", "scripts", "run", "run", "--cwd", wt}, nil)
	testing.expect(t, !r_err, r_out)
	testing.expect(t, strings.contains(r_out, "run-override"))

	// 2. Review status integrated with diff comments (additive v1 schema).
	add_out, add_err := cli_unified_run({"--json", "review", "add", "--session", "t-rev-1", "--cwd", wt, "--path", "src/a.odin", "--line", "10-12", "--text", "Handle empty case"}, nil)
	testing.expect(t, !add_err, add_out)
	testing.expect(t, strings.contains(add_out, `"review_status":"in_review"`))

	st_out, st_err := cli_unified_run({"--json", "review", "status", "--session", "t-rev-1", "--cwd", wt, "--set", "approved"}, nil)
	testing.expect(t, !st_err, st_out)
	testing.expect(t, strings.contains(st_out, `"review_status":"approved"`))
	testing.expect(t, strings.contains(st_out, `"total_comments":1`))

	// 3. Artifact publish / show / list / preview + workspace inspector + path traversal block.
	d: Daemon
	store_state_init(&d.state)
	defer {
		team_store_destroy(&d.teams)
		artifact_store_destroy(&d.artifacts)
		events_engine_destroy(&d.events)
		store_state_destroy(&d.state)
	}
	d.artifacts.path = strings.clone(fmt.tprintf("%s/artifacts.json", dir))
	g_artifacts_store.path = strings.clone(d.artifacts.path)
	g_artifacts_store.loaded = false
	defer {
		artifact_store_destroy(&g_artifacts_store)
	}

	report_file := fmt.tprintf("%s/report.md", dir)
	_ = os.write_entire_file(report_file, transmute([]u8)string("# Build Report\nAll green.\n"))

	p_out, p_err := cli_unified_run({"--json", "artifact", "publish", "--title", "Build Report", "--path", report_file, "--session", "t-rev-1"}, &d)
	testing.expect(t, !p_err, p_out)
	testing.expect_value(t, len(d.artifacts.items), 1)
	art_id := strings.clone(d.artifacts.items[0].id, context.temp_allocator)

	// Path traversal rejected.
	_, bad_art := cli_unified_run({"--json", "artifact", "publish", "--title", "Bad", "--path", "../etc/passwd"}, &d)
	testing.expect(t, bad_art, "path traversal must be rejected")

	// Preview URL artifact listed by `preview list` and surfaced to workspace inspector.
	_, prev_err := cli_unified_run({"--json", "artifact", "publish", "--title", "App Preview", "--url", "http://localhost:3000", "--kind", "preview", "--session", "t-rev-1"}, &d)
	testing.expect(t, !prev_err)
	pl_out, pl_err := cli_unified_run({"--json", "preview", "list", "t-rev-1"}, &d)
	testing.expect(t, !pl_err, pl_out)
	testing.expect(t, strings.contains(pl_out, "http://localhost:3000"))

	// Workspace inspector picks up published artifacts for the session.
	g_artifacts_store.loaded = false
	captured: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	cap_cnt := 0
	artifacts_append_for_session("t-rev-1", &captured, &cap_cnt)
	testing.expect(t, cap_cnt >= 2, "published artifacts surface in workspace inspector")

	// Show + remove artifact.
	sh_out, sh_err := cli_unified_run({"artifact", "show", art_id}, &d)
	testing.expect(t, !sh_err, sh_out)
	testing.expect(t, strings.contains(sh_out, "All green."))
	_, rm_err := cli_unified_run({"--json", "artifact", "remove", art_id}, &d)
	testing.expect(t, !rm_err)

	// 4. Issue / PR automation preset creates a real route in Event_Engine.
	d.events.config_path = strings.clone(fmt.tprintf("%s/events.json", dir))
	append(&d.events.config.sources, Event_Source{
		id      = strings.clone("src-gh"),
		name    = strings.clone("github"),
		kind    = .GitHub,
		enabled = true,
	})
	pr_out, pr_err := cli_unified_run({"--json", "automation", "preset", "pr-review", "--project", wt}, &d)
	testing.expect(t, !pr_err, pr_out)
	testing.expect_value(t, len(d.events.config.routes), 1)
	testing.expect_value(t, d.events.config.routes[0].event_glob, "pull_request.opened")
}

@(test)
test_p1_parked_restore_caches_and_lazy_search :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := p1_scratch_dir("perf")
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	// 1. Parked-chat restore must NOT switch active session, selected worktree/branch, group, or focus!
	app := new(App_State)
	defer free(app)

	app.group_count = 2
	app.groups[0].name_len = copy(app.groups[0].name_buf[:], "repo-a")
	app.groups[0].path_len = copy(app.groups[0].path_buf[:], "/tmp/repo-a")
	app.groups[1].name_len = copy(app.groups[1].name_buf[:], "repo-b")
	app.groups[1].path_len = copy(app.groups[1].path_buf[:], "/tmp/repo-b")

	// Active chat on repo-a with an explicitly chosen New_Worktree branch and focused composer.
	app.agent_count = 1
	app.agents[0].data = Chat_Data{}
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "t-active")
	app.agents[0].group = 0
	app.active_agent = 0
	app_set_active_thread_id(app, "t-active")
	app.new_chat_group = 0
	app.beh.focused_id = ID_COMPOSER_INPUT
	app.checkout.mode = .New_Worktree
	app.checkout.loaded_path_len = copy(app.checkout.loaded_path_buf[:], "/tmp/repo-a")
	checkout_set_selected_branch(&app.checkout, "release/v2", true)

	// Closed chat from repo-b sitting in undo stack at index 0 (before active).
	closed: Agent_Thread
	closed.data = Chat_Data{}
	closed.id_len = copy(closed.id_buf[:], "t-parked")
	closed.group = 1
	app.undo_closed[0] = Closed_Local_Entry{orig_idx = 0, agent = closed}
	app.undo_closed_count = 1

	restored := restore_parked_session(app)
	testing.expect(t, restored, "parked restore succeeds")
	testing.expect_value(t, app.agent_count, 2)
	testing.expect_value(t, agent_id(&app.agents[0]), "t-parked")
	// Active selection stays anchored to `t-active` (now shifted to index 1).
	testing.expect_value(t, app.active_agent, 1)
	testing.expect_value(t, app_active_thread_id(app), "t-active")
	// Selected worktree mode/branch, group, and focus are untouched.
	testing.expect_value(t, app.checkout.mode, Checkout_Mode.New_Worktree)
	testing.expect_value(t, checkout_selected_branch(&app.checkout), "release/v2")
	testing.expect_value(t, app.checkout.selected_explicit, true)
	testing.expect_value(t, app.new_chat_group, 0)
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
	testing.expect_value(t, app.pending_select_tid_len, 0)
	testing.expect(t, !app.pending_select_newest)

	// 2. Conversation summary cache: builds once per roster, hits on repeat, rebuilds on mutation.
	cc: Conv_Summary_Cache
	defer conv_cache_destroy(&cc)
	threads := make([dynamic]Store_Thread, 0, 4, context.temp_allocator)
	append(&threads, Store_Thread{id = "t-1", group_idx = 0, title = "Alpha", updated_at = 100})
	append(&threads, Store_Thread{id = "t-2", group_idx = 1, title = "Beta", updated_at = 200})

	conv_cache_sync(&cc, threads[:], 1)
	testing.expect_value(t, cc.rebuilds, u64(1))
	m1, ok1 := conv_cache_find(&cc, "t-2")
	testing.expect(t, ok1)
	testing.expect_value(t, m1.idx, 1)
	conv_cache_sync(&cc, threads[:], 1)
	testing.expect_value(t, cc.rebuilds, u64(1)) // cache hit, no rebuild
	threads[1].updated_at = 205
	conv_cache_sync(&cc, threads[:], 2)
	testing.expect_value(t, cc.rebuilds, u64(2)) // rebuilt on change

	// 3. Project metadata cache: hits on repeat, invalidates when .git/HEAD changes.
	repo := fmt.tprintf("%s/git-repo", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.git/refs/heads", repo))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/HEAD", repo), transmute([]u8)string("ref: refs/heads/main\n"))
	_ = os.write_entire_file(fmt.tprintf("%s/.git/refs/heads/main", repo), transmute([]u8)string("deadbeef\n"))

	pc: Project_Meta_Cache
	defer project_cache_destroy(&pc)
	e1, h1 := project_cache_lookup(&pc, repo, 1000)
	testing.expect(t, !h1)
	testing.expect(t, e1.is_git_repo)
	testing.expect_value(t, e1.head_branch, "main")

	e2, h2 := project_cache_lookup(&pc, repo, 2000)
	testing.expect(t, h2, "second lookup within TTL hits cache")
	testing.expect_value(t, e2.head_branch, "main")

	// Past TTL forces refresh cleanly.
	e3, h3 := project_cache_lookup(&pc, repo, 10_000)
	testing.expect(t, !h3, "lookup after TTL refreshes")
	testing.expect_value(t, e3.head_branch, "main")

	// 4. Lazy search indexing predicate: inactive at cold start, activates on palette/history/request.
	saved_search := g_search
	saved_hist_open := g_hist.open
	defer {
		g_search = saved_search
		g_hist.open = saved_hist_open
	}
	g_search = {}
	g_hist.open = false
	testing.expect(t, !search_should_activate(app), "idle startup must not trigger search indexing")
	g_hist.open = true
	testing.expect(t, search_should_activate(app), "opening history lazily activates search")
	g_hist.open = false
	g_search.scan_requested = true
	testing.expect(t, search_should_activate(app), "explicit scan request activates search")
}

@(test)
test_p1_hooks_extension_seam_and_agent_wrappers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := p1_scratch_dir("hooks")
	prev_dir := g_test_data_dir
	g_test_data_dir = dir
	saved_hooks := g_hooks_store
	g_hooks_store = {}
	defer {
		hooks_store_destroy(&g_hooks_store)
		g_hooks_store = saved_hooks
		g_test_data_dir = prev_dir
		_ = os.remove_all(dir)
		delete(dir)
	}

	g_hooks_store.path = strings.clone(fmt.tprintf("%s/hooks.json", dir))

	// 1. In-process callback seam.
	@(static) seen_count: int
	@(static) seen_event: [64]u8
	@(static) seen_event_len: int
	seen_count = 0
	seen_event_len = 0
	sub_id := hooks_ext_subscribe(&g_hooks_store, "team.*", proc(event, payload: string, _: rawptr) {
		seen_count += 1
		seen_event_len = copy(seen_event[:], event)
		_ = payload
	})
	defer hooks_ext_unsubscribe(&g_hooks_store, sub_id)

	hooks_ext_emit("team.created", `{"team_id":"team-1"}`)
	hooks_ext_emit("worktree.created", `{}`) // does not match team.*
	testing.expect_value(t, seen_count, 1)
	testing.expect_value(t, string(seen_event[:seen_event_len]), "team.created")

	// 2. Persistent shell hook register / test / reload / remove via unified CLI.
	d: Daemon
	store_state_init(&d.state)
	defer {
		team_store_destroy(&d.teams)
		artifact_store_destroy(&d.artifacts)
		store_state_destroy(&d.state)
	}
	reg_out, reg_err := cli_unified_run({"--json", "hook", "register", "audit", "--event", "review.*", "--command", "echo ev=$DIRI_HOOK_EVENT v=$DIRI_HOOK_VERSION"}, &d)
	testing.expect(t, !reg_err, reg_out)
	testing.expect_value(t, len(g_hooks_store.entries), 1)
	hid := strings.clone(g_hooks_store.entries[0].id, context.temp_allocator)

	test_out, test_err := cli_unified_run({"--json", "hook", "test", "review.status_changed", "--payload", `{"status":"approved"}`}, &d)
	testing.expect(t, !test_err, test_out)
	testing.expect(t, strings.contains(test_out, "ev=review.status_changed v=1"))

	// Reload from hooks.json.
	hs2: Hooks_Store
	defer hooks_store_destroy(&hs2)
	hooks_store_load(&hs2, g_hooks_store.path)
	testing.expect_value(t, len(hs2.entries), 1)
	testing.expect_value(t, hs2.entries[0].name, "audit")

	_, rm_err := cli_unified_run({"--json", "hook", "remove", hid}, &d)
	testing.expect(t, !rm_err)
	testing.expect_value(t, len(g_hooks_store.entries), 0)

	// 3. Agent wrappers & additive team/CLI env vars in mcp_inject_env_and_args.
	w_out, w_err := cli_unified_run({"--json", "hook", "wrappers"}, &d)
	testing.expect(t, !w_err, w_out)
	testing.expect(t, strings.contains(w_out, `"claude"`))
	testing.expect(t, strings.contains(w_out, `"codex"`))
	testing.expect(t, strings.contains(w_out, `"opencode"`))

	inj := mcp_inject_env_and_args(.Codex, Mcp_Inject_Spec{
		exe_path   = "/usr/local/bin/diri-odin",
		sock_path  = "/tmp/test.sock",
		session_id = "t-1",
		team_id    = "team-9",
		team_role  = "worker",
	}, false)
	defer mcp_inject_result_destroy(&inj)
	has_cli_v, has_tid, has_role := false, false, false
	for e in inj.env_vars {
		if e.key == "DIRI_CLI_VERSION" && e.value == "1" do has_cli_v = true
		if e.key == "DIRI_TEAM_ID" && e.value == "team-9" do has_tid = true
		if e.key == "DIRI_TEAM_ROLE" && e.value == "worker" do has_role = true
	}
	testing.expect(t, has_cli_v && has_tid && has_role, "additive CLI & team env vars injected")
}

// ── 6. Headless UI renders (team status line + workspace published artifacts) ─
// Run with DIRI_P1_PNG=<dir> to write 2x Retina PNGs headlessly without opening a window.

@(test)
test_p1_visual_frames :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	png_dir, has_png := os.lookup_env("DIRI_P1_PNG", context.temp_allocator)
	if !has_png || len(png_dir) == 0 do return
	_ = os.make_directory_all(png_dir)

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless init") do return

	W :: f32(820)
	H :: f32(360)
	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	g_app.size_tier = .Default

	// Save & restore global client threads so other tests never see fixture state.
	saved_threads := g_app.client.state.threads
	defer g_app.client.state.threads = saved_threads

	lead := Store_Thread{
		id             = "t-team-lead",
		title          = "Auth refactor lead",
		team_id        = "team-auth",
		team_role      = "lead",
		owned_worktree = "/repo/worktrees/auth-lead",
		running        = false,
	}
	w1 := Store_Thread{
		id             = "t-team-w1",
		title          = "Token refresh worker",
		team_id        = "team-auth",
		team_role      = "worker",
		owned_worktree = "/repo/worktrees/auth-refresh",
		running        = true,
	}
	w2 := Store_Thread{
		id             = "t-team-w2",
		title          = "Session tests worker",
		team_id        = "team-auth",
		team_role      = "tester",
		owned_worktree = "/repo/worktrees/auth-tests",
		running        = true,
	}
	fixture_threads := make([dynamic]Store_Thread, 0, 3)
	append(&fixture_threads, lead, w1, w2)
	defer delete(fixture_threads)
	g_app.client.state.threads = fixture_threads

	// 1. Quiet team status line in the existing subagent dock (dark + light).
	for dark in ([?]bool{true, false}) {
		dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, W, H}}
		tm := theme_build(.Neutral, dark, false)
		sm := size_metrics(.Default)
		draw_rect(&dl, Rect{0, 0, W, H}, tm.surfaces[0], 0)

		cw: f32 = 680
		cx := (W - cw) * 0.5
		comp_r := Rect{cx - 8, H - 24 - 96, cw + 16, 96}

		pad := sub_dock_pad(&lead)
		testing.expect(t, pad > 0, "team status line reserves dock padding")

		// User message + lead reply above the composer
		user_prompt := "Split the auth refactor across two worktrees and run tests"
		ub_w := measure_text(user_prompt, sm.body_pt) + 28
		ub := Rect{cx + cw - ub_w, 32, ub_w, 44}
		draw_surface(&dl, ub, 2, USER_BUBBLE_R, &tm, 0)
		draw_text(&dl, user_prompt, ub.x + 14, ub.y + 27, sm.body_pt, tm.text)
		y: f32 = 108
		draw_text(&dl, "Assigned token refresh to auth-refresh and session tests to auth-tests.", cx, y, sm.body_pt, tm.text)
		draw_text(&dl, "Shared the token schema decision in team handoff memory; waiting on both workers.", cx, y + 23, sm.body_pt, tm.text)

		// Composer + quiet team line in existing dock
		draw_surface(&dl, comp_r, 2, 22, &tm, 0)
		draw_text(&dl, "Queue follow-up...", comp_r.x + 18, comp_r.y + 28, sm.body_pt, tm.text_muted)
		draw_text(&dl, "Claude Opus 5.5 · Medium", comp_r.x + 18, comp_r.y + comp_r.h - 16, sm.cap_pt, tm.text_secondary)

		_ = sub_dock_draw(&dl, &lead, comp_r, comp_r.y - SUB_DOCK_GAP, 20, .Claude, &tm, -1, -1, false)
		testing.expect_value(t, g_sub_dock.summary_r.w, f32(0)) // team-only status has no fake empty sheet trigger

		bg := tm.surfaces[0]
		bg[3] = 1
		name := dark ? "01-team-dock-dark.png" : "02-team-dock-light.png"
		path := fmt.ctprintf("%s/%s", png_dir, name)
		testing.expect(t, diri_os_headless_render_png(path, dl.count, W, H, &bg[0]), string(path))
	}

	// 2. Workspace inspector popover surfacing published session artifacts (dark + light).
	saved_arts := g_artifacts_store
	g_artifacts_store = Artifact_Store{loaded = true}
	defer {
		artifact_store_destroy(&g_artifacts_store)
		g_artifacts_store = saved_arts
	}
	root := fmt.tprintf("%s/diri-p1-vis-%d", os.get_env("TMPDIR", context.temp_allocator), os.get_pid())
	_ = os.make_directory_all(root)
	defer os.remove_all(root)
	g_artifacts_store.path = strings.clone(fmt.tprintf("%s/artifacts.json", root))
	report_path := fmt.tprintf("%s/coverage.html", root)
	_ = os.write_entire_file(report_path, transmute([]u8)string("<html><body>Coverage 94%</body></html>"))

	_, err1 := artifact_publish(&g_artifacts_store, "t-p1-vis", "team-auth", "preview", "Preview · localhost:4173", "", "http://localhost:4173/storybook", "", root)
	testing.expect_value(t, err1, "")
	_, err2 := artifact_publish(&g_artifacts_store, "t-p1-vis", "team-auth", "html", "Coverage report", report_path, "", "", root)
	testing.expect_value(t, err2, "")

	app := new(App_State)
	defer free(app)
	app.agent_count = 1
	app.active_agent = 0
	app.group_count = 1
	app.agents[0].data = Chat_Data{}
	copy(app.agents[0].id_buf[:], "t-p1-vis")
	app.agents[0].id_len = len("t-p1-vis")
	app.agents[0].group = 0
	wt_cwd := "/Users/dev/.diri-odin/worktrees/auth-refresh"
	copy(app.groups[0].path_buf[:], wt_cwd)
	app.groups[0].path_len = len(wt_cwd)

	wi := &app.ws_inspect
	wi.is_git_repo = true
	copy(wi.cwd_buf[:], wt_cwd); wi.cwd_len = len(wt_cwd)
	copy(wi.branch_buf[:], "feat/auth-refresh"); wi.branch_len = len("feat/auth-refresh")
	copy(wi.base_buf[:], "main"); wi.base_len = len("main")
	wi.changes_vs_base = true
	wi.additions = 184
	wi.deletions = 27
	wi.changed_files = 6
	wi.can_create_pr = true
	wi.ahead = 3
	copy(wi.editor_label_buf[:], "Open in Cursor"); wi.editor_label_len = len("Open in Cursor")
	copy(wi.editor_app_buf[:], "Cursor"); wi.editor_app_len = len("Cursor")

	arts: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	n_arts := workspace_collect_session_artifacts(app, 0, &arts)
	testing.expect_value(t, n_arts, 2)

	PW :: f32(420)
	PH :: f32(360)
	for dark in ([?]bool{true, false}) {
		dl := Draw_List{quads = quads, cap = qcap, clip = Rect{0, 0, PW, PH}}
		tm := theme_build(.Neutral, dark, false)
		draw_rect(&dl, Rect{0, 0, PW, PH}, tm.surfaces[0], 0)

		pop_x := (PW - WS_POP_W) * 0.5
		pop_y := f32(28)
		pop := ws_pop_build(app, pop_x, pop_y, n_arts, n_arts)
		pr := Rect{pop_x, pop_y, WS_POP_W, pop.h}
		draw_surface(&dl, pr, 3, 12, &tm, 0)
		ws_pop_draw(&dl, app, &pop, pr, arts[:n_arts], &tm, -1, -1)

		bg := tm.surfaces[0]
		bg[3] = 1
		name := dark ? "03-workspace-artifacts-dark.png" : "04-workspace-artifacts-light.png"
		path := fmt.ctprintf("%s/%s", png_dir, name)
		testing.expect(t, diri_os_headless_render_png(path, dl.count, PW, PH, &bg[0]), string(path))
	}
}
