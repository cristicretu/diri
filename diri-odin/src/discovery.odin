package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// NATIVE AGENT & LOCAL HISTORY DISCOVERY
// - Detects real installed agent CLIs (Claude, Codex, Pi, Gemini, OpenCode, Aider, Amp)
// - Scans real Claude Code (~/.claude/projects), Codex (~/.codex/sessions), and
//   Pi (~/.pi/agent/sessions) JSONL transcripts in milliseconds (first 8 KB only!)
// - Resolves clean `owner/repo` names from `.git/config` origin URLs
// - Groups by project path, tracks thread counts, active agents & last-active age
// ═════════════════════════════════════════════════════════════════════════════

MAX_DISCOVERED_PROJECTS :: 64
MAX_RECENT_THREADS      :: 4

Agent_CLI_Info :: struct {
	id:            string,
	name:          string,
	bin:           string,
	logo_id:       i32,
	primary:       bool,
	ready:         bool,
	session_count: int,
}

Discovered_Thread :: struct {
	title_buf:  [96]u8,
	title_len:  int,
	mtime_unix: i64,
	source:     u8, // 1=claude, 2=codex, 3=pi
}

Discovered_Project :: struct {
	name_buf:      [96]u8,
	name_len:      int,
	path_buf:      [256]u8,
	path_len:      int,
	thread_count:  int,
	last_active:   i64, // Unix seconds
	has_claude:    bool,
	has_codex:     bool,
	has_pi:        bool,
	selected:      bool,
	threads:       [MAX_RECENT_THREADS]Discovered_Thread,
	thread_titles: int,
}

Discovery_Result :: struct {
	device_buf:    [96]u8,
	device_len:    int,
	agents:        [7]Agent_CLI_Info,
	agent_count:   int,
	projects:      [MAX_DISCOVERED_PROJECTS]Discovered_Project,
	project_count: int,
	scanned:       bool,
}

project_name :: proc(p: ^Discovered_Project) -> string {
	return string(p.name_buf[:p.name_len])
}

project_path :: proc(p: ^Discovered_Project) -> string {
	return string(p.path_buf[:p.path_len])
}

device_name_str :: proc(d: ^Discovery_Result) -> string {
	if d.device_len <= 0 do return "Mac"
	return string(d.device_buf[:d.device_len])
}

discovery_selected_count :: proc(d: ^Discovery_Result) -> int {
	n := 0
	for i in 0 ..< d.project_count {
		if d.projects[i].selected do n += 1
	}
	return n
}

discovery_select_all :: proc(d: ^Discovery_Result, val: bool) {
	for i in 0 ..< d.project_count {
		d.projects[i].selected = val
	}
}

// Fast JSON string field extractor (reads `"key":"value"` without full JSON DOM allocation!)
extract_json_string_field :: proc(data: string, key: string) -> (val: string, ok: bool) {
	needle_buf: [64]u8
	needle := fmt.bprintf(needle_buf[:], "\"%s\"", key)
	idx := strings.index(data, needle)
	if idx < 0 do return "", false
	rest := data[idx + len(needle):]

	// Skip whitespace and colon
	i := 0
	for i < len(rest) && (rest[i] == ' ' || rest[i] == '\t' || rest[i] == ':') {
		i += 1
	}
	if i >= len(rest) || rest[i] != '"' do return "", false
	i += 1
	start := i
	for i < len(rest) {
		if rest[i] == '\\' && i + 1 < len(rest) {
			i += 2
			continue
		}
		if rest[i] == '"' {
			return rest[start:i], true
		}
		i += 1
	}
	return "", false
}

// The "cwd" of a JSONL head, unescaped: Windows writes `"C:\\Users\\x"`, which read raw and
// spelled with forward slashes became "C://Users//x".
extract_json_cwd :: proc(data: string) -> (cwd: string, ok: bool) {
	raw := extract_json_string_field(data, "cwd") or_return
	if strings.index_byte(raw, '\\') < 0 do return raw, true
	v, err := json.parse_string(fmt.tprintf(`"%s"`, raw), allocator = context.temp_allocator)
	s, is_s := v.(json.String)
	if err != nil || !is_s do return "", false
	return s, true
}

