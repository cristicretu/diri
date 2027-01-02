package diri

// One-click Commit / Push / Open PR actions for the Changes pane.
//
// Strict anti-slop: the footer bar only renders when at least one action applies right now (or an
// action is in flight / reporting an error). No disabled placeholder buttons, no "(0)" counts.
// Every git/gh command runs off the main thread via argv arrays (never a shell).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

DIFF_GIT_BAR_H :: f32(38)
DIFF_GIT_ERR_H :: f32(26) // the error line over an open commit / PR form

Diff_File_Stage :: enum u8 {
	None,
	Unstaged,
	Staged,
	Partial,
	Untracked,
}

Diff_Git_Status :: struct {
	cwd:            string,
	is_repo:        bool,
	detached:       bool,
	branch:         string,
	upstream:       string,
	has_remote:     bool,
	is_default:     bool,
	has_base:       bool,
	has_commits:    bool,
	dirty_count:    int,
	staged_count:   int,
	file_stages:    map[string]Diff_File_Stage,
	ahead_upstream: int,
	ahead_base:     int,
	has_open_pr:    bool,
	pr_number:      int,
	pr_url:         string,
	forge_kind:     Forge_Kind,
	compare_url:    string,
	has_gh:         bool,
	has_glab:       bool,
	has_claude:     bool,
	loaded:         bool,
}

Diff_Git_Actions :: struct {
	show_commit:      bool,
	show_push:        bool,
	push_set_up:      bool,
	show_open_pr:     bool,
	open_pr_uses_url: bool,
	show_pr_link:     bool,
	show_review:      bool, // Claude's cloud review (ultrareview.odin)
}

Diff_Git_Input_Mode :: enum u8 {
	None,
	Commit,
	Open_PR,
}

Diff_Git_Op :: enum u8 {
	None,
	Commit,
	Push,
	Open_PR,
	Stage_File,
	Unstage_File,
	Discard_File,
	Stage_Hunk,
	Unstage_Hunk,
	Discard_Hunk,
}

Diff_Git_UI :: struct {
	cwd:          [1024]u8,
	cwd_len:      int,
	status:       Diff_Git_Status,
	mode:         Diff_Git_Input_Mode,
	input:        Text_Field,
	input_store:  [512]u8,
	ime:          [4]f32,
	busy_op:      Diff_Git_Op,
	done_rev:     u64, // actions that worked, in any repository
	busy_cwd:     [1024]u8, // repo the running action works in: the pane may have moved on since
	busy_cwd_len: int,
	err_buf:      [256]u8,
	err_len:      int,
	err_cwd:      [1024]u8, // repo the error belongs to; it only shows there
	err_cwd_len:  int,
	// Geometry of last drawn footer bar
	bar_r:        Rect,
	input_r:      Rect,
	commit_r:     Rect,
	push_r:       Rect,
	pr_r:         Rect,
	pr_link_r:    Rect,
	review_r:     Rect,
	submit_r:     Rect,
	cancel_r:     Rect,
	err_close_r:  Rect,
}

g_dga: Diff_Git_UI

dga_shown_cwd :: proc() -> string {return string(g_dga.cwd[:g_dga.cwd_len])}

dga_err_clear :: proc(cwd: string) {
	if string(g_dga.err_cwd[:g_dga.err_cwd_len]) == cwd do g_dga.err_len, g_dga.err_cwd_len = 0, 0
}

dga_err_text :: proc() -> string {
	if g_dga.err_len <= 0 || string(g_dga.err_cwd[:g_dga.err_cwd_len]) != dga_shown_cwd() do return ""
	return string(g_dga.err_buf[:g_dga.err_len])
}

// ── Pure helpers (tested) ───────────────────────────────────────────────────

diff_git_status_free :: proc(s: ^Diff_Git_Status) {
	a := runtime.heap_allocator()
	delete(s.cwd, a)
	delete(s.branch, a)
	delete(s.upstream, a)
	delete(s.pr_url, a)
	delete(s.compare_url, a)
	for k in s.file_stages do delete(k, a)
	delete(s.file_stages)
	s^ = {}
}

diff_git_file_stage :: proc(path: string) -> Diff_File_Stage {
	if !g_dga.status.loaded || !g_dga.status.is_repo || len(path) == 0 do return .None
	return g_dga.status.file_stages[path]
}

// Parses `git status --porcelain=v1 -z --untracked-files=normal` into per-file staging states.
diff_git_parse_porcelain_v1_z :: proc(out: string, allocator := context.allocator) -> (files: map[string]Diff_File_Stage, staged_count: int) {
	files = make(map[string]Diff_File_Stage, 16, allocator)
	rest := out
	for len(rest) > 0 {
		nul := strings.index_byte(rest, 0)
		rec := nul >= 0 ? rest[:nul] : rest
		rest = nul >= 0 ? rest[nul + 1:] : ""
		if len(rec) < 4 do continue
		x, y := rec[0], rec[1]
		if rec[2] != ' ' do continue
		path := rec[3:]
		// Renames/copies emit a second NUL-terminated source path; consume it.
		if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
			n2 := strings.index_byte(rest, 0)
			rest = n2 >= 0 ? rest[n2 + 1:] : ""
		}
		if len(path) == 0 || path[len(path) - 1] == '/' do continue
		st: Diff_File_Stage
		if x == '?' && y == '?' {
			st = .Untracked
		} else {
			is_staged := x != ' ' && x != '?' && x != '!'
			is_unstaged := y != ' ' && y != '?' && y != '!'
			if is_staged && is_unstaged {
				st = .Partial
			} else if is_staged {
				st = .Staged
			} else if is_unstaged {
				st = .Unstaged
			}
		}
		if st == .None do continue
		if prev, has := files[path]; has {
			if (prev == .Staged || prev == .Partial) do staged_count -= 1
			files[path] = st
		} else {
			files[strings.clone(path, allocator)] = st
		}
		if st == .Staged || st == .Partial do staged_count += 1
	}
	return
}

// Rejects empty paths, absolute paths, NUL bytes, and parent-directory traversal.
diff_git_safe_rel_path :: proc(rel: string) -> bool {
	if len(rel) == 0 do return false
	if rel[0] == '/' || rel[0] == '\\' do return false
	if strings.index_byte(rel, 0) >= 0 do return false
	rest := rel
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." do return false
		if strings.index_byte(part, '\\') >= 0 && part == ".." do return false
	}
	return true
}

// Builds a standalone single-hunk unified patch suitable for `git apply`.
diff_build_hunk_patch :: proc(patch: ^Diff_Patch, file_idx, hunk_idx: int, allocator := context.temp_allocator) -> string {
	if patch == nil || file_idx < 0 || file_idx >= len(patch.files) do return ""
	f := &patch.files[file_idx]
	if f.binary || f.too_large do return ""
	if hunk_idx < f.first_hunk || hunk_idx >= f.first_hunk + f.hunk_count do return ""
	h := &patch.hunks[hunk_idx]
	old_p := f.status == .Added || len(f.old_path) == 0 ? "/dev/null" : fmt.tprintf("a/%s", f.old_path)
	new_p := f.status == .Deleted || len(f.new_path) == 0 ? "/dev/null" : fmt.tprintf("b/%s", f.new_path)
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, "--- %s\n+++ %s\n", old_p, new_p)
	// Strip optional section context after the closing @@ so git apply parses strictly.
	hdr := h.header
	if end := strings.index(hdr[min(3, len(hdr)):], " @@"); end >= 0 {
		hdr = hdr[:min(3, len(hdr)) + end + 3]
	}
	strings.write_string(&sb, hdr)
	strings.write_byte(&sb, '\n')
	for li in h.first_line ..< h.first_line + h.line_count {
		if li < 0 || li >= len(patch.lines) do break
		ln := &patch.lines[li]
		switch ln.kind {
		case .Context:
			strings.write_byte(&sb, ' ')
			strings.write_string(&sb, ln.text)
			strings.write_byte(&sb, '\n')
		case .Add:
			strings.write_byte(&sb, '+')
			strings.write_string(&sb, ln.text)
			strings.write_byte(&sb, '\n')
		case .Del:
			strings.write_byte(&sb, '-')
			strings.write_string(&sb, ln.text)
			strings.write_byte(&sb, '\n')
		case .No_Newline:
			strings.write_string(&sb, ln.text)
			strings.write_byte(&sb, '\n')
		}
	}
	return strings.to_string(sb)
}

