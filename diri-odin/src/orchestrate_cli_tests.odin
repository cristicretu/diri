package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_orchestrate_parse_and_validation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	_, err := orchestrate_parse_args({})
	testing.expect(t, strings.contains(err, "--goal"), "missing --goal rejected")

	_, err = orchestrate_parse_args({"--goal", "Ship feature", "--workers", "0"})
	testing.expect(t, strings.contains(err, "--workers"), "workers=0 rejected")

	_, err = orchestrate_parse_args({"--goal", "Ship feature", "--workers", "99"})
	testing.expect(t, strings.contains(err, "--workers"), "workers>8 rejected")

	_, err = orchestrate_parse_args({"--goal", "Ship feature", "--split", "diagonal"})
	testing.expect(t, strings.contains(err, "--split"), "bad split rejected")

	opts, ok_err := orchestrate_parse_args({
		"--goal", "Close P0 gaps",
		"--task", "Fix streaming locks",
		"--task", "Trim MCP tokens",
		"--lead-model", "claude-opus-5-5",
		"--worker-model", "claude-sonnet-4-6",
		"--effort", "high",
		"--split", "right",
		"--wait",
		"--timeout", "120",
	})
	testing.expect_value(t, ok_err, "")
	testing.expect_value(t, opts.workers, 2)
	testing.expect_value(t, len(opts.tasks), 2)
	testing.expect_value(t, opts.lead_model, "claude-opus-5-5")
	testing.expect_value(t, opts.worker_model, "claude-sonnet-4-6")
	testing.expect_value(t, opts.split, "right")
	testing.expect(t, opts.wait, "--wait parsed")
	testing.expect_value(t, opts.timeout_s, f64(120))

	h_opts, h_err := orchestrate_parse_args({"--help"})
	testing.expect_value(t, h_err, "")
	testing.expect(t, h_opts.help, "--help sets help flag")
}

@(test)
test_orchestrate_dry_run_json_and_git_worktree_auto :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	root := fmt.tprintf("%s/diri-orch-dry-%d", os.temp_dir(context.temp_allocator), os.get_pid())
	plain_dir := fmt.tprintf("%s/plain", root)
	git_dir := fmt.tprintf("%s/repo", root)
	_ = os.make_directory_all(plain_dir)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", git_dir))
	defer os.remove_all(root)

	// Git directory auto-enables worktrees.
	out_git, err_git := orchestrate_cli_run({"--goal", "Refactor parser", "--cwd", git_dir, "--workers", "3", "--dry-run"})
	testing.expect(t, !err_git, out_git)
	vg, perr := json.parse(transmute([]u8)out_git, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	og := vg.(json.Object)
	testing.expect_value(t, json_obj_int(og, "schema_version", 0), ORCHESTRATE_SCHEMA_VERSION)
	testing.expect(t, json_obj_bool(og, "dry_run", false), "dry_run true")
	testing.expect(t, json_obj_bool(og, "worktrees", false), "git repo auto-enables worktrees")
	testing.expect_value(t, len(og["workers"].(json.Array)), 3)

	// Non-git directory auto-disables worktrees.
	out_plain, err_plain := orchestrate_cli_run({"--goal", "Audit docs", "--cwd", plain_dir, "--dry-run"})
	testing.expect(t, !err_plain, out_plain)
	vp, perr2 := json.parse(transmute([]u8)out_plain, allocator = context.temp_allocator)
	testing.expect_value(t, perr2, json.Error.None)
	op := vp.(json.Object)
	testing.expect(t, !json_obj_bool(op, "worktrees", true), "plain dir defaults worktrees=false")

	// Explicit --no-worktrees overrides git detection.
	out_no_wt, err_no_wt := orchestrate_cli_run({"--goal", "Refactor parser", "--cwd", git_dir, "--no-worktrees", "--dry-run"})
	testing.expect(t, !err_no_wt, out_no_wt)
	vn, _ := json.parse(transmute([]u8)out_no_wt, allocator = context.temp_allocator)
	testing.expect(t, !json_obj_bool(vn.(json.Object), "worktrees", true), "--no-worktrees honored")
}

@(private = "file")
Orch_Mock_State :: struct {
	next_id:      int,
	lead_id:      string,
	lead_prompt:  string,
	worker_calls: int,
	wait_order:   [dynamic]string,
	all_parent_ok: bool,
	all_wt_ok:     bool,
	all_report_ok: bool,
}

