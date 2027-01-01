package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// WORKSPACE INSPECTOR + DIRI 1.0 CAPTURED LINKS & ARTIFACTS
//
// Combines a floating right Workspace Card (device, Open in Editor,
// git branch, live GitHub PR + CI check status, +N -M diff changes) with
// Diri 1.0's ArtifactScanner (`diri/crates/diri-engine/src/artifacts.rs`)
// capturing PRs, Linear issues, Slack threads, dev previews, and links from
// both GUI chat threads and live TUI terminal sessions.
// ═════════════════════════════════════════════════════════════════════════════

Artifact_Kind :: enum {
	Pull_Request,
	Linear_Issue,
	Slack_Thread,
	Notion_Doc,
	Figma_File,
	Preview,
	Link,
}

// Official brand logos for Captured Links.
artifact_brand_logo_id :: proc(a: ^Captured_Artifact) -> Logo_Kind {
	if a == nil do return .None
	u := strings.to_lower(artifact_url(a), context.temp_allocator)
	switch a.kind {
	case .Pull_Request:
		return .GitHub
	case .Slack_Thread:
		return .Slack
	case .Linear_Issue:
		return .Linear
	case .Notion_Doc:
		return .Notion
	case .Figma_File:
		return .Figma
	case .Preview:
		if strings.contains(u, "vercel.app") || strings.contains(u, "vercel.com") do return .Vercel
		return .None
	case .Link:
		if strings.contains(u, "github.com/") do return .GitHub
		if strings.contains(u, "slack.com/") do return .Slack
		if strings.contains(u, "linear.app/") do return .Linear
		if strings.contains(u, "notion.so/") || strings.contains(u, "notion.site/") do return .Notion
		if strings.contains(u, "figma.com/") do return .Figma
		if strings.contains(u, "vercel.com/") || strings.contains(u, "vercel.app") do return .Vercel
		return .None
	}
	return .None
}

Captured_Artifact :: struct {
	kind:      Artifact_Kind,
	url_buf:   [256]u8,
	url_len:   int,
	label_buf: [72]u8,
	label_len: int,
}

MAX_CAPTURED_ARTIFACTS :: 16

artifact_url :: proc(a: ^Captured_Artifact) -> string {
	if a == nil || a.url_len <= 0 do return ""
	return string(a.url_buf[:a.url_len])
}

artifact_label :: proc(a: ^Captured_Artifact) -> string {
	if a == nil || a.label_len <= 0 do return ""
	return string(a.label_buf[:a.label_len])
}

// Normalizes a URL token (strips trailing terminal punctuation, guarantees https:// scheme)
artifact_normalize_url :: proc(raw: string, out_buf: []u8) -> string {
	u := strings.trim_space(raw)
	for len(u) > 0 {
		last := u[len(u) - 1]
		switch last {
		case '.', ',', ';', ':', '!', '?', ')', ']', '}', '>', '\'', '"', '`':
			u = u[:len(u) - 1]
			continue
		}
		break
	}
	if len(u) == 0 do return ""
	low := strings.to_lower(u, context.temp_allocator)
	if strings.has_prefix(low, "http://") || strings.has_prefix(low, "https://") {
		n := min(len(u), len(out_buf))
		copy(out_buf[:n], u[:n])
		return string(out_buf[:n])
	}
	return fmt.bprintf(out_buf, "https://%s", u)
}

// Classifies a normalized URL using Diri 1.0's specific -> generic priority order
artifact_classify_url :: proc(url: string, label_buf: []u8) -> (Artifact_Kind, string) {
	low := strings.to_lower(url, context.temp_allocator)

	// Strip scheme for host/path extraction
	hp := url
	if strings.has_prefix(low, "https://") {
		hp = url[8:]
	} else if strings.has_prefix(low, "http://") {
		hp = url[7:]
	}
	hp_low := strings.to_lower(hp, context.temp_allocator)

	// 1. GitHub Pull Request: github.com/<owner>/<repo>/pull/<num>
	if strings.has_prefix(hp_low, "github.com/") {
		if pidx := strings.index(hp_low, "/pull/"); pidx > 11 {
			after := hp[pidx + 6:]
			num_end := 0
			for num_end < len(after) && after[num_end] >= '0' && after[num_end] <= '9' {
				num_end += 1
			}
			if num_end > 0 {
				// Extract repo name
				before := hp[11:pidx]
				repo := before
				if sl := strings.last_index_byte(before, '/'); sl >= 0 && sl + 1 < len(before) {
					repo = before[sl + 1:]
				}
				return .Pull_Request, fmt.bprintf(label_buf, "%s #%s", repo, after[:num_end])
			}
		}
	}

	// 2. Linear Issue: linear.app/<team>/issue/<KEY-123>
	if strings.has_prefix(hp_low, "linear.app/") {
		if iidx := strings.index(hp_low, "/issue/"); iidx > 10 {
			after := hp[iidx + 7:]
			k_end := 0
			for k_end < len(after) && after[k_end] != '/' && after[k_end] != '?' && after[k_end] != '#' {
				k_end += 1
			}
			if k_end > 0 {
				return .Linear_Issue, fmt.bprintf(label_buf, "%s", after[:k_end])
			}
		}
	}

	// 3. Slack Thread: *.slack.com/archives/...
	if strings.contains(hp_low, ".slack.com/archives/") {
		return .Slack_Thread, fmt.bprintf(label_buf, "Slack thread")
	}

	// 3b. Notion Doc: notion.so / *.notion.site
	if strings.contains(hp_low, "notion.so/") || strings.contains(hp_low, ".notion.site") {
		slug := "Notion page"
		if sl := strings.last_index_byte(hp, '/'); sl >= 0 && sl + 1 < len(hp) {
			cand := hp[sl + 1:]
			if q := strings.index_byte(cand, '?'); q >= 0 do cand = cand[:q]
			if len(cand) > 34 && cand[len(cand) - 33] == '-' {
				cand = cand[:len(cand) - 33]
			}
			if len(cand) > 0 && len(cand) <= 44 {
				slug, _ = strings.replace_all(cand, "-", " ", context.temp_allocator)
			}
		}
		return .Notion_Doc, fmt.bprintf(label_buf, "%s", slug)
	}

	// 3c. Figma File: figma.com/(file|design|board|proto)/...
	if strings.contains(hp_low, "figma.com/") {
		return .Figma_File, fmt.bprintf(label_buf, "Figma file")
	}

	// 4. Local / Preview URLs: localhost:<port>, 127.0.0.1:<port>, *.vercel.app, *.ngrok*
	if strings.has_prefix(hp_low, "localhost:") || strings.has_prefix(hp_low, "127.0.0.1:") {
		host_end := 0
		for host_end < len(hp) && hp[host_end] != '/' && hp[host_end] != '?' {
			host_end += 1
		}
		return .Preview, fmt.bprintf(label_buf, "%s", hp[:min(host_end, len(label_buf) - 1)])
	}
	host_end := 0
	for host_end < len(hp) && hp[host_end] != '/' && hp[host_end] != '?' {
		host_end += 1
	}
	host := hp[:host_end]
	host_low := hp_low[:host_end]
	if strings.has_suffix(host_low, ".vercel.app") || strings.contains(host_low, ".ngrok") {
		return .Preview, fmt.bprintf(label_buf, "%s", host[:min(len(host), len(label_buf) - 1)])
	}

	// 5. Generic Link: host + short path
	short := hp
	if len(short) > 36 {
		short = short[:36]
	}
	return .Link, fmt.bprintf(label_buf, "%s", short)
}

