package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// ── Inline context chips (@thread, @project, #PR) & composer # PR picker ─────
//
// Picking a thread, project folder, or PR inserts a compact inline token in the
// composer ("@Fix-auth", "@dirijor", "#123") backed by metadata here. Backspace
// or clicking × removes the token; on send, only tokens still present in the
// prompt expand into a structured <diri-context> block at the end of the prompt.
// Thread references carry the session ID for on-demand `diri_read_session` calls
// instead of dumping transcripts.

CTX_CHIP_CAP     :: 16
CTX_PR_CACHE_TTL :: i64(60)
CTX_PR_LIST_CAP  :: 32
CTX_TAG_OPEN     :: "<diri-context>"
CTX_TAG_CLOSE    :: "</diri-context>"

Context_Chip_Kind :: enum u8 {
	Thread,
	Project,
	PR,
	Issue,
}

Context_Chip :: struct {
	kind:        Context_Chip_Kind,
	token:       string, // heap: "@Fix-auth", "@dirijor", "#123", "!45", "ENG-123"
	label:       string, // heap: human title / folder name
	session_id:  string, // heap: .Thread
	folder_path: string, // heap: .Project
	pr_number:   int,    // .PR / numeric .Issue
	pr_title:    string, // heap: .PR / .Issue title
	pr_branch:   string, // heap: .PR
	pr_url:      string, // heap: .PR / .Issue URL
	pr_state:    Pr_State, // .PR
	forge_kind:  Forge_Link_Kind, // .PR / .Issue source
	ref_host:    string, // heap: "gitlab.com", "linear.app", "acme.atlassian.net"
	ref_scope:   string, // heap: "group/sub/repo", "ENG", "PROJ"
	ref_key:     string, // heap: "123", "ENG-123", "PROJ-45"
	ref_status:  string, // heap: human status ("In Progress", "Merged", etc.)
}

Composer_Context_State :: struct {
	chips: [CTX_CHIP_CAP]Context_Chip,
	n:     int,
	gen:   u64, // bumped on every mutation to invalidate mention_tokens_cached
}

g_ctx_chips: Composer_Context_State

// ── Context chip storage ─────────────────────────────────────────────────────

@(private = "file")
ctx_chip_free :: proc(c: ^Context_Chip) {
	delete(c.token)
	delete(c.label)
	delete(c.session_id)
	delete(c.folder_path)
	delete(c.pr_title)
	delete(c.pr_branch)
	delete(c.pr_url)
	delete(c.ref_host)
	delete(c.ref_scope)
	delete(c.ref_key)
	delete(c.ref_status)
	c^ = {}
}

composer_context_clear :: proc() {
	if g_ctx_chips.n == 0 do return
	for i in 0 ..< g_ctx_chips.n do ctx_chip_free(&g_ctx_chips.chips[i])
	g_ctx_chips.n = 0
	g_ctx_chips.gen += 1
}

composer_context_find_token :: proc(tok: string) -> ^Context_Chip {
	if len(tok) == 0 do return nil
	for i in 0 ..< g_ctx_chips.n {
		if g_ctx_chips.chips[i].token == tok do return &g_ctx_chips.chips[i]
	}
	return nil
}

composer_context_remove_token :: proc(tok: string) -> bool {
	for i in 0 ..< g_ctx_chips.n {
		if g_ctx_chips.chips[i].token == tok {
			ctx_chip_free(&g_ctx_chips.chips[i])
			copy(g_ctx_chips.chips[i:g_ctx_chips.n - 1], g_ctx_chips.chips[i + 1:g_ctx_chips.n])
			g_ctx_chips.chips[g_ctx_chips.n - 1] = {}
			g_ctx_chips.n -= 1
			g_ctx_chips.gen += 1
			return true
		}
	}
	return false
}

// Removes chips whose inline token is no longer present in `text`.
composer_context_prune :: proc(text: string) {
	if g_ctx_chips.n == 0 do return
	i := 0
	for i < g_ctx_chips.n {
		if strings.contains(text, g_ctx_chips.chips[i].token) {
			i += 1
			continue
		}
		ctx_chip_free(&g_ctx_chips.chips[i])
		copy(g_ctx_chips.chips[i:g_ctx_chips.n - 1], g_ctx_chips.chips[i + 1:g_ctx_chips.n])
		g_ctx_chips.chips[g_ctx_chips.n - 1] = {}
		g_ctx_chips.n -= 1
		g_ctx_chips.gen += 1
	}
}

