package diri

// Changing a local chat's project never moves files. Both the sidebar and the daemon check
// the same folders. The daemon checks again on receipt, before touching a live process.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

chat_project_idle :: proc(th: ^Store_Thread) -> bool {
	return th != nil && len(space_thread_id(th)) == 0 && th.kind != .Other && !th.archived && !th.closed_bg &&
	       len(th.host) == 0 && len(th.remote_cwd) == 0 &&
	       !th.running && !th.background && !th.elsewhere && !th.gemini_retrying &&
	       len(th.queued) == 0 && !pending_ask_active(&th.pending_ask) && !thread_has_tool_approval(th) &&
	       th.auto.at == 0 && th.limit.resume_at == 0 && !th.limit.switching && th.turn_resume.status != .Pending
}

// Git's common directory identifies a repository even through a linked checkout or a subfolder.
// Never infer that two repositories are the same from a folder name or remote URL.
chat_project_git :: proc(dir: string) -> (repo: string, linked: bool) {
	p := strings.trim_right(path_clean(wtc_realpath(dir)), "/")
	for len(p) > 0 && path_abs(p) {
		if admin, common, ok := checkout_resolve_git_dirs(p); ok {
			linked = !path_same(admin, common)
			// A stale worktree pointer can outlive its commondir file.
			if !linked && strings.contains(admin, "/.git/worktrees/") do return "", true
			return wtc_realpath(common), linked
		}
		slash := strings.last_index_byte(p, '/')
		if slash <= 0 do break
		p = p[:slash]
	}
	// A cleaned-up Diri worktree must not silently become an unrestricted chat.
	return "", wtc_inside(dir, fmt.tprintf("%s/worktrees", diri_data_dir(context.temp_allocator)))
}

chat_project_bound_repo :: proc(st: ^Store_State, th: ^Store_Thread) -> (repo: string, ok: bool) {
	if len(th.worktree_repo) > 0 do return th.worktree_repo, true
	dir := th.cwd
	if len(dir) == 0 && th.group_idx >= 0 && th.group_idx < len(st.groups) do dir = st.groups[th.group_idx].path
	if len(dir) == 0 do return "", true
	if common, linked := chat_project_git(dir); linked do return common, len(common) > 0
	return "", true
}

// The client cleans project paths when it reads state. The daemon can still have native
// separators, and Git for Windows can spell the same directory with long names instead of 8.3.
chat_project_same_dir :: proc(a, b: string) -> bool {
	if path_same(path_clean(a), path_clean(b)) do return true
	return path_abs(a) && path_abs(b) && wtc_same_dir(a, b)
}

chat_project_target :: proc(st: ^Store_State, th: ^Store_Thread, g: int, repo: string) -> bool {
	if g < 0 || g >= len(st.groups) do return false
	dir := st.groups[g].path
	// Its own project only takes it back from another folder.
	if g == th.group_idx && (len(th.cwd) == 0 || chat_project_same_dir(th.cwd, dir)) do return false
	if !path_abs(dir) || !os.is_dir(dir) do return false
	if len(repo) == 0 do return true
	common, _ := chat_project_git(dir)
	return chat_project_same_dir(repo, common)
}

// Any folder the person picks, as long as a worktree's chat stays in its repository.
chat_project_takes_folder :: proc(dir, repo: string) -> bool {
	if !path_abs(dir) || !os.is_dir(dir) do return false
	if len(repo) == 0 do return true
	common, _ := chat_project_git(dir)
	return len(common) > 0 && chat_project_same_dir(repo, common)
}