// Derives which actions apply right now from repository + PR/MR state.
diff_git_derive_actions :: proc(s: Diff_Git_Status) -> Diff_Git_Actions {
	if !s.loaded || !s.is_repo do return {}
	a: Diff_Git_Actions
	a.show_commit = s.dirty_count > 0
	needs_initial_push := len(s.upstream) == 0 && (s.ahead_base > 0 || (!s.has_base && s.has_commits))
	a.show_push = !s.detached && len(s.branch) > 0 && s.has_remote && (s.ahead_upstream > 0 || needs_initial_push)
	a.push_set_up = len(s.upstream) == 0
	can_cli := (s.forge_kind == .GitLab && s.has_glab) || ((s.forge_kind == .GitHub || s.forge_kind == .Unknown) && s.has_gh)
	can_url := !can_cli && len(s.compare_url) > 0 && (s.forge_kind == .GitLab || s.forge_kind == .Bitbucket || s.forge_kind == .GitHub)
	a.show_open_pr = !s.detached && len(s.branch) > 0 && !s.is_default && s.has_remote && (can_cli || can_url) && !s.has_open_pr && len(s.upstream) > 0 && s.ahead_upstream == 0 && s.ahead_base > 0
	a.open_pr_uses_url = a.show_open_pr && can_url
	a.show_pr_link = s.has_open_pr && len(s.pr_url) > 0
	a.show_review = s.has_claude && s.has_commits && (s.dirty_count > 0 || s.ahead_base > 0 || s.has_open_pr)
	return a
}

// Parses `git status --porcelain=2 --branch` output into branch, upstream, ahead count and dirty file count.
diff_git_parse_porcelain_v2 :: proc(out: string) -> (branch, upstream: string, detached: bool, ahead_upstream, dirty_count: int) {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if len(line) == 0 do continue
		switch {
		case strings.has_prefix(line, "# branch.head "):
			head := strings.trim_space(line[len("# branch.head "):])
			if head == "(detached)" || head == "(unknown)" {
				detached = true
			} else {
				branch = head
			}
		case strings.has_prefix(line, "# branch.upstream "):
			upstream = strings.trim_space(line[len("# branch.upstream "):])
		case strings.has_prefix(line, "# branch.ab "):
			ab := strings.trim_space(line[len("# branch.ab "):])
			sp := strings.index_byte(ab, ' ')
			a_tok := sp >= 0 ? ab[:sp] : ab
			if strings.has_prefix(a_tok, "+") {
				ahead_upstream, _ = strconv.parse_int(a_tok[1:])
			}
		case strings.has_prefix(line, "# "):
		case:
			dirty_count += 1
		}
	}
	return
}

// Argv array builders (never concatenate shell strings).
diff_git_stage_all_argv :: proc(git: string, allocator := context.temp_allocator) -> []string {
	out := make([]string, 3, allocator)
	out[0], out[1], out[2] = git, "add", "-A"
	return out
}

diff_git_commit_argv :: proc(git, message: string, allocator := context.temp_allocator) -> []string {
	out := make([]string, 4, allocator)
	out[0], out[1], out[2], out[3] = git, "commit", "-m", message
	return out
}

diff_git_push_argv :: proc(git, branch: string, set_upstream: bool, allocator := context.temp_allocator) -> []string {
	if set_upstream && len(branch) > 0 {
		out := make([]string, 5, allocator)
		out[0], out[1], out[2], out[3], out[4] = git, "push", "-u", "origin", branch
		return out
	}
	out := make([]string, 2, allocator)
	out[0], out[1] = git, "push"
	return out
}

diff_git_open_pr_argv :: proc(gh, title, body: string, allocator := context.temp_allocator) -> []string {
	t := strings.trim_space(title)
	if len(t) == 0 {
		out := make([]string, 4, allocator)
		out[0], out[1], out[2], out[3] = gh, "pr", "create", "--fill"
		return out
	}
	out := make([]string, 7, allocator)
	out[0], out[1], out[2], out[3], out[4], out[5], out[6] = gh, "pr", "create", "--title", t, "--body", strings.trim_space(body)
	return out
}

diff_git_open_mr_argv :: proc(glab, title, body: string, allocator := context.temp_allocator) -> []string {
	t := strings.trim_space(title)
	if len(t) == 0 {
		out := make([]string, 5, allocator)
		out[0], out[1], out[2], out[3], out[4] = glab, "mr", "create", "--fill", "--yes"
		return out
	}
	out := make([]string, 8, allocator)
	out[0], out[1], out[2], out[3], out[4], out[5], out[6], out[7] = glab, "mr", "create", "--title", t, "--description", strings.trim_space(body), "--yes"
	return out
}

// Extracts GitHub PR, GitLab MR, or Bitbucket PR URL + number from CLI output.
diff_git_extract_pr_url :: proc(out: string) -> (url: string, number: int) {
	u, num, _ := forge_extract_change_request_url(out, context.temp_allocator)
	return u, num
}

// Picks the first useful line from stderr/stdout for inline error feedback.
diff_git_first_error_line :: proc(stderr_txt, stdout_txt: string) -> string {
	for src in ([2]string{stderr_txt, stdout_txt}) {
		rest := src
		for line in strings.split_lines_iterator(&rest) {
			t := strings.trim_space(line)
			if len(t) == 0 do continue
			return t
		}
	}
	return ""
}

// ── Background status probe ─────────────────────────────────────────────────

@(private = "file") g_dga_st_busy:  bool
@(private = "file") g_dga_st_again: bool
@(private = "file") g_dga_st_cwd:   string
@(private = "file") g_dga_st_out:   Diff_Git_Status

// The pull request (merge request) of the branch checked out in `cwd`, as gh or glab finds it.
diff_git_branch_pr :: proc(cwd: string, forge: Forge_Kind, run := Dga_Run{}) -> (url: string, number: int, state: Pr_State) {
	mr := forge == .GitLab
	if forge == .Bitbucket do return
	bin := workspace_find_bin(mr ? "glab" : "gh")
	if len(bin) == 0 do return
	argv := mr ? []string{bin, "mr", "view", "--output", "json"} : []string{bin, "pr", "view", "--json", "number,url,state"}
	ok, js, _ := dga_exec(cwd, argv, run)
	if !ok do return
	val, jerr := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	obj, is_o := val.(json.Object)
	if jerr != .None || !is_o do return
	raw := json_obj_str(obj, "state", "")
	if strings.equal_fold(raw, "opened") do raw = "open" // GitLab's word
	return json_obj_str(obj, mr ? "web_url" : "url", ""), json_obj_int(obj, mr ? "iid" : "number", 0), pr_state_parse(raw)
}