composer_context_add :: proc(chip: Context_Chip) -> bool {
	if len(chip.token) == 0 do return false
	// Replace existing chip with the same token.
	for i in 0 ..< g_ctx_chips.n {
		if g_ctx_chips.chips[i].token == chip.token {
			ctx_chip_free(&g_ctx_chips.chips[i])
			g_ctx_chips.chips[i] = ctx_chip_clone(chip)
			g_ctx_chips.gen += 1
			return true
		}
	}
	if g_ctx_chips.n >= CTX_CHIP_CAP {
		ctx_chip_free(&g_ctx_chips.chips[0])
		copy(g_ctx_chips.chips[:CTX_CHIP_CAP - 1], g_ctx_chips.chips[1:])
		g_ctx_chips.chips[CTX_CHIP_CAP - 1] = {}
		g_ctx_chips.n -= 1
	}
	g_ctx_chips.chips[g_ctx_chips.n] = ctx_chip_clone(chip)
	g_ctx_chips.n += 1
	g_ctx_chips.gen += 1
	return true
}

@(private = "file")
ctx_chip_clone :: proc(c: Context_Chip) -> Context_Chip {
	return Context_Chip{
		kind        = c.kind,
		token       = strings.clone(c.token),
		label       = strings.clone(c.label),
		session_id  = strings.clone(c.session_id),
		folder_path = strings.clone(c.folder_path),
		pr_number   = c.pr_number,
		pr_title    = strings.clone(c.pr_title),
		pr_branch   = strings.clone(c.pr_branch),
		pr_url      = strings.clone(c.pr_url),
		pr_state    = c.pr_state,
		forge_kind  = c.forge_kind,
		ref_host    = strings.clone(c.ref_host),
		ref_scope   = strings.clone(c.ref_scope),
		ref_key     = strings.clone(c.ref_key),
		ref_status  = strings.clone(c.ref_status),
	}
}

// Builds a clean single-token handle like "@Fix-auth-timeout" or "@dirijor".
ctx_make_handle :: proc(raw_name: string, fallback: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 40, context.temp_allocator)
	strings.write_byte(&sb, '@')
	prev_dash := true
	written := 0
	for i := 0; i < len(raw_name) && written < 28; i += 1 {
		b := raw_name[i]
		is_alnum := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
		if is_alnum || b == '_' || b == '.' {
			strings.write_byte(&sb, b)
			prev_dash = false
			written += 1
		} else if !prev_dash && written > 0 {
			strings.write_byte(&sb, '-')
			prev_dash = true
			written += 1
		}
	}
	base := strings.trim_right(strings.to_string(sb), "-._")
	if len(base) <= 1 do base = strings.concatenate({"@", fallback}, context.temp_allocator)
	// Avoid colliding with another already-attached chip that points elsewhere.
	if composer_context_find_token(base) == nil do return strings.clone(base, allocator)
	for suffix in 2 ..= 16 {
		cand := fmt.tprintf("%s-%d", base, suffix)
		if composer_context_find_token(cand) == nil do return strings.clone(cand, allocator)
	}
	return strings.clone(base, allocator)
}

// Registers a Thread chip (reusing its token if this session_id is already attached) and returns its token.
composer_context_attach_thread :: proc(session_id, title: string, allocator := context.temp_allocator) -> string {
	for i in 0 ..< g_ctx_chips.n {
		c := &g_ctx_chips.chips[i]
		if c.kind == .Thread && c.session_id == session_id {
			return strings.clone(c.token, allocator)
		}
	}
	tok := ctx_make_handle(title, "thread", context.temp_allocator)
	composer_context_add(Context_Chip{
		kind       = .Thread,
		token      = tok,
		label      = len(title) > 0 ? title : session_id,
		session_id = session_id,
	})
	return strings.clone(tok, allocator)
}

// Registers a Project folder chip (reusing its token if this path is already attached) and returns its token.
composer_context_attach_project :: proc(name, path: string, allocator := context.temp_allocator) -> string {
	clean := strings.trim_right(path, "/")
	for i in 0 ..< g_ctx_chips.n {
		c := &g_ctx_chips.chips[i]
		if c.kind == .Project && c.folder_path == clean {
			return strings.clone(c.token, allocator)
		}
	}
	lbl := len(name) > 0 ? name : ctx_path_basename(clean)
	tok := ctx_make_handle(lbl, "project", context.temp_allocator)
	composer_context_add(Context_Chip{
		kind        = .Project,
		token       = tok,
		label       = lbl,
		folder_path = clean,
	})
	return strings.clone(tok, allocator)
}