// The project a picked folder is listed under: the innermost one holding it, its repository's, or a
// new one for it. The person chose it, so their home or a temporary folder will do as well.
@(private = "file")
chat_project_for_folder :: proc(d: ^Daemon, dir: string) -> int {
	if g := session_project_for(d, dir); g >= 0 do return g // session_project.odin
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"add_group","name":`)
	json_write_str(&sb, path_base(dir))
	strings.write_string(&sb, `,"path":`)
	json_write_str(&sb, dir)
	strings.write_byte(&sb, '}')
	daemon_handle_client_line(d, -1, strings.to_string(sb))
	for &g, i in d.state.groups do if chat_project_same_dir(g.path, dir) do return i
	return -1
}

// Claude stores transcripts by folder. ACP (including Gemini, Grok and Cursor) can load a
// workspace-bound session, and Pi's --session file is stored in acp_sid. Forget those handles,
// including a pending native fork, so handoff_build supplies the conversation on the next turn.
// Codex explicitly takes cwd on thread/resume and thread/fork. codex_server_launch_prepare
// prepares the same history fallback if the server refuses either.
chat_project_set_folder :: proc(th: ^Store_Thread, g: int, dir, repo: string) {
	th.group_idx = g
	th.cwd_fixed = true
	if repo != th.worktree_repo {
		delete(th.worktree_repo)
		th.worktree_repo = strings.clone(repo)
	}
	delete(th.cwd)
	th.cwd = strings.clone(dir)
	fork_forget(th)
	claude_resume_forget(th) // with the point Undo Send left in it
	delete(th.gemini_sid); th.gemini_sid = ""
	delete(th.grok_sid); th.grok_sid = ""
	delete(th.acp_sid); th.acp_sid = ""
	delete(th.acp_agent); th.acp_agent = ""
	if th.last_provider != .Codex {
		th.ctx_used_tokens, th.ctx_window_tokens = 0, 0
		delete(th.ctx_model); th.ctx_model = ""
		delete(th.ctx_parts); th.ctx_parts = ""
	}
}

// A tagged agent works where its chat does. Once the chat has moved, the agent comes along with its
// next tag, unless the person moved it somewhere themselves. It stays free to follow again.
chat_project_follow_parent :: proc(d: ^Daemon, th: ^Store_Thread, req_cwd: string) {
	if len(th.parent_id) == 0 || th.cwd_fixed || len(th.host) > 0 || len(req_cwd) == 0 do return
	pi := store_find_thread(&d.state, th.parent_id)
	if pi < 0 do return
	p := &d.state.threads[pi]
	if !p.cwd_fixed || len(p.host) > 0 || req_cwd != p.cwd do return
	if th.group_idx == p.group_idx && th.cwd == p.cwd do return
	bg_compact_cancel(d, th.id)
	chat_project_set_folder(th, p.group_idx, p.cwd, p.worktree_repo)
	th.cwd_fixed = false
	journal_daemon_project(d, th)
}

// `set_thread_group` {thread_id, group_idx, group_path}: to a project's folder. With `cwd` instead of
// a project: to that folder, listed under the project it belongs to.
daemon_move_chat_project :: proc(d: ^Daemon, fd: i32, obj: json.Object) {
	// Only the requester gets the notice, and only after the daemon has accepted the move.
	tid := json_obj_str(obj, "thread_id", "")
	moved := ""
	defer if fd >= 0 {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, "{\"ev\":\"chat_project\",\"thread_id\":")
		json_write_str(&sb, tid)
		strings.write_string(&sb, ",\"cwd\":")
		json_write_str(&sb, moved)
		strings.write_byte(&sb, '}')
		_ = daemon_send_line(fd, strings.to_string(sb))
	}
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if !chat_project_idle(th) || store_thread_has_pending_approval(&d.state, tid) do return
	if claude_refresh_gate_has_pending_turn(d, tid) || side_daemon_waits(d, tid) || t3_has_it(d, th) do return
	repo, ok := chat_project_bound_repo(&d.state, th)
	if !ok do return
	g := json_obj_int(obj, "group_idx", -1)
	dir := json_obj_str(obj, "cwd", "")
	picked := len(dir) > 0
	if picked {
		dir = path_clean(dir)
		if len(dir) > 1 do dir = strings.trim_right(dir, "/")
		if !chat_project_takes_folder(dir, repo) do return
		if chat_project_same_dir(daemon_thread_cwd(d, th, ""), dir) {
			moved = dir // already there
			return
		}
	} else {
		if g < 0 || g >= len(d.state.groups) do return
		dir = d.state.groups[g].path
		if !chat_project_same_dir(json_obj_str(obj, "group_path", dir), dir) do return // the project list changed under the pointer
		if !chat_project_target(&d.state, th, g, repo) do return
	}

	if ji := daemon_find_job(d, tid); ji >= 0 {
		job := &d.jobs[ji]
		if live_main_busy(job) || live_unread(job) > 0 || live_may_lose(th, job) do return
		if !job.live.warm && job.stdin_fd > 0 && !live_only_suggesting(job) do return
	}
	if picked {
		g = chat_project_for_folder(d, dir)
		if g < 0 do return
	}
	// An idle agent between turns still runs in the old folder.
	if daemon_find_job(d, tid) >= 0 do _ = daemon_supersede_active_job(d, tid)
	if d.prewarm.active && d.prewarm.tid == tid do prewarm_clear(d)
	bg_compact_cancel(d, tid)
	t3_turn_starts(d, th) // a later import must not put back the old session
	chat_project_set_folder(th, g, dir, repo)
	journal_daemon_project(d, th)
	daemon_save_state(d)
	daemon_broadcast_state(d)
	moved = dir
}