diff_git_probe_bg :: proc(cwd: string, a: runtime.Allocator, find_pr := true) -> Diff_Git_Status {
	s := Diff_Git_Status{cwd = strings.clone(cwd, a), loaded = true}
	if len(cwd) == 0 || !os.is_dir(cwd) do return s
	git := workspace_find_bin("git")
	if len(git) == 0 do return s

	st_out, ok := ws_run(cwd, {git, "status", "--porcelain=2", "--branch", "--untracked-files=normal"})
	if !ok do return s
	s.is_repo = true
	br, up, det, ahead_up, dirty := diff_git_parse_porcelain_v2(st_out)
	s.branch = strings.clone(br, a)
	s.upstream = strings.clone(up, a)
	s.detached = det
	s.ahead_upstream = ahead_up
	s.dirty_count = dirty

	if v1_out, v1_ok := ws_run(cwd, {git, "-c", "core.quotePath=false", "status", "--porcelain=v1", "-z", "--untracked-files=normal"}); v1_ok {
		s.file_stages, s.staged_count = diff_git_parse_porcelain_v1_z(v1_out, a)
	}

	_, s.has_commits = ws_run(cwd, {git, "rev-parse", "--verify", "--quiet", "HEAD"})
	origin_url, has_rem := ws_run(cwd, {git, "remote", "get-url", "origin"})
	s.has_remote = has_rem
	remote, has_forge := forge_parse_remote(origin_url, context.temp_allocator)
	if has_forge do s.forge_kind = remote.kind

	base_short := ""
	if base, bok := diff_resolve_base(cwd); bok && len(base) > 0 {
		s.has_base = true
		base_short = base
		if sl := strings.index_byte(base, '/'); sl >= 0 do base_short = base[sl + 1:]
		s.is_default = len(br) > 0 && br == base_short
		if s.has_commits {
			if cnt, cok := ws_run(cwd, {git, "rev-list", "--count", fmt.tprintf("%s..HEAD", base)}); cok {
				s.ahead_base, _ = strconv.parse_int(cnt)
			}
		}
	}

	if has_forge && !s.detached && len(br) > 0 && !s.is_default {
		s.compare_url = forge_compare_url(remote, base_short, br, a)
	}

	s.has_claude = agent_defaults_enabled(.Claude) && len(claude_bin()) > 0
	gh := workspace_find_bin("gh")
	s.has_gh = len(gh) > 0
	glab := workspace_find_bin("glab")
	s.has_glab = len(glab) > 0

	if find_pr && !s.detached && len(br) > 0 && !s.is_default && len(up) > 0 {
		if url, number, state := diff_git_branch_pr(cwd, s.forge_kind); state == .Open {
			s.has_open_pr = true
			s.pr_number = number
			s.pr_url = strings.clone(url, a)
		}
	}
	return s
}

diff_git_status_request :: proc(cwd: string) {
	if g_dv.multi != nil do return
	if len(cwd) == 0 do return
	changed := dga_shown_cwd() != cwd
	if changed do dga_err_clear(dga_shown_cwd()) // seen; one that arrived for another repo waits there
	ws_set(g_dga.cwd[:], &g_dga.cwd_len, cwd)
	if changed {
		diff_git_status_free(&g_dga.status)
		g_dga.mode = .None
		field_clear(&g_dga.input)
	}
	if g_dga_st_busy {
		g_dga_st_again = true
		return
	}
	h := runtime.heap_allocator()
	delete(g_dga_st_cwd, h)
	g_dga_st_cwd = strings.clone(cwd, h)
	g_dga_st_busy = true
	g_dga_st_again = false
	diri_os_dispatch_async_bg(dga_st_work, dga_st_done, nil)
}

@(private = "file")
dga_st_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dga_st_out = diff_git_probe_bg(g_dga_st_cwd, runtime.heap_allocator())
}

@(private = "file")
dga_st_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	g_dga_st_busy = false
	want := string(g_dga.cwd[:g_dga.cwd_len])
	if g_dv.multi == nil && g_dga_st_cwd == want {
		diff_git_status_free(&g_dga.status)
		g_dga.status = g_dga_st_out
		g_dga_st_out = {}
		diff_view_on_git_status()
	} else {
		diff_git_status_free(&g_dga_st_out)
	}
	if g_dga_st_again || g_dga_st_cwd != want do diff_git_status_request(want)
	diri_os_request_render()
}

// Synchronous status load for tests.
diff_git_status_load_now :: proc(cwd: string) {
	ws_set(g_dga.cwd[:], &g_dga.cwd_len, cwd)
	diff_git_status_free(&g_dga.status)
	g_dga.status = diff_git_probe_bg(cwd, runtime.heap_allocator())
}

// Combines probed git status with live pr_tracking.odin state for the active thread.
diff_git_effective_status :: proc(tid: string) -> Diff_Git_Status {
	s := g_dga.status
	if !s.loaded || !s.is_repo || s.has_open_pr || len(s.branch) == 0 do return s
	if r := prt_find(tid); r != nil {
		for i in 0 ..< r.pr_count {
			p := &r.prs[i]
			if !prt_pr_is_active(p) do continue
			head := prt_str(p.head_buf[:], p.head_len)
			if len(head) == 0 || head == s.branch {
				s.has_open_pr = true
				s.pr_number = p.number
				s.pr_url = prt_pr_url(p)
				break
			}
		}
	}
	return s
}

// ── Background git/gh action execution ──────────────────────────────────────

Dga_Action_Job :: struct {
	op:           Diff_Git_Op,
	cwd:          string,
	tid:          string,
	arg1:         string, // commit message, branch, PR title, file path, or hunk patch
	branch:       string, // branch checked out when the action started
	forge_kind:   Forge_Kind,
	set_upstream: bool,
	staged_only:  bool,   // Commit: commit index only when files are explicitly staged; Discard_Hunk: file is staged
	keep_staged:  bool,   // Discard_File: go back to what is staged, not to the last commit
	ok:           bool,
	err:          string,
	pr_url:       string,
	pr_num:       int,
}

g_dga_job: Dga_Action_Job

// How a command is run: the phone (phone_ship.odin) sets a time limit and leaves nothing to ask on a terminal.
Dga_Run :: struct {
	env:        []string,
	timeout_ms: int,
}

@(private = "file")
dga_exec :: proc(cwd: string, argv: []string, run := Dga_Run{}) -> (ok: bool, stdout_txt, stderr_txt: string) {
	st, out_b, err_b, err := proc_exec(os.Process_Desc{working_dir = cwd, command = argv, env = run.env}, context.temp_allocator, run.timeout_ms)
	stdout_txt = string(out_b)
	stderr_txt = string(err_b)
	if err == os.General_Error.Timeout do stderr_txt = fmt.tprintf("fatal: stopped after %d seconds\n%s", run.timeout_ms / 1000, stderr_txt)
	ok = err == nil && st.exited && st.exit_code == 0
	return
}

@(private = "file")
dga_repo_top :: proc(cwd, git: string) -> string {
	if ok, out, _ := dga_exec(cwd, {git, "rev-parse", "--show-toplevel"}); ok {
		t := strings.trim_space(out)
		if len(t) > 0 do return t
	}
	return cwd
}