// Extract clean `owner/repo` from `.git/config` remote origin URL (e.g., git@github.com:anaralabs/anara.git)
parse_git_owner_repo :: proc(git_config: string) -> (name: string, ok: bool) {
	idx := strings.index(git_config, "url =")
	if idx < 0 {
		idx = strings.index(git_config, "url=")
	}
	if idx < 0 do return "", false
	rest := git_config[idx:]
	nl := strings.index_byte(rest, '\n')
	line := nl >= 0 ? rest[:nl] : rest
	eq := strings.index_byte(line, '=')
	if eq < 0 do return "", false
	u := strings.trim_space(line[eq + 1:])
	u = strings.trim_suffix(u, ".git")
	u = strings.trim_suffix(u, "/")
	if len(u) == 0 do return "", false

	// Normalize SSH `git@host:owner/repo` -> `owner/repo`
	if colon := strings.last_index_byte(u, ':'); colon >= 0 && !strings.contains(u[colon:], "://") {
		u = u[colon + 1:]
	}
	// Take last two path segments (`owner/repo`)
	last_slash := strings.last_index_byte(u, '/')
	if last_slash <= 0 do return u, len(u) > 0
	prev_slash := strings.last_index_byte(u[:last_slash], '/')
	if prev_slash >= 0 {
		return u[prev_slash + 1:], true
	}
	return u, true
}

// True when `path` is inside one of macOS's TCC-protected user folders (`~/Desktop`,
// `~/Documents`, `~/Downloads`, `~/Library/Mobile Documents`). Passive scans (Welcome Frame 0,
// background history discovery) must not stat or read inside these folders or macOS pops cold
// privacy dialogs before the user asked to open them.
path_is_tcc_protected :: proc(path, home: string) -> bool {
	h := strings.trim_right(home, "/")
	if len(h) == 0 || !strings.has_prefix(path, h) do return false
	if len(path) <= len(h) || path[len(h)] != '/' do return false
	rel := path[len(h) + 1:]
	for prefix in ([4]string{"Desktop", "Documents", "Downloads", "Library/Mobile Documents"}) {
		if rel == prefix do return true
		if strings.has_prefix(rel, prefix) && len(rel) > len(prefix) && rel[len(prefix)] == '/' {
			return true
		}
	}
	return false
}

// Derive clean display name from project directory (prefers `.git/config` owner/repo, falls back to folder name)
resolve_project_display_name :: proc(cwd: string, out_buf: []u8) -> int {
	trimmed := strings.trim_right(path_clean(cwd), "/")
	if len(trimmed) == 0 do return 0

	// Try reading `<cwd>/.git/config` for crisp `owner/repo` — skip TCC-protected folders so
	// passive history scans never trigger unsolicited macOS folder prompts.
	home := os.get_env("HOME", context.temp_allocator)
	if !path_is_tcc_protected(trimmed, home) {
		git_cfg_path := fmt.tprintf("%s/.git/config", trimmed)
		if raw, err := os.read_entire_file_from_path(git_cfg_path, context.temp_allocator); err == nil {
			if repo, ok := parse_git_owner_repo(string(raw)); ok && len(repo) > 0 {
				n := min(len(repo), len(out_buf))
				copy(out_buf[:n], repo[:n])
				return n
			}
		}
	}

	// Fallback: basename (or `parent/basename` if short)
	last_slash := strings.last_index_byte(trimmed, '/')
	base := last_slash >= 0 ? trimmed[last_slash + 1:] : trimmed
	n := min(len(base), len(out_buf))
	copy(out_buf[:n], base[:n])
	return n
}

// Format compact relative age ("Now", "1m", "15m", "3h", "1d", "11d")
format_relative_age :: proc(buf: []u8, now_unix, ts_unix: i64) -> string {
	if ts_unix <= 0 do return ""
	diff := now_unix - ts_unix
	if diff < 60 do return "Now"
	if diff < 3600 do return fmt.bprintf(buf, "%dm", diff / 60)
	if diff < 86400 do return fmt.bprintf(buf, "%dh", diff / 3600)
	return fmt.bprintf(buf, "%dd", diff / 86400)
}

// Read only the first `max_bytes` of a JSONL file (super fast even for 50 MB transcripts!)
read_file_head :: proc(path: string, buf: []u8) -> string {
	f, err := os.open(path)
	if err != nil do return ""
	defer os.close(f)
	n, rerr := os.read(f, buf)
	if rerr != nil || n <= 0 do return ""
	return string(buf[:n])
}