artifact_push_unique :: proc(url_raw: string, out: ^[MAX_CAPTURED_ARTIFACTS]Captured_Artifact, count: ^int) {
	if count^ >= MAX_CAPTURED_ARTIFACTS do return
	nbuf: [256]u8
	norm := artifact_normalize_url(url_raw, nbuf[:])
	if len(norm) < 10 do return

	for i in 0 ..< count^ {
		if artifact_url(&out[i]) == norm do return
	}

	lbuf: [72]u8
	kind, lbl := artifact_classify_url(norm, lbuf[:])
	a := &out[count^]
	a^ = Captured_Artifact{kind = kind}
	un := min(len(norm), len(a.url_buf))
	copy(a.url_buf[:un], norm[:un])
	a.url_len = un
	ln := min(len(lbl), len(a.label_buf))
	copy(a.label_buf[:ln], lbl[:ln])
	a.label_len = ln
	count^ += 1
}

// Scans plain text for URLs (http(s)://..., bare github.com/.../pull/N, bare linear.app/.../issue/...)
artifacts_scan_text :: proc(text: string, out: ^[MAX_CAPTURED_ARTIFACTS]Captured_Artifact, count: ^int) {
	if len(text) < 10 || count^ >= MAX_CAPTURED_ARTIFACTS do return
	i := 0
	for i < len(text) && count^ < MAX_CAPTURED_ARTIFACTS {
		// Quick trigger check for http(s):// or bare github.com/ or linear.app/
		matched := false
		if text[i] == 'h' || text[i] == 'H' {
			if strings.has_prefix(text[i:], "https://") || strings.has_prefix(text[i:], "http://") {
				matched = true
			}
		} else if (text[i] == 'g' || text[i] == 'G') && strings.has_prefix(text[i:], "github.com/") {
			if i == 0 || text[i - 1] <= ' ' || text[i - 1] == '(' || text[i - 1] == '[' || text[i - 1] == '<' {
				matched = true
			}
		} else if (text[i] == 'l' || text[i] == 'L') && strings.has_prefix(text[i:], "linear.app/") {
			if i == 0 || text[i - 1] <= ' ' || text[i - 1] == '(' || text[i - 1] == '[' || text[i - 1] == '<' {
				matched = true
			}
		}
		if matched {
			j := i
			for j < len(text) {
				b := text[j]
				if b <= ' ' || b == '"' || b == '\'' || b == '<' || b == '>' || b == ')' || b == ']' || b == '`' {
					break
				}
				j += 1
			}
			if j > i + 8 {
				artifact_push_unique(text[i:j], out, count)
			}
			i = j
			continue
		}
		i += 1
	}
}

// Scans active session (GUI chat messages OR live Terminal screen/scrollback + OSC 8 hyperlinks)
workspace_collect_session_artifacts :: proc(
	app: ^App_State,
	agent_idx: int,
	out: ^[MAX_CAPTURED_ARTIFACTS]Captured_Artifact,
) -> int {
	cnt := 0
	if app == nil || agent_idx < 0 || agent_idx >= app.agent_count do return 0
	a := &app.agents[agent_idx]

	if row_kind(a) == .Chat {
		if st := app_store_thread_for_agent(app, agent_idx); st != nil {
			// Scan newest messages first so latest links appear at top!
			for mi := len(st.messages) - 1; mi >= 0 && cnt < MAX_CAPTURED_ARTIFACTS; mi -= 1 {
				artifacts_scan_text(st.messages[mi].text, out, &cnt)
			}
		} else {
			msgs := row_offline_msgs(a)
			for mi := len(msgs) - 1; mi >= 0 && cnt < MAX_CAPTURED_ARTIFACTS; mi -= 1 {
				artifacts_scan_text(msg_text(&msgs[mi], app.locale), out, &cnt)
			}
		}
	} else if ts := app_term_for_agent(app, agent_idx); ts != nil {
		// 1. Explicit OSC 8 hyperlinks first
		for hi := len(ts.hyperlinks) - 1; hi >= 0 && cnt < MAX_CAPTURED_ARTIFACTS; hi -= 1 {
			artifact_push_unique(ts.hyperlinks[hi], out, &cnt)
		}
		// 2. Live screen + recent scrollback lines
		sc := term_active_screen(ts)
		sb: strings.Builder
		strings.builder_init_len_cap(&sb, 0, 4096, context.temp_allocator)
		for r in 0 ..< sc.rows {
			row := sc.cells[r * sc.cols : (r + 1) * sc.cols]
			for c in row {
				if c.wide_cont do continue
				if c.ch >= 0x20 && c.ch < 0x7F {
					strings.write_byte(&sb, u8(c.ch))
				} else {
					strings.write_byte(&sb, ' ')
				}
			}
			strings.write_byte(&sb, '\n')
		}
		artifacts_scan_text(strings.to_string(sb), out, &cnt)
	}
	return cnt
}

// ── Async Workspace Git / PR / Diff Inspector (Background GCD Worker!) ───────

Workspace_Inspect_State :: struct {
	changes: Changes_Kind,
	cwd_buf:          [256]u8,
	cwd_len:          int,
	device_buf:       [64]u8,
	device_len:       int,
	editor_label_buf: [32]u8,
	editor_label_len: int,
	editor_app_buf:   [32]u8,
	editor_app_len:   int,
	is_git_repo:      bool,
	branch_buf:       [96]u8,
	branch_len:       int,
	additions:        int,
	deletions:        int,
	changed_files:    int,
	has_pr:           bool,
	pr_number:        int,
	pr_title_buf:     [96]u8,
	pr_title_len:     int,
	pr_url_buf:       [256]u8,
	pr_url_len:       int,
	pr_checks_failed: int,
	pr_checks_passed: int,
	pr_checks_pend:   int,
	compare_url_buf:  [256]u8,
	compare_url_len:  int,
	editor_id_buf:    [24]u8,
	editor_id_len:    int,
	detached:         bool,
	base_buf:         [96]u8, // comparison base, e.g. "origin/main"
	base_len:         int,
	changes_vs_base:  bool,   // false: totals are uncommitted changes against HEAD
	is_default:       bool,   // current branch is the base branch
	ahead:            int,    // commits on HEAD not in base
	can_create_pr:    bool,
	pr_state:         Pr_State,
	untracked:        int,    // untracked files, shown separately from the line counts
	shared:           bool,   // the repository's main checkout, which every session there shares
	session_only:     bool,   // totals cover only files that changed since this session began
	from_thread_pr:   bool,   // folder is the shared checkout; values come from the thread's own PR
	pr_only:          bool,   // that PR's branch has no local checkout: counts are GitHub's PR totals
	memory_buf:       [512]u8, // Claude's notes on this project, and the one to open (claude_memory.odin)
	memory_len:       int,
	memory_note_buf:  [128]u8,
	memory_note_len:  int,
	scanned_at_sec:   f64,
	loading:          bool,
	pr_review_buf:      [24]u8, // tracked PR's review decision (pr_tracking.odin)
	pr_review_len:      int,
	pr_merge_buf:       [16]u8, // tracked PR's mergeability
	pr_merge_len:       int,
	pr_author_buf:      [64]u8, // PR author's GitHub login
	pr_author_len:      int,
	pr_head_oid_buf:    [48]u8, // PR head commit SHA (for commit artifact caching)
	pr_head_oid_len:    int,
	pr_viewer_approved: bool,   // current gh viewer already approved this PR
	prt_gen:            int,    // g_prt_gen these values were last matched against
	prt_tid:            u64,    // thread they were matched for
}