// Registers a PR chip and returns its "#<number>" (or "!<number>" for GitLab MR) token.
composer_context_attach_pr :: proc(number: int, title, branch, url: string, state: Pr_State, allocator := context.temp_allocator) -> string {
	fk := Forge_Link_Kind.GitHub_PR
	host, scope, key := "", "", fmt.tprintf("%d", number)
	tok := fmt.tprintf("#%d", number)
	if len(url) > 0 {
		if ref, rok := forge_parse_url(url, context.temp_allocator); rok && forge_link_is_change_request(ref.kind) {
			fk = ref.kind
			host = ref.host
			scope = ref.scope
			key = ref.key
			tok = ref.display_key
		}
	}
	composer_context_add(Context_Chip{
		kind       = .PR,
		token      = tok,
		label      = tok,
		pr_number  = number,
		pr_title   = title,
		pr_branch  = branch,
		pr_url     = url,
		pr_state   = state,
		forge_kind = fk,
		ref_host   = host,
		ref_scope  = scope,
		ref_key    = key,
	})
	return strings.clone(tok, allocator)
}

// Registers any multi-forge PR/MR or tracker issue reference (GitHub, GitLab, Bitbucket, Linear, Jira)
// and returns its compact inline token ("!123", "#45", "ENG-123", "PROJ-456").
composer_context_attach_link :: proc(
	ref: Forge_Link_Ref,
	title := "",
	status := "",
	branch := "",
	pr_state: Pr_State = .Unknown,
	allocator := context.temp_allocator,
) -> string {
	if ref.kind == .Unknown || len(ref.display_key) == 0 do return ""
	tok := ref.display_key
	is_cr := forge_link_is_change_request(ref.kind)
	composer_context_add(Context_Chip{
		kind       = is_cr ? .PR : .Issue,
		token      = tok,
		label      = tok,
		pr_number  = ref.number,
		pr_title   = title,
		pr_branch  = branch,
		pr_url     = ref.url,
		pr_state   = pr_state,
		forge_kind = ref.kind,
		ref_host   = ref.host,
		ref_scope  = ref.scope,
		ref_key    = ref.key,
		ref_status = status,
	})
	return strings.clone(tok, allocator)
}

@(private = "file")
ctx_path_basename :: proc(p: string) -> string {
	s := strings.trim_right(p, "/")
	if sl := strings.last_index_byte(s, '/'); sl >= 0 && sl + 1 < len(s) do return s[sl + 1:]
	return s
}

@(private = "file")
ctx_short_path :: proc(p: string, allocator := context.temp_allocator) -> string {
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	if len(home) > 0 && strings.has_prefix(p, home) {
		rest := p[len(home):]
		if len(rest) == 0 do return strings.clone("~", allocator)
		if rest[0] == '/' do return strings.concatenate({"~", rest}, allocator)
	}
	return strings.clone(p, allocator)
}

// ── Send-time expansion & bubble stripping ───────────────────────────────────