@(private = "file")
orch_mock_dispatch :: proc(
	srv: ^Mcp_Server,
	tool_name: string,
	args: json.Object,
	allocator: mem.Allocator,
) -> (string, bool) {
	st := (^Orch_Mock_State)(srv.user_data)
	switch tool_name {
	case "diri_open_session":
		st.next_id += 1
		parent := json_obj_str(args, "parent_session_id", "")
		if len(parent) == 0 {
			sid := fmt.tprintf("lead-%d", st.next_id)
			st.lead_id = sid
			return fmt.aprintf(`{{"ok":true,"session_id":"%s","model_id":"claude-opus-5-5","cwd":"/repo"}}`, sid, allocator = allocator), false
		}
		st.worker_calls += 1
		if parent != st.lead_id do st.all_parent_ok = false
		if !json_obj_bool(args, "worktree", false) do st.all_wt_ok = false
		if !strings.contains(json_obj_str(args, "prompt", ""), "diri_report_to_parent") do st.all_report_ok = false
		sid := fmt.tprintf("worker-%d", st.worker_calls)
		wt := fmt.tprintf("/repo/.worktrees/w-%d", st.worker_calls)
		return fmt.aprintf(`{{"ok":true,"session_id":"%s","parent_session_id":"%s","model_id":"claude-sonnet-4-6","cwd":"%s"}}`, sid, parent, wt, allocator = allocator), false

	case "diri_send_message":
		st.lead_prompt = strings.clone(json_obj_str(args, "prompt", ""), context.temp_allocator)
		return strings.clone(`{"ok":true}`, allocator), false

	case "diri_wait_for_session":
		sid := json_obj_str(args, "session_id", "")
		append(&st.wait_order, strings.clone(sid, context.temp_allocator))
		return fmt.aprintf(`{{"ok":true,"session_id":"%s","settled":true,"status":"done","reply":"completed %s"}}`, sid, sid, allocator = allocator), false
	}
	return fmt.aprintf("unexpected tool: %s", tool_name, allocator = allocator), true
}

@(test)
test_orchestrate_live_parent_child_worktrees_and_handoff :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	st := Orch_Mock_State{
		wait_order    = make([dynamic]string, 0, 4, context.temp_allocator),
		all_parent_ok = true,
		all_wt_ok     = true,
		all_report_ok = true,
	}
	srv := Mcp_Server{
		mock_dispatch = orch_mock_dispatch,
		user_data     = &st,
	}

	out, is_err := orchestrate_cli_run({
		"--goal", "Harden daemon reliability",
		"--task", "Bound client stream polling",
		"--task", "Add network cut auto-resume",
		"--cwd", "/repo",
		"--worktrees",
		"--split", "right",
		"--wait",
		"--timeout", "60",
	}, &srv)
	testing.expect(t, !is_err, out)
	testing.expect_value(t, st.worker_calls, 2)
	testing.expect(t, st.all_parent_ok, "every worker nested under lead session")
	testing.expect(t, st.all_wt_ok, "every worker received worktree=true")
	testing.expect(t, st.all_report_ok, "every worker prompt requires diri_report_to_parent handoff")
	testing.expect(t, strings.contains(st.lead_prompt, "worker-1") && strings.contains(st.lead_prompt, "worker-2"), "lead prompt lists all worker IDs")
	testing.expect(t, strings.contains(st.lead_prompt, "/repo/.worktrees/w-1"), "lead prompt includes worker worktree paths")
	testing.expect_value(t, len(st.wait_order), 3)
	testing.expect_value(t, st.wait_order[0], "worker-1")
	testing.expect_value(t, st.wait_order[1], "worker-2")
	testing.expect_value(t, st.wait_order[2], "lead-1")

	v, perr := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
	testing.expect_value(t, perr, json.Error.None)
	root := v.(json.Object)
	testing.expect_value(t, json_obj_int(root, "schema_version", 0), ORCHESTRATE_SCHEMA_VERSION)
	testing.expect(t, json_obj_bool(root, "ok", false), "ok=true")
	testing.expect(t, json_obj_bool(root, "waited", false), "waited=true")
	lead := root["lead"].(json.Object)
	testing.expect_value(t, json_obj_str(lead, "session_id", ""), "lead-1")
	testing.expect(t, json_obj_bool(lead, "settled", false), "lead settled")
	workers := root["workers"].(json.Array)
	testing.expect_value(t, len(workers), 2)
	testing.expect_value(t, json_obj_str(workers[0].(json.Object), "parent_session_id", ""), "lead-1")
	testing.expect_value(t, json_obj_str(workers[0].(json.Object), "cwd", ""), "/repo/.worktrees/w-1")
}

@(test)
test_orchestrate_palette_entry_searchable :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)

	entries: [48]Cmd_Entry
	n1 := build_command_entries(app, "team", &entries)
	found_team := false
	for i in 0 ..< n1 {
		if entries[i].kind == .Start_Team && entries[i].label == "Start agent team" {
			found_team = true
		}
	}
	testing.expect(t, found_team, "⌘K 'team' finds Start agent team")

	n2 := build_command_entries(app, "orchestrate", &entries)
	found_orch := false
	for i in 0 ..< n2 {
		if entries[i].kind == .Start_Team {
			found_orch = true
		}
	}
	testing.expect(t, found_orch, "⌘K 'orchestrate' finds Start agent team")
}