// ── Editors (catalog + discovery: PATH, /Applications, ~/Applications) ──

Editor_Spec :: struct {
	id:    string,
	label: string,
	app:   string, // macOS bundle name without .app
	cli:   string, // command-line launcher
}

EDITOR_CATALOG := [?]Editor_Spec{
	{"cursor", "Cursor", "Cursor", "cursor"},
	{"trae", "Trae", "Trae", "trae"},
	{"kiro", "Kiro", "Kiro", "kiro"},
	{"vscode", "VS Code", "Visual Studio Code", "code"},
	{"vscode-insiders", "VS Code Insiders", "Visual Studio Code - Insiders", "code-insiders"},
	{"vscodium", "VSCodium", "VSCodium", "codium"},
	{"zed", "Zed", "Zed", ""}, // PATH `zed` is often OpenZFS's daemon: trust the bundle only
	{"antigravity", "Antigravity", "Antigravity", "antigravity"},
	{"windsurf", "Windsurf", "Windsurf", "windsurf"},
	{"sublime", "Sublime Text", "Sublime Text", "subl"},
	{"idea", "IntelliJ IDEA", "IntelliJ IDEA", "idea"},
	{"webstorm", "WebStorm", "WebStorm", "webstorm"},
	{"pycharm", "PyCharm", "PyCharm", "pycharm"},
	{"goland", "GoLand", "GoLand", "goland"},
	{"rustrover", "RustRover", "RustRover", "rustrover"},
	{"clion", "CLion", "CLion", "clion"},
	{"xcode", "Xcode", "Xcode", ""},
}

workspace_find_app_bundle :: proc(app: string) -> string {
	if len(app) == 0 do return ""
	home := os.get_env("HOME", context.temp_allocator)
	for dir in ([2]string{"/Applications", fmt.tprintf("%s/Applications", home)}) {
		p := fmt.tprintf("%s/%s.app", dir, app)
		if os.exists(p) do return p
	}
	return ""
}

// Full path of a CLI. A GUI app started from Finder has a minimal PATH, so search the user's
// login-shell PATH, npm/Node-manager dirs, and standard install dirs too (shell_env.odin).
workspace_find_bin :: proc(bin: string) -> string {
	return cli_find_bin(bin, wait_shell = false)
}

// workspace_find_bin for callers that ask every frame (main thread only). A miss probes every
// PATH folder (three names each on Windows), so the answer is kept for WS_BIN_CACHE_SECS: a CLI
// installed meanwhile turns up within that.
WS_BIN_CACHE_SECS :: 10

@(private = "file")
Ws_Bin_Cached :: struct {
	name:     [32]u8,
	name_len: int,
	path:     [1024]u8,
	path_len: int,
	at:       time.Tick,
	used:     bool,
}

@(private = "file")
g_ws_bin_cache: [4]Ws_Bin_Cached

workspace_find_bin_cached :: proc(bin: string) -> string {
	if len(bin) == 0 || len(bin) > len(g_ws_bin_cache[0].name) do return workspace_find_bin(bin)
	now := time.tick_now()
	slot := -1
	for &e, i in g_ws_bin_cache {
		if e.used && string(e.name[:e.name_len]) == bin {
			if time.duration_seconds(time.tick_diff(e.at, now)) < WS_BIN_CACHE_SECS {
				return strings.clone(string(e.path[:e.path_len]), context.temp_allocator)
			}
			slot = i
			break
		}
		if slot < 0 && !e.used do slot = i
	}
	if slot < 0 { // full: the oldest goes
		slot = 0
		for e, i in g_ws_bin_cache do if time.tick_diff(e.at, g_ws_bin_cache[slot].at) > 0 do slot = i
	}
	p := workspace_find_bin(bin)
	e := &g_ws_bin_cache[slot]
	if len(p) > len(e.path) {
		e.used = false
		return p
	}
	e.name_len = copy(e.name[:], bin)
	e.path_len = copy(e.path[:], p)
	e.at = now
	e.used = true
	return p
}

workspace_editor_installed :: proc(e: Editor_Spec) -> bool {
	if len(workspace_find_app_bundle(e.app)) > 0 do return true
	bin := workspace_find_bin(e.cli)
	if len(bin) == 0 do return false
	// A launcher symlinked into some other app's bundle is not this editor
	// (e.g. /usr/local/bin/cursor -> "Grok Build.app/.../bin/code").
	real, err := os.get_absolute_path(bin, context.temp_allocator)
	if err == nil {
		if lnk, lerr := os.read_link(bin, context.temp_allocator); lerr == nil do real = lnk
	}
	if i := strings.index(real, ".app/"); i >= 0 {
		return strings.has_suffix(real[:i + 4], fmt.tprintf("/%s.app", e.app))
	}
	return true
}

workspace_last_editor_path :: proc() -> string {
	return fmt.tprintf("%s/last-editor", diri_ensure_data_dir())
}

workspace_remember_editor :: proc(id: string) {
	if len(id) == 0 do return
	_ = os.write_entire_file(workspace_last_editor_path(), transmute([]u8)id)
}

// Explicit preferred editor chosen in Settings › General ("" = Automatic).
g_preferred_editor_buf: [64]u8
g_preferred_editor_len: int
// Parallel catalog indices for the currently listed Preferred_Editor select menu (0 = Automatic).
g_pref_editor_ids:      [20]string
g_pref_editor_count:    int

preferred_editor_normalize :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 || strings.equal_fold(s, "auto") || strings.equal_fold(s, "automatic") do return ""
	for e in EDITOR_CATALOG {
		if strings.equal_fold(e.id, s) do return e.id
	}
	return ""
}

preferred_editor_id :: proc() -> string {
	return string(g_preferred_editor_buf[:g_preferred_editor_len])
}

preferred_editor_set :: proc(id: string) {
	norm := preferred_editor_normalize(id)
	g_preferred_editor_len = copy(g_preferred_editor_buf[:], norm)
}

preferred_editor_label_for_id :: proc(id: string) -> string {
	for e in EDITOR_CATALOG {
		if e.id == id do return e.label
	}
	return ""
}

preferred_editor_row_title :: proc(loc: Locale) -> string {
	switch loc {
	case .ES: return "Editor preferido"
	case .ZH: return "首选编辑器"
	case .JA: return "優先エディタ"
	case .KO: return "기본 에디터"
	case .EN: return "Preferred editor"
	}
	return "Preferred editor"
}

preferred_editor_auto_label :: proc(loc: Locale) -> string {
	switch loc {
	case .ES: return "Automático"
	case .ZH: return "自动"
	case .JA: return "自動"
	case .KO: return "자동"
	case .EN: return "Automatic"
	}
	return "Automatic"
}