// Expands any context chips still referenced in `prompt` into a structured trailing block.
composer_context_compose :: proc(prompt: string, allocator := context.temp_allocator) -> string {
	if g_ctx_chips.n == 0 || len(prompt) == 0 do return prompt
	sb := strings.builder_make(allocator)
	matched := 0
	for i in 0 ..< g_ctx_chips.n {
		c := &g_ctx_chips.chips[i]
		if !strings.contains(prompt, c.token) do continue
		if matched == 0 {
			strings.write_string(&sb, prompt)
			strings.write_string(&sb, "\n\n")
			strings.write_string(&sb, CTX_TAG_OPEN)
			strings.write_byte(&sb, '\n')
		}
		matched += 1
		switch c.kind {
		case .Thread:
			fmt.sbprintf(&sb, "- Thread \"%s\" (session_id: %s) — read on demand with diri_read_session(session_id=\"%s\")\n", c.label, c.session_id, c.session_id)
		case .Project:
			fmt.sbprintf(&sb, "- Project \"%s\" (path: %s)\n", c.label, c.folder_path)
		case .PR:
			switch c.forge_kind {
			case .GitLab_MR:
				fmt.sbprintf(&sb, "- GitLab MR !%d", c.pr_number)
			case .Bitbucket_PR:
				fmt.sbprintf(&sb, "- Bitbucket PR #%d", c.pr_number)
			case .GitHub_PR, .Unknown, .GitHub_Issue, .GitLab_Issue, .Linear_Issue, .Jira_Issue:
				fmt.sbprintf(&sb, "- PR #%d", c.pr_number)
			}
			if len(c.pr_title) > 0 do fmt.sbprintf(&sb, " \"%s\"", c.pr_title)
			has_meta := len(c.pr_branch) > 0 || c.pr_state != .Unknown || len(c.ref_status) > 0 || len(c.pr_url) > 0
			if has_meta {
				strings.write_string(&sb, " (")
				first := true
				if len(c.pr_branch) > 0 {
					fmt.sbprintf(&sb, "branch: %s", c.pr_branch)
					first = false
				}
				if c.pr_state != .Unknown {
					if !first do strings.write_string(&sb, ", ")
					fmt.sbprintf(&sb, "state: %s", pr_state_wire(c.pr_state))
					first = false
				} else if len(c.ref_status) > 0 {
					if !first do strings.write_string(&sb, ", ")
					fmt.sbprintf(&sb, "status: %s", c.ref_status)
					first = false
				}
				if len(c.pr_url) > 0 {
					if !first do strings.write_string(&sb, ", ")
					fmt.sbprintf(&sb, "url: %s", c.pr_url)
				}
				strings.write_byte(&sb, ')')
			}
			strings.write_byte(&sb, '\n')
		case .Issue:
			src := forge_link_source_label(c.forge_kind)
			fmt.sbprintf(&sb, "- %s %s", src, c.token)
			if len(c.pr_title) > 0 do fmt.sbprintf(&sb, " \"%s\"", c.pr_title)
			has_meta := len(c.ref_status) > 0 || len(c.pr_url) > 0
			if has_meta {
				strings.write_string(&sb, " (")
				first := true
				if len(c.ref_status) > 0 {
					fmt.sbprintf(&sb, "status: %s", c.ref_status)
					first = false
				}
				if len(c.pr_url) > 0 {
					if !first do strings.write_string(&sb, ", ")
					fmt.sbprintf(&sb, "url: %s", c.pr_url)
				}
				strings.write_byte(&sb, ')')
			}
			strings.write_byte(&sb, '\n')
		}
	}
	if matched == 0 do return prompt
	strings.write_string(&sb, CTX_TAG_CLOSE)
	return strings.to_string(sb)
}

// Splits a trailing `<diri-context>...</diri-context>` block off a sent prompt for clean bubbles.
prompt_split_context :: proc(text: string) -> (body, block: string) {
	trimmed := strings.trim_right(text, " \t\r\n")
	if !strings.has_suffix(trimmed, CTX_TAG_CLOSE) do return text, ""
	open := strings.last_index(trimmed, CTX_TAG_OPEN)
	if open < 0 do return text, ""
	if open > 0 && trimmed[open - 1] != '\n' do return text, ""
	inner := strings.trim_space(trimmed[open + len(CTX_TAG_OPEN):len(trimmed) - len(CTX_TAG_CLOSE)])
	return strings.trim_right(trimmed[:open], " \t\r\n"), inner
}

prompt_strip_context :: proc(text: string) -> string {
	body, _ := prompt_split_context(text)
	return body
}

// ── @ picker: Threads & Projects candidates ──────────────────────────────────

MENTION_THREADS_BARE  :: 3
MENTION_THREADS_QUERY :: 4
MENTION_PROJECTS_BARE :: 3
MENTION_PROJECTS_QUERY :: 4