@(private = "file")
dga_write_temp_patch :: proc(patch_txt: string) -> (path: string, ok: bool) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(tmp_dir) == 0 do tmp_dir = "/tmp"
	@(static) seq: int
	seq += 1
	path = fmt.tprintf("%s/diri-hunk-%d-%d.patch", strings.trim_right(tmp_dir, "/"), os.get_pid(), seq)
	ok = os.write_entire_file(path, transmute([]u8)patch_txt) == nil
	return
}

// Everything a failed command said, for a place with room for more than its first line.
@(private = "file")
dga_said :: proc(stderr_txt, stdout_txt: string) -> string {
	e, o := strings.trim_space(stderr_txt), strings.trim_space(stdout_txt)
	if len(e) == 0 do return o
	if len(o) == 0 do return e
	return strings.concatenate({o, "\n", e}, context.temp_allocator)
}

// Synchronous git operations (called on background thread by dga_action_work and directly in tests).
diff_git_commit_sync :: proc(cwd, message: string, staged_only: bool) -> (ok: bool, err_msg: string) {
	ok, err_msg, _ = diff_git_commit_run(cwd, message, staged_only)
	return
}

// `detail` is all the failed command said. A commit that didn't happen leaves staged what was staged before.
diff_git_commit_run :: proc(cwd, message: string, staged_only: bool, run := Dga_Run{}) -> (ok: bool, err_msg, detail: string) {
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found", ""
	_, before, _ := dga_exec(cwd, {git, "rev-parse", "--verify", "--quiet", "HEAD"})
	index := ""
	if !staged_only {
		if tok, tree, _ := dga_exec(cwd, {git, "write-tree"}); tok do index = strings.trim_space(tree)
	}
	if !staged_only {
		if aok, aout, aerr := dga_exec(cwd, diff_git_stage_all_argv(git), run); !aok {
			if len(index) > 0 do _, _, _ = dga_exec(cwd, {git, "read-tree", index})
			msg := diff_git_first_error_line(aerr, aout)
			return false, len(msg) > 0 ? msg : "Could not stage changes", dga_said(aerr, aout)
		}
	}
	if cok, cout, cerr := dga_exec(cwd, diff_git_commit_argv(git, message), run); !cok {
		// Ended while its last hook ran: the commit is there.
		if hok, parent, _ := dga_exec(cwd, {git, "rev-parse", "--verify", "--quiet", "HEAD^"}); hok && len(before) > 0 && parent == before do return true, "", ""
		if len(index) > 0 do _, _, _ = dga_exec(cwd, {git, "read-tree", index})
		msg := diff_git_first_error_line(cerr, cout)
		return false, len(msg) > 0 ? msg : "Commit failed", dga_said(cerr, cout)
	}
	return true, "", ""
}

// The line of a failed push that says why. git starts with where it pushed to.
diff_git_push_error_line :: proc(stderr_txt, stdout_txt: string) -> string {
	rest := stderr_txt
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if strings.has_prefix(t, "! [") || strings.has_prefix(t, "fatal:") || strings.has_prefix(t, "remote: error") do return t
	}
	rest = stderr_txt
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if len(t) > 0 && !strings.has_prefix(t, "To ") do return t
	}
	return diff_git_first_error_line("", stdout_txt)
}

diff_git_push_run :: proc(cwd, branch: string, set_upstream: bool, run := Dga_Run{}) -> (ok: bool, err_msg, detail: string) {
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found", ""
	if pok, pout, perr := dga_exec(cwd, diff_git_push_argv(git, branch, set_upstream), run); !pok {
		msg := diff_git_push_error_line(perr, pout)
		return false, len(msg) > 0 ? msg : "Push failed", dga_said(perr, pout)
	}
	return true, "", ""
}

diff_git_open_run :: proc(cwd: string, forge: Forge_Kind, title, body: string, run := Dga_Run{}) -> (ok: bool, err_msg, detail, url: string, number: int) {
	mr := forge == .GitLab
	bin := workspace_find_bin(mr ? "glab" : "gh")
	if len(bin) == 0 do return false, mr ? "glab not found" : "gh not found", "", "", 0
	gok, gout, gerr := dga_exec(cwd, mr ? diff_git_open_mr_argv(bin, title, body) : diff_git_open_pr_argv(bin, title, body), run)
	if !gok {
		msg := diff_git_first_error_line(gerr, gout)
		return false, len(msg) > 0 ? msg : (mr ? "Could not open merge request" : "Could not open pull request"), dga_said(gerr, gout), "", 0
	}
	url, number = diff_git_extract_pr_url(gout)
	if len(url) == 0 && mr do url, number = diff_git_extract_pr_url(gerr)
	return true, "", "", url, number
}

diff_git_stage_file_sync :: proc(cwd, rel: string) -> (ok: bool, err_msg: string) {
	if !diff_git_safe_rel_path(rel) do return false, "Invalid file path"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	if aok, aout, aerr := dga_exec(top, {git, "add", "--", rel}); !aok {
		msg := diff_git_first_error_line(aerr, aout)
		return false, len(msg) > 0 ? msg : "Could not stage file"
	}
	return true, ""
}

diff_git_unstage_file_sync :: proc(cwd, rel: string) -> (ok: bool, err_msg: string) {
	if !diff_git_safe_rel_path(rel) do return false, "Invalid file path"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	has_head, _, _ := dga_exec(top, {git, "rev-parse", "--verify", "--quiet", "HEAD"})
	if has_head {
		if rok, rout, rerr := dga_exec(top, {git, "reset", "-q", "HEAD", "--", rel}); !rok {
			msg := diff_git_first_error_line(rerr, rout)
			return false, len(msg) > 0 ? msg : "Could not unstage file"
		}
	} else {
		if rok, rout, rerr := dga_exec(top, {git, "rm", "--cached", "--", rel}); !rok {
			msg := diff_git_first_error_line(rerr, rout)
			return false, len(msg) > 0 ? msg : "Could not unstage file"
		}
	}
	return true, ""
}

diff_git_discard_file_sync :: proc(cwd, rel: string) -> (ok: bool, err_msg: string) {
	if !diff_git_safe_rel_path(rel) do return false, "Invalid file path"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	has_head, _, _ := dga_exec(top, {git, "rev-parse", "--verify", "--quiet", "HEAD"})
	in_head := false
	if has_head {
		in_head, _, _ = dga_exec(top, {git, "cat-file", "-e", fmt.tprintf("HEAD:%s", rel)})
	}
	if in_head {
		// Reset index entry first so staged/partially staged edits revert cleanly too.
		_, _, _ = dga_exec(top, {git, "reset", "-q", "HEAD", "--", rel})
		if cok, cout, cerr := dga_exec(top, {git, "checkout", "HEAD", "--", rel}); !cok {
			msg := diff_git_first_error_line(cerr, cout)
			return false, len(msg) > 0 ? msg : "Could not discard file"
		}
		return true, ""
	}
	// Newly added (staged or untracked): unstage from index if present, then remove worktree file.
	_, _, _ = dga_exec(top, {git, "rm", "--cached", "-f", "--ignore-unmatch", "--", rel})
	full := fmt.tprintf("%s/%s", strings.trim_right(top, "/"), rel)
	if os.exists(full) {
		if rerr := os.remove(full); rerr != nil {
			return false, "Could not remove untracked file"
		}
	}
	return true, ""
}