// Clean up a raw first prompt line into a neat short thread title
sanitize_thread_title :: proc(raw: string, out_buf: []u8) -> int {
	s := strings.trim_space(raw)
	if len(s) == 0 do return 0
	// Skip XML/command noise lines like `<command-name>` or `<local-command`
	if strings.has_prefix(s, "<") do return 0
	w := 0
	for i := 0; i < len(s) && w < len(out_buf); i += 1 {
		ch := s[i]
		if ch == '\\' && i + 1 < len(s) {
			next := s[i + 1]
			if next == 'n' || next == 'r' || next == 't' {
				out_buf[w] = ' '
				w += 1
				i += 1
				continue
			}
			if next == '"' || next == '\\' {
				out_buf[w] = next
				w += 1
				i += 1
				continue
			}
		}
		if ch == '\n' || ch == '\r' || ch == '\t' {
			out_buf[w] = ' '
		} else {
			out_buf[w] = ch
		}
		w += 1
	}
	return w
}

// Extract a reasonable first user message preview from JSONL head
extract_preview_title :: proc(head: string, out_buf: []u8) -> int {
	// Look for `"content":"..."` or `"text":"..."` after a user turn
	if v, ok := extract_json_string_field(head, "summary"); ok {
		if n := sanitize_thread_title(v, out_buf); n > 0 do return n
	}
	// Scan for user message content
	if uidx := strings.index(head, "\"role\":\"user\""); uidx >= 0 {
		sub := head[uidx:]
		if v, ok := extract_json_string_field(sub, "content"); ok {
			if n := sanitize_thread_title(v, out_buf); n > 0 do return n
		}
		if v, ok := extract_json_string_field(sub, "text"); ok {
			if n := sanitize_thread_title(v, out_buf); n > 0 do return n
		}
	}
	return 0
}

// Parse a git worktree `.git` pointer file (`gitdir: /path/to/repo/.git/worktrees/<name>`) -> `/path/to/repo`
parse_worktree_gitdir :: proc(content: string) -> (parent_repo: string, ok: bool) {
	idx := strings.index(content, "gitdir:")
	if idx < 0 do return "", false
	rest := content[idx + 7:]
	if nl := strings.index_byte(rest, '\n'); nl >= 0 {
		rest = rest[:nl]
	}
	gd := strings.trim_space(rest)
	if wt := strings.index(gd, "/.git/worktrees/"); wt > 0 {
		return gd[:wt], true
	}
	if strings.has_suffix(gd, "/.git") && len(gd) > 5 {
		return gd[:len(gd) - 5], true
	}
	return "", false
}

// Roll up git worktrees, `.worktrees/*` dirs, deleted sibling worktrees, and subdirs to their canonical parent repo root!
resolve_canonical_repo_root :: proc(cwd: string) -> string {
	trimmed := strings.trim_right(path_clean(cwd), "/")
	if len(trimmed) < 2 || !path_abs(trimmed) do return trimmed

	// Handle `.../.worktrees/<name>` immediately
	if wt_idx := strings.index(trimmed, "/.worktrees/"); wt_idx > 0 {
		trimmed = trimmed[:wt_idx]
	}

	// Never stat inside macOS TCC-protected folders during passive history discovery.
	if path_is_tcc_protected(trimmed, os.get_env("HOME", context.temp_allocator)) {
		return trimmed
	}

	// Walk up to 6 parent directories looking for `.git` (file = worktree pointer, dir = repo root)
	cur := trimmed
	for _ in 0 ..< 6 {
		dot_git := fmt.tprintf("%s/.git", cur)
		if info, err := os.stat(dot_git, context.temp_allocator); err == nil {
			if info.type == .Regular {
				if raw, rerr := os.read_entire_file_from_path(dot_git, context.temp_allocator); rerr == nil {
					if parent, ok := parse_worktree_gitdir(string(raw)); ok && len(parent) > 1 {
						return strings.clone(parent, context.temp_allocator)
					}
				}
			}
			// `.git` is a directory -> `cur` IS the canonical parent repo root!
			return strings.clone(cur, context.temp_allocator)
		}
		last_slash := strings.last_index_byte(cur, '/')
		if last_slash <= 0 do break
		cur = cur[:last_slash]
	}

	// If this was a deleted sibling worktree like `/Users/giga/fun/anara-cretu-pm-foo`,
	// check if `<parent>/<first-segment>/.git` exists (e.g. `/Users/giga/fun/anara/.git`)!
	if !os.exists(trimmed) {
		if last_slash := strings.last_index_byte(trimmed, '/'); last_slash > 0 {
			parent_dir := trimmed[:last_slash]
			base := trimmed[last_slash + 1:]
			if dash := strings.index_byte(base, '-'); dash > 0 {
				cand := fmt.tprintf("%s/%s", parent_dir, base[:dash])
				if os.exists(fmt.tprintf("%s/.git", cand)) {
					return cand
				}
			}
		}
	}

	return trimmed
}