// Appends matching sessions (excluding current thread) after `count` in `out`.
mention_add_thread_candidates :: proc(app: ^App_State, query: string, out: []Mention_Candidate, count: int) -> int {
	if app == nil || count >= len(out) do return count
	q := strings.trim_space(query)
	cur_tid := app.active_agent >= 0 ? app_active_thread_id(app) : ""

	Hit :: struct {
		id, title, sub: string,
		score:          int,
		updated_at:     i64,
	}
	hits := make([dynamic]Hit, 0, 16, context.temp_allocator)

	if app.client.has_state && len(app.client.state.threads) > 0 {
		for &th in app.client.state.threads {
			if len(th.id) == 0 || th.id == cur_tid || th.archived || th.closed_bg do continue
			if th.kind == .Other do continue
			title := strings.trim_space(th.title)
			if len(title) == 0 do continue
			sub := ctx_path_basename(th.cwd)
			sc := 100
			if len(q) > 0 {
				sc = -1
				if s1, ok := folder_fuzzy(q, title); ok do sc = s1 * 2 + 10
				if len(sub) > 0 {
					if s2, ok := folder_fuzzy(q, sub); ok do sc = max(sc, s2)
				}
				if sc < 0 do continue
			}
			append(&hits, Hit{id = th.id, title = title, sub = sub, score = sc, updated_at = th.updated_at})
		}
	} else if app.agent_count > 0 {
		// Offline / unit-test fallback using app.agents.
		for i in 0 ..< app.agent_count {
			if i == app.active_agent do continue
			a := &app.agents[i]
			if row_kind(a) != .Chat do continue
			id := agent_id(a)
			if len(id) == 0 || id == cur_tid do continue
			title := strings.trim_space(agent_title(a, app.locale))
			if len(title) == 0 do continue
			sub := ""
			if a.group >= 0 && a.group < app.group_count {
				sub = string(app.groups[a.group].name_buf[:app.groups[a.group].name_len])
			}
			sc := 100
			if len(q) > 0 {
				sc = -1
				if s1, ok := folder_fuzzy(q, title); ok do sc = s1 * 2 + 10
				if len(sub) > 0 {
					if s2, ok := folder_fuzzy(q, sub); ok do sc = max(sc, s2)
				}
				if sc < 0 do continue
			}
			append(&hits, Hit{id = id, title = title, sub = sub, score = sc, updated_at = i64(app.agent_count - i)})
		}
	}

	if len(hits) == 0 do return count
	// Sort descending by score, then by updated_at (newest first).
	for i in 1 ..< len(hits) {
		key := hits[i]
		j := i - 1
		for j >= 0 && (hits[j].score < key.score || (hits[j].score == key.score && hits[j].updated_at < key.updated_at)) {
			hits[j + 1] = hits[j]
			j -= 1
		}
		hits[j + 1] = key
	}

	lim := len(q) == 0 ? MENTION_THREADS_BARE : MENTION_THREADS_QUERY
	n := count
	for k in 0 ..< min(len(hits), lim) {
		if n >= len(out) do break
		h := hits[k]
		c := &out[n]
		th: Mention_Thread
		th.id_len = copy(th.id_buf[:], h.id)
		c^ = Mention_Candidate{payload = th, score = h.score}
		c.handle_len = utf8_prefix_len(h.title, len(c.handle_buf))
		copy(c.handle_buf[:c.handle_len], h.title[:c.handle_len])
		c.subtitle_len = utf8_prefix_len(h.sub, len(c.subtitle_buf))
		copy(c.subtitle_buf[:c.subtitle_len], h.sub[:c.subtitle_len])
		n += 1
	}
	return n
}

// Appends matching project folders after `count` in `out`.
mention_add_project_candidates :: proc(app: ^App_State, query: string, out: []Mention_Candidate, count: int) -> int {
	if app == nil || count >= len(out) do return count
	q := strings.trim_space(query)

	Hit :: struct {
		name, path: string,
		score:      int,
	}
	hits := make([dynamic]Hit, 0, 16, context.temp_allocator)

	add_proj :: proc(hits: ^[dynamic]Hit, q, name_in, path_in: string) {
		path := strings.trim_right(strings.trim_space(path_in), "/")
		if len(path) == 0 do return
		for h in hits^ {
			if h.path == path do return
		}
		name := strings.trim_space(name_in)
		if len(name) == 0 do name = ctx_path_basename(path)
		if len(name) == 0 do return
		sc := 100
		if len(q) > 0 {
			sc = -1
			if s1, ok := folder_fuzzy(q, name); ok do sc = s1 * 2 + 10
			if s2, ok := folder_fuzzy(q, path, nil, strings.index_byte(q, '/') >= 0); ok do sc = max(sc, s2)
			if sc < 0 do return
		}
		append(hits, Hit{name = name, path = path, score = sc})
	}

	for gi in 0 ..< app.group_count {
		g := &app.groups[gi]
		add_proj(&hits, q, string(g.name_buf[:g.name_len]), string(g.path_buf[:g.path_len]))
	}
	if app.client.has_state {
		for &sg in app.client.state.groups {
			add_proj(&hits, q, sg.name, sg.path)
		}
	}

	if len(hits) == 0 do return count
	for i in 1 ..< len(hits) {
		key := hits[i]
		j := i - 1
		for j >= 0 && hits[j].score < key.score {
			hits[j + 1] = hits[j]
			j -= 1
		}
		hits[j + 1] = key
	}

	lim := len(q) == 0 ? MENTION_PROJECTS_BARE : MENTION_PROJECTS_QUERY
	n := count
	for k in 0 ..< min(len(hits), lim) {
		if n >= len(out) do break
		h := hits[k]
		c := &out[n]
		c^ = Mention_Candidate{payload = Mention_Project(mention_path_make(h.path)), score = h.score}
		c.handle_len = utf8_prefix_len(h.name, len(c.handle_buf))
		copy(c.handle_buf[:c.handle_len], h.name[:c.handle_len])
		short := ctx_short_path(h.path, context.temp_allocator)
		c.subtitle_len = utf8_prefix_len(short, len(c.subtitle_buf))
		copy(c.subtitle_buf[:c.subtitle_len], short[:c.subtitle_len])
		n += 1
	}
	return n
}