// Drops only what is not staged: a tracked file goes back to its staged content, an untracked one is
// removed. Whatever is staged stays staged.
diff_git_discard_unstaged_sync :: proc(cwd, rel: string) -> (ok: bool, err_msg: string) {
	if !diff_git_safe_rel_path(rel) do return false, "Invalid file path"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	if tracked, _, _ := dga_exec(top, {git, "--literal-pathspecs", "ls-files", "--error-unmatch", "--", rel}); !tracked {
		return diff_git_discard_file_sync(cwd, rel)
	}
	if cok, cout, cerr := dga_exec(top, {git, "--literal-pathspecs", "checkout", "--", rel}); !cok {
		msg := diff_git_first_error_line(cerr, cout)
		return false, len(msg) > 0 ? msg : "Could not discard file"
	}
	return true, ""
}

// Takes one hunk of the staged diff (HEAD .. index) back out of the index. The work tree keeps it.
diff_git_unstage_hunk_sync :: proc(cwd, patch_txt: string) -> (ok: bool, err_msg: string) {
	if len(patch_txt) == 0 do return false, "Empty hunk patch"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	tmp, tok := dga_write_temp_patch(patch_txt)
	if !tok do return false, "Could not prepare patch"
	defer os.remove(tmp)
	if aok, aout, aerr := dga_exec(top, {git, "apply", "-R", "--cached", "--recount", "--", tmp}); !aok {
		msg := diff_git_first_error_line(aerr, aout)
		return false, len(msg) > 0 ? msg : "Could not unstage hunk"
	}
	return true, ""
}

diff_git_stage_hunk_sync :: proc(cwd, patch_txt: string) -> (ok: bool, err_msg: string) {
	if len(patch_txt) == 0 do return false, "Empty hunk patch"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	tmp, tok := dga_write_temp_patch(patch_txt)
	if !tok do return false, "Could not prepare patch"
	defer os.remove(tmp)
	if aok, aout, aerr := dga_exec(top, {git, "apply", "--cached", "--recount", "--", tmp}); !aok {
		msg := diff_git_first_error_line(aerr, aout)
		return false, len(msg) > 0 ? msg : "Could not stage hunk"
	}
	return true, ""
}

diff_git_discard_hunk_sync :: proc(cwd, patch_txt: string, staged: bool) -> (ok: bool, err_msg: string) {
	if len(patch_txt) == 0 do return false, "Empty hunk patch"
	git := workspace_find_bin("git")
	if len(git) == 0 do return false, "git not found"
	top := dga_repo_top(cwd, git)
	tmp, tok := dga_write_temp_patch(patch_txt)
	if !tok do return false, "Could not prepare patch"
	defer os.remove(tmp)
	if staged {
		if aok, _, _ := dga_exec(top, {git, "apply", "-R", "--index", "--recount", "--", tmp}); aok {
			return true, ""
		}
	}
	if aok, aout, aerr := dga_exec(top, {git, "apply", "-R", "--recount", "--", tmp}); !aok {
		msg := diff_git_first_error_line(aerr, aout)
		return false, len(msg) > 0 ? msg : "Could not discard hunk"
	}
	return true, ""
}

@(private = "file")
dga_action_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_dga_job
	h := runtime.heap_allocator()
	j.ok = false
	switch j.op {
	case .Commit:
		ok, em := diff_git_commit_sync(j.cwd, j.arg1, j.staged_only)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Stage_File:
		ok, em := diff_git_stage_file_sync(j.cwd, j.arg1)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Unstage_File:
		ok, em := diff_git_unstage_file_sync(j.cwd, j.arg1)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Discard_File:
		discard := j.keep_staged ? diff_git_discard_unstaged_sync : diff_git_discard_file_sync
		ok, em := discard(j.cwd, j.arg1)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Stage_Hunk:
		ok, em := diff_git_stage_hunk_sync(j.cwd, j.arg1)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Unstage_Hunk:
		ok, em := diff_git_unstage_hunk_sync(j.cwd, j.arg1)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Discard_Hunk:
		ok, em := diff_git_discard_hunk_sync(j.cwd, j.arg1, j.staged_only)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Push:
		ok, em, _ := diff_git_push_run(j.cwd, j.arg1, j.set_upstream)
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
	case .Open_PR:
		ok, em, _, url, num := diff_git_open_run(j.cwd, j.forge_kind, j.arg1, "")
		j.ok = ok
		if !ok do j.err = strings.clone(em, h)
		if len(url) > 0 do j.pr_url, j.pr_num = strings.clone(url, h), num
	case .None:
	}
}

dga_action_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := &g_dga_job
	h := runtime.heap_allocator()
	op := j.op
	cwd := strings.clone(j.cwd, context.temp_allocator)
	tid := strings.clone(j.tid, context.temp_allocator)
	branch := strings.clone(j.branch, context.temp_allocator)
	ok := j.ok
	err_msg := strings.clone(j.err, context.temp_allocator)
	pr_url := strings.clone(j.pr_url, context.temp_allocator)
	pr_num := j.pr_num

	delete(j.cwd, h)
	delete(j.tid, h)
	delete(j.arg1, h)
	delete(j.branch, h)
	delete(j.err, h)
	delete(j.pr_url, h)
	j^ = {}
	g_dga.busy_op, g_dga.busy_cwd_len = .None, 0
	if m := g_dv.multi; m != nil && m.snap != nil {
		for r in m.snap.roots do if r.id.top == cwd do m.stale = true
	}
	here := g_dv.multi == nil && dga_shown_cwd() == cwd // the pane may show another repo by now: leave its form and status alone

	if !ok {
		ws_set(g_dga.err_buf[:], &g_dga.err_len, len(err_msg) > 0 ? err_msg : "Action failed")
		ws_set(g_dga.err_cwd[:], &g_dga.err_cwd_len, cwd)
		diri_os_request_render()
		return
	}

	g_dga.done_rev += 1
	if here {
		dga_err_clear(cwd)
		g_dga.mode = .None
		field_clear(&g_dga.input)
	}

	// Refresh PR tracking immediately when a PR was created.
	if op == .Open_PR {
		if len(pr_url) > 0 {
			if here {
				delete(g_dga.status.pr_url, h)
				g_dga.status.has_open_pr = true
				g_dga.status.pr_number = pr_num
				g_dga.status.pr_url = strings.clone(pr_url, h)
			}
			if len(tid) > 0 {
				// Auto-link created PR to Store_Thread on the daemon (pr_watch_daemon.odin).
				if daemon_client_connected(&g_app.client) {
					sb := strings.builder_make(context.temp_allocator)
					strings.write_string(&sb, `{"op":"pr_link","thread_id":`)
					json_write_str(&sb, tid)
					fmt.sbprintf(&sb, `,"pr_number":%d,"pr_url":`, pr_num)
					json_write_str(&sb, pr_url)
					if len(branch) > 0 {
						strings.write_string(&sb, `,"pr_branch":`)
						json_write_str(&sb, branch)
					}
					strings.write_byte(&sb, '}')
					_ = daemon_client_write_line(&g_app.client, strings.to_string(sb))
				}
				if r := prt_find(tid); r != nil {
					p := Prt_PR{number = pr_num, created = true}
					ws_set(p.url_buf[:], &p.url_len, pr_url)
					p.state = .Open
					ws_set(p.head_buf[:], &p.head_len, branch)
					prt_add_pr(&r.prs, &r.pr_count, p)
					prt_order_prs(r.prs[:r.pr_count])
					r.polled_at = 0 // schedule background poll to fill full checks/title
					g_prt_gen += 1
					g_prt_dirty = true
				}
			}
			g_ws_pf_agent_len = 0
		}
	}

	if here do diff_git_status_request(cwd)
	if op == .Commit || op == .Stage_File || op == .Unstage_File || op == .Discard_File || op == .Stage_Hunk || op == .Unstage_Hunk || op == .Discard_Hunk {
		diff_request(cwd, tid, .Uncommitted, urgent = true)
		diff_request(cwd, tid, .Branch, urgent = true)
		if g_dv.filter != .All && diff_view_cwd() == cwd do diff_view_refresh() // what is on screen first
		if op == .Commit && g_dc.cwd_len > 0 && string(g_dc.cwd[:g_dc.cwd_len]) == cwd {
			diff_commits_request(cwd)
		}
		if g_fv.idx_cwd_len > 0 && fv_index_cwd() == cwd {
			fv_index_request(cwd)
		}
	}
	diri_os_request_render()
}