preferred_editor_select_options :: proc(loc: Locale, out: ^[SETTINGS_SELECT_MAX]string) -> (count: int, cur_idx: int) {
	cur := preferred_editor_id()
	out[0] = preferred_editor_auto_label(loc)
	g_pref_editor_ids[0] = ""
	n := 1
	cur_idx = 0
	found_cur := len(cur) == 0
	for e in EDITOR_CATALOG {
		if n >= SETTINGS_SELECT_MAX do break
		if !workspace_editor_installed(e) do continue
		out[n] = e.label
		g_pref_editor_ids[n] = e.id
		if e.id == cur {
			cur_idx = n
			found_cur = true
		}
		n += 1
	}
	// Preserve a saved choice even if temporarily uninstalled so Settings doesn't silently clear it.
	if !found_cur && n < SETTINGS_SELECT_MAX {
		if lbl := preferred_editor_label_for_id(cur); len(lbl) > 0 {
			out[n] = lbl
			g_pref_editor_ids[n] = cur
			cur_idx = n
			n += 1
		}
	}
	g_pref_editor_count = n
	return n, cur_idx
}

preferred_editor_apply_index :: proc(idx: int) {
	if idx < 0 || idx >= g_pref_editor_count do return
	preferred_editor_set(g_pref_editor_ids[idx])
}

// Preferred editor: explicit Settings preference if installed, else the last one used, else the first installed in catalog order.
workspace_detect_editor :: proc(out_label: []u8, out_app: []u8, out_id: []u8) -> (int, int, int) {
	pref := preferred_editor_id()
	if len(pref) > 0 {
		for e in EDITOR_CATALOG {
			if e.id == pref && workspace_editor_installed(e) {
				lbl := fmt.tprintf("Open in %s", e.label)
				ln := min(len(lbl), len(out_label)); copy(out_label[:ln], lbl[:ln])
				an := min(len(e.app), len(out_app)); copy(out_app[:an], e.app[:an])
				idn := min(len(e.id), len(out_id)); copy(out_id[:idn], e.id[:idn])
				return ln, an, idn
			}
		}
	}
	last := ""
	if raw, err := os.read_entire_file_from_path(workspace_last_editor_path(), context.temp_allocator); err == nil {
		last = strings.trim_space(string(raw))
	}
	pick := -1
	for e, i in EDITOR_CATALOG {
		if !workspace_editor_installed(e) do continue
		if e.id == last { pick = i; break }
		if pick < 0 do pick = i
	}
	if pick < 0 do return 0, 0, 0
	e := EDITOR_CATALOG[pick]
	lbl := fmt.tprintf("Open in %s", e.label)
	ln := min(len(lbl), len(out_label)); copy(out_label[:ln], lbl[:ln])
	an := min(len(e.app), len(out_app)); copy(out_app[:an], e.app[:an])
	idn := min(len(e.id), len(out_id)); copy(out_id[:idn], e.id[:idn])
	return ln, an, idn
}

// Parses `git diff --shortstat` output (" 4 files changed, 128 insertions(+), 19 deletions(-)")
workspace_parse_git_shortstat :: proc(out_txt: string) -> (files, adds, dels: int) {
	rest := out_txt
	for part in strings.split_iterator(&rest, ",") {
		tr := strings.trim_space(part)
		sp := strings.index_byte(tr, ' ')
		if sp <= 0 do continue
		n, ok := strconv.parse_int(tr[:sp])
		if !ok || n < 0 do continue
		if strings.contains(tr, "file") {
			files += n
		} else if strings.contains(tr, "insertion") {
			adds += n
		} else if strings.contains(tr, "deletion") {
			dels += n
		}
	}
	return
}

// Normalizes git remote URL (`git@github.com:org/repo.git` or `https://github.com/org/repo.git`) -> `https://github.com/org/repo`
workspace_normalize_github_remote :: proc(raw: string, out_buf: []u8) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""
	s = strings.trim_suffix(s, ".git")
	if strings.has_prefix(s, "git@github.com:") {
		return fmt.bprintf(out_buf, "https://github.com/%s", s[len("git@github.com:"):])
	}
	if strings.has_prefix(s, "ssh://git@github.com/") {
		return fmt.bprintf(out_buf, "https://github.com/%s", s[len("ssh://git@github.com/"):])
	}
	if strings.has_prefix(s, "https://github.com/") || strings.has_prefix(s, "http://github.com/") {
		n := min(len(s), len(out_buf))
		copy(out_buf[:n], s[:n])
		return string(out_buf[:n])
	}
	return ""
}

// Sums `git diff-index --numstat` output. Binary files ("-\t-") count as 0.
workspace_parse_numstat :: proc(out_txt: string) -> (files, adds, dels: int) {
	rest := out_txt
	for line in strings.split_lines_iterator(&rest) {
		f1 := strings.index_byte(line, '\t')
		if f1 <= 0 do continue
		f2 := strings.index_byte(line[f1 + 1:], '\t')
		if f2 < 0 do continue
		files += 1
		if a, ok := strconv.parse_int(line[:f1]); ok do adds += a
		if d, ok := strconv.parse_int(line[f1 + 1:f1 + 1 + f2]); ok do dels += d
	}
	return
}

ws_run :: proc(cwd: string, cmd: []string, env: []string = nil) -> (string, bool) {
	st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = cwd, command = cmd, env = env}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return "", false
	return strings.trim_right(string(stdout), "\r\n"), true
}

ws_set :: proc(buf: []u8, n: ^int, v: string) {
	k := min(len(v), len(buf))
	copy(buf[:k], v[:k])
	n^ = k
}

