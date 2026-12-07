package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// WORKSPACE INSPECTOR + DIRI 1.0 CAPTURED LINKS & ARTIFACTS
//
// Combines T3 Code's floating right Workspace Card (device, Open in Editor,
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

// Official brand logo IDs for Captured Links (rendered via diri_os_agent_logo):
// 7=GitHub, 8=Slack, 9=Linear, 10=Notion, 11=Figma, 12=Vercel, -1=generic
artifact_brand_logo_id :: proc(a: ^Captured_Artifact) -> i32 {
	if a == nil do return -1
	u := strings.to_lower(artifact_url(a), context.temp_allocator)
	switch a.kind {
	case .Pull_Request:
		return 7
	case .Slack_Thread:
		return 8
	case .Linear_Issue:
		return 9
	case .Notion_Doc:
		return 10
	case .Figma_File:
		return 11
	case .Preview:
		if strings.contains(u, "vercel.app") || strings.contains(u, "vercel.com") do return 12
		return -1
	case .Link:
		if strings.contains(u, "github.com/") do return 7
		if strings.contains(u, "slack.com/") do return 8
		if strings.contains(u, "linear.app/") do return 9
		if strings.contains(u, "notion.so/") || strings.contains(u, "notion.site/") do return 10
		if strings.contains(u, "figma.com/") do return 11
		if strings.contains(u, "vercel.com/") || strings.contains(u, "vercel.app") do return 12
		return -1
	}
	return -1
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

	if a.kind == .Chat {
		if st := app_store_thread_for_agent(app, agent_idx); st != nil {
			// Scan newest messages first so latest links appear at top!
			for mi := len(st.messages) - 1; mi >= 0 && cnt < MAX_CAPTURED_ARTIFACTS; mi -= 1 {
				artifacts_scan_text(st.messages[mi].text, out, &cnt)
			}
		} else {
			for mi := a.msg_count - 1; mi >= 0 && cnt < MAX_CAPTURED_ARTIFACTS; mi -= 1 {
				artifacts_scan_text(msg_text(&a.msgs[mi], app.locale), out, &cnt)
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
				if (c.flags & TERM_FLAG_WIDE_CONT) != 0 do continue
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
	scanned_at_sec:   f32,
	loading:          bool,
}

workspace_detect_editor :: proc(out_label: []u8, out_app: []u8) -> (int, int) {
	cands := [3][2]string{
		{"Open in Cursor", "Cursor"},
		{"Open in VS Code", "Visual Studio Code"},
		{"Open in Zed", "Zed"},
	}
	for c in cands {
		app_path := fmt.tprintf("/Applications/%s.app", c[1])
		if os.exists(app_path) {
			ln := min(len(c[0]), len(out_label))
			an := min(len(c[1]), len(out_app))
			copy(out_label[:ln], c[0][:ln])
			copy(out_app[:an], c[1][:an])
			return ln, an
		}
	}
	lbl := "Open in Finder"
	app := "Finder"
	ln := min(len(lbl), len(out_label))
	an := min(len(app), len(out_app))
	copy(out_label[:ln], lbl[:ln])
	copy(out_app[:an], app[:an])
	return ln, an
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

// Runs OFF the main thread (GCD background queue!) to gather git diff stats, remote compare URL, and GitHub PR + CI checks.
workspace_inspect_cwd_bg :: proc(cwd: string, out: ^Workspace_Inspect_State) {
	out^ = {}
	clean := strings.trim_right(strings.trim_space(cwd), "/")
	cn := min(len(clean), len(out.cwd_buf))
	if cn > 0 do copy(out.cwd_buf[:cn], clean[:cn])
	out.cwd_len = cn

	when ODIN_OS == .Darwin {
		dn := int(diri_os_device_name(raw_data(out.device_buf[:]), i32(len(out.device_buf))))
		if dn > 0 do out.device_len = min(dn, len(out.device_buf))
	}
	if out.device_len == 0 {
		copy(out.device_buf[:], "Mac")
		out.device_len = 3
	}
	out.editor_label_len, out.editor_app_len = workspace_detect_editor(out.editor_label_buf[:], out.editor_app_buf[:])
	if len(clean) == 0 do return

	// 1. Instant git branch check (pure filesystem!)
	cs: Checkout_State
	checkout_sync_for_path(&cs, clean)
	out.is_git_repo = cs.is_git_repo
	if br := checkout_current_branch(&cs); len(br) > 0 {
		bn := min(len(br), len(out.branch_buf))
		copy(out.branch_buf[:bn], br[:bn])
		out.branch_len = bn
	}
	if !out.is_git_repo do return

	// 2. Unstaged + staged diff shortstat
	for cached in ([2]bool{false, true}) {
		cmd := cached ? []string{"git", "-C", clean, "diff", "--cached", "--shortstat"} : []string{"git", "-C", clean, "diff", "--shortstat"}
		st, stdout, _, err := os.process_exec(os.Process_Desc{command = cmd}, context.temp_allocator)
		if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 0 {
			f, a, d := workspace_parse_git_shortstat(string(stdout))
			out.changed_files += f
			out.additions += a
			out.deletions += d
		}
	}

	// 3. Remote URL -> GitHub compare URL for 1-click "Create PR"
	{
		st, stdout, _, err := os.process_exec(
			os.Process_Desc{command = {"git", "-C", clean, "remote", "get-url", "origin"}},
			context.temp_allocator,
		)
		if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 0 {
			rbuf: [200]u8
			gh := workspace_normalize_github_remote(string(stdout), rbuf[:])
			if len(gh) > 0 && out.branch_len > 0 {
				br := string(out.branch_buf[:out.branch_len])
				cu := fmt.bprintf(out.compare_url_buf[:], "%s/compare/%s?expand=1", gh, br)
				out.compare_url_len = len(cu)
			}
		}
	}

	// 4. Optional `gh pr view` for current branch PR title, number, URL, and CI check rollup
	{
		st, stdout, _, err := os.process_exec(
			os.Process_Desc{
				working_dir = clean,
				command = {"gh", "pr", "view", "--json", "number,title,url,statusCheckRollup"},
			},
			context.temp_allocator,
		)
		if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 2 {
			if val, jerr := json.parse(stdout); jerr == .None {
				defer json.destroy_value(val)
				if obj, is_o := val.(json.Object); is_o {
					num := json_obj_int(obj, "number", 0)
					ttl := json_obj_str(obj, "title", "")
					url := json_obj_str(obj, "url", "")
					if num > 0 {
						out.has_pr = true
						out.pr_number = num
						tn := min(len(ttl), len(out.pr_title_buf))
						if tn > 0 do copy(out.pr_title_buf[:tn], ttl[:tn])
						out.pr_title_len = tn
						un := min(len(url), len(out.pr_url_buf))
						if un > 0 do copy(out.pr_url_buf[:un], url[:un])
						out.pr_url_len = un

						if cv, has_c := obj["statusCheckRollup"]; has_c {
							if carr, is_a := cv.(json.Array); is_a {
								for item in carr {
									cobj, is_co := item.(json.Object)
									if !is_co do continue
									conc := strings.to_upper(json_obj_str(cobj, "conclusion", ""), context.temp_allocator)
									state := strings.to_upper(json_obj_str(cobj, "state", ""), context.temp_allocator)
									status := strings.to_upper(json_obj_str(cobj, "status", ""), context.temp_allocator)
									if conc == "FAILURE" || conc == "TIMED_OUT" || conc == "CANCELLED" || state == "FAILURE" || state == "ERROR" {
										out.pr_checks_failed += 1
									} else if conc == "SUCCESS" || conc == "NEUTRAL" || conc == "SKIPPED" || state == "SUCCESS" {
										out.pr_checks_passed += 1
									} else if status == "IN_PROGRESS" || status == "QUEUED" || state == "PENDING" {
										out.pr_checks_pend += 1
									}
								}
							}
						}
					}
				}
			}
		}
	}
}

workspace_open_in_editor :: proc(app_name, cwd: string) {
	if len(cwd) == 0 do return
	if len(app_name) > 0 && app_name != "Finder" {
		_, _ = os.process_start(os.Process_Desc{command = {"open", "-a", app_name, cwd}})
	} else {
		_, _ = os.process_start(os.Process_Desc{command = {"open", cwd}})
	}
}

workspace_open_in_finder :: proc(cwd: string) {
	if len(cwd) == 0 do return
	_, _ = os.process_start(os.Process_Desc{command = {"open", cwd}})
}

// ── Automated Workspace & Diri 1.0 Artifact Capture Proofs ─────────────────────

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