dga_start :: proc(op: Diff_Git_Op, cwd, tid, arg1: string, set_upstream := false, staged_only := false, keep_staged := false) {
	if g_dv.multi != nil do return
	if g_dga.busy_op != .None || len(cwd) == 0 do return
	h := runtime.heap_allocator()
	g_dga.busy_op = op
	ws_set(g_dga.busy_cwd[:], &g_dga.busy_cwd_len, cwd)
	dga_err_clear(cwd)
	g_dga_job = Dga_Action_Job{
		op           = op,
		cwd          = strings.clone(cwd, h),
		tid          = strings.clone(tid, h),
		arg1         = strings.clone(arg1, h),
		branch       = strings.clone(dga_shown_cwd() == cwd ? g_dga.status.branch : "", h),
		forge_kind   = dga_shown_cwd() == cwd ? g_dga.status.forge_kind : .Unknown,
		set_upstream = set_upstream,
		staged_only  = staged_only,
		keep_staged  = keep_staged,
	}
	diri_os_dispatch_async_bg(dga_action_work, dga_action_done, nil)
}

diff_git_stage_file :: proc(cwd, tid, rel: string) {
	dga_start(.Stage_File, cwd, tid, rel)
}

diff_git_unstage_file :: proc(cwd, tid, rel: string) {
	dga_start(.Unstage_File, cwd, tid, rel)
}

diff_git_discard_file :: proc(cwd, tid, rel: string, keep_staged := false) {
	dga_start(.Discard_File, cwd, tid, rel, keep_staged = keep_staged)
}

diff_git_stage_hunk :: proc(cwd, tid: string, patch: ^Diff_Patch, file_idx, hunk_idx: int) {
	txt := diff_build_hunk_patch(patch, file_idx, hunk_idx, context.temp_allocator)
	if len(txt) == 0 do return
	dga_start(.Stage_Hunk, cwd, tid, txt)
}

// `patch` is the staged diff.
diff_git_unstage_hunk :: proc(cwd, tid: string, patch: ^Diff_Patch, file_idx, hunk_idx: int) {
	txt := diff_build_hunk_patch(patch, file_idx, hunk_idx, context.temp_allocator)
	if len(txt) == 0 do return
	dga_start(.Unstage_Hunk, cwd, tid, txt)
}

// `unstaged`: `patch` is the index .. work tree diff, so the hunk is not in the index.
diff_git_discard_hunk :: proc(cwd, tid: string, patch: ^Diff_Patch, file_idx, hunk_idx: int, unstaged := false) {
	if patch == nil || file_idx < 0 || file_idx >= len(patch.files) do return
	txt := diff_build_hunk_patch(patch, file_idx, hunk_idx, context.temp_allocator)
	if len(txt) == 0 do return
	st := diff_git_file_stage(diff_file_display_path(&patch.files[file_idx]))
	dga_start(.Discard_Hunk, cwd, tid, txt, staged_only = !unstaged && (st == .Staged || st == .Partial))
}

diff_git_open_input :: proc(mode: Diff_Git_Input_Mode) {
	if g_dv.multi != nil do return
	g_df.focused = false
	g_dga.mode = mode
	dga_err_clear(dga_shown_cwd())
	g_dga.input.ext = g_dga.input_store[:]
	field_clear(&g_dga.input)
}

diff_git_cancel_input :: proc() {
	if g_dga.mode != .None do dga_err_clear(dga_shown_cwd()) // it was about this form
	g_dga.mode = .None
	field_clear(&g_dga.input)
}

diff_git_submit_input :: proc(cwd, tid: string) {
	if g_dv.multi != nil do return
	txt := strings.trim_space(field_str(&g_dga.input))
	switch g_dga.mode {
	case .Commit:
		if len(txt) == 0 do return
		dga_start(.Commit, cwd, tid, txt, staged_only = g_dga.status.staged_count > 0)
	case .Open_PR:
		dga_start(.Open_PR, cwd, tid, txt)
	case .None:
	}
}

// ── Footer bar layout, draw & events ────────────────────────────────────────

diff_git_bar_height :: proc(tid: string) -> f32 {
	if g_dv.multi != nil do return 0
	has_err := len(dga_err_text()) > 0
	if g_dga.busy_op == .None && g_dga.mode != .None && has_err do return DIFF_GIT_BAR_H + DIFF_GIT_ERR_H
	if g_dga.busy_op != .None || has_err || g_dga.mode != .None do return DIFF_GIT_BAR_H
	s := diff_git_effective_status(tid)
	a := diff_git_derive_actions(s)
	if a.show_commit || a.show_push || a.show_open_pr || a.show_pr_link || a.show_review do return DIFF_GIT_BAR_H
	return 0
}