find_or_add_project :: proc(res: ^Discovery_Result, cwd: string) -> ^Discovered_Project {
	trimmed := strings.trim_right(path_clean(cwd), "/")
	if len(trimmed) < 2 || !path_abs(trimmed) do return nil
	if path_is_scratch(trimmed) do return nil // ephemeral temp paths

	canon := resolve_canonical_repo_root(trimmed)
	if len(canon) < 2 || !path_abs(canon) do return nil

	for i in 0 ..< res.project_count {
		if path_same(project_path(&res.projects[i]), canon) {
			return &res.projects[i]
		}
	}
	if res.project_count >= MAX_DISCOVERED_PROJECTS do return nil
	p := &res.projects[res.project_count]
	res.project_count += 1
	p^ = Discovered_Project{}
	pn := min(len(canon), len(p.path_buf))
	copy(p.path_buf[:pn], canon[:pn])
	p.path_len = pn
	p.name_len = resolve_project_display_name(canon, p.name_buf[:])
	return p
}

record_project_thread :: proc(p: ^Discovered_Project, title_buf: []u8, title_len: int, mtime: i64, source: u8) {
	if p == nil do return
	p.thread_count += 1
	if mtime > p.last_active {
		p.last_active = mtime
	}
	switch source {
	case 1: p.has_claude = true
	case 2: p.has_codex = true
	case 3: p.has_pi = true
	}
	if title_len <= 0 do return

	// Keep the top MAX_RECENT_THREADS most recent readable titles
	if p.thread_titles < MAX_RECENT_THREADS {
		t := &p.threads[p.thread_titles]
		p.thread_titles += 1
		n := min(title_len, len(t.title_buf))
		copy(t.title_buf[:n], title_buf[:n])
		t.title_len = n
		t.mtime_unix = mtime
		t.source = source
	} else {
		// Replace oldest slot if this thread is newer
		oldest := 0
		for i in 1 ..< p.thread_titles {
			if p.threads[i].mtime_unix < p.threads[oldest].mtime_unix {
				oldest = i
			}
		}
		if mtime > p.threads[oldest].mtime_unix {
			t := &p.threads[oldest]
			n := min(title_len, len(t.title_buf))
			copy(t.title_buf[:n], title_buf[:n])
			t.title_len = n
			t.mtime_unix = mtime
			t.source = source
		}
	}
}

// Scan Claude Code `~/.claude/projects/<encoded>/*.jsonl`
scan_claude_projects :: proc(res: ^Discovery_Result, home: string) {
	root := fmt.tprintf("%s/.claude/projects", home)
	dirs, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return

	head_buf: [8192]u8
	title_buf: [96]u8

	for d in dirs {
		if d.type != .Directory do continue
		files, ferr := os.read_all_directory_by_path(d.fullpath, context.temp_allocator)
		if ferr != nil do continue

		dir_cwd := ""
		jsonl_count := 0
		newest_mtime: i64 = 0
		sample_files: [4]os.File_Info
		sample_count := 0

		for f in files {
			if f.type != .Regular || !strings.has_suffix(f.name, ".jsonl") do continue
			jsonl_count += 1
			mt := time.time_to_unix(f.modification_time)
			if mt > newest_mtime do newest_mtime = mt
			// Keep up to 4 newest files to read head metadata quickly
			if sample_count < 4 {
				sample_files[sample_count] = f
				sample_count += 1
			} else {
				oldest := 0
				for si in 1 ..< 4 {
					if time.time_to_unix(sample_files[si].modification_time) < time.time_to_unix(sample_files[oldest].modification_time) {
						oldest = si
					}
				}
				if mt > time.time_to_unix(sample_files[oldest].modification_time) {
					sample_files[oldest] = f
				}
			}
		}
		if jsonl_count == 0 do continue

		// Extract real cwd from sample JSONL files
		for si in 0 ..< sample_count {
			head := read_file_head(sample_files[si].fullpath, head_buf[:])
			if cwd, ok := extract_json_cwd(head); ok && len(cwd) > 1 {
				dir_cwd = strings.clone(cwd, context.temp_allocator)
				break
			}
		}
		if len(dir_cwd) == 0 do continue

		p := find_or_add_project(res, dir_cwd)
		if p == nil do continue
		p.has_claude = true
		p.thread_count += jsonl_count
		res.agents[0].session_count += jsonl_count
		if newest_mtime > p.last_active do p.last_active = newest_mtime

		// Extract up to 4 recent thread titles from sampled newest files
		for si in 0 ..< sample_count {
			head := read_file_head(sample_files[si].fullpath, head_buf[:])
			tlen := extract_preview_title(head, title_buf[:])
			if tlen > 0 {
				mt := time.time_to_unix(sample_files[si].modification_time)
				// Record title without double-counting thread_count
				p.thread_count -= 1
				record_project_thread(p, title_buf[:], tlen, mt, 1)
			}
		}
	}
}