// ── # PR picker (tracked PRs + async off-main-thread `gh pr list`) ───────────

@(private = "file")
pr_query_byte :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '/'
}

// Detects `#query` at the cursor when `#` starts the text or follows whitespace.
pr_query_at_cursor :: proc(text: string, cursor_byte: int) -> (query: string, trigger_start: int, active: bool) {
	pos := clamp(cursor_byte, 0, len(text))
	if pos <= 0 do return "", -1, false
	i := pos
	for i > 0 && pr_query_byte(text[i - 1]) do i -= 1
	if i < 1 || text[i - 1] != '#' do return "", -1, false
	start := i - 1
	if start > 0 && text[start - 1] > ' ' do return "", -1, false
	return text[i:pos], start, true
}

Pr_Picker_Cache :: struct {
	root:       string, // heap
	prs:        [CTX_PR_LIST_CAP]Prt_PR,
	count:      int,
	fetched_at: i64,
}

@(private = "file")
g_pr_cache: Pr_Picker_Cache
@(private = "file")
g_pr_fetch_busy: bool
@(private = "file")
g_pr_fetch_req: string
@(private = "file")
g_pr_fetch_out: ^Pr_Picker_Cache

// Pure parser for `gh pr list --limit 25 --json number,title,url,state,isDraft,headRefName`.
pr_picker_parse_gh_json :: proc(js: string, out: []Prt_PR) -> int {
	if len(js) == 0 || len(out) == 0 do return 0
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return 0
	arr, is_a := val.(json.Array)
	if !is_a do return 0
	n := 0
	for item in arr {
		if n >= len(out) do break
		obj, is_o := item.(json.Object)
		if !is_o do continue
		if p, ok := prt_pr_from_json(obj, false); ok {
			out[n] = p
			n += 1
		}
	}
	return n
}

// Pure parser for `glab mr list --per-page 25 --output json`.
pr_picker_parse_glab_json :: proc(js: string, out: []Prt_PR) -> int {
	if len(js) == 0 || len(out) == 0 do return 0
	val, err := json.parse(transmute([]u8)js, allocator = context.temp_allocator)
	if err != .None do return 0
	arr, is_a := val.(json.Array)
	if !is_a do return 0
	n := 0
	for item in arr {
		if n >= len(out) do break
		obj, is_o := item.(json.Object)
		if !is_o do continue
		iid := json_obj_int(obj, "iid", 0)
		url := json_obj_str(obj, "web_url", "")
		if iid <= 0 || len(url) == 0 do continue
		p := Prt_PR{number = iid}
		ws_set(p.url_buf[:], &p.url_len, url)
		ws_set(p.title_buf[:], &p.title_len, json_obj_str(obj, "title", ""))
		ws_set(p.head_buf[:], &p.head_len, json_obj_str(obj, "source_branch", ""))
		st_raw := strings.to_lower(json_obj_str(obj, "state", ""), context.temp_allocator)
		is_draft := json_obj_bool(obj, "draft", false) || json_obj_bool(obj, "work_in_progress", false)
		switch st_raw {
		case "opened", "open": p.state = is_draft ? .Draft : .Open
		case "merged":         p.state = .Merged
		case "closed":         p.state = .Closed
		case:                  p.state = .Unknown
		}
		out[n] = p
		n += 1
	}
	return n
}

@(private = "file")
pr_picker_fetch_request :: proc(root: string) {
	if g_pr_fetch_busy || len(root) == 0 do return
	g_pr_fetch_busy = true
	g_pr_fetch_req = strings.clone(root, runtime.heap_allocator())
	diri_os_dispatch_async_bg(pr_picker_work, pr_picker_done, nil)
}