diff_git_draw_bar :: proc(dl: ^Draw_List, th: ^Theme, app: ^App_State, r: Rect, tid: string, mx, my: f32, focused, blocked: bool, out_ime: ^[4]f32) -> (anim: bool) {
	g_dga.bar_r, g_dga.input_r, g_dga.commit_r, g_dga.push_r, g_dga.pr_r, g_dga.pr_link_r = {}, {}, {}, {}, {}, {}
	g_dga.review_r = {}
	g_dga.submit_r, g_dga.cancel_r, g_dga.err_close_r = {}, {}, {}
	if r.h <= 0 || r.w < 120 do return false
	r := r
	g_dga.bar_r = r
	err_txt := dga_err_text()

	if !skin_draw_groove(dl, r.x, r.y, r.w, th) {
		draw_rect(dl, Rect{r.x, r.y, r.w, 1}, th.border)
	}
	if r.h > DIFF_GIT_BAR_H { // a form whose last try failed: why, over what was typed
		dga_draw_err(dl, th, err_txt, Rect{r.x + 14, r.y + 4, r.w - 22, DIFF_GIT_ERR_H}, mx, my, blocked)
		r = Rect{r.x, r.y + r.h - DIFF_GIT_BAR_H, r.w, DIFF_GIT_BAR_H}
	}
	cy := r.y + r.h * 0.5

	// Inline Commit or Open PR/MR input mode.
	if g_dga.mode != .None && g_dga.busy_op == .None {
		is_commit := g_dga.mode == .Commit
		is_mr := g_dga.status.forge_kind == .GitLab
		submit_lbl := is_commit ? (g_dga.status.staged_count > 0 ? "Commit staged" : "Commit") : (is_mr ? "Create MR" : "Create PR")
		sw := measure_text(submit_lbl, 12.0, .Regular) + 22
		cw := measure_text("Cancel", 12.0, .Regular) + 20
		bh := f32(26)
		by := cy - bh * 0.5
		g_dga.submit_r = Rect{r.x + r.w - 12 - sw, by, sw, bh}
		g_dga.cancel_r = Rect{g_dga.submit_r.x - 6 - cw, by, cw, bh}

		can_submit := !is_commit || len(strings.trim_space(field_str(&g_dga.input))) > 0
		sh := !blocked && rect_contains(g_dga.submit_r, mx, my)
		if can_submit && skin_draw_button(dl, g_dga.submit_r, 13, th, .Primary, sh, false, -1.0) {
			draw_text_center(dl, submit_lbl, g_dga.submit_r, 12.0, skin_primary_btn_fg(th), .Regular)
		} else if !can_submit && skin_draw_button(dl, g_dga.submit_r, 13, th, .Secondary, false, false, -1.0) {
			draw_text_center(dl, submit_lbl, g_dga.submit_r, 12.0, th.text_muted, .Regular)
		} else {
			sbg := can_submit ? (sh ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg) : th.hover_fill
			draw_rect(dl, g_dga.submit_r, sbg, 13)
			draw_text_center(dl, submit_lbl, g_dga.submit_r, 12.0, can_submit ? th.primary_fg : th.text_muted, .Regular)
		}

		ch := !blocked && rect_contains(g_dga.cancel_r, mx, my)
		csk := skin_draw_button(dl, g_dga.cancel_r, 13, th, .Secondary, ch, false, -1.0)
		if !csk && ch do draw_rect(dl, g_dga.cancel_r, th.hover_fill, 13)
		draw_text_center(dl, "Cancel", g_dga.cancel_r, 12.0, (csk || ch) ? th.text : th.text_secondary, .Regular)

		in_r := Rect{r.x + 12, by, max(40, g_dga.cancel_r.x - 8 - (r.x + 12)), bh}
		g_dga.input_r = in_r
		if !skin_draw_input_well(dl, in_r, 6, th, focused && !blocked) {
			draw_rect(dl, in_r, th.hover_fill, 6, focused ? th.border_strong : th.border, 1)
		}
		ph := is_commit ? "Commit message" : (is_mr ? "MR title (blank to fill from commits)" : "PR title (blank to fill from commits)")
		_ = ff_line_draw(dl, Rect{in_r.x + 8, in_r.y, max(10, in_r.w - 16), in_r.h}, &g_dga.input, ph, focused && !blocked, th, &g_dga.ime, 12.5)
		if focused && !blocked && out_ime != nil do out_ime^ = g_dga.ime
		return false
	}

	// Busy state.
	if g_dga.busy_op != .None {
		draw_matrix_loader(dl, r.x + 20, cy, app.elapsed_sec, th.text_muted)
		lbl := "Working…"
		#partial switch g_dga.busy_op {
		case .Commit:       lbl = "Committing…"
		case .Push:         lbl = "Pushing…"
		case .Open_PR:      lbl = g_dga.status.forge_kind == .GitLab ? "Opening MR…" : "Opening PR…"
		case .Stage_File, .Stage_Hunk:     lbl = "Staging…"
		case .Unstage_File, .Unstage_Hunk: lbl = "Unstaging…"
		case .Discard_File, .Discard_Hunk: lbl = "Discarding…"
		}
		if busy := string(g_dga.busy_cwd[:g_dga.busy_cwd_len]); busy != dga_shown_cwd() {
			lbl = fmt.tprintf("%s in %s…", strings.trim_suffix(lbl, "…"), filepath.base(busy))
		}
		draw_text_ellipsized(dl, lbl, r.x + 34, r, r.w - 48, 12.0, th.text_secondary, .Regular)
		return true
	}

	s := diff_git_effective_status(tid)
	a := diff_git_derive_actions(s)

	// Right-aligned action buttons (only those that apply right now).
	rx := r.x + r.w - 12
	bh := f32(26)
	by := cy - bh * 0.5

	if a.show_pr_link {
		pb: [32]u8
		is_mr := s.forge_kind == .GitLab
		lbl := s.pr_number > 0 ? (is_mr ? fmt.bprintf(pb[:], "MR !%d", s.pr_number) : fmt.bprintf(pb[:], "PR #%d", s.pr_number)) : (is_mr ? "Open MR" : "Open PR")
		w := measure_text(lbl, 12.0, .Regular) + 34
		g_dga.pr_link_r = Rect{rx - w, by, w, bh}
		hov := !blocked && rect_contains(g_dga.pr_link_r, mx, my)
		psk := skin_draw_button(dl, g_dga.pr_link_r, 13, th, .Secondary, hov, false, -1.0)
		if !psk do draw_rect(dl, g_dga.pr_link_r, hov ? th.active_fill : th.hover_fill, 13, th.border, 1)
		draw_text_centered_y(dl, lbl, g_dga.pr_link_r.x + 11, g_dga.pr_link_r, 12.0, (hov || psk) ? th.text : th.text_secondary, .Regular)
		draw_ui_icon(dl, .Link_External_01, g_dga.pr_link_r.x + g_dga.pr_link_r.w - 13, cy, 11.5, (hov || psk) ? th.text : th.text_muted)
		rx = g_dga.pr_link_r.x - 6
	}

	if a.show_open_pr {
		lbl := s.forge_kind == .GitLab ? "Open MR" : "Open PR"
		w := measure_text(lbl, 12.0, .Regular) + 22
		g_dga.pr_r = Rect{rx - w, by, w, bh}
		hov := !blocked && rect_contains(g_dga.pr_r, mx, my)
		if skin_draw_button(dl, g_dga.pr_r, 13, th, .Primary, hov, false, 1.0) {
			draw_text_center(dl, lbl, g_dga.pr_r, 12.0, skin_primary_btn_fg(th), .Regular)
		} else {
			draw_rect(dl, g_dga.pr_r, hov ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg, 13)
			draw_text_center(dl, lbl, g_dga.pr_r, 12.0, th.primary_fg, .Regular)
		}
		rx = g_dga.pr_r.x - 6
	}

	if a.show_push {
		pb: [32]u8
		lbl := s.ahead_upstream > 0 ? fmt.bprintf(pb[:], "Push ↑%d", s.ahead_upstream) : "Push"
		w := measure_text(lbl, 12.0, .Regular) + 22
		g_dga.push_r = Rect{rx - w, by, w, bh}
		hov := !blocked && rect_contains(g_dga.push_r, mx, my)
		primary := !a.show_commit && !a.show_open_pr
		if primary {
			if skin_draw_button(dl, g_dga.push_r, 13, th, .Primary, hov, false, 1.0) {
				draw_text_center(dl, lbl, g_dga.push_r, 12.0, skin_primary_btn_fg(th), .Regular)
			} else {
				draw_rect(dl, g_dga.push_r, hov ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg, 13)
				draw_text_center(dl, lbl, g_dga.push_r, 12.0, th.primary_fg, .Regular)
			}
		} else {
			psk := skin_draw_button(dl, g_dga.push_r, 13, th, .Secondary, hov, false, -1.0)
			if !psk do draw_rect(dl, g_dga.push_r, hov ? th.active_fill : th.hover_fill, 13, th.border, 1)
			draw_text_center(dl, lbl, g_dga.push_r, 12.0, (hov || psk) ? th.text : th.text_secondary, .Regular)
		}
		rx = g_dga.push_r.x - 6
	}

	if a.show_commit {
		cb: [32]u8
		lbl := s.staged_count > 0 ? fmt.bprintf(cb[:], "Commit %d staged", s.staged_count) : "Commit"
		w := measure_text(lbl, 12.0, .Regular) + 22
		g_dga.commit_r = Rect{rx - w, by, w, bh}
		hov := !blocked && rect_contains(g_dga.commit_r, mx, my)
		if skin_draw_button(dl, g_dga.commit_r, 13, th, .Primary, hov, false, 1.0) {
			draw_text_center(dl, lbl, g_dga.commit_r, 12.0, skin_primary_btn_fg(th), .Regular)
		} else {
			draw_rect(dl, g_dga.commit_r, hov ? Color{th.primary_bg[0], th.primary_bg[1], th.primary_bg[2], 0.9} : th.primary_bg, 13)
			draw_text_center(dl, lbl, g_dga.commit_r, 12.0, th.primary_fg, .Regular)
		}
		rx = g_dga.commit_r.x - 6
	}

	if a.show_review {
		w := measure_text("Ultrareview", 12.0, .Regular) + 22
		// Not in a narrow pane, where it would push out what the footer is for.
		if rx - w >= r.x + 12 {
			g_dga.review_r = Rect{rx - w, by, w, bh}
			hov := !blocked && rect_contains(g_dga.review_r, mx, my)
			rsk := skin_draw_button(dl, g_dga.review_r, 13, th, .Secondary, hov, false, -1.0)
			if !rsk do draw_rect(dl, g_dga.review_r, hov ? th.active_fill : th.hover_fill, 13, th.border, 1)
			draw_text_center(dl, "Ultrareview", g_dga.review_r, 12.0, (hov || rsk) ? th.text : th.text_secondary, .Regular)
			tip(g_dga.review_r, "Claude reviews this in the cloud. You see the price first.", "", 9401, blocked)
			rx = g_dga.review_r.x - 6
		}
	}

	// Left side: error feedback (dismissible), else quiet branch name (+ staged count when staged).
	lx := r.x + 14
	avail := max(0, rx - lx - 8)
	if len(err_txt) > 0 && avail > 30 {
		dga_draw_err(dl, th, err_txt, Rect{lx, r.y, rx - lx, r.h}, mx, my, blocked)
	} else if len(s.branch) > 0 && avail > 40 {
		draw_ui_icon(dl, .Git_Branch_02, lx + 6, cy, 12.0, th.text_muted)
		bb: [128]u8
		blbl := s.staged_count > 0 ? fmt.bprintf(bb[:], "%s · %d staged", s.branch, s.staged_count) : s.branch
		draw_text_ellipsized(dl, blbl, lx + 18, r, max(0, avail - 18), 12.0, th.text_muted, .Regular)
	}
	return false
}