// Runs OFF the main thread. Every value comes from the
// thread's own working directory (its worktree when it has one).
workspace_inspect_cwd_bg :: proc(cwd: string, out: ^Workspace_Inspect_State, skip_git := false) {
	out^ = {}
	clean := strings.trim_right(strings.trim_space(cwd), "/")
	if len(clean) <= len(out.cwd_buf) do ws_set(out.cwd_buf[:], &out.cwd_len, clean)

	// 2. Preferred installed editor.
	out.editor_label_len, out.editor_app_len, out.editor_id_len = workspace_detect_editor(out.editor_label_buf[:], out.editor_app_buf[:], out.editor_id_buf[:])
	if len(clean) == 0 || !os.exists(clean) do return
	common_dir := ""
	defer claude_memory_inspect_bg(clean, common_dir, out)
	if skip_git do return

	git := workspace_find_bin("git")
	if len(git) == 0 do return

	// 3. Branch: `git status --porcelain=2 --branch` (detached HEAD -> no branch).
	status, ok := ws_run(clean, {git, "status", "--porcelain=2", "--branch", "--untracked-files=normal"})
	if !ok do return
	out.is_git_repo = true
	rest := status
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "# branch.head ") {
			head := line[len("# branch.head "):]
			if head == "(detached)" || head == "(unknown)" {
				out.detached = true
			} else {
				ws_set(out.branch_buf[:], &out.branch_len, head)
			}
		}
	}
	branch := string(out.branch_buf[:out.branch_len])
	if dirs, dok := ws_run(clean, {git, "rev-parse", "--path-format=absolute", "--git-common-dir", "--absolute-git-dir"}); dok {
		nl := strings.index_byte(dirs, '\n')
		if nl > 0 do common_dir = strings.trim_right(dirs[:nl], "\r")
		out.shared = nl > 0 && strings.trim_right(dirs[:nl], "\r") == dirs[nl + 1:]
	}

	// 4. PR for this branch via the gh CLI (full path: Finder-launched apps lack Homebrew on PATH).
	pr_base := ""
	gh := workspace_find_bin("gh")
	if len(gh) > 0 && len(branch) > 0 {
		viewer := prt_viewer_ensure_bg(gh)
		if js, jok := ws_run(clean, {gh, "pr", "view", "--json", "number,title,url,state,isDraft,baseRefName,headRefOid,author,statusCheckRollup,reviewDecision,mergeable,latestReviews"}); jok && len(js) > 2 {
			if val, jerr := json.parse(transmute([]u8)js); jerr == .None {
				defer json.destroy_value(val)
				if obj, is_o := val.(json.Object); is_o {
					workspace_apply_pr_json(obj, out, viewer)
					if out.has_pr do pr_base = strings.clone(json_obj_str(obj, "baseRefName", ""), context.temp_allocator)
				}
			}
		}
	}

	// 5. Base branch: the PR's base, else origin/HEAD, else origin/main|master, else main|master.
	base := ""
	if len(pr_base) > 0 {
		for cand in ([2]string{fmt.tprintf("origin/%s", pr_base), pr_base}) {
			if _, vok := ws_run(clean, {git, "rev-parse", "--verify", "--quiet", cand}); vok { base = cand; break }
		}
	}
	if len(base) > 0 {
	} else if sym, sok := ws_run(clean, {git, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"}); sok && strings.has_prefix(sym, "refs/remotes/") {
		base = sym[len("refs/remotes/"):]
	} else {
		for cand in ([4]string{"origin/main", "origin/master", "main", "master"}) {
			if _, vok := ws_run(clean, {git, "rev-parse", "--verify", "--quiet", cand}); vok { base = cand; break }
		}
	}
	ws_set(out.base_buf[:], &out.base_len, base)
	base_short := base
	if sl := strings.index_byte(base, '/'); sl >= 0 do base_short = base[sl + 1:]
	out.is_default = len(branch) > 0 && branch == base_short

	merge_base := "HEAD"
	head_sha, _ := ws_run(clean, {git, "rev-parse", "HEAD"})
	if len(base) > 0 {
		// A merge-base equal to HEAD (e.g. on main itself) means only uncommitted work differs.
		if mb, mok := ws_run(clean, {git, "merge-base", base, "HEAD"}); mok && len(mb) > 0 && mb != head_sha do merge_base = mb
		if cnt, cok := ws_run(clean, {git, "rev-list", "--count", fmt.tprintf("%s..HEAD", base)}); cok {
			out.ahead, _ = strconv.parse_int(cnt)
		}
	}

	// 6. Changes since the merge-base (committed + staged + unstaged, tracked files). Untracked
	//    files are counted separately: agent output folders would otherwise swamp the totals.
	if ns, nok := ws_run(clean, {git, "diff-index", "-M", "--numstat", merge_base, "--"}); nok {
		out.changed_files, out.additions, out.deletions = workspace_parse_numstat(ns)
		out.changes_vs_base = merge_base != "HEAD"
	}
	if out.additions + out.deletions == 0 && merge_base != "HEAD" {
		if ns, nok := ws_run(clean, {git, "diff-index", "-M", "--numstat", "HEAD", "--"}); nok {
			out.changed_files, out.additions, out.deletions = workspace_parse_numstat(ns)
			out.changes_vs_base = false
		}
	}
	rest2 := status
	for line in strings.split_lines_iterator(&rest2) {
		if strings.has_prefix(line, "? ") do out.untracked += 1
	}

	// 7. Remote -> compare URL (used by Create PR).
	if remote, rok := ws_run(clean, {git, "remote", "get-url", "origin"}); rok && len(branch) > 0 {
		rbuf: [200]u8
		gh_url := workspace_normalize_github_remote(remote, rbuf[:])
		if len(gh_url) > 0 {
			cu := len(base_short) > 0 ? fmt.bprintf(out.compare_url_buf[:], "%s/compare/%s...%s?expand=1", gh_url, base_short, branch) : fmt.bprintf(out.compare_url_buf[:], "%s/compare/%s?expand=1", gh_url, branch)
			out.compare_url_len = len(cu)
		}
	}

	// On the default branch only an open PR is meaningful.
	if out.has_pr && out.is_default && out.pr_state != .Open {
		out.has_pr = false
	}
	open_pr := out.has_pr && out.pr_state == .Open
	// Create PR only where it can succeed: a named non-default branch, ahead of base, no open PR.
	out.can_create_pr = !out.detached && len(branch) > 0 && !out.is_default && out.ahead > 0 && !open_pr && out.compare_url_len > 0
}

// One session's card: its folder, corrected for what the folder cannot know. Runs off the main thread.
workspace_inspect_session_bg :: proc(cwd, pr_url, thread_id: string, out: ^Workspace_Inspect_State) {
	workspace_inspect_cwd_bg(cwd, out)
	if !out.is_git_repo do return
	if len(pr_url) > 0 && (out.shared || out.is_default || out.detached) {
		if workspace_inspect_thread_pr(pr_url, out) do return
	}
	if out.shared do workspace_scope_shared(pr_url, thread_id, out)
}

