package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// WORKTREE WORKFLOW PARITY:
//   1. Per-worktree setup/run/test script config & execution (.diri/worktree.json
//      or ~/.diri-odin/worktree-scripts.json), direct or via daemon terminal.
//   2. Integrated worktree review status + diff comments summary.
//   3. Issue / PR automation preset routes on top of events.odin.
// ═════════════════════════════════════════════════════════════════════════════

WORKTREE_SCRIPTS_VERSION :: 1
WORKTREE_SCRIPTS_USER_FILE :: "worktree-scripts.json"
WORKTREE_SCRIPTS_REPO_REL  :: ".diri/worktree.json"

Worktree_Scripts :: struct {
	version:    int,
	setup:      string,
	run:        string,
	test:       string,
	auto_setup: bool,
	source:     string, // "repo", "user", or "none"
}

Worktree_Script_Result :: struct {
	ok:          bool,
	kind:        string,
	command:     string,
	cwd:         string,
	exit_code:   int,
	duration_ms: i64,
	stdout:      string,
	stderr:      string,
	error_msg:   string,
}

Worktree_Review_Summary :: struct {
	key:               string,
	session_id:        string,
	worktree_path:     string,
	branch:            string,
	review_status:     string,
	review_round:      int,
	review_updated_at: i64,
	total_comments:    int,
	unsent_comments:   int,
	dirty_files:       int,
	owner_team_id:     string,
	owner_session_id:  string,
	owner_role:        string,
}

worktree_scripts_user_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/%s", diri_ensure_data_dir(), WORKTREE_SCRIPTS_USER_FILE, allocator = allocator)
}

worktree_scripts_norm_path :: proc(p: string) -> string {
	return strings.trim_right(strings.trim_space(p), "/")
}

@(private = "file")
worktree_scripts_parse_obj :: proc(o: json.Object, source: string, allocator := context.temp_allocator) -> Worktree_Scripts {
	return Worktree_Scripts{
		version    = max(1, json_obj_int(o, "version", WORKTREE_SCRIPTS_VERSION)),
		setup      = strings.clone(strings.trim_space(json_obj_str(o, "setup", "")), allocator),
		run        = strings.clone(strings.trim_space(json_obj_str(o, "run", "")), allocator),
		test       = strings.clone(strings.trim_space(json_obj_str(o, "test", "")), allocator),
		auto_setup = json_obj_bool(o, "auto_setup", false),
		source     = source,
	}
}

// Resolves the main repository root for a worktree path if available, else returns `dir`.
worktree_repo_root_for :: proc(dir: string, allocator := context.temp_allocator) -> string {
	clean := worktree_scripts_norm_path(dir)
	if len(clean) == 0 do return ""
	_, common_dir, ok := checkout_resolve_git_dirs(clean, context.temp_allocator)
	if !ok do return strings.clone(clean, allocator)
	if strings.has_suffix(common_dir, "/.git") {
		return strings.clone(common_dir[:len(common_dir) - len("/.git")], allocator)
	}
	return strings.clone(clean, allocator)
}

// Loads per-worktree scripts: checks `<worktree>/.diri/worktree.json`, then
// `<repo>/.diri/worktree.json`, then `~/.diri-odin/worktree-scripts.json` (by worktree or repo path).
worktree_scripts_load :: proc(worktree_path: string, user_file_override := "", allocator := context.temp_allocator) -> Worktree_Scripts {
	wt := worktree_scripts_norm_path(worktree_path)
	repo := worktree_repo_root_for(wt, context.temp_allocator)

	// 1. User-level overrides in ~/.diri-odin/worktree-scripts.json take precedence when explicitly set for this worktree,
	//    else repo-local `.diri/worktree.json`, else user-level override for the repo root.
	load_repo_file :: proc(dir: string, allocator: runtime.Allocator) -> (Worktree_Scripts, bool) {
		if len(dir) == 0 do return {}, false
		p := fmt.tprintf("%s/%s", dir, WORKTREE_SCRIPTS_REPO_REL)
		data, err := os.read_entire_file_from_path(p, context.temp_allocator)
		if err != nil || len(data) == 0 do return {}, false
		v, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do return {}, false
		o, is_o := v.(json.Object)
		if !is_o do return {}, false
		return worktree_scripts_parse_obj(o, "repo", allocator), true
	}

	load_user_entry :: proc(user_path, key: string, allocator: runtime.Allocator) -> (Worktree_Scripts, bool) {
		if len(key) == 0 || len(user_path) == 0 do return {}, false
		data, err := os.read_entire_file_from_path(user_path, context.temp_allocator)
		if err != nil || len(data) == 0 do return {}, false
		v, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do return {}, false
		root, is_o := v.(json.Object)
		if !is_o do return {}, false
		entries, has_e := root["worktrees"].(json.Object)
		if !has_e do return {}, false
		if ev, ok := entries[key]; ok {
			if eo, is_eo := ev.(json.Object); is_eo {
				return worktree_scripts_parse_obj(eo, "user", allocator), true
			}
		}
		return {}, false
	}

	upath := len(user_file_override) > 0 ? user_file_override : worktree_scripts_user_path(context.temp_allocator)

	if len(wt) > 0 {
		if ws, ok := load_user_entry(upath, wt, allocator); ok do return ws
		if ws, ok := load_repo_file(wt, allocator); ok do return ws
	}
	if len(repo) > 0 && repo != wt {
		if ws, ok := load_repo_file(repo, allocator); ok do return ws
		if ws, ok := load_user_entry(upath, repo, allocator); ok do return ws
	}
	return Worktree_Scripts{version = WORKTREE_SCRIPTS_VERSION, source = "none"}
}

