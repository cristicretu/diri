package diri

// Runs on: Cloud. A new Claude session on claude.ai's machines, started with `claude --cloud "…"` in
// a terminal of its own, where Claude shows it and its link. When that ends, the tab is a shell with
// the link still in it. ⌘K's "Continue a cloud session here…" is `claude --teleport`, Claude's own
// list of them.
//
// Offered for a Claude model in a git project, once this computer's Claude Code has said it can
// (the flag is in its help) and is signed in with claude.ai, which cloud sessions need. Of what the
// sign-in check prints, only that is read.
//
// A schedule, or an @agent in the message, runs here: Claude has no such thing for the cloud.

import "base:runtime"
import "core:encoding/json"
import "core:strings"

CLOUD_ASK_S      :: f64(600) // how long a yes is good for
CLOUD_ASK_NO_S   :: f64(30)  // a no may have been a sign-in still to come
CLOUD_PROMPT_MAX :: 16 * 1024 // it is one argument of the command

g_cloud: struct {
	ok:       bool,
	loading:  bool,
	asked:    bool,
	asked_at: f64,
	home:     bool, // the new-session page was on screen last frame
}

// Tests only: what would have been started (tests never start a cloud session).
g_cloud_started: struct {argv: [dynamic]string, cwd: string, n: int}

// Whether the menu has it for the session being written.
cloud_offered :: proc(app: ^App_State) -> bool {
	g := app.new_chat_group
	return g_cloud.ok && app.checkout.is_git_repo && g >= 0 && g < app.group_count && app.groups[g].path_len > 0 && model_current(app).provider == .Claude
}

// Whether a session started now goes there.
cloud_chosen :: proc(app: ^App_State) -> bool {
	return g_remote.cloud && ckm_host() < 0 && cloud_offered(app) && !sched_composer_is_armed(app)
}

// ── Can it? ──────────────────────────────────────────────────────────────────

cloud_help_has :: proc(help: string) -> bool {
	return strings.contains(help, "--cloud ") && strings.contains(help, "--teleport ")
}

// `claude auth status`: signed in with claude.ai, on Anthropic's own API.
cloud_auth_ok :: proc(text: string) -> bool {
	v, err := json.parse_string(text, allocator = context.temp_allocator)
	if err != .None do return false
	o, is_o := v.(json.Object)
	if !is_o do return false
	return json_obj_bool(o, "loggedIn", false) && json_obj_str(o, "authMethod", "") == "claude.ai" && json_obj_str(o, "apiProvider", "") == "firstParty"
}

@(private = "file")
Cloud_Job :: struct {
	bin: string,
	ok:  bool,
}

// Once a frame: asked as the new-session page comes up with a Claude model.
cloud_tick :: proc(app: ^App_State, on_home: bool) {
	came := on_home && !g_cloud.home
	g_cloud.home = on_home
	when ODIN_TEST do return // it would run this computer's Claude
	if !came || g_cloud.loading || model_current(app).provider != .Claude do return
	if g_cloud.asked && app.elapsed_sec - g_cloud.asked_at < (g_cloud.ok ? CLOUD_ASK_S : CLOUD_ASK_NO_S) do return
	bin := workspace_find_bin("claude")
	if len(bin) == 0 do return
	g_cloud.asked, g_cloud.asked_at, g_cloud.loading = true, app.elapsed_sec, true
	j := new(Cloud_Job, runtime.heap_allocator())
	j.bin = strings.clone(bin, runtime.heap_allocator())
	diri_os_dispatch_async_bg(cloud_work, cloud_done, j)
}

@(private = "file")
cloud_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j := (^Cloud_Job)(p)
	help, code, ran := phone_run({j.bin, "--help"}, "", 1 << 17, 10_000)
	if !ran || code != 0 || !cloud_help_has(help) do return
	auth, _, asked := phone_run({j.bin, "auth", "status"}, "", 1 << 16, 10_000)
	j.ok = asked && cloud_auth_ok(auth)
}

@(private = "file")
cloud_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Cloud_Job)(p)
	changed := g_cloud.ok != j.ok
	g_cloud.ok, g_cloud.loading = j.ok, false
	delete(j.bin)
	free(j)
	if changed do diri_os_request_render()
}

// ── Starting one ─────────────────────────────────────────────────────────────