@(private = "file")
pr_picker_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	h := runtime.heap_allocator()
	res := new(Pr_Picker_Cache, h)
	res.root = strings.clone(g_pr_fetch_req, h)
	res.fetched_at = diri_now_unix()
	fk := Forge_Kind.Unknown
	if git := workspace_find_bin("git"); len(git) > 0 {
		if orig, ok := ws_run(g_pr_fetch_req, {git, "remote", "get-url", "origin"}); ok {
			if rem, rok := forge_parse_remote(orig, context.temp_allocator); rok do fk = rem.kind
		}
	}
	if fk == .GitLab {
		if glab := workspace_find_bin("glab"); len(glab) > 0 {
			cmd := []string{glab, "mr", "list", "--per-page", "25", "--output", "json"}
			st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = g_pr_fetch_req, command = cmd}, context.temp_allocator)
			if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 0 {
				res.count = pr_picker_parse_glab_json(string(stdout), res.prs[:])
			}
		}
	} else if fk != .Bitbucket {
		if gh := workspace_find_bin("gh"); len(gh) > 0 {
			cmd := []string{gh, "pr", "list", "--limit", "25", "--json", "number,title,url,state,isDraft,headRefName"}
			st, stdout, _, err := proc_exec(os.Process_Desc{working_dir = g_pr_fetch_req, command = cmd}, context.temp_allocator)
			if err == nil && st.exited && st.exit_code == 0 && len(stdout) > 0 {
				res.count = pr_picker_parse_gh_json(string(stdout), res.prs[:])
			}
		}
	}
	g_pr_fetch_out = res
}

@(private = "file")
pr_picker_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	h := runtime.heap_allocator()
	r := g_pr_fetch_out
	g_pr_fetch_out = nil
	g_pr_fetch_busy = false
	delete(g_pr_fetch_req, h)
	g_pr_fetch_req = ""
	if r != nil {
		delete(g_pr_cache.root, h)
		g_pr_cache = r^
		free(r, h)
		st := &g_app.mention_popup
		f := &g_app.composer_field
		if _, _, active := pr_query_at_cursor(field_str(f), field_cursor(f)); active {
			mention_popup_sync(st, field_str(f), field_cursor(f))
		}
	}
	diri_os_request_render()
}

// Collects tracked PRs (from pr_tracking.odin) merged with cached `gh pr list` results for `root`.
pr_picker_collect_prs :: proc(root: string, out: []Prt_PR, trigger_fetch := true) -> int {
	n := 0
	add_unique :: proc(out: []Prt_PR, n: ^int, p: Prt_PR) {
		if p.number <= 0 do return
		for i in 0 ..< n^ {
			if out[i].number == p.number {
				// Prefer entry with more metadata (title / branch).
				if out[i].title_len == 0 && p.title_len > 0 do out[i] = p
				return
			}
		}
		if n^ < len(out) {
			out[n^] = p
			n^ += 1
		}
	}

	// 1. Tracked PRs from pr_tracking.odin (active repo first, then any tracked PRs).
	clean_root := strings.trim_right(root, "/")
	for i in 0 ..< g_prt_count {
		rec := &g_prt[i]
		wt := strings.trim_right(prt_str(rec.wt_buf[:], rec.wt_len), "/")
		same_repo := len(clean_root) > 0 && len(wt) > 0 && (wt == clean_root || strings.has_prefix(wt, clean_root))
		if !same_repo do continue
		for pi in 0 ..< rec.pr_count do add_unique(out, &n, rec.prs[pi])
	}
	// 2. Cached `gh pr list` results for this repo.
	if len(clean_root) > 0 {
		if g_pr_cache.root == clean_root {
			for i in 0 ..< g_pr_cache.count do add_unique(out, &n, g_pr_cache.prs[i])
			if trigger_fetch && diri_now_unix() - g_pr_cache.fetched_at > CTX_PR_CACHE_TTL {
				pr_picker_fetch_request(clean_root)
			}
		} else if trigger_fetch {
			pr_picker_fetch_request(clean_root)
		}
	}
	// 3. Fallback: any remaining tracked PRs if nothing matched the active repo yet.
	if n == 0 {
		for i in 0 ..< g_prt_count {
			rec := &g_prt[i]
			for pi in 0 ..< rec.pr_count do add_unique(out, &n, rec.prs[pi])
		}
	}
	return n
}

@(private = "file")
pr_is_digits :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' do return false
	}
	return true
}