// Saves user-scoped per-worktree/repo script config atomically (0600) in ~/.diri-odin/worktree-scripts.json.
worktree_scripts_save_user :: proc(target_path: string, cfg: Worktree_Scripts, user_file_override := "") -> bool {
	key := worktree_scripts_norm_path(target_path)
	if len(key) == 0 do return false
	upath := len(user_file_override) > 0 ? user_file_override : worktree_scripts_user_path(context.temp_allocator)
	if sl := strings.last_index_byte(upath, '/'); sl > 0 {
		_ = diri_posix_mkdir_0700(strings.clone_to_cstring(upath[:sl], context.temp_allocator))
	}

	existing := make(map[string]Worktree_Scripts, 8, context.temp_allocator)
	if data, err := os.read_entire_file_from_path(upath, context.temp_allocator); err == nil && len(data) > 0 {
		if v, perr := json.parse(data, allocator = context.temp_allocator); perr == .None {
			if root, is_o := v.(json.Object); is_o {
				if entries, has_e := root["worktrees"].(json.Object); has_e {
					for k, ev in entries {
						if eo, is_eo := ev.(json.Object); is_eo {
							existing[strings.clone(k, context.temp_allocator)] = worktree_scripts_parse_obj(eo, "user", context.temp_allocator)
						}
					}
				}
			}
		}
	}
	existing[key] = cfg

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"worktrees":{{`, WORKTREE_SCRIPTS_VERSION)
	first := true
	for k, v in existing {
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, k)
		strings.write_string(&sb, `:{"setup":`)
		json_write_str(&sb, v.setup)
		strings.write_string(&sb, `,"run":`)
		json_write_str(&sb, v.run)
		strings.write_string(&sb, `,"test":`)
		json_write_str(&sb, v.test)
		fmt.sbprintf(&sb, `,"auto_setup":%v}`, v.auto_setup)
	}
	strings.write_string(&sb, "}}\n")
	payload := strings.to_string(sb)
	bytes := transmute([]u8)payload
	return diri_atomic_write_file(strings.clone_to_cstring(upath, context.temp_allocator), raw_data(bytes), i32(len(bytes))) == 0
}

worktree_scripts_write_json :: proc(sb: ^strings.Builder, s: Worktree_Scripts) {
	fmt.sbprintf(sb, `{{"version":%d,"source":`, max(1, s.version))
	json_write_str(sb, len(s.source) > 0 ? s.source : "none")
	strings.write_string(sb, `,"setup":`)
	json_write_str(sb, s.setup)
	strings.write_string(sb, `,"run":`)
	json_write_str(sb, s.run)
	strings.write_string(sb, `,"test":`)
	json_write_str(sb, s.test)
	fmt.sbprintf(sb, `,"auto_setup":%v}`, s.auto_setup)
}

worktree_script_for_kind :: proc(s: Worktree_Scripts, kind: string) -> (cmd: string, ok: bool) {
	switch strings.to_lower(strings.trim_space(kind), context.temp_allocator) {
	case "setup": return s.setup, true
	case "run":   return s.run, true
	case "test":  return s.test, true
	}
	return "", false
}

// Executes a worktree script synchronously (headless-safe via proc_exec).
worktree_script_run_sync :: proc(worktree_path, kind: string, cmd_override := "", user_file_override := "", allocator := context.temp_allocator) -> Worktree_Script_Result {
	wt := worktree_scripts_norm_path(worktree_path)
	res := Worktree_Script_Result{kind = kind, cwd = strings.clone(wt, allocator)}
	if len(wt) == 0 || !os.is_dir(wt) {
		res.error_msg = strings.clone("Worktree directory does not exist", allocator)
		return res
	}
	cmd := strings.trim_space(cmd_override)
	if len(cmd) == 0 {
		cfg := worktree_scripts_load(wt, user_file_override, context.temp_allocator)
		c, valid := worktree_script_for_kind(cfg, kind)
		if !valid {
			res.error_msg = strings.clone("Unknown script kind (use setup, run, or test)", allocator)
			return res
		}
		cmd = c
	}
	if len(cmd) == 0 {
		res.error_msg = fmt.aprintf("No %s script configured for %s", kind, wt, allocator = allocator)
		return res
	}
	res.command = strings.clone(cmd, allocator)

	repo := worktree_repo_root_for(wt, context.temp_allocator)
	cs: Checkout_State
	checkout_sync_for_path(&cs, wt)
	br := checkout_current_branch(&cs)

	// Inherit minimal safe env + worktree metadata (never log secret values).
	env := make([dynamic]string, 0, 16, context.temp_allocator)
	for k in ([?]string{"PATH", "HOME", "USER", "SHELL", "LANG", "LC_ALL", "TMPDIR"}) {
		if v, ok := os.lookup_env(k, context.temp_allocator); ok {
			append(&env, fmt.tprintf("%s=%s", k, v))
		}
	}
	append(&env, fmt.tprintf("DIRI_WORKTREE_PATH=%s", wt))
	append(&env, fmt.tprintf("DIRI_REPO_PATH=%s", repo))
	append(&env, fmt.tprintf("DIRI_BRANCH=%s", br))
	append(&env, fmt.tprintf("DIRI_SCRIPT_KIND=%s", kind))

	shell_cmd: [3]string
	when ODIN_OS == .Windows {
		shell_cmd = {"cmd", "/c", cmd}
	} else {
		shell_cmd = {"/bin/sh", "-c", cmd}
	}

	t0 := time.tick_now()
	st, so, se, err := proc_exec(
		os.Process_Desc{
			working_dir = wt,
			command     = shell_cmd[:],
			env         = env[:],
		},
		context.temp_allocator,
	)
	res.duration_ms = i64(time.duration_milliseconds(time.tick_since(t0)))
	if err != nil {
		res.exit_code = -1
		res.error_msg = strings.clone("Failed to execute worktree script", allocator)
		return res
	}
	res.exit_code = st.exit_code
	res.ok = st.exited && st.exit_code == 0
	res.stdout = strings.clone(clip_utf8(string(so), 32 * 1024), allocator)
	res.stderr = strings.clone(clip_utf8(string(se), 16 * 1024), allocator)
	hooks_ext_emit("worktree.script_finished", fmt.tprintf(`{{"cwd":%q,"kind":%q,"exit_code":%d,"ok":%v}}`, wt, kind, res.exit_code, res.ok))
	return res
}

// ── Worktree Review Status (integrated with diff_comments.odin + teams) ─────

worktree_review_inspect :: proc(
	tid, cwd: string,
	teams: ^Team_Store = nil,
	diff_dir_override := "",
	allocator := context.temp_allocator,
) -> Worktree_Review_Summary {
	kb: [128]u8
	key := diff_comments_key(tid, cwd, kb[:])
	store := Diff_Comment_Store{dir = diff_dir_override}
	diff_comments_load(&store, key)
	defer {
		diff_comments_clear(&store)
		delete(store.comments)
	}

	wt := len(cwd) > 0 ? worktree_scripts_norm_path(cwd) : store.worktree_path
	br := ""
	dirty := 0
	if len(wt) > 0 && os.is_dir(wt) {
		cs: Checkout_State
		checkout_sync_for_path(&cs, wt)
		br = checkout_current_branch(&cs)
		if cs.is_git_repo {
			st, so, _, err := proc_exec(os.Process_Desc{command = {"git", "--no-optional-locks", "-C", wt, "status", "--porcelain"}}, context.temp_allocator)
			if err == nil && st.exited && st.exit_code == 0 {
				rest := string(so)
				for ln in strings.split_lines_iterator(&rest) {
					if len(strings.trim_space(ln)) > 0 do dirty += 1
				}
			}
		}
	}

	ot, osid, orole := "", "", ""
	if teams != nil && len(wt) > 0 {
		team_store_ensure_loaded(teams)
		ot, osid, orole, _ = team_worktree_owner(teams, wt)
	}

	return Worktree_Review_Summary{
		key               = strings.clone(key, allocator),
		session_id        = strings.clone(tid, allocator),
		worktree_path     = strings.clone(wt, allocator),
		branch            = strings.clone(br, allocator),
		review_status     = strings.clone(diff_comments_effective_review_status(&store), allocator),
		review_round      = store.review_round,
		review_updated_at = store.review_updated_at,
		total_comments    = len(store.comments),
		unsent_comments   = diff_comments_unsent(&store),
		dirty_files       = dirty,
		owner_team_id     = strings.clone(ot, allocator),
		owner_session_id  = strings.clone(osid, allocator),
		owner_role        = strings.clone(orole, allocator),
	}
}

worktree_review_write_json :: proc(sb: ^strings.Builder, r: ^Worktree_Review_Summary) {
	strings.write_string(sb, `{"key":`)
	json_write_str(sb, r.key)
	strings.write_string(sb, `,"session_id":`)
	json_write_str(sb, r.session_id)
	strings.write_string(sb, `,"worktree_path":`)
	json_write_str(sb, r.worktree_path)
	strings.write_string(sb, `,"branch":`)
	json_write_str(sb, r.branch)
	strings.write_string(sb, `,"review_status":`)
	json_write_str(sb, r.review_status)
	fmt.sbprintf(sb, `,"review_round":%d,"review_updated_at":%d,"total_comments":%d,"unsent_comments":%d,"dirty_files":%d`,
		r.review_round, r.review_updated_at, r.total_comments, r.unsent_comments, r.dirty_files)
	if len(r.owner_team_id) > 0 {
		strings.write_string(sb, `,"owner_team_id":`)
		json_write_str(sb, r.owner_team_id)
		strings.write_string(sb, `,"owner_session_id":`)
		json_write_str(sb, r.owner_session_id)
		strings.write_string(sb, `,"owner_role":`)
		json_write_str(sb, r.owner_role)
	}
	strings.write_byte(sb, '}')
}

// ── Git worktree list parser ─────────────────────────────────────────────────

Worktree_List_Item :: struct {
	path:   string,
	head:   string,
	branch: string,
	bare:   bool,
}

worktree_git_list :: proc(repo_path: string, allocator := context.temp_allocator) -> [dynamic]Worktree_List_Item {
	out := make([dynamic]Worktree_List_Item, 0, 8, allocator)
	clean := worktree_scripts_norm_path(repo_path)
	if len(clean) == 0 || !os.is_dir(clean) do return out
	st, so, _, err := proc_exec(os.Process_Desc{command = {"git", "--no-optional-locks", "-C", clean, "worktree", "list", "--porcelain"}}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return out

	cur: Worktree_List_Item
	has_cur := false
	rest := string(so)
	for ln in strings.split_lines_iterator(&rest) {
		if len(strings.trim_space(ln)) == 0 {
			if has_cur && len(cur.path) > 0 do append(&out, cur)
			cur = {}
			has_cur = false
			continue
		}
		if strings.has_prefix(ln, "worktree ") {
			cur.path = strings.clone(strings.trim_space(ln[len("worktree "):]), allocator)
			has_cur = true
		} else if strings.has_prefix(ln, "HEAD ") {
			cur.head = strings.clone(strings.trim_space(ln[len("HEAD "):]), allocator)
		} else if strings.has_prefix(ln, "branch ") {
			b := strings.trim_space(ln[len("branch "):])
			b = strings.trim_prefix(b, "refs/heads/")
			cur.branch = strings.clone(b, allocator)
		} else if ln == "bare" {
			cur.bare = true
		}
	}
	if has_cur && len(cur.path) > 0 do append(&out, cur)
	return out
}

// ── Issue / PR automation presets (reuses events.odin + events_mcp.odin) ─────

Automation_Preset_Spec :: struct {
	source:     string,
	event_glob: string,
	name:       string,
	prompt:     string,
	filter_field: string,
	filter_op:    string,
	filter_val:   string,
}

automation_preset_spec :: proc(preset: string) -> (spec: Automation_Preset_Spec, ok: bool) {
	switch strings.to_lower(strings.trim_space(preset), context.temp_allocator) {
	case "pr-review", "pr_review":
		return Automation_Preset_Spec{
			source     = "github",
			event_glob = "pull_request.opened",
			name       = "PR review",
			prompt     = "Review pull request {{title}} ({{url}}). Summarize risks, bugs, and missing tests.",
		}, true
	case "pr-comments", "pr_comments":
		return Automation_Preset_Spec{
			source     = "github",
			event_glob = "issue_comment.created",
			name       = "PR comment follow-up",
			prompt     = "Respond to comment by {{sender}} on {{title}} ({{url}}):\n\n{{text}}",
		}, true
	case "issue-triage", "issue_triage":
		return Automation_Preset_Spec{
			source     = "github",
			event_glob = "issues.opened",
			name       = "Issue triage",
			prompt     = "Triage issue {{title}} ({{url}}): reproduce, locate the relevant code, and propose a fix plan.\n\n{{text}}",
		}, true
	case "linear-triage", "linear_triage":
		return Automation_Preset_Spec{
			source     = "linear",
			event_glob = "issue.create",
			name       = "Linear issue triage",
			prompt     = "Triage Linear issue {{title}} ({{url}}): investigate the codebase and outline the fix.\n\n{{text}}",
		}, true
	case "ci-fix", "ci_fix":
		return Automation_Preset_Spec{
			source       = "github",
			event_glob   = "check_run.completed",
			name         = "CI failure diagnosis",
			prompt       = "Diagnose failing check {{title}} ({{url}}) and propose a minimal fix.",
			filter_field = "check_run.conclusion",
			filter_op    = "eq",
			filter_val   = "failure",
		}, true
	}
	return {}, false
}

// ── Daemon op handler for worktree scripts & review status ───────────────────

worktree_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> (handled: bool, reply: string) {
	switch op {
	case "worktree_scripts_get":
		cwd := json_obj_str(obj, "cwd", "")
		if len(cwd) == 0 {
			if tid := json_obj_str(obj, "session_id", ""); len(tid) > 0 {
				if ti := store_find_thread(&d.state, tid); ti >= 0 do cwd = d.state.threads[ti].cwd
			}
		}
		cfg := worktree_scripts_load(cwd)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"cwd":`)
		json_write_str(&sb, cwd)
		strings.write_string(&sb, `,"scripts":`)
		worktree_scripts_write_json(&sb, cfg)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "worktree_scripts_set":
		cwd := worktree_scripts_norm_path(json_obj_str(obj, "cwd", ""))
		if len(cwd) == 0 {
			out := `{"ev":"mcp_result","ok":false,"error":"Missing cwd"}`
			if client_fd >= 0 do daemon_send_line(client_fd, out)
			return true, out
		}
		cur := worktree_scripts_load(cwd)
		if _, has := obj["setup"]; has do cur.setup = strings.trim_space(json_obj_str(obj, "setup", ""))
		if _, has := obj["run"]; has do cur.run = strings.trim_space(json_obj_str(obj, "run", ""))
		if _, has := obj["test"]; has do cur.test = strings.trim_space(json_obj_str(obj, "test", ""))
		if _, has := obj["auto_setup"]; has do cur.auto_setup = json_obj_bool(obj, "auto_setup", cur.auto_setup)
		cur.source = "user"
		ok := worktree_scripts_save_user(cwd, cur)
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":%v,"cwd":`, ok)
		json_write_str(&sb, cwd)
		strings.write_string(&sb, `,"scripts":`)
		worktree_scripts_write_json(&sb, cur)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "worktree_scripts_run":
		cwd := worktree_scripts_norm_path(json_obj_str(obj, "cwd", ""))
		sid := json_obj_str(obj, "session_id", "")
		if len(cwd) == 0 && len(sid) > 0 {
			if ti := store_find_thread(&d.state, sid); ti >= 0 do cwd = d.state.threads[ti].cwd
		}
		kind := strings.to_lower(strings.trim_space(json_obj_str(obj, "kind", "setup")), context.temp_allocator)
		cmd_ov := json_obj_str(obj, "command", "")
		use_terminal := json_obj_bool(obj, "terminal", false)
		if use_terminal {
			cfg := worktree_scripts_load(cwd)
			cmd := len(cmd_ov) > 0 ? cmd_ov : ""
			if len(cmd) == 0 {
				c, valid := worktree_script_for_kind(cfg, kind)
				if !valid || len(c) == 0 {
					out := fmt.tprintf(`{{"ev":"mcp_result","ok":false,"error":"No %s script configured"}}`, kind)
					if client_fd >= 0 do daemon_send_line(client_fd, out)
					return true, out
				}
				cmd = c
			}
			// Delegate to existing daemon terminal family (`term_family.odin`)!
			tsb := strings.builder_make(context.temp_allocator)
			strings.write_string(&tsb, `{"kind":"shell","cwd":`)
			json_write_str(&tsb, cwd)
			strings.write_string(&tsb, `,"title":`)
			json_write_str(&tsb, fmt.tprintf("Worktree %s", kind))
			strings.write_string(&tsb, `,"prompt":`)
			json_write_str(&tsb, cmd)
			if len(sid) > 0 {
				strings.write_string(&tsb, `,"parent_session_id":`)
				json_write_str(&tsb, sid)
			}
			strings.write_byte(&tsb, '}')
			if v, perr := json.parse_string(strings.to_string(tsb), allocator = context.temp_allocator); perr == .None {
				if to, is_to := v.(json.Object); is_to {
					_ = fam_open_terminal_op(d, client_fd, to)
					return true, `{"ev":"mcp_result","ok":true,"mode":"terminal"}`
				}
			}
		}
		r := worktree_script_run_sync(cwd, kind, cmd_ov)
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"ev":"mcp_result","ok":%v,"kind":`, r.ok)
		json_write_str(&sb, r.kind)
		strings.write_string(&sb, `,"cwd":`)
		json_write_str(&sb, r.cwd)
		strings.write_string(&sb, `,"command":`)
		json_write_str(&sb, r.command)
		fmt.sbprintf(&sb, `,"exit_code":%d,"duration_ms":%d,"stdout":`, r.exit_code, r.duration_ms)
		json_write_str(&sb, r.stdout)
		strings.write_string(&sb, `,"stderr":`)
		json_write_str(&sb, r.stderr)
		if len(r.error_msg) > 0 {
			strings.write_string(&sb, `,"error":`)
			json_write_str(&sb, r.error_msg)
		}
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "worktree_review_status":
		sid := json_obj_str(obj, "session_id", "")
		cwd := json_obj_str(obj, "cwd", "")
		if len(cwd) == 0 && len(sid) > 0 {
			if ti := store_find_thread(&d.state, sid); ti >= 0 do cwd = d.state.threads[ti].cwd
		}
		rev := worktree_review_inspect(sid, cwd, &d.teams)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"review":`)
		worktree_review_write_json(&sb, &rev)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out

	case "worktree_review_set":
		sid := json_obj_str(obj, "session_id", "")
		cwd := json_obj_str(obj, "cwd", "")
		status := json_obj_str(obj, "status", "")
		if len(cwd) == 0 && len(sid) > 0 {
			if ti := store_find_thread(&d.state, sid); ti >= 0 do cwd = d.state.threads[ti].cwd
		}
		kb: [128]u8
		key := diff_comments_key(sid, cwd, kb[:])
		store := Diff_Comment_Store{}
		diff_comments_load(&store, key)
		defer {
			diff_comments_clear(&store)
			delete(store.comments)
		}
		if !diff_comments_set_review_status(&store, status, cwd) {
			out := `{"ev":"mcp_result","ok":false,"error":"Unknown review status (use pending, in_review, changes_requested, approved, or merged)"}`
			if client_fd >= 0 do daemon_send_line(client_fd, out)
			return true, out
		}
		hooks_ext_emit("review.status_changed", fmt.tprintf(`{{"key":%q,"status":%q}}`, key, store.review_status))
		rev := worktree_review_inspect(sid, cwd, &d.teams)
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"review":`)
		worktree_review_write_json(&sb, &rev)
		strings.write_byte(&sb, '}')
		out := strings.to_string(sb)
		if client_fd >= 0 do daemon_send_line(client_fd, out)
		return true, out
	}
	return false, ""
}