// Scan Codex `~/.codex/sessions/YYYY/MM/DD/*.jsonl` (recursively up to depth 3)
scan_codex_dir :: proc(res: ^Discovery_Result, dir_path: string, depth: int, head_buf: []u8, title_buf: []u8, scanned_files: ^int) {
	if depth > 3 || scanned_files^ > 400 do return
	entries, err := os.read_all_directory_by_path(dir_path, context.temp_allocator)
	if err != nil do return

	// Sort descending by name so newest dates (YYYY/MM/DD) are scanned first!
	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name > b.name
	})

	for e in entries {
		if scanned_files^ > 400 do break
		if e.type == .Directory {
			scan_codex_dir(res, e.fullpath, depth + 1, head_buf, title_buf, scanned_files)
		} else if e.type == .Regular && strings.has_suffix(e.name, ".jsonl") {
			scanned_files^ += 1
			head := read_file_head(e.fullpath, head_buf)
			if cwd, ok := extract_json_cwd(head); ok && len(cwd) > 1 {
				p := find_or_add_project(res, cwd)
				if p != nil {
					res.agents[1].session_count += 1
					mt := time.time_to_unix(e.modification_time)
					tlen := extract_preview_title(head, title_buf)
					record_project_thread(p, title_buf, tlen, mt, 2)
				}
			}
		}
	}
}

// Scan Pi `~/.pi/agent/sessions/--<encoded>--/*.jsonl`
scan_pi_sessions :: proc(res: ^Discovery_Result, home: string) {
	root := fmt.tprintf("%s/.pi/agent/sessions", home)
	dirs, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil do return

	head_buf: [4096]u8
	title_buf: [96]u8
	for d in dirs {
		if d.type != .Directory do continue
		files, ferr := os.read_all_directory_by_path(d.fullpath, context.temp_allocator)
		if ferr != nil do continue
		for f in files {
			if f.type != .Regular || !strings.has_suffix(f.name, ".jsonl") do continue
			head := read_file_head(f.fullpath, head_buf[:])
			if cwd, ok := extract_json_cwd(head); ok && len(cwd) > 1 {
				p := find_or_add_project(res, cwd)
				if p != nil {
					res.agents[2].session_count += 1
					mt := time.time_to_unix(f.modification_time)
					tlen := extract_preview_title(head, title_buf[:])
					record_project_thread(p, title_buf[:], tlen, mt, 3)
				}
			}
		}
	}
}

check_binary_installed :: proc(bin: string, home: string) -> bool {
	dirs := [8]string{
		"/opt/homebrew/bin",
		"/usr/local/bin",
		"/usr/bin",
		fmt.tprintf("%s/.local/bin", home),
		fmt.tprintf("%s/.npm-global/bin", home),
		fmt.tprintf("%s/.bun/bin", home),
		fmt.tprintf("%s/.volta/bin", home),
		fmt.tprintf("%s/.cargo/bin", home),
	}
	for dir in dirs {
		if len(bin_in_dir(dir, bin)) > 0 do return true
	}
	if path_env, ok := os.lookup_env("PATH", context.temp_allocator); ok {
		for seg in strings.split_iterator(&path_env, PATH_SEP) {
			if len(bin_in_dir(seg, bin)) > 0 do return true
		}
	}
	return false
}

// Instant zero-I/O initialization so Frame 0 can render Onboarding cleanly before background disk scan finishes!
discovery_init_defaults :: proc(res: ^Discovery_Result) {
	res^ = Discovery_Result{}
	res.device_len = int(diri_os_device_name(raw_data(res.device_buf[:]), i32(len(res.device_buf))))
	res.agents = {
		{id = "claude",   name = "Claude",   bin = "claude",   logo_id = 0, primary = true},
		{id = "codex",    name = "Codex",    bin = "codex",    logo_id = 1, primary = true},
		{id = "pi",       name = "Pi",       bin = "pi",       logo_id = 2, primary = false},
		{id = "gemini",   name = "Gemini",   bin = "gemini",   logo_id = 3, primary = false},
		{id = "opencode", name = "OpenCode", bin = "opencode", logo_id = 4, primary = false},
		{id = "cursor",   name = "Cursor",   bin = "cursor",   logo_id = 5, primary = false},
		{id = "amp",      name = "Amp",      bin = "amp",      logo_id = 6, primary = false},
	}
	res.agent_count = len(res.agents)
}