// The main checkout is shared, and often parked on a branch whose PR merged long ago. That PR is not
// this session's, and the branch's old commits are not its changes: only an open PR is about the
// branch as it stands. Without one, the totals are narrowed to files that changed since the session
// began, when a checkpoint says which those are. A merged or default branch has only uncommitted edits.
workspace_scope_shared :: proc(pr_url, thread_id: string, out: ^Workspace_Inspect_State) {
	cwd := string(out.cwd_buf[:out.cwd_len])
	merged := false
	if out.has_pr && out.pr_state != .Open && out.pr_state != .Draft {
		if out.pr_state == .Merged {
			// Commits added after the merge are new work; without them the branch is finished.
			_, merged = cp_git(cwd, {"merge-base", "--is-ancestor", "HEAD", string(out.pr_head_oid_buf[:out.pr_head_oid_len])})
		}
		if string(out.pr_url_buf[:out.pr_url_len]) != pr_url {
			out.has_pr, out.pr_number = false, 0
			out.pr_checks_failed, out.pr_checks_passed, out.pr_checks_pend = 0, 0, 0
		}
	}
	if merged {
		out.ahead = 0
		out.can_create_pr = false
	}
	if out.has_pr && (out.pr_state == .Open || out.pr_state == .Draft) do return

	// A branch still being worked on counts its commits too, whatever GitHub could say about it.
	from := "HEAD"
	if !merged && !out.is_default && out.changes_vs_base {
		if mb, ok := cp_git(cwd, {"merge-base", string(out.base_buf[:out.base_len]), "HEAD"}); ok && len(mb) > 0 do from = mb
	}
	head, hok := cp_git(cwd, {"diff-index", "--no-renames", "--numstat", "-z", from, "--"})
	if !hok do return
	touched := make(map[string]bool, 64, context.temp_allocator)
	base := checkpoint_first_here(cwd, thread_id)
	narrowed := false
	if len(base) > 0 {
		// Deletions by name only: files untracked then and now read as deleted, and counting their lines
		// takes seconds in a folder full of them.
		gone, gok := cp_git(cwd, {"diff-index", "--no-renames", "--diff-filter=D", "--name-only", "-z", base, "--"})
		if since, ok := cp_git(cwd, {"diff-index", "--no-renames", "--diff-filter=d", "--numstat", "-z", base, "--"}); ok && gok {
			narrowed = true
			for p in strings.split_iterator(&gone, "\x00") do if len(p) > 0 do touched[p] = true
			for e in diff_parse_numstat(since) do if e.binary || e.additions + e.deletions > 0 do touched[e.path] = true
		}
	}
	if !narrowed && from != "HEAD" do return
	out.changes_vs_base, out.session_only = from != "HEAD", narrowed
	out.changed_files, out.additions, out.deletions = 0, 0, 0
	for e in diff_parse_numstat(head) {
		if narrowed && e.path not_in touched do continue
		out.changed_files += 1
		out.additions += max(0, e.additions)
		out.deletions += max(0, e.deletions)
	}
	if !narrowed || out.untracked == 0 do return
	out.untracked = 0
	files, fok := cp_git(cwd, {"ls-files", "-z", "--others", "--exclude-standard", "--full-name", "--", ":/"})
	before, bok := cp_git(cwd, {"ls-tree", "-r", "-z", "--name-only", "--full-tree", base})
	if !fok || !bok do return
	known := make(map[string]bool, 1024, context.temp_allocator)
	for p in strings.split_iterator(&before, "\x00") do known[p] = true
	for p in strings.split_iterator(&files, "\x00") do if len(p) > 0 && p[len(p) - 1] != '/' && p not_in known do out.untracked += 1 // "dir/": a nested repository
}

// A thread whose folder is the shared checkout did its work elsewhere: in a worktree or another
// checkout, ending in a PR. That folder's branch and edits belong to no thread, so show the thread's
// own PR instead: the local checkout of its branch when one exists (live, uncommitted work included),
// else GitHub's totals for the PR. False when GitHub could not be asked.
workspace_inspect_thread_pr :: proc(pr_url: string, out: ^Workspace_Inspect_State) -> bool {
	gh := workspace_find_bin("gh")
	git := workspace_find_bin("git")
	if len(gh) == 0 || len(git) == 0 || len(pr_url) == 0 do return false
	root := string(out.cwd_buf[:out.cwd_len])
	viewer := prt_viewer_ensure_bg(gh)
	js, ok := ws_run(root, {gh, "pr", "view", pr_url, "--json", "number,title,url,state,isDraft,headRefName,headRefOid,baseRefName,author,additions,deletions,changedFiles,statusCheckRollup,reviewDecision,mergeable,latestReviews"})
	if !ok do return false
	val, jerr := json.parse(transmute([]u8)js)
	if jerr != .None do return false
	defer json.destroy_value(val)
	obj, is_o := val.(json.Object)
	if !is_o do return false
	head := json_obj_str(obj, "headRefName", "")
	if len(head) == 0 do return false

	// Local checkout of the PR branch? The main checkout (listed first) counts only while the PR is
	// open: left there after the merge, it collects everyone's edits.
	open := json_obj_str(obj, "state", "") == "OPEN"
	if wl, wok := ws_run(root, {git, "worktree", "list", "--porcelain"}); wok {
		wt, seen := "", 0
		rest := wl
		for line in strings.split_lines_iterator(&rest) {
			if strings.has_prefix(line, "worktree ") {
				wt = line[len("worktree "):]
				seen += 1
			}
			if seen == 1 && !open do continue
			if line == fmt.tprintf("branch refs/heads/%s", head) && len(wt) > 0 && os.exists(wt) {
				keep := out^
				workspace_inspect_cwd_bg(wt, out)
				out.device_buf, out.device_len = keep.device_buf, keep.device_len
				out.from_thread_pr = true
				if !out.has_pr do workspace_apply_pr_json(obj, out, viewer)
				return true
			}
		}
	}

	// No checkout: GitHub's numbers for the PR.
	out.has_pr, out.pr_checks_failed, out.pr_checks_passed, out.pr_checks_pend = false, 0, 0, 0
	workspace_apply_pr_json(obj, out, viewer)
	out.from_thread_pr = true
	out.pr_only = true
	out.detached = false
	ws_set(out.branch_buf[:], &out.branch_len, head)
	ws_set(out.base_buf[:], &out.base_len, json_obj_str(obj, "baseRefName", ""))
	out.is_default = false
	out.changes_vs_base = true
	out.additions = json_obj_int(obj, "additions", 0)
	out.deletions = json_obj_int(obj, "deletions", 0)
	out.changed_files = json_obj_int(obj, "changedFiles", 0)
	out.untracked = 0
	out.ahead = 0
	out.can_create_pr = false
	out.compare_url_len = 0
	return true
}

workspace_apply_pr_json :: proc(obj: json.Object, out: ^Workspace_Inspect_State, viewer := "") {
	num := json_obj_int(obj, "number", 0)
	if num <= 0 do return
	out.has_pr = true
	out.pr_number = num
	ws_set(out.pr_title_buf[:], &out.pr_title_len, json_obj_str(obj, "title", ""))
	ws_set(out.pr_url_buf[:], &out.pr_url_len, json_obj_str(obj, "url", ""))
	out.pr_state = pr_state_parse(json_obj_str(obj, "state", ""), json_obj_bool(obj, "isDraft", false))
	ws_set(out.pr_author_buf[:], &out.pr_author_len, prt_pr_author_from_json(obj))
	ws_set(out.pr_head_oid_buf[:], &out.pr_head_oid_len, json_obj_str(obj, "headRefOid", ""))
	ws_set(out.pr_review_buf[:], &out.pr_review_len, strings.to_upper(json_obj_str(obj, "reviewDecision", ""), context.temp_allocator))
	ws_set(out.pr_merge_buf[:], &out.pr_merge_len, strings.to_upper(json_obj_str(obj, "mergeable", ""), context.temp_allocator))
	v := len(viewer) > 0 ? viewer : prt_viewer_login()
	out.pr_viewer_approved = prt_viewer_approved_from_json(obj, v)
	if cv, has_c := obj["statusCheckRollup"]; has_c {
		if carr, is_a := cv.(json.Array); is_a {
			for item in carr {
				cobj, is_co := item.(json.Object)
				if !is_co do continue
				conc := strings.to_upper(json_obj_str(cobj, "conclusion", ""), context.temp_allocator)
				cst := strings.to_upper(json_obj_str(cobj, "state", ""), context.temp_allocator)
				status_s := strings.to_upper(json_obj_str(cobj, "status", ""), context.temp_allocator)
				if conc == "FAILURE" || conc == "TIMED_OUT" || conc == "CANCELLED" || cst == "FAILURE" || cst == "ERROR" {
					out.pr_checks_failed += 1
				} else if conc == "SUCCESS" || conc == "NEUTRAL" || conc == "SKIPPED" || cst == "SUCCESS" {
					out.pr_checks_passed += 1
				} else if status_s == "IN_PROGRESS" || status_s == "QUEUED" || cst == "PENDING" {
					out.pr_checks_pend += 1
				}
			}
		}
	}
}