// Ranks `prs` against `query` (digits match PR number; words match title/branch) into `out`.
pr_picker_build_candidates :: proc(prs: []Prt_PR, query: string, out: []Mention_Candidate) -> int {
	if len(prs) == 0 || len(out) == 0 do return 0
	q := strings.trim_space(query)
	digits := pr_is_digits(q)
	q_num := 0
	if digits {
		if v, ok := strconv.parse_int(q); ok do q_num = v
	}

	Hit :: struct {
		idx, score: int,
		active:     bool,
	}
	hits := make([dynamic]Hit, 0, len(prs), context.temp_allocator)
	for &p, i in prs {
		title := string(p.title_buf[:p.title_len])
		branch := string(p.head_buf[:p.head_len])
		num_s := fmt.tprintf("%d", p.number)
		active := prt_pr_is_active(&p)
		sc := active ? 200 : 100
		if len(q) > 0 {
			sc = -1
			if digits {
				if p.number == q_num {
					sc = 1000
				} else if strings.has_prefix(num_s, q) {
					sc = 800
				} else if strings.contains(num_s, q) {
					sc = 600
				}
			}
			if s1, ok := folder_fuzzy(q, title); ok do sc = max(sc, 200 + s1 * 2)
			if len(branch) > 0 {
				if s2, ok := folder_fuzzy(q, branch); ok do sc = max(sc, 150 + s2)
			}
			if sc < 0 do continue
			if active do sc += 20
		}
		append(&hits, Hit{idx = i, score = sc, active = active})
	}
	if len(hits) == 0 do return 0
	for i in 1 ..< len(hits) {
		key := hits[i]
		j := i - 1
		for j >= 0 && hits[j].score < key.score {
			hits[j + 1] = hits[j]
			j -= 1
		}
		hits[j + 1] = key
	}

	n := min(len(hits), len(out))
	for k in 0 ..< n {
		p := &prs[hits[k].idx]
		c := &out[k]
		pr := Mention_PR{number = p.number, state = p.state}
		pr.branch_len = copy(pr.branch_buf[:], string(p.head_buf[:p.head_len]))
		pr.url_len = copy(pr.url_buf[:], prt_pr_url(p))
		c^ = Mention_Candidate{payload = pr, score = hits[k].score}
		h := strings.contains(prt_pr_url(p), "/-/merge_requests/") ? fmt.tprintf("!%d", p.number) : fmt.tprintf("#%d", p.number)
		c.handle_len = min(len(h), len(c.handle_buf))
		copy(c.handle_buf[:c.handle_len], h[:c.handle_len])
		title := string(p.title_buf[:p.title_len])
		c.subtitle_len = utf8_prefix_len(title, len(c.subtitle_buf))
		copy(c.subtitle_buf[:c.subtitle_len], title[:c.subtitle_len])
	}
	return n
}

// Opens, updates or closes the popup for a `#` PR query. False = not a `#` query.
pr_picker_popup_sync :: proc(st: ^Mention_Popup_State, text: string, cursor_byte: int) -> bool {
	q, trig, active := pr_query_at_cursor(text, cursor_byte)
	if !active do return false
	prs: [CTX_PR_LIST_CAP]Prt_PR
	root := mention_project_root()
	if th := app_active_store_thread(&g_app); th != nil && len(th.cwd) > 0 do root = th.cwd
	pn := pr_picker_collect_prs(root, prs[:], true)
	cnt := pr_picker_build_candidates(prs[:pn], q, st.candidates[:MAX_MENTION_CANDIDATES])
	if cnt == 0 {
		mention_popup_close(st)
		return true
	}
	if !st.open || string(st.query_buf[:st.query_len]) != q || st.trigger_start != trig {
		st.selected = 0
		st.scroll_y = 0
		st.ensure_visible = true
		st.key_nav = false
	}
	st.open = true
	st.trigger_start = trig
	st.trigger_end = clamp(cursor_byte, trig, len(text))
	qn := min(len(q), len(st.query_buf))
	if qn > 0 do copy(st.query_buf[:qn], q[:qn])
	st.query_len = qn
	st.candidate_count = cnt
	st.selected = clamp(st.selected, 0, cnt - 1)
	st.open_sp = spring_init(1.0)
	return true
}

// Injects PRs into the picker cache (for deterministic tests without spawning `gh`).
pr_picker_test_set_cache :: proc(root: string, prs: []Prt_PR) {
	h := runtime.heap_allocator()
	delete(g_pr_cache.root, h)
	g_pr_cache = {}
	g_pr_cache.root = strings.clone(strings.trim_right(root, "/"), h)
	g_pr_cache.count = min(len(prs), CTX_PR_LIST_CAP)
	for i in 0 ..< g_pr_cache.count do g_pr_cache.prs[i] = prs[i]
	g_pr_cache.fetched_at = diri_now_unix()
}

pr_picker_test_clear_cache :: proc() {
	h := runtime.heap_allocator()
	delete(g_pr_cache.root, h)
	g_pr_cache = {}
}