// The model and permission mode are the composer's: a cloud session has its own unless told.
cloud_argv :: proc(bin, model: string, perm: Perm_Mode, prompt: string) -> []string {
	task := strings.trim_space(prompt)
	// "-x …" would be read as an option of its own.
	if strings.has_prefix(task, "-") do task = strings.concatenate({" ", task}, context.temp_allocator)
	out := make([dynamic]string, 0, 7, context.temp_allocator)
	append(&out, bin)
	if len(model) > 0 do append(&out, "--model", model)
	append(&out, ..perm_mode_args(.Claude, perm))
	append(&out, "--cloud", task)
	return out[:]
}

// Return in the new-session box with Cloud chosen. True: it was for the cloud, and was sent or, with
// a reason shown, left in the box.
cloud_submit :: proc(app: ^App_State, prompt_in, typed: string, open_in_split: bool) -> bool {
	if app.active_agent >= 0 || !cloud_chosen(app) do return false
	if len(mention_extract_targets(typed, context.temp_allocator)) > 0 do return false
	if len(app.composer_attachments) > 0 {
		cloud_notice(app, .Cloud_No_Files, .Cloud_No_Files_Body)
		return true
	}
	prompt := composer_context_compose(prompt_in)
	prompt = composer_paste_compose(prompt)
	prompt = composer_secrets_compose(prompt)
	if len(strings.trim_space(prompt)) == 0 do return true
	if len(prompt) > CLOUD_PROMPT_MAX {
		cloud_notice(app, .Cloud_Long, .Cloud_Long_Body)
		return true
	}
	title := strings.trim_space(typed)
	if i := strings.index_byte(title, '\n'); i > 0 do title = title[:i]
	title = strings.clone(title, context.temp_allocator) // it is a slice of the box's text
	bin := workspace_find_bin("claude")
	when ODIN_TEST do if len(bin) == 0 do bin = "claude" // CI has none; nothing runs in tests
	if !cloud_terminal(app, cloud_argv(bin, model_current(app).id, perm_ui_current(app, nil), prompt), title, open_in_split) do return true
	composer_context_clear()
	composer_paste_clear()
	composer_secrets_clear()
	composer_quotes_clear()
	field_clear(&app.composer_field)
	return true
}

@(private = "file")
cloud_notice :: proc(app: ^App_State, title, body: Remote_Str) {
	when !ODIN_TEST do diri_os_show_notice(strings.clone_to_cstring(rtr(app.locale, title), context.temp_allocator), strings.clone_to_cstring(rtr(app.locale, body), context.temp_allocator))
}

// `argv` in a terminal of Claude's in the new session's project folder itself, never a new worktree.
@(private = "file")
cloud_terminal :: proc(app: ^App_State, argv: []string, title: string, open_in_split := false) -> bool {
	g := app.new_chat_group
	if len(argv[0]) == 0 || g < 0 || g >= app.group_count do return false
	cwd := strings.clone(string(app.groups[g].path_buf[:app.groups[g].path_len]), context.temp_allocator)
	when ODIN_TEST {
		for a in argv do append(&g_cloud_started.argv, strings.clone(a))
		g_cloud_started.cwd = strings.clone(cwd)
		g_cloud_started.n += 1
		return true
	} else {
		draft := split_focused_draft(app) // from a ⌘D pane: the session fills that pane
		anchor := ""
		if open_in_split && draft == 0 && app.prev_active_agent >= 0 && app.prev_active_agent < app.agent_count {
			anchor = strings.clone(agent_id(&app.agents[app.prev_active_agent]), context.temp_allocator)
		}
		home_draft_note_start(app)
		g_open_argv = argv
		defer g_open_argv = nil
		idx := create_terminal_session(app, g, .Claude, cwd)
		if idx < 0 do return false
		a := &app.agents[idx]
		a.cloud_session = true
		if len(title) > 0 do a.title_len = copy(a.title_buf[:], title)
		if draft != 0 do split_draft_after_launch(app, draft, false)
		else if len(anchor) > 0 do _ = split_put(app, idx, find_agent_idx_by_id(app, anchor), .Right)
		return true
	}
}

// ── ⌘K ───────────────────────────────────────────────────────────────────────

// On the new-session page only: "here" is the project it shows.
cloud_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n: int) -> int {
	lbl := rtr(app.locale, .Cloud_Here)
	if n >= len(out) || app.active_agent >= 0 || !cloud_offered(app) || !contains_ci(lbl, query) do return n
	out[n] = Cmd_Entry{kind = .Cloud_Here, agent_idx = -1, label = lbl}
	return n + 1
}

cloud_here :: proc(app: ^App_State) {
	bin := workspace_find_bin("claude")
	when ODIN_TEST do bin = "claude"
	_ = cloud_terminal(app, {bin, "--teleport"}, "")
}