workspace_open_in_editor :: proc(app_name, editor_id, cwd: string) {
	if len(cwd) == 0 do return
	if len(app_name) > 0 && len(workspace_find_app_bundle(app_name)) > 0 {
		_, _ = proc_start(os.Process_Desc{command = {"/usr/bin/open", "-a", app_name, cwd}})
	} else {
		for e in EDITOR_CATALOG {
			if e.id != editor_id do continue
			if bin := workspace_find_bin(e.cli); len(bin) > 0 {
				_, _ = proc_start(os.Process_Desc{command = {bin, cwd}})
				break
			}
		}
	}
	workspace_remember_editor(editor_id)
}

// Row heights of the popover's git section, shared by geometry, drawing and hit-testing.
WS_ROW_H :: 30.0
WS_PR_ROW_H :: 50.0

ws_git_rows :: proc(w: ^Workspace_Inspect_State) -> (pr_h, create_h, total: f32) {
	if !w.is_git_repo do return 0, 0, 0
	pr_h = w.has_pr ? WS_PR_ROW_H : 0
	create_h = w.can_create_pr ? WS_ROW_H : 0
	total = WS_ROW_H + pr_h + create_h + WS_ROW_H + 6.0 // branch + PR + create + changes
	return
}

ws_pr_state_color :: proc(state: Pr_State, th: ^Theme) -> Color {
	switch state {
	case .Open:   return th.status_active
	case .Merged: return rgba_hex(th.dark ? 0xA78BFA : 0x8250DF)
	case .Closed: return skin_danger()
	case .Draft, .Unknown:
	}
	return th.text_muted
}

ws_pr_state_label :: proc(state: Pr_State) -> string {
	switch state {
	case .Open:    return "Open"
	case .Merged:  return "Merged"
	case .Closed:  return "Closed"
	case .Draft:   return "Draft"
	case .Unknown:
	}
	return ""
}

// ── Live PR metadata for links in the thread ─────────────────────────────────
// A PR URL in a message is only a claim; `gh pr view <url>` supplies its real number, title and
// state (open/merged/closed/draft). Fetched off the main thread. While the popover is open, a link
// that is not merged is read again, so a merge done on GitHub shows here; merged is final.

PR_META_CAP :: 48
PR_META_BATCH :: 8
PR_META_FRESH_SECS :: 15
PR_META_RETRY_SECS :: 60 // after a failed read: offline, signed out, no access

PR_Meta :: struct {
	url_buf:   [256]u8,
	url_len:   int,
	number:    int,
	title_buf: [120]u8,
	title_len: int,
	state:     Pr_State,
	read_at:   i64,    // unix time of the last read, ok or not
	failed:    bool,   // the last read failed; the fields keep what an earlier one said
	ok:        bool,   // some read worked
}

g_pr_meta:           [PR_META_CAP]PR_Meta
g_pr_meta_count:     int
g_pr_bg_jobs:        [PR_META_BATCH]PR_Meta
g_pr_bg_job_count:   int
g_pr_bg_in_flight:   bool

pr_meta_find :: proc(url: string) -> ^PR_Meta {
	for i in 0 ..< g_pr_meta_count {
		m := &g_pr_meta[i]
		if string(m.url_buf[:m.url_len]) == url do return m
	}
	return nil
}

pr_meta_title :: proc(m: ^PR_Meta) -> string { return string(m.title_buf[:m.title_len]) }

// Whether a link already read is due another look.
pr_meta_due :: proc(m: ^PR_Meta, now: i64) -> bool {
	if m.state == .Merged do return false
	return now - m.read_at >= (m.failed ? PR_META_RETRY_SECS : PR_META_FRESH_SECS)
}

// Puts a finished read in the cache. A failed one keeps the title and state already known.
pr_meta_take :: proc(m, read: ^PR_Meta) {
	if read.ok {
		m^ = read^
		return
	}
	m.read_at, m.failed = read.read_at, true
}

// Queue PR URLs that have no metadata yet, and with `refresh` those due another look; starts one
// background batch at a time.
pr_meta_request :: proc(arts: []Captured_Artifact, refresh := false) {
	if g_pr_bg_in_flight || len(workspace_find_bin_cached("gh")) == 0 do return // runs every frame the popover is open
	g_pr_bg_job_count = 0
	now := diri_now_unix()
	for &a in arts {
		if a.kind != .Pull_Request do continue
		u := artifact_url(&a)
		if m := pr_meta_find(u); m != nil && !(refresh && pr_meta_due(m, now)) do continue
		if g_pr_bg_job_count >= PR_META_BATCH do break
		j := &g_pr_bg_jobs[g_pr_bg_job_count]
		j^ = {}
		ws_set(j.url_buf[:], &j.url_len, u)
		g_pr_bg_job_count += 1
	}
	if g_pr_bg_job_count == 0 do return
	// Reserve cache slots now so the same URLs are not queued again while in flight.
	for i in 0 ..< g_pr_bg_job_count {
		if pr_meta_find(string(g_pr_bg_jobs[i].url_buf[:g_pr_bg_jobs[i].url_len])) != nil do continue // a second look
		if g_pr_meta_count >= PR_META_CAP {
			copy(g_pr_meta[:PR_META_CAP - 1], g_pr_meta[1:]) // drop oldest
			g_pr_meta_count -= 1
		}
		g_pr_meta[g_pr_meta_count] = g_pr_bg_jobs[i]
		g_pr_meta_count += 1
	}
	g_pr_bg_in_flight = true
	diri_os_dispatch_async_bg(pr_meta_bg_work, pr_meta_bg_done, nil)
}

pr_meta_bg_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	gh := workspace_find_bin("gh")
	for i in 0 ..< g_pr_bg_job_count {
		j := &g_pr_bg_jobs[i]
		j.read_at = diri_now_unix()
		js, ok := ws_run("", {gh, "pr", "view", string(j.url_buf[:j.url_len]), "--json", "number,title,state,isDraft"})
		if !ok do continue
		val, jerr := json.parse(transmute([]u8)js)
		if jerr != .None do continue
		defer json.destroy_value(val)
		obj, is_o := val.(json.Object)
		if !is_o do continue
		j.number = json_obj_int(obj, "number", 0)
		ws_set(j.title_buf[:], &j.title_len, json_obj_str(obj, "title", ""))
		j.state = pr_state_parse(json_obj_str(obj, "state", ""), json_obj_bool(obj, "isDraft", false))
		j.ok = j.number > 0
	}
}

pr_meta_bg_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	for i in 0 ..< g_pr_bg_job_count {
		j := &g_pr_bg_jobs[i]
		if m := pr_meta_find(string(j.url_buf[:j.url_len])); m != nil do pr_meta_take(m, j)
		if j.ok do prt_note_state(string(j.url_buf[:j.url_len]), j.state)
	}
	g_pr_bg_in_flight = false
	diri_os_request_render()
}

workspace_open_in_finder :: proc(cwd: string) {
	if len(cwd) == 0 do return
	when ODIN_OS == .Darwin do _, _ = proc_start(os.Process_Desc{command = {"/usr/bin/open", cwd}})
	else do diri_os_open_url(strings.clone_to_cstring(cwd, context.temp_allocator))
}