// The last failure, with its ✕ at the right end of `r`.
@(private = "file")
dga_draw_err :: proc(dl: ^Draw_List, th: ^Theme, txt: string, r: Rect, mx, my: f32, blocked: bool) {
	cy := r.y + r.h * 0.5
	g_dga.err_close_r = Rect{r.x + r.w - 22, cy - 10, 20, 20}
	xh := !blocked && rect_contains(g_dga.err_close_r, mx, my)
	if xh do draw_rect(dl, g_dga.err_close_r, th.hover_fill, 6)
	draw_close_icon(dl, g_dga.err_close_r.x + 10, cy, xh ? th.text : th.text_muted)
	er := Rect{r.x, r.y, max(0, g_dga.err_close_r.x - 6 - r.x), r.h}
	draw_text_ellipsized(dl, txt, er.x, er, er.w, 12.0, skin_danger(), .Regular)
	tip(er, txt, "", 9400, blocked)
}

diff_git_mouse_down :: proc(cwd, tid: string, x, y: f32) -> bool {
	if g_dv.multi != nil do return false
	if g_dga.bar_r.w <= 0 || !rect_contains(g_dga.bar_r, x, y) do return false
	if g_dga.err_close_r.w > 0 && rect_contains(g_dga.err_close_r, x, y) {
		dga_err_clear(dga_shown_cwd())
		return true
	}
	if g_dga.mode != .None {
		switch {
		case rect_contains(g_dga.submit_r, x, y):
			diff_git_submit_input(cwd, tid)
		case rect_contains(g_dga.cancel_r, x, y):
			diff_git_cancel_input()
		}
		return true
	}
	if g_dga.commit_r.w > 0 && rect_contains(g_dga.commit_r, x, y) {
		diff_git_open_input(.Commit)
		return true
	}
	if g_dga.push_r.w > 0 && rect_contains(g_dga.push_r, x, y) {
		s := diff_git_effective_status(tid)
		a := diff_git_derive_actions(s)
		if a.show_push do dga_start(.Push, cwd, tid, s.branch, a.push_set_up)
		return true
	}
	if g_dga.pr_r.w > 0 && rect_contains(g_dga.pr_r, x, y) {
		s := diff_git_effective_status(tid)
		a := diff_git_derive_actions(s)
		if a.open_pr_uses_url && len(s.compare_url) > 0 {
			diri_os_open_url(strings.clone_to_cstring(s.compare_url, context.temp_allocator))
		} else {
			diff_git_open_input(.Open_PR)
		}
		return true
	}
	if g_dga.review_r.w > 0 && rect_contains(g_dga.review_r, x, y) {
		ti := store_find_thread(&g_app.client.state, tid)
		_ = ultrareview_open(&g_app, cwd, ultrareview_target(diff_git_effective_status(tid)), ti >= 0 ? &g_app.client.state.threads[ti] : nil)
		return true
	}
	if g_dga.pr_link_r.w > 0 && rect_contains(g_dga.pr_link_r, x, y) {
		s := diff_git_effective_status(tid)
		if len(s.pr_url) > 0 {
			diri_os_open_url(strings.clone_to_cstring(s.pr_url, context.temp_allocator))
		}
		return true
	}
	return true
}

diff_git_handle_key :: proc(cwd, tid: string, ev: Event) -> bool {
	if g_dv.multi != nil do return false
	if g_dga.mode == .None || g_dga.busy_op != .None do return false
	if ev.kind == .Key_Down {
		if (ev.mods & MOD_CMD) != 0 {
			#partial switch ev.key {
			case .Left, .Right, .Backspace, .Delete, .Home, .End:
				_ = field_handle_event(&g_dga.input, ev)
				return true
			}
			return false // ⌘C/⌘V/⌘X/⌘A/⌘Z go through edit_commands.odin
		}
		#partial switch ev.key {
		case .Escape:
			diff_git_cancel_input()
			return true
		case .Enter:
			diff_git_submit_input(cwd, tid)
			return true
		}
	}
	_ = field_handle_event(&g_dga.input, ev)
	return true
}

// Leave in-flight work and its owned parameters intact. Its completion will
// release them but cannot republish the previous checkout into this view.
dga_detach_view :: proc() {
	diff_git_cancel_input()
	diff_git_status_free(&g_dga.status)
	g_dga.cwd_len, g_dga_st_again = 0,false
	g_dga.ime, g_dga.bar_r, g_dga.input_r, g_dga.commit_r, g_dga.push_r = {}, {}, {}, {}, {}
	g_dga.pr_r, g_dga.pr_link_r, g_dga.review_r, g_dga.submit_r, g_dga.cancel_r, g_dga.err_close_r = {}, {}, {}, {}, {}, {}
	g_dv.tab_r, g_dv.filter_r, g_dv.confirm_kind, g_dv.stage_hit_count = {}, {}, .None, 0
	pr_review_close_reply()
	g_pr_rev.active_entry = nil
	pr_review_begin_frame()
}