// Run complete local discovery (device name, agent CLIs, and local Claude/Codex/Pi history!)
run_local_discovery :: proc(res: ^Discovery_Result) {
	discovery_init_defaults(res)

	home, has_home := os.lookup_env("HOME", context.temp_allocator)
	if !has_home do home = ""

	// 1. Discover installed agent CLIs
	for i in 0 ..< res.agent_count {
		res.agents[i].ready = check_binary_installed(res.agents[i].bin, home)
	}

	// 2. Scan Claude Code, Codex, and Pi local history directories
	if len(home) > 0 {
		scan_claude_projects(res, home)
		codex_root := fmt.tprintf("%s/.codex/sessions", home)
		head_buf: [4096]u8
		title_buf: [96]u8
		scanned := 0
		scan_codex_dir(res, codex_root, 0, head_buf[:], title_buf[:], &scanned)
		scan_pi_sessions(res, home)
	}

	// 3. Sort discovered projects by most recently active first!
	if res.project_count > 1 {
		slice.sort_by(res.projects[:res.project_count], proc(a, b: Discovered_Project) -> bool {
			return a.last_active > b.last_active
		})
	}

	// 4. Smart default pre-selection: top 5 real non-tmp projects that exist on disk!
	auto_selected := 0
	for i in 0 ..< res.project_count {
		p := &res.projects[i]
		path := project_path(p)
		is_tmp := strings.has_prefix(path, "/tmp") || strings.has_prefix(path, "/private/tmp")
		if !is_tmp && auto_selected < 5 && os.exists(path) {
			p.selected = true
			auto_selected += 1
		}
	}
	res.scanned = true
}

// ── Deterministic Discovery Unit Tests (zero dependence on developer HOME!) ──

@(test)
test_git_config_owner_repo_parsing :: proc(t: ^testing.T) {
	ssh_cfg := "[remote \"origin\"]\n\turl = git@github.com:anaralabs/anara.git\n"
	n1, ok1 := parse_git_owner_repo(ssh_cfg)
	testing.expect(t, ok1)
	testing.expect_value(t, n1, "anaralabs/anara")

	https_cfg := "[remote \"origin\"]\n\turl = https://github.com/cristicretu/diri.git\n"
	n2, ok2 := parse_git_owner_repo(https_cfg)
	testing.expect(t, ok2)
	testing.expect_value(t, n2, "cristicretu/diri")
}

@(test)
test_jsonl_cwd_and_relative_age :: proc(t: ^testing.T) {
	sample := `{"type":"session_meta","payload":{"cwd":"/Users/test/dev/diri","id":"abc"}}`
	cwd, ok := extract_json_string_field(sample, "cwd")
	testing.expect(t, ok)
	testing.expect_value(t, cwd, "/Users/test/dev/diri")
	win, wok := extract_json_cwd(`{"cwd":"C:\\Users\\apava\\github\\diri","x":1}`)
	testing.expect(t, wok)
	testing.expect_value(t, win, `C:\Users\apava\github\diri`)
	when ODIN_OS == .Windows do testing.expect_value(t, path_clean(win), "C:/Users/apava/github/diri")
	plain, pok := extract_json_cwd(sample)
	testing.expect(t, pok)
	testing.expect_value(t, plain, "/Users/test/dev/diri")

	buf: [16]u8
	testing.expect_value(t, format_relative_age(buf[:], 1000, 970), "Now")
	testing.expect_value(t, format_relative_age(buf[:], 1000, 1000 - 15 * 60), "15m")
	testing.expect_value(t, format_relative_age(buf[:], 1_000_000, 1_000_000 - 3 * 86400), "3d")
}

@(test)
test_worktree_gitdir_resolves_parent_repo :: proc(t: ^testing.T) {
	wt := "gitdir: /Users/giga/fun/anara/.git/worktrees/anara-cretu-pm-table-block-actions\n"
	repo, ok := parse_worktree_gitdir(wt)
	testing.expect(t, ok)
	testing.expect_value(t, repo, "/Users/giga/fun/anara")
}