// A PR merged on GitHub after its link was first read: read again, then left alone.
@(test)
test_pr_meta_reads_again_until_merged :: proc(t: ^testing.T) {
	m := PR_Meta{number = 7, state = .Open, ok = true, read_at = 1000}
	testing.expect(t, !pr_meta_due(&m, 1000 + PR_META_FRESH_SECS - 1), "just read")
	testing.expect(t, pr_meta_due(&m, 1000 + PR_META_FRESH_SECS), "an open one is read again")

	failed := PR_Meta{read_at = 1020}
	pr_meta_take(&m, &failed)
	testing.expect(t, m.ok && m.number == 7 && m.state == .Open, "a failed read keeps what was known")
	testing.expect(t, !pr_meta_due(&m, 1020 + PR_META_RETRY_SECS - 1), "a failed read waits longer")
	testing.expect(t, pr_meta_due(&m, 1020 + PR_META_RETRY_SECS), "and is tried again")

	merged := PR_Meta{number = 7, state = .Merged, ok = true, read_at = 1100}
	pr_meta_take(&m, &merged)
	testing.expect(t, m.state == .Merged && !m.failed, "the merge shows")
	testing.expect(t, !pr_meta_due(&m, 1100 + 24 * 60 * 60), "merged is final")

	closed := PR_Meta{state = .Closed, ok = true, read_at = 1000}
	testing.expect(t, pr_meta_due(&closed, 1000 + PR_META_FRESH_SECS), "a closed one can be reopened")
}

// ── Automated Workspace & Diri 1.0 Artifact Capture Proofs ─────────────────────

// The per-frame lookup answers what the full search does, and from memory the second time.
@(test)
test_workspace_find_bin_cached :: proc(t: ^testing.T) {
	for name in ([]string{"git", "diri-no-such-cli"}) {
		want := workspace_find_bin(name)
		testing.expect_value(t, workspace_find_bin_cached(name), want)
		t0 := time.tick_now()
		testing.expect_value(t, workspace_find_bin_cached(name), want)
		testing.expectf(t, time.duration_milliseconds(time.tick_since(t0)) < 1, "%s cached", name)
	}
}

@(test)
test_workspace_artifacts_and_git_shortstat :: proc(t: ^testing.T) {
	arts: [MAX_CAPTURED_ARTIFACTS]Captured_Artifact
	cnt := 0

	sample := "PR at https://github.com/anaralabs/anara/pull/13586 and Slack https://anaralabsteam.slack.com/archives/C0CG7L2MYPL/p179623290 plus preview http://localhost:3000/app, Linear (linear.app/anara/issue/PRD-42), and docs https://example.com/guide."
	artifacts_scan_text(sample, &arts, &cnt)
	testing.expect_value(t, cnt, 5)
	testing.expect_value(t, arts[0].kind, Artifact_Kind.Pull_Request)
	testing.expect_value(t, artifact_label(&arts[0]), "anara #13586")
	testing.expect_value(t, arts[1].kind, Artifact_Kind.Slack_Thread)
	testing.expect_value(t, arts[2].kind, Artifact_Kind.Preview)
	testing.expect_value(t, artifact_label(&arts[2]), "localhost:3000")
	testing.expect_value(t, arts[3].kind, Artifact_Kind.Linear_Issue)
	testing.expect_value(t, artifact_url(&arts[3]), "https://linear.app/anara/issue/PRD-42")
	testing.expect_value(t, artifact_label(&arts[3]), "PRD-42")
	testing.expect_value(t, arts[4].kind, Artifact_Kind.Link)
	testing.expect_value(t, artifact_url(&arts[4]), "https://example.com/guide")

	// Dedup check
	artifacts_scan_text("repeat https://github.com/anaralabs/anara/pull/13586", &arts, &cnt)
	testing.expect_value(t, cnt, 5)

	// Git diff shortstat parser
	f, a, d := workspace_parse_git_shortstat(" 14 files changed, 1486 insertions(+), 102 deletions(-)\n")
	testing.expect_value(t, f, 14)
	testing.expect_value(t, a, 1486)
	testing.expect_value(t, d, 102)

	// GitHub remote normalizer
	rbuf: [128]u8
	testing.expect_value(t, workspace_normalize_github_remote("git@github.com:anaralabs/anara.git\n", rbuf[:]), "https://github.com/anaralabs/anara")
}

@(test)
test_workspace_inspect_real_repo :: proc(t: ^testing.T) {
	git := workspace_find_bin("git")
	if len(git) == 0 do return
	root := fmt.tprintf("%s/diri-ws-test-%d-%d", os.get_env("TMPDIR", context.temp_allocator), os.get_pid(), diri_now_unix())
	defer os.remove_all(root)
	_ = os.make_directory_all(root)
	run :: proc(cwd: string, cmd: []string) { _, _ = ws_run(cwd, cmd) }
	run(root, {git, "init", "-q", "-b", "main"})
	run(root, {git, "config", "user.email", "t@t"})
	run(root, {git, "config", "user.name", "t"})
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", root), transmute([]u8)string("one\ntwo\n"))
	run(root, {git, "add", "."})
	run(root, {git, "commit", "-q", "-m", "init"})

	// On main with an uncommitted edit: changes are "uncommitted", no Create PR.
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", root), transmute([]u8)string("one\ntwo\nthree\n"))
	w: Workspace_Inspect_State
	workspace_inspect_cwd_bg(root, &w)
	testing.expect(t, w.is_git_repo, "repo detected")
	testing.expect_value(t, string(w.branch_buf[:w.branch_len]), "main")
	testing.expect(t, w.is_default, "main is the base branch")
	testing.expect(t, !w.changes_vs_base, "on main the diff is uncommitted work")
	testing.expect_value(t, w.additions, 1)
	testing.expect(t, !w.can_create_pr, "never offer a PR from the default branch")

	// Feature branch: one commit + one untracked file, all counted against main.
	run(root, {git, "checkout", "-q", "-b", "feat"})
	run(root, {git, "commit", "-q", "-am", "three"})
	_ = os.write_entire_file(fmt.tprintf("%s/new.txt", root), transmute([]u8)string("x\ny\n"))
	workspace_inspect_cwd_bg(root, &w)
	testing.expect_value(t, string(w.branch_buf[:w.branch_len]), "feat")
	testing.expect(t, w.changes_vs_base, "branch changes are measured from the merge-base")
	testing.expect_value(t, string(w.base_buf[:w.base_len]), "main")
	testing.expect_value(t, w.additions, 1) // the committed line; untracked files are counted apart
	testing.expect_value(t, w.untracked, 1)
	testing.expect_value(t, w.ahead, 1)
	testing.expect(t, !w.can_create_pr, "no GitHub remote -> no Create PR")
	// The real index must not pick up the untracked file.
	staged, _ := ws_run(root, {git, "diff", "--cached", "--name-only"})
	testing.expect_value(t, staged, "")

	f, a, d := workspace_parse_numstat("3\t1\tsrc/a.odin\n-\t-\timg.png\n")
	testing.expect_value(t, f, 2)
	testing.expect_value(t, a, 3)
	testing.expect_value(t, d, 1)
}
