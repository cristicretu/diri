package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

// ═════════════════════════════════════════════════════════════════════════════
// iMESSAGE-STYLE MULTI-AGENT @MENTION & PARENT-CHILD THREADING ENGINE
// - Live alias matching against `model_catalog_slice()` (@Claude, @Opus,
//   @Sonnet, @Codex, @Astra, @Sol, @Gemini, @Neon, @Carbon, etc.)
// - Composer `@` autocomplete popup state, scoring, keyboard navigation &
//   official brand SVG logo rendering
// - Structured cross-agent reply metadata (`Message_Mention_Info`)
// - Metal renderer helpers:
//     * Inline @mention pills (mention_tokens.odin)
//     * Compact reply-preview quote bar (`Replying to @Claude: ...`)
//     * Indented child-session sidebar tree elbow indicator
// ═════════════════════════════════════════════════════════════════════════════

MAX_MENTION_CANDIDATES :: 16
MENTION_POPUP_MAX      :: 64 // rows the popup can hold: @/# pickers use up to 16, commands all

Mention_Candidate_Kind :: enum u8 {
	Family, // agents this chat sent: picking one writes to it (family_line.odin)
	Agent,
	Thread,
	Project,
	File,
	PR,
	Command,
	Skill,
}

Parsed_Mention :: struct {
	start:     int,        // Byte offset of '@' in source string
	end:       int,        // Exclusive byte offset after mention token
	raw_token: string,     // Slice into source string, e.g. "@Astra"
	handle:    string,     // Slice without leading '@', e.g. "Astra"
	model:     Model_Spec, // Resolved live catalog entry
}

Mention_Text_Run :: struct {
	text:       string,
	is_mention: bool,
	model:      Model_Spec,
}

// A row of the composer's picker. The payload is what it is and what picking it needs.
Mention_Candidate :: struct {
	handle_buf:   [128]u8, // "@Opus", a session's title, "#42", "/plugin:skill"; a file shows its path instead
	handle_len:   int,
	subtitle_buf: [128]u8,
	subtitle_len: int,
	score:        int,
	payload:      Mention_Payload,
}

Mention_Payload :: union #no_nil {
	Mention_Agent,
	Mention_Thread,
	Mention_Project,
	Mention_File,
	Mention_PR,
	Mention_Command,
	Mention_Skill,
}

Mention_Agent :: struct {
	model: Model_Spec,
}

Mention_Thread :: struct {
	id_buf: [64]u8,
	id_len: int,
	family: bool, // an agent this chat sent
}

Mention_Path :: struct {
	path_buf: [240]u8,
	path_len: int,
}

Mention_Project :: distinct Mention_Path
Mention_File :: distinct Mention_Path

Mention_PR :: struct {
	number:     int,
	branch_buf: [96]u8,
	branch_len: int,
	url_buf:    [256]u8,
	url_len:    int,
	state:      Pr_State,
}

Mention_Command :: struct {} // an agent's command or skill (slash_menu.odin)
Mention_Skill   :: distinct Mention_Path // local SKILL.md expanded inline on selection (skill_expand.odin)

Mention_Popup_State :: struct {
	open:            bool,
	trigger_start:   int,
	trigger_end:     int,
	query_buf:       [128]u8,
	query_len:       int,
	candidates:      [MENTION_POPUP_MAX]Mention_Candidate,
	candidate_count: int,
	selected:        int,
	hover:           Fluid_Hover,
	open_sp:         Spring,
	item_rects:      [MENTION_POPUP_MAX]Rect,
	popup_rect:      Rect,
	last_mx:         f32,
	last_my:         f32,
	scroll_y:        f32,
	scroll_max:      f32,
	ensure_visible:  bool,
	key_nav:         bool,
}

Message_Mention_Info :: struct {
	sender_model_id:  string, // e.g. "claude-opus-5-5" or "user"
	target_model_id:  string, // e.g. "gpt-6.2-astra"
	reply_to_sender:  string, // e.g. "@Claude" or "@Opus"
	reply_to_preview: string, // Compact single-line snippet of the prompt/reply quoted
	child_thread_id:  string, // Spawned/linked child session ID (clickable!)
	parent_thread_id: string, // Owning parent session ID
	is_cross_agent:   bool,
	// Group chat (group_chat.odin): a tagged agent's reply block is posted when the agent starts,
	// so its place in the timeline is fixed by start time. pending until the agent's turn ends.
	pending:          bool,
	failed:           bool,
	// A reply from a session an agent opened or tagged: the parent's agent has not read it yet and
	// gets it with its next turn (group_relay_prompt, group_chat.odin).
	relay:            bool,
	// For the parent's agent only, never drawn in the chat: what a session it opened (not tagged)
	// reported, replied or asked. Only tagged agents speak in the person's timeline (group_chat.odin).
	agent_only:       bool,
	// Between the person, or the parent's agent, and one session (family_daemon.odin): in the parent's
	// chat, words for `child_thread_id` and the block they are answered in; in the session's own chat
	// (no child_thread_id), words of its parent's agent.
	direct:           bool,
	// The agent of the chat it stands in has this reply, whichever way it came (group_relay_taken,
	// group_apply_main_sync): it is never sent it twice.
	taken:            bool,
	error_text:       string,
}

Sidebar_Tree_Entry :: struct {
	thread_idx:     int,
	depth:          int,  // 0 = root session, 1+ = indented child session
	is_last_child:  bool, // Controls '└─' vs '├─' elbow connector
	parent_idx:     int,  // -1 for roots
}

// ── Handle & Alias Resolution against live `model_catalog_slice()` ───────────

mention_candidate_handle :: proc(c: ^Mention_Candidate) -> string {
	return string(c.handle_buf[:c.handle_len])
}

mention_candidate_subtitle :: proc(c: ^Mention_Candidate) -> string {
	return string(c.subtitle_buf[:c.subtitle_len])
}

mention_candidate_kind :: proc(c: ^Mention_Candidate) -> Mention_Candidate_Kind {
	switch p in c.payload {
	case Mention_Agent:   return .Agent
	case Mention_Thread:  return p.family ? .Family : .Thread
	case Mention_Project: return .Project
	case Mention_File:    return .File
	case Mention_PR:      return .PR
	case Mention_Command: return .Command
	case Mention_Skill:   return .Skill
	}
	return .Agent
}

mention_provider_display :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "Claude"
	case .Codex:  return "Codex"
	case .Gemini: return "Gemini"
	case .Grok:   return "Grok Build"
	case .Acp:    return "Agent"
	}
	return "Agent"
}

// Returns a crisp iMessage-style handle (always starting with '@') for any catalog Model_Spec.
mention_canonical_handle :: proc(spec: Model_Spec, allocator := context.temp_allocator) -> string {
	low_id := strings.to_lower(spec.id, context.temp_allocator)
	low_lbl := strings.to_lower(spec.label, context.temp_allocator)

	switch spec.provider {
	case .Claude:
		if strings.contains(low_id, "opus") || strings.contains(low_lbl, "opus") do return strings.clone("@Opus", allocator)
		if strings.contains(low_id, "sonnet") || strings.contains(low_lbl, "sonnet") do return strings.clone("@Sonnet", allocator)
		if strings.contains(low_id, "fable") || strings.contains(low_lbl, "fable") do return strings.clone("@Fable", allocator)
		if strings.contains(low_id, "haiku") || strings.contains(low_lbl, "haiku") do return strings.clone("@Haiku", allocator)
		return strings.clone("@Claude", allocator)
	case .Codex:
		if strings.contains(low_id, "astra") || strings.contains(low_lbl, "astra") do return strings.clone("@Astra", allocator)
		if strings.contains(low_id, "sol") || strings.contains(low_lbl, "sol") do return strings.clone("@Sol", allocator)
		if strings.contains(low_id, "terra") || strings.contains(low_lbl, "terra") do return strings.clone("@Terra", allocator)
		if strings.contains(low_id, "codex") || strings.contains(low_lbl, "codex") do return strings.clone("@Codex", allocator)
		return strings.clone("@Codex", allocator)
	case .Gemini:
		if strings.contains(low_id, "neon") || strings.contains(low_lbl, "neon") do return strings.clone("@Neon", allocator)
		if strings.contains(low_id, "carbon") || strings.contains(low_lbl, "carbon") do return strings.clone("@Carbon", allocator)
		if strings.contains(low_id, "hydrogen") || strings.contains(low_lbl, "hydrogen") do return strings.clone("@Hydrogen", allocator)
		return strings.clone("@Gemini", allocator)
	case .Grok:
		if strings.contains(low_id, "composer") || strings.contains(low_lbl, "composer") do return strings.clone("@Composer", allocator)
		return strings.clone("@Grok", allocator)
	case .Acp: // falls through to the agent's own name below
	}
	if len(spec.short) > 0 {
		clean := strings.trim_space(spec.short)
		// Replace spaces with hyphens for single-token @mention handles
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		strings.write_byte(&sb, '@')
		for i := 0; i < len(clean); i += 1 {
			strings.write_byte(&sb, clean[i] == ' ' ? '-' : clean[i])
		}
		return strings.to_string(sb)
	}
	return strings.clone("@Agent", allocator)
}

@(private = "file")
g_mention_cat_mu: sync.Mutex

// Thread-safe wrapper around `model_catalog_slice()` so concurrent `@(test)` threads
// never observe a half-initialized `g_model_catalog`.
@(private = "file")
mention_catalog_slice :: proc() -> []Model_Spec {
	sync.mutex_lock(&g_mention_cat_mu)
	defer sync.mutex_unlock(&g_mention_cat_mu)
	return model_catalog_slice()
}

// Finds the first model in `cat` belonging to `prov`, optionally containing `needle` in id/label/short.
@(private = "file")
mention_find_in_catalog :: proc(cat: []Model_Spec, prov: Agent_Provider, needle: string = "") -> (spec: Model_Spec, found: bool) {
	if len(needle) > 0 {
		for m in cat {
			if m.provider != prov do continue
			if contains_ci(m.id, needle) || contains_ci(m.label, needle) || contains_ci(m.short, needle) {
				return m, true
			}
		}
	}
	for m in cat {
		if m.provider == prov {
			return m, true
		}
	}
	return {}, false
}

// Returns true when this model + effort tier is already a fast UI executor
// (used to set DIRI_CUA_FAST_WORKER=1 so fast workers execute directly and never re-delegate).
model_is_fast_executor :: proc(model_id: string, effort: Effort_Level = .Default) -> bool {
	if effort == .Low do return true
	low := strings.to_lower(strings.trim_space(model_id), context.temp_allocator)
	if len(low) == 0 do return false
	return strings.contains(low, "haiku") ||
		strings.contains(low, "flash") ||
		strings.contains(low, "-mini") ||
		strings.contains(low, "luna") ||
		strings.has_suffix(low, "-low")
}

// Picks the fastest authenticated model available in `cat` and clamps it to Low effort.
mention_find_fast_in_catalog :: proc(cat: []Model_Spec) -> (spec: Model_Spec, found: bool) {
	candidates := [4]struct{ prov: Agent_Provider, needle: string }{
		{.Claude, "haiku"},
		{.Gemini, "flash"},
		{.Codex, "mini"},
		{.Codex, "luna"},
	}
	for c in candidates {
		for m in cat {
			if m.provider != c.prov do continue
			if contains_ci(m.id, c.needle) || contains_ci(m.label, c.needle) || contains_ci(m.short, c.needle) {
				out := m
				out.effort = effort_clamp(out, .Low)
				return out, true
			}
		}
	}
	if m, ok := mention_find_in_catalog(cat, .Claude, "sonnet"); ok {
		out := m
		out.effort = effort_clamp(out, .Low)
		return out, true
	}
	if len(cat) > 0 {
		out := cat[0]
		out.effort = effort_clamp(out, .Low)
		return out, true
	}
	return {}, false
}

// Resolves a mention query (`@Opus`, `codex`, `@neon`, `@Fast`, `gpt-6.2-astra`, `@claude`, etc.)
// against the live `model_catalog_slice()`.
mention_resolve_model :: proc(raw_query: string) -> (spec: Model_Spec, ok: bool) {
	q := strings.trim_space(raw_query)
	if strings.has_prefix(q, "@") {
		q = q[1:]
	}
	q = strings.trim_space(q)
	if len(q) == 0 do return {}, false

	if id, known := acp_model_resolve(q); known do return model_spec_by_id(id), true // "opencode/some-model"
	low := strings.to_lower(q, context.temp_allocator)
	if p, is_def := model_cli_default_provider(low); is_def do return model_cli_default_spec(p), true

	cat := mention_catalog_slice()
	if len(cat) == 0 do return {}, false

	// 1. Exact ID, label, or short match (case-insensitive)
	for m in cat {
		if strings.to_lower(m.id, context.temp_allocator) == low ||
		   strings.to_lower(m.label, context.temp_allocator) == low ||
		   strings.to_lower(m.short, context.temp_allocator) == low {
			return m, true
		}
	}

	// 2. Canonical well-known agent & model family aliases
	switch low {
	case "fast", "quick", "flash", "cua-fast":
		return mention_find_fast_in_catalog(cat)
	case "claude", "anthropic", "claude-code":
		if dm := agent_defaults_model(.Claude); len(dm) > 0 do return model_spec_by_id(dm), true
		return mention_find_in_catalog(cat, .Claude)
	case "opus":
		return mention_find_in_catalog(cat, .Claude, "opus")
	case "sonnet":
		return mention_find_in_catalog(cat, .Claude, "sonnet")
	case "haiku":
		return mention_find_in_catalog(cat, .Claude, "haiku")
	case "fable":
		return mention_find_in_catalog(cat, .Claude, "fable")
	case "codex", "gpt", "openai":
		if dm := agent_defaults_model(.Codex); len(dm) > 0 do return model_spec_by_id(dm), true
		return mention_find_in_catalog(cat, .Codex)
	case "astra":
		return mention_find_in_catalog(cat, .Codex, "astra")
	case "sol":
		return mention_find_in_catalog(cat, .Codex, "sol")
	case "terra":
		return mention_find_in_catalog(cat, .Codex, "terra")
	case "gemini", "agy", "antigravity", "google":
		if dm := agent_defaults_model(.Gemini); len(dm) > 0 do return model_spec_by_id(dm), true
		return mention_find_in_catalog(cat, .Gemini)
	case "neon":
		return mention_find_in_catalog(cat, .Gemini, "neon")
	case "carbon":
		return mention_find_in_catalog(cat, .Gemini, "carbon")
	case "hydrogen":
		return mention_find_in_catalog(cat, .Gemini, "hydrogen")
	}

	// 3. Exact canonical handle match (without '@')
	for m in cat {
		h := mention_canonical_handle(m, context.temp_allocator)
		if len(h) > 1 && strings.to_lower(h[1:], context.temp_allocator) == low {
			return m, true
		}
	}

	// 4. Prefix or substring match for >= 3-char queries (supports dynamically loaded models!)
	if len(low) >= 3 {
		for m in cat {
			id_l := strings.to_lower(m.id, context.temp_allocator)
			sh_l := strings.to_lower(m.short, context.temp_allocator)
			if strings.has_prefix(id_l, low) || strings.has_prefix(sh_l, low) {
				return m, true
			}
		}
		for m in cat {
			if contains_ci(m.id, low) || contains_ci(m.label, low) || contains_ci(m.short, low) {
				return m, true
			}
		}
	}

	return {}, false
}

// ── Mention Parsing (Prompts + Agent Replies, Code-Safe & Email-Safe!) ───────

@(private = "file")
is_mention_boundary_before :: proc(b: u8) -> bool {
	if b <= ' ' do return true
	switch b {
	case '(', '[', '{', '"', '\'', ':', ',', ';', '!', '?', '>', '/':
		return true
	}
	return false
}

@(private = "file")
is_mention_token_byte :: proc(b: u8) -> bool {
	if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') {
		return true
	}
	return b == '-' || b == '_' || b == '.'
}

// Parses all valid `@ModelName` / `@agent` mentions in `text`.
// Strictly skips fenced code blocks (```), inline code (`...`), and email addresses (user@host).
// Returned slice tokens reference `text` directly; caller frees the `[dynamic]Parsed_Mention`.
mention_parse_all :: proc(text: string, allocator := context.allocator) -> [dynamic]Parsed_Mention {
	out := make([dynamic]Parsed_Mention, 0, 8, allocator)
	n := len(text)
	in_fence := false
	in_code := false
	i := 0

	for i < n {
		// Toggle fenced code block at line start
		if !in_code && (i == 0 || text[i - 1] == '\n') && strings.has_prefix(text[i:], "```") {
			in_fence = !in_fence
			i += 3
			continue
		}
		if in_fence {
			i += 1
			continue
		}
		if text[i] == '`' {
			in_code = !in_code
			i += 1
			continue
		}
		if in_code {
			i += 1
			continue
		}

		if text[i] == '@' {
			// Guard against emails (`foo@claude.ai`) and mid-word '@'
			if i > 0 && !is_mention_boundary_before(text[i - 1]) {
				i += 1
				continue
			}
			j := i + 1
			for j < n && is_mention_token_byte(text[j]) {
				j += 1
			}
			// Trim trailing punctuation like `@Claude.` or `@Codex:` or `@Neon,`
			for j > i + 1 && (text[j - 1] == '.' || text[j - 1] == '-' || text[j - 1] == '_') {
				j -= 1
			}
			if j > i + 1 {
				handle := text[i + 1:j]
				if spec, matched := mention_resolve_model(handle); matched {
					append(&out, Parsed_Mention{
						start     = i,
						end       = j,
						raw_token = text[i:j],
						handle    = handle,
						model     = spec,
					})
					i = j
					continue
				}
			}
		}
		i += 1
	}
	return out
}

// Extracts deduplicated target models mentioned in `text` (in order of first appearance).
mention_extract_targets :: proc(text: string, allocator := context.allocator) -> [dynamic]Model_Spec {
	targets := make([dynamic]Model_Spec, 0, 4, allocator)
	parsed := mention_parse_all(text, context.temp_allocator)
	for pm in parsed {
		dup := false
		for existing in targets {
			if existing.id == pm.model.id {
				dup = true
				break
			}
		}
		if !dup {
			append(&targets, pm.model)
		}
	}
	return targets
}

// Splits `text` into alternating plain-text and inline `@Mention` runs for direct Metal rendering.
mention_split_inline_runs :: proc(text: string, allocator := context.allocator) -> [dynamic]Mention_Text_Run {
	runs := make([dynamic]Mention_Text_Run, 0, 8, allocator)
	if len(text) == 0 do return runs

	mentions := mention_parse_all(text, context.temp_allocator)
	if len(mentions) == 0 {
		append(&runs, Mention_Text_Run{text = text, is_mention = false})
		return runs
	}

	pos := 0
	for m in mentions {
		if m.start > pos {
			append(&runs, Mention_Text_Run{text = text[pos:m.start], is_mention = false})
		}
		append(&runs, Mention_Text_Run{text = m.raw_token, is_mention = true, model = m.model})
		pos = m.end
	}
	if pos < len(text) {
		append(&runs, Mention_Text_Run{text = text[pos:], is_mention = false})
	}
	return runs
}

// ── Composer `@` Autocomplete State & Matcher ────────────────────────────────

// Detects whether the cursor at `cursor_byte` is currently typing an `@mention` query.
// Returns the query string (without '@'), the byte offset of '@', and `active = true`.
mention_query_at_cursor :: proc(text: string, cursor_byte: int) -> (query: string, trigger_start: int, active: bool) {
	pos := clamp(cursor_byte, 0, len(text))
	if pos <= 0 do return "", -1, false

	// Scan backwards until whitespace, newline, or '@'
	i := pos - 1
	for i >= 0 {
		b := text[i]
		if b == '@' {
			if i > 0 && !is_mention_boundary_before(text[i - 1]) && !quote_tok_at(text, i - 4) {
				return "", -1, false
			}
			q := text[i + 1:pos]
			// Reject queries containing spaces or invalid control bytes
			for k := 0; k < len(q); k += 1 {
				if !is_mention_token_byte(q[k]) && q[k] != '/' {
					return "", -1, false
				}
			}
			return q, i, true
		}
		if b <= ' ' || (!is_mention_token_byte(b) && b != '/') {
			return "", -1, false
		}
		i -= 1
	}
	return "", -1, false
}

@(private = "file")
mention_fill_candidate :: proc(dst: ^Mention_Candidate, spec: Model_Spec, handle: string, score: int) {
	dst^ = Mention_Candidate{payload = Mention_Agent{model = spec}, score = score}
	hn := min(len(handle), len(dst.handle_buf))
	copy(dst.handle_buf[:hn], handle[:hn])
	dst.handle_len = hn

	sn := min(len(spec.label), len(dst.subtitle_buf))
	copy(dst.subtitle_buf[:sn], spec.label[:sn])
	dst.subtitle_len = sn
}

@(private = "file")
mention_ascii_eq_ci :: #force_inline proc(s, q_low: string) -> bool {
	if len(s) != len(q_low) do return false
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 'A' && c <= 'Z' do c += 32
		if c != q_low[i] do return false
	}
	return true
}

@(private = "file")
mention_ascii_has_prefix_ci :: #force_inline proc(s, q_low: string) -> bool {
	if len(s) < len(q_low) do return false
	for i in 0 ..< len(q_low) {
		c := s[i]
		if c >= 'A' && c <= 'Z' do c += 32
		if c != q_low[i] do return false
	}
	return true
}

@(private = "file")
mention_score_match :: proc(query_low, handle_no_at, id, label, prov: string) -> int {
	if len(query_low) == 0 do return 100
	if mention_ascii_eq_ci(handle_no_at, query_low) || mention_ascii_eq_ci(prov, query_low) || mention_ascii_eq_ci(id, query_low) do return 500
	if mention_ascii_has_prefix_ci(handle_no_at, query_low) do return 400 - len(handle_no_at)
	if mention_ascii_has_prefix_ci(prov, query_low) do return 350 - len(handle_no_at)
	if mention_ascii_has_prefix_ci(id, query_low) do return 300 - len(id)
	if contains_ci(handle_no_at, query_low) do return 250
	if contains_ci(label, query_low) || contains_ci(id, query_low) do return 200
	if contains_ci(prov, query_low) do return 150
	if s, ok := folder_fuzzy(query_low, handle_no_at); ok do return 100 + min(s, 45)
	if s, ok := folder_fuzzy(query_low, label); ok do return 80 + min(s, 45)
	if s, ok := folder_fuzzy(query_low, id); ok do return 70 + min(s, 45)
	return 0
}

// Populates `out` with ranked `@mention` autocomplete candidates from live `model_catalog_slice()`.
mention_build_candidates :: proc(query: string, out: []Mention_Candidate) -> int {
	if len(out) == 0 do return 0
	cat := mention_catalog_slice()
	q_clean := strings.trim_space(query)
	if strings.has_prefix(q_clean, "@") do q_clean = q_clean[1:]
	q_low := strings.to_lower(q_clean, context.temp_allocator)

	tmp := make([]Mention_Candidate, len(cat) + 3, context.temp_allocator) // and the three below
	count := 0

	// Add provider-level quick handles (@Claude, @Codex, @Gemini) first when they match cleanly
	Quick_Provider :: struct {
		prov:   Agent_Provider,
		handle: string,
	}
	quick := [3]Quick_Provider{
		{.Claude, "@Claude"},
		{.Codex, "@Codex"},
		{.Gemini, "@Gemini"},
	}
	for qp in quick {
		if spec, found := mention_find_in_catalog(cat, qp.prov); found {
			sc := mention_score_match(q_low, qp.handle[1:], spec.id, spec.label, mention_provider_display(qp.prov))
			if len(q_low) == 0 {
				sc += 40 // Keep @Claude / @Codex / @Gemini right at the top when user types bare '@'
			} else if strings.to_lower(qp.handle[1:], context.temp_allocator) == q_low {
				sc += 60
			}
			if sc > 0 && count < len(tmp) {
				mention_fill_candidate(&tmp[count], spec, qp.handle, sc)
				count += 1
			}
		}
	}

	// Add individual catalog models with their canonical @Handles (deduplicating identical handles)
	for m in cat {
		if m.more && len(q_low) == 0 do continue // found by name
		h := mention_canonical_handle(m, context.temp_allocator)
		dup := false
		for k in 0 ..< count {
			if ag, ok := tmp[k].payload.(Mention_Agent); ok && mention_candidate_handle(&tmp[k]) == h && ag.model.id == m.id {
				dup = true
				break
			}
		}
		if dup do continue

		// If handle already exists for another model (e.g. two Haiku versions), fall back to compact short name
		handle_taken := false
		for k in 0 ..< count {
			if mention_candidate_handle(&tmp[k]) == h {
				handle_taken = true
				break
			}
		}
		eff_h := h
		if handle_taken {
			eff_h = fmt.tprintf("@%s", m.id)
		}

		sc := mention_score_match(q_low, eff_h[1:], m.id, m.label, mention_provider_display(m.provider))
		if sc > 0 && count < len(tmp) {
			mention_fill_candidate(&tmp[count], m, eff_h, sc)
			count += 1
		}
	}

	// Stable insertion sort descending by score
	for i in 1 ..< count {
		key := tmp[i]
		j := i - 1
		for j >= 0 && tmp[j].score < key.score {
			tmp[j + 1] = tmp[j]
			j -= 1
		}
		tmp[j + 1] = key
	}

	n := min(count, len(out))
	for i in 0 ..< n {
		out[i] = tmp[i]
	}
	return n
}

mention_popup_close :: proc(st: ^Mention_Popup_State) {
	st.open = false
	st.candidate_count = 0
	st.selected = 0
	st.open_sp.target = 0.0
	st.hover = {}
	st.scroll_y = 0
	st.scroll_max = 0
	st.ensure_visible = false
	st.key_nav = false
}

mention_popup_sync :: proc(st: ^Mention_Popup_State, text: string, cursor_byte: int) {
	if slash_popup_sync(st, text, cursor_byte) do return // "/" starting a word: the agent's commands (slash_menu.odin)
	if skill_popup_sync(st, text, cursor_byte) do return // ":" starting a word: local skills expanded inline (skill_expand.odin)
	if pr_picker_popup_sync(st, text, cursor_byte) do return // "#" starting a word: project PRs (composer_context.odin)
	q, trig, active := mention_query_at_cursor(text, cursor_byte)
	if !active {
		mention_popup_close(st)
		return
	}
	agents_all: [MAX_MENTION_CANDIDATES]Mention_Candidate
	n_agents := mention_build_candidates(q, agents_all[:])
	others: [MAX_MENTION_CANDIDATES]Mention_Candidate
	n_other := 0
	n_other = mention_add_thread_candidates(&g_app, q, others[:], n_other)
	n_other = mention_add_project_candidates(&g_app, q, others[:], n_other)
	n_other = mention_add_file_candidates(q, mention_project_root(), others[:], n_other) // mention_picker.odin
	keep_agents := n_other > 0 ? min(n_agents, MENTION_AGENTS_WITH_FILES) : n_agents
	cnt := 0
	if st == &g_app.mention_popup && len(strings.trim_space(text[:trig])) == 0 do cnt = mention_add_family_candidates(&g_app, q, st.candidates[:], 0) // family_line.odin
	family := cnt
	for i in 0 ..< keep_agents {
		if cnt >= MAX_MENTION_CANDIDATES do break
		st.candidates[cnt] = agents_all[i]
		cnt += 1
	}
	for i in 0 ..< n_other {
		if cnt >= MAX_MENTION_CANDIDATES do break
		if mention_in_family(st.candidates[:family], &others[i]) do continue
		st.candidates[cnt] = others[i]
		cnt += 1
	}
	if cnt == 0 {
		mention_popup_close(st)
		return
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
}

// Replaces `[trigger_start:trigger_end]` in `text` with `handle + " "`.
mention_apply_completion_str :: proc(
	text: string,
	trigger_start, trigger_end: int,
	handle: string,
	allocator := context.allocator,
) -> string {
	s0 := clamp(trigger_start, 0, len(text))
	s1 := clamp(trigger_end, s0, len(text))

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, text[:s0])
	if !strings.has_prefix(handle, "@") && !strings.has_prefix(handle, "#") {
		strings.write_byte(&sb, '@')
	}
	strings.write_string(&sb, handle)
	// Add a trailing space unless the suffix already begins with whitespace
	if s1 >= len(text) || text[s1] > ' ' {
		strings.write_byte(&sb, ' ')
	}
	strings.write_string(&sb, text[s1:])
	return strings.to_string(sb)
}

// Applies the selected (or explicit `candidate_idx`) mention candidate directly into a `Text_Field`.
mention_apply_completion :: proc(f: ^Text_Field, st: ^Mention_Popup_State, candidate_idx: int = -1) -> bool {
	if f == nil || st == nil || !st.open || st.candidate_count <= 0 do return false
	idx := candidate_idx >= 0 ? candidate_idx : st.selected
	if idx < 0 || idx >= st.candidate_count do return false

	c := &st.candidates[idx]
	handle := mention_candidate_handle(c)
	switch &p in c.payload {
	case Mention_Command:
		return slash_apply_completion(f, st, idx) // slash_menu.odin
	case Mention_Skill:
		return skill_apply_expansion(f, st, idx) // skill_expand.odin
	case Mention_Agent:
	case Mention_File:
		handle = strings.concatenate({"@", mention_path(&p)}, context.temp_allocator)
	case Mention_Thread:
		if p.family do return mention_address_family(f, st, string(p.id_buf[:p.id_len]))
		handle = composer_context_attach_thread(string(p.id_buf[:p.id_len]), handle)
	case Mention_Project:
		handle = composer_context_attach_project(handle, mention_path(&p))
	case Mention_PR:
		handle = composer_context_attach_pr(p.number, mention_candidate_subtitle(c), string(p.branch_buf[:p.branch_len]), string(p.url_buf[:p.url_len]), p.state)
	}
	cur := field_str(f)
	s0 := clamp(st.trigger_start, 0, len(cur))
	s1 := clamp(st.trigger_end, s0, len(cur))
	replaced := mention_apply_completion_str(cur, s0, s1, handle, context.temp_allocator)
	n := min(len(replaced), len(f.buf))
	copy(f.buf[:n], replaced[:n])
	f.len = n
	at_len := (strings.has_prefix(handle, "@") || strings.has_prefix(handle, "#")) ? 0 : 1
	new_cur := min(n, s0 + at_len + len(handle) + 1)
	f.cursor = new_cur
	f.cursor_active = true
	f.sel_anchor = -1
	f.marked_len = 0
	f.stick_bottom = true
	mention_popup_close(st)
	return true
}

// Keyboard handler for the composer `@mention` popup (Up/Down/Tab/Enter/Escape).
// Returns true if the event was consumed by the popup.
mention_popup_handle_key :: proc(st: ^Mention_Popup_State, f: ^Text_Field, key: Key_Code) -> bool {
	if st == nil || !st.open || st.candidate_count <= 0 do return false
	#partial switch key {
	case .Up:
		st.selected = (st.selected + st.candidate_count - 1) % st.candidate_count
		st.ensure_visible = true
		st.key_nav = true
		return true
	case .Down:
		st.selected = (st.selected + 1) % st.candidate_count
		st.ensure_visible = true
		st.key_nav = true
		return true
	case .Tab, .Enter:
		return mention_apply_completion(f, st)
	case .Escape:
		mention_popup_close(st)
		return true
	}
	return false
}

// Mouse wheel / trackpad scroll over the inline @ / / / # popup. Always consumes scroll when the
// pointer is inside the popup so the chat behind never scrolls underneath.
mention_popup_scroll :: proc(st: ^Mention_Popup_State, x, y, dy: f32) -> bool {
	if st == nil || !st.open || st.popup_rect.w <= 0 || !rect_contains(st.popup_rect, x, y) {
		return false
	}
	st.scroll_y = clamp(st.scroll_y - dy, 0.0, st.scroll_max)
	st.ensure_visible = false
	st.key_nav = false
	return true
}

// Dismissable-layer pointer handler for the inline @ / / / # composer popup (mirrors @ui-sdk/core
// createDismiss semantics without pushing a typing-blocking modal onto g_app.beh.overlays):
// - Click inside popup -> pick row (if hit) and consume click so it never clicks through to chat.
// - Click inside composer (text/send/footer) -> dismiss popup and pass click through.
// - Click anywhere else outside -> dismiss popup and consume click (same as behavior_pointer_down).
mention_popup_mouse_down :: proc(app: ^App_State, comp_r: Rect, x, y: f32) -> bool {
	st := &app.mention_popup
	if !st.open do return false
	if st.popup_rect.w > 0 && rect_contains(st.popup_rect, x, y) {
		for mi in 0 ..< st.candidate_count {
			if rect_contains(st.item_rects[mi], x, y) {
				mention_apply_completion(&app.composer_field, st, mi)
				app.beh.focused_id = ID_COMPOSER_INPUT
				break
			}
		}
		return true
	}
	mention_popup_close(st)
	if rect_contains(comp_r, x, y) do return false
	return true
}

// ── Cross-Agent Message Metadata Helpers ─────────────────────────────────────

message_mention_info_clone :: proc(src: ^Message_Mention_Info, allocator := context.allocator) -> Message_Mention_Info {
	if src == nil do return {}
	return Message_Mention_Info{
		sender_model_id  = strings.clone(src.sender_model_id, allocator),
		target_model_id  = strings.clone(src.target_model_id, allocator),
		reply_to_sender  = strings.clone(src.reply_to_sender, allocator),
		reply_to_preview = strings.clone(src.reply_to_preview, allocator),
		child_thread_id  = strings.clone(src.child_thread_id, allocator),
		parent_thread_id = strings.clone(src.parent_thread_id, allocator),
		is_cross_agent   = src.is_cross_agent,
		pending          = src.pending,
		failed           = src.failed,
		error_text       = strings.clone(src.error_text, allocator),
		relay            = src.relay,
		agent_only       = src.agent_only,
		direct           = src.direct,
		taken            = src.taken,
	}
}

message_mention_info_destroy :: proc(info: ^Message_Mention_Info) {
	if info == nil do return
	delete(info.sender_model_id)
	delete(info.target_model_id)
	delete(info.reply_to_sender)
	delete(info.reply_to_preview)
	delete(info.child_thread_id)
	delete(info.parent_thread_id)
	delete(info.error_text)
	info^ = {}
}

message_mention_info_write_json :: proc(sb: ^strings.Builder, info: ^Message_Mention_Info) {
	strings.write_string(sb, "{\"is_cross_agent\":")
	strings.write_string(sb, info.is_cross_agent ? "true" : "false")
	strings.write_string(sb, ",\"sender_model_id\":")
	json_write_str(sb, info.sender_model_id)
	strings.write_string(sb, ",\"target_model_id\":")
	json_write_str(sb, info.target_model_id)
	strings.write_string(sb, ",\"reply_to_sender\":")
	json_write_str(sb, info.reply_to_sender)
	strings.write_string(sb, ",\"reply_to_preview\":")
	json_write_str(sb, info.reply_to_preview)
	strings.write_string(sb, ",\"child_thread_id\":")
	json_write_str(sb, info.child_thread_id)
	strings.write_string(sb, ",\"parent_thread_id\":")
	json_write_str(sb, info.parent_thread_id)
	if info.pending do strings.write_string(sb, ",\"pending\":true")
	if info.failed do strings.write_string(sb, ",\"failed\":true")
	if info.relay do strings.write_string(sb, ",\"relay\":true")
	if info.agent_only do strings.write_string(sb, ",\"agent_only\":true")
	if info.direct do strings.write_string(sb, ",\"direct\":true")
	if info.taken do strings.write_string(sb, ",\"taken\":true")
	if len(info.error_text) > 0 {
		strings.write_string(sb, ",\"error_text\":")
		json_write_str(sb, info.error_text)
	}
	strings.write_byte(sb, '}')
}

message_mention_info_from_json :: proc(obj: json.Object, allocator := context.allocator) -> Message_Mention_Info {
	return Message_Mention_Info{
		is_cross_agent   = json_obj_bool(obj, "is_cross_agent", false),
		sender_model_id  = strings.clone(json_obj_str(obj, "sender_model_id", ""), allocator),
		target_model_id  = strings.clone(json_obj_str(obj, "target_model_id", ""), allocator),
		reply_to_sender  = strings.clone(json_obj_str(obj, "reply_to_sender", ""), allocator),
		reply_to_preview = strings.clone(json_obj_str(obj, "reply_to_preview", ""), allocator),
		child_thread_id  = strings.clone(json_obj_str(obj, "child_thread_id", ""), allocator),
		parent_thread_id = strings.clone(json_obj_str(obj, "parent_thread_id", ""), allocator),
		pending          = json_obj_bool(obj, "pending", false),
		failed           = json_obj_bool(obj, "failed", false),
		error_text       = strings.clone(json_obj_str(obj, "error_text", ""), allocator),
		relay            = json_obj_bool(obj, "relay", false),
		agent_only       = json_obj_bool(obj, "agent_only", false),
		direct           = json_obj_bool(obj, "direct", false),
		taken            = json_obj_bool(obj, "taken", false),
	}
}

// Compact single-line preview normalizer for reply-quote bars (collapses newlines & trims length).
mention_compact_preview :: proc(text: string, max_bytes: int = 96, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	prev_sp := true
	for i := 0; i < len(text) && strings.builder_len(sb) < max_bytes; {
		r, sz := utf8.decode_rune_in_string(text[i:])
		if sz <= 0 do sz = 1
		if r == '\r' || r == '\n' || r == '\t' || r == ' ' {
			if !prev_sp && strings.builder_len(sb) > 0 {
				strings.write_byte(&sb, ' ')
				prev_sp = true
			}
		} else if r >= 0x20 {
			if strings.builder_len(sb) + sz > max_bytes do break
			strings.write_rune(&sb, r)
			prev_sp = false
		}
		i += sz
	}
	res := strings.trim_space(strings.to_string(sb))
	return res
}

// Encodes an optional wire-safe cross-agent attribution line at the top of a message
// so cross-agent replies remain self-describing even in plain text transcripts.
mention_encode_reply_header :: proc(info: ^Message_Mention_Info, body: string, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "<!--diri-reply:")
	message_mention_info_write_json(&sb, info)
	strings.write_string(&sb, "-->\n")
	strings.write_string(&sb, body)
	return strings.to_string(sb)
}

// Decodes a `<!--diri-reply:{...}-->\n` header if present, returning metadata and clean body slice.
mention_decode_reply_header :: proc(
	text: string,
	allocator := context.allocator,
) -> (info: Message_Mention_Info, body: string, has_header: bool) {
	PREFIX :: "<!--diri-reply:"
	SUFFIX :: "-->"
	if !strings.has_prefix(text, PREFIX) {
		return {}, text, false
	}
	end_idx := strings.index(text[len(PREFIX):], SUFFIX)
	if end_idx < 0 {
		return {}, text, false
	}
	json_slice := text[len(PREFIX):len(PREFIX) + end_idx]
	val, err := json.parse(transmute([]u8)json_slice)
	if err != .None {
		return {}, text, false
	}
	defer json.destroy_value(val)
	obj, is_obj := val.(json.Object)
	if !is_obj {
		return {}, text, false
	}
	info = message_mention_info_from_json(obj, allocator)
	rest := text[len(PREFIX) + end_idx + len(SUFFIX):]
	if strings.has_prefix(rest, "\r\n") {
		rest = rest[2:]
	} else if strings.has_prefix(rest, "\n") {
		rest = rest[1:]
	}
	return info, rest, true
}

// ── Parent-Child Sidebar Tree Ordering ───────────────────────────────────────

// Builds a flat sidebar display order where child threads immediately follow their parent
// with `depth` and `is_last_child` computed cleanly for tree-elbow rendering.
// `parent_ids[i]` is the parent thread ID for `thread_ids[i]` (or "" if root).
mention_build_child_tree_order :: proc(
	thread_ids: []string,
	parent_ids: []string,
	allocator := context.allocator,
) -> [dynamic]Sidebar_Tree_Entry {
	n := min(len(thread_ids), len(parent_ids))
	out := make([dynamic]Sidebar_Tree_Entry, 0, n, allocator)
	if n == 0 do return out

	visited := make([]bool, n, context.temp_allocator)

	find_parent_idx :: proc(thread_ids: []string, pid: string) -> int {
		if len(pid) == 0 do return -1
		for id, idx in thread_ids {
			if id == pid do return idx
		}
		return -1
	}

	visit_children :: proc(
		parent_idx: int,
		depth: int,
		thread_ids, parent_ids: []string,
		visited: []bool,
		out: ^[dynamic]Sidebar_Tree_Entry,
	) {
		if depth > 4 do return // Prevent pathological deep nesting or cycles
		pid := thread_ids[parent_idx]
		// Collect direct children preserving their existing order
		children := make([dynamic]int, 0, 4, context.temp_allocator)
		for i in 0 ..< len(thread_ids) {
			if visited[i] || i == parent_idx do continue
			if parent_ids[i] == pid {
				append(&children, i)
			}
		}
		for ci, pos in children {
			visited[ci] = true
			append(out, Sidebar_Tree_Entry{
				thread_idx    = ci,
				depth         = depth,
				is_last_child = (pos == len(children) - 1),
				parent_idx    = parent_idx,
			})
			visit_children(ci, depth + 1, thread_ids, parent_ids, visited, out)
		}
	}

	// Emit roots (and any orphaned children whose parent was deleted) first, then their subtrees
	for i in 0 ..< n {
		if visited[i] do continue
		pidx := find_parent_idx(thread_ids[:n], parent_ids[i])
		if pidx >= 0 do continue
		visited[i] = true
		append(&out, Sidebar_Tree_Entry{
			thread_idx    = i,
			depth         = 0,
			is_last_child = true,
			parent_idx    = -1,
		})
		visit_children(i, 1, thread_ids[:n], parent_ids[:n], visited, &out)
	}

	// Safety net: append any remaining cyclic nodes as roots so no session ever disappears
	for i in 0 ..< n {
		if !visited[i] {
			visited[i] = true
			append(&out, Sidebar_Tree_Entry{
				thread_idx    = i,
				depth         = 0,
				is_last_child = true,
				parent_idx    = -1,
			})
		}
	}
	return out
}

// ── Metal Renderer Helpers (iMessage Pill Chips, Quote Bar, Popup, Tree Elbow) ─

// Brand-tinted pill palette matching Fluid Functionalism restraint (subtle wash + crisp logo).
mention_pill_colors :: proc(logo_id: Logo_Kind, th: ^Theme) -> (bg, border, text_col, logo_col: Color) {
	logo_col = agent_logo_tint(logo_id, th)
	switch logo_id {
	case .Claude: // Claude terracotta
		accent := rgba_hex(0xD97757)
		bg = Color{accent[0], accent[1], accent[2], th.dark ? 0.16 : 0.12}
		border = Color{accent[0], accent[1], accent[2], th.dark ? 0.30 : 0.24}
		text_col = th.dark ? rgba_hex(0xF3A68A) : rgba_hex(0xA64B2A)
	case .Gemini: // Gemini blue
		accent := rgba_hex(0x4F8FF7)
		bg = Color{accent[0], accent[1], accent[2], th.dark ? 0.17 : 0.12}
		border = Color{accent[0], accent[1], accent[2], th.dark ? 0.32 : 0.24}
		text_col = th.dark ? rgba_hex(0x93C5FD) : rgba_hex(0x1D5FD1)
	case .Codex: // Codex / OpenAI crisp monochrome-emerald accent
		accent := th.dark ? rgba_hex(0xE5E7EB) : rgba_hex(0x171717)
		bg = Color{accent[0], accent[1], accent[2], th.dark ? 0.12 : 0.08}
		border = Color{accent[0], accent[1], accent[2], th.dark ? 0.24 : 0.16}
		text_col = th.text
	case .Pi: // Pi emerald
		accent := rgba_hex(0x22C55E)
		bg = Color{accent[0], accent[1], accent[2], th.dark ? 0.15 : 0.11}
		border = Color{accent[0], accent[1], accent[2], th.dark ? 0.28 : 0.22}
		text_col = th.dark ? rgba_hex(0x86EFAC) : rgba_hex(0x15803D)
	case .None, .OpenCode, .Cursor, .Grok, .Amp, .GitHub, .Slack, .Linear, .Notion, .Figma, .Vercel, .Sentry, .Git:
		bg = th.active_fill
		border = th.border_strong
		text_col = th.text
	}
	return
}

// Measures text containing inline @mention pills (agents and files). Measure and draw share
// mention_flow_layout, so a bubble sized from this always holds what draw_text_with_mentions
// draws at the same `max_w`. Pills never change the line height.
measure_text_with_mentions :: proc(
	text: string,
	max_w, size_pt, line_h: f32,
	style: Font_Style = .Regular,
) -> (used_w: f32, total_h: f32) {
	if len(text) == 0 || max_w <= 0 do return 0, 0
	toks := mention_tokens_cached(text)
	if len(toks) == 0 {
		raw_w := measure_text(text, size_pt, style)
		w_use := min(raw_w, max_w)
		_, h := measure_text_wrapped(text, max(1.0, w_use + 1.0), size_pt, line_h, style)
		return w_use, h
	}
	items := make([dynamic]Mention_Flow_Item, 0, 32, context.temp_allocator)
	w, lines := mention_flow_layout(text, toks, max_w, size_pt, style, &items)
	return w, f32(lines) * line_h
}

// Draws text with inline @mention pills at (x, y), wrapped at `max_w` (pass the width the
// text was measured with). Returns the height drawn.
draw_text_with_mentions :: proc(
	dl: ^Draw_List,
	text: string,
	x, y, max_w, size_pt, line_h: f32,
	color: Color,
	th: ^Theme,
	style: Font_Style = .Regular,
) -> f32 {
	if len(text) == 0 || max_w <= 0 do return 0
	toks := mention_tokens_cached(text)
	if len(toks) == 0 do return draw_text_wrapped(dl, text, x, y, max_w, size_pt, line_h, color, style)
	items := make([dynamic]Mention_Flow_Item, 0, 32, context.temp_allocator)
	_, lines := mention_flow_layout(text, toks, max_w, size_pt, style, &items)
	draw_mention_flow(dl, text, toks, items[:], x, y, line_h, size_pt, color, style, th)
	return f32(lines) * line_h
}

// Draws a whisper-quiet, w-fit iMessage-style reply quote caption above a cross-agent reply:
// `│ Replying to You · "can u say hi" ↗` (never stretches full-width!)
draw_reply_quote_bar :: proc(
	dl: ^Draw_List,
	x, y, max_w: f32,
	info: ^Message_Mention_Info,
	th: ^Theme,
	mx, my: f32,
	blocked: bool = false,
) -> (bar_r: Rect, height: f32, hovered: bool) {
	if info == nil || !info.is_cross_agent || max_w < 80.0 {
		return {}, 0, false
	}

	bar_h: f32 = 22.0
	ref_id := len(info.sender_model_id) > 0 && info.sender_model_id != "user" ? info.sender_model_id : info.target_model_id
	sender_spec := model_spec_by_id(ref_id)
	_, _, _, logo_col := mention_pill_colors(sender_spec.logo_id, th)

	who := len(info.reply_to_sender) > 0 ? info.reply_to_sender : "You"
	prefix := fmt.tprintf("Replying to %s", who)
	snip := len(info.reply_to_preview) > 0 ? fmt.tprintf(" · %s", info.reply_to_preview) : ""

	pw := measure_text(prefix, 11.5, .Regular)
	sw := len(snip) > 0 ? measure_text(snip, 11.5, .Regular) : 0.0
	ext_w: f32 = len(info.child_thread_id) > 0 ? 18.0 : 0.0
	fit_w := clamp(10.0 + pw + sw + ext_w + 8.0, 72.0, min(max_w, 440.0))

	bar_r = Rect{x, y, fit_w, bar_h}
	hovered = !blocked && len(info.child_thread_id) > 0 && rect_contains(bar_r, mx, my)

	if hovered {
		draw_rect(dl, bar_r, th.hover_fill, 6.0)
	}
	// Refined 2px left hairline accent (iMessage quote line — zero heavy stretched banner!)
	rail_col := logo_col
	if !hovered do rail_col[3] *= 0.65
	draw_rect(dl, Rect{bar_r.x + 2.0, bar_r.y + 3.0, 2.0, bar_r.h - 6.0}, rail_col, 1.0)

	old := clip_push(dl, bar_r)
	defer dl.clip = old

	cx := bar_r.x + 10.0
	right_limit := bar_r.x + bar_r.w - (len(info.child_thread_id) > 0 ? 20.0 : 6.0)
	pcol := hovered ? th.text : th.text_secondary
	drawn_pw := draw_text_centered_y(dl, prefix, cx, bar_r, 11.5, pcol, .Regular)
	cx += drawn_pw

	if len(snip) > 0 && right_limit > cx + 16.0 {
		scol := hovered ? th.text_secondary : th.text_muted
		draw_text_ellipsized(dl, snip, cx, bar_r, right_limit - cx, 11.5, scol, .Regular)
	}
	if len(info.child_thread_id) > 0 {
		ic := hovered ? th.text : th.text_muted
		if !hovered do ic[3] *= 0.7
		draw_ui_icon(dl, .Link_External_01, bar_r.x + bar_r.w - 10.0, bar_r.y + bar_r.h * 0.5, 10.5, ic)
	}
	return bar_r, bar_h, hovered
}

// Draws a refined tree elbow connector (`│` + `└─` / `├─`) in the left sidebar gutter
// for indented child sessions spawned by a parent agent, returning the indented row Rect!
draw_sidebar_child_indent :: proc(
	dl: ^Draw_List,
	row_r: Rect,
	depth: int,
	is_last_child: bool,
	active: bool,
	th: ^Theme,
) -> (indented_r: Rect) {
	if depth <= 0 do return row_r
	d := clamp(depth, 1, 3)
	step_w: f32 = 16.0
	indent_w := f32(d) * step_w

	// Vertical rail & horizontal branch tick in the left gutter
	rail_x := row_r.x + indent_w - 9.0
	mid_y := row_r.y + row_r.h * 0.5
	line_c := active ? th.border_strong : th.border
	line_c[3] = clamp(line_c[3] * (active ? 1.5 : 1.25), 0.14, 0.55)

	// Vertical stem from top of row to midpoint (or full height if siblings continue below)
	stem_h := is_last_child ? (row_r.h * 0.5 + 0.5) : row_r.h
	draw_rect(dl, Rect{rail_x, row_r.y, 1.0, stem_h}, line_c, 0.5)
	// Horizontal elbow branch into the indented child pill
	draw_rect(dl, Rect{rail_x, mid_y, 7.0, 1.0}, line_c, 0.5)

	return Rect{
		x = row_r.x + indent_w,
		y = row_r.y,
		w = max(40.0, row_r.w - indent_w),
		h = row_r.h,
	}
}

// ── Unit Tests (0-Leak Verified!) ────────────────────────────────────────────

@(test)
test_mention_alias_resolution :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Verify all key aliases resolve to their right providers against live model_catalog_slice()
	s_claude, ok_cl := mention_resolve_model("@claude")
	testing.expect(t, ok_cl, "@claude must resolve")
	testing.expect_value(t, s_claude.provider, Agent_Provider.Claude)

	s_codex, ok_cx := mention_resolve_model("@codex")
	testing.expect(t, ok_cx, "@codex must resolve")
	testing.expect_value(t, s_codex.provider, Agent_Provider.Codex)

	s_astra, ok_as := mention_resolve_model("@astra")
	testing.expect(t, ok_as, "@astra must resolve")
	testing.expect_value(t, s_astra.provider, Agent_Provider.Codex)

	s_neon, ok_ne := mention_resolve_model("@neon")
	testing.expect(t, ok_ne, "@neon must resolve")
	testing.expect_value(t, s_neon.provider, Agent_Provider.Gemini)
	testing.expect(t, strings.contains(s_neon.id, "neon"), "@neon must match Gemini 4 Neon")

	s_carbon, ok_ca := mention_resolve_model("Carbon")
	testing.expect(t, ok_ca, "Carbon without @ must resolve")
	testing.expect_value(t, s_carbon.provider, Agent_Provider.Gemini)
	testing.expect(t, strings.contains(s_carbon.id, "carbon"), "Carbon must match Gemini 4 Carbon")

	_, ok_bad := mention_resolve_model("@not_a_real_agent_xyz")
	testing.expect(t, !ok_bad, "unknown mention must not resolve")
}

@(test)
test_mention_parsing_and_code_email_safety :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	prompt := "Hey @Claude, ask @Astra to audit the shader and email dev@claude.ai. Ignore `@Neon` and ```\n@Codex in fence\n``` then ping @Carbon!"
	mentions := mention_parse_all(prompt)
	defer delete(mentions)

	testing.expect_value(t, len(mentions), 3)
	if len(mentions) == 3 {
		testing.expect_value(t, mentions[0].raw_token, "@Claude")
		testing.expect_value(t, mentions[0].model.provider, Agent_Provider.Claude)
		testing.expect_value(t, mentions[1].raw_token, "@Astra")
		testing.expect_value(t, mentions[1].model.provider, Agent_Provider.Codex)
		testing.expect_value(t, mentions[2].raw_token, "@Carbon")
		testing.expect_value(t, mentions[2].model.provider, Agent_Provider.Gemini)
	}

	// Inline runs preserve exact source text cleanly
	runs := mention_split_inline_runs("Ask @Neon to check @Claude.")
	defer delete(runs)
	testing.expect_value(t, len(runs), 5)
	if len(runs) == 5 {
		testing.expect(t, !runs[0].is_mention && runs[0].text == "Ask ", "leading text run")
		testing.expect(t, runs[1].is_mention && runs[1].text == "@Neon", "first mention chip")
		testing.expect(t, !runs[2].is_mention && runs[2].text == " to check ", "middle text run")
		testing.expect(t, runs[3].is_mention && runs[3].text == "@Claude", "second mention chip")
		testing.expect(t, !runs[4].is_mention && runs[4].text == ".", "trailing punctuation run")
	}
}

@(test)
test_mention_autocomplete_and_insertion :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	// Query detection at cursor
	q1, s1, a1 := mention_query_at_cursor("Can @ne", 7)
	testing.expect(t, a1, "active mention query")
	testing.expect_value(t, q1, "ne")
	testing.expect_value(t, s1, 4)

	// Email must NOT trigger autocomplete
	_, _, a_email := mention_query_at_cursor("mail@cl", 7)
	testing.expect(t, !a_email, "email must not trigger mention popup")

	// Popup sync + completion insertion into Text_Field
	f: Text_Field
	field_append_text(&f, "Ask @ne")
	st: Mention_Popup_State
	mention_popup_sync(&st, field_str(&f), f.len)
	testing.expect(t, st.open, "popup opens for @ne")
	testing.expect(t, st.candidate_count >= 1, "at least one candidate for @ne")
	testing.expect_value(t, mention_candidate_handle(&st.candidates[0]), "@Neon")

	applied := mention_apply_completion(&f, &st)
	testing.expect(t, applied, "completion must apply")
	testing.expect(t, !st.open, "popup closes after completion")
	testing.expect_value(t, field_str(&f), "Ask @Neon ")
}

@(test)
test_mention_reply_metadata_and_child_tree :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	info := Message_Mention_Info{
		is_cross_agent   = true,
		sender_model_id  = strings.clone("claude-opus-5-5"),
		target_model_id  = strings.clone("gemini-4-neon-high"),
		reply_to_sender  = strings.clone("@Opus"),
		reply_to_preview = strings.clone("Check the Metal quad clipping"),
		child_thread_id  = strings.clone("t-child-99"),
		parent_thread_id = strings.clone("t-parent-1"),
	}
	defer message_mention_info_destroy(&info)

	encoded := mention_encode_reply_header(&info, "Verified: clipping is tight.")
	defer delete(encoded)

	decoded, body, ok := mention_decode_reply_header(encoded)
	defer message_mention_info_destroy(&decoded)
	testing.expect(t, ok, "reply header decodes cleanly")
	testing.expect_value(t, decoded.is_cross_agent, true)
	testing.expect_value(t, decoded.reply_to_sender, "@Opus")
	testing.expect_value(t, decoded.child_thread_id, "t-child-99")
	testing.expect_value(t, body, "Verified: clipping is tight.")

	// Sidebar parent -> child tree ordering
	ids := []string{"root-1", "root-2", "child-1a", "child-1b", "grandchild-1a"}
	pids := []string{"", "", "root-1", "root-1", "child-1a"}
	order := mention_build_child_tree_order(ids, pids)
	defer delete(order)
	testing.expect_value(t, len(order), 5)
	if len(order) == 5 {
		testing.expect_value(t, order[0].thread_idx, 0) // root-1 (depth 0)
		testing.expect_value(t, order[0].depth, 0)
		testing.expect_value(t, order[1].thread_idx, 2) // child-1a (depth 1, not last)
		testing.expect_value(t, order[1].depth, 1)
		testing.expect_value(t, order[1].is_last_child, false)
		testing.expect_value(t, order[2].thread_idx, 4) // grandchild-1a (depth 2, last)
		testing.expect_value(t, order[2].depth, 2)
		testing.expect_value(t, order[2].is_last_child, true)
		testing.expect_value(t, order[3].thread_idx, 3) // child-1b (depth 1, last)
		testing.expect_value(t, order[3].depth, 1)
		testing.expect_value(t, order[3].is_last_child, true)
		testing.expect_value(t, order[4].thread_idx, 1) // root-2 (depth 0)
		testing.expect_value(t, order[4].depth, 0)
	}
}

@(test)
test_mention_apply_completion_advances_cursor :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	f: Text_Field
	_ = field_append_text(&f, "@", false)
	testing.expect_value(t, field_cursor(&f), 1)

	st: Mention_Popup_State
	mention_popup_sync(&st, field_str(&f), field_cursor(&f))
	testing.expect(t, st.open && st.candidate_count > 0, "mention popup opens on @")

	applied := mention_apply_completion(&f, &st, 0)
	testing.expect(t, applied, "completion applies")
	testing.expect(t, !st.open, "popup closes after completion")
	testing.expect_value(t, field_cursor(&f), f.len)

	// Typing immediately after accepting @mention appends AFTER the handle + space (never right after '@')!
	_ = field_append_text(&f, "hello", false)
	testing.expect(t, strings.has_suffix(field_str(&f), " hello"), "subsequent text appends after completed mention")
	testing.expect(t, !strings.has_prefix(field_str(&f), "@hello"), "caret must never stay trapped after @")
}

@(test)
test_mention_popup_click_outside_dismisses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	_ = field_append_text(&app.composer_field, "@", false)
	mention_popup_sync(&app.mention_popup, field_str(&app.composer_field), field_cursor(&app.composer_field))
	testing.expect(t, app.mention_popup.open && app.mention_popup.candidate_count > 0, "popup opens on @")
	app.mention_popup.popup_rect = Rect{300, 420, 260, 220}
	app.mention_popup.item_rects[0] = Rect{306, 450, 248, 32}
	comp_r := Rect{300, 660, 680, 96}

	// Clicking a section header inside popup_rect consumes the click and keeps the popup open.
	testing.expect(t, mention_popup_mouse_down(app, comp_r, 320, 430), "header click inside popup is consumed")
	testing.expect(t, app.mention_popup.open, "header click inside popup keeps popup open")

	// Clicking outside both popup_rect and comp_r dismisses and consumes (matching behavior_pointer_down).
	testing.expect(t, mention_popup_mouse_down(app, comp_r, 120, 200), "outside click is consumed")
	testing.expect(t, !app.mention_popup.open, "outside click closes @ popup")

	// Clicking inside comp_r (outside popup_rect) dismisses and passes the click through to the composer.
	mention_popup_sync(&app.mention_popup, field_str(&app.composer_field), field_cursor(&app.composer_field))
	app.mention_popup.popup_rect = Rect{300, 420, 260, 220}
	testing.expect(t, !mention_popup_mouse_down(app, comp_r, 500, 690), "composer click passes through")
	testing.expect(t, !app.mention_popup.open, "composer click also closes @ popup")

	// Clicking a row inside popup_rect applies completion, focuses composer, and consumes.
	mention_popup_sync(&app.mention_popup, field_str(&app.composer_field), field_cursor(&app.composer_field))
	app.mention_popup.popup_rect = Rect{300, 420, 260, 220}
	app.mention_popup.item_rects[0] = Rect{306, 450, 248, 32}
	testing.expect(t, mention_popup_mouse_down(app, comp_r, 340, 466), "row click is consumed")
	testing.expect(t, !app.mention_popup.open, "row click closes @ popup")
	testing.expect_value(t, app.beh.focused_id, ID_COMPOSER_INPUT)
}

@(test)
test_mention_popup_scroll_and_key_nav :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	st := new(Mention_Popup_State)
	defer free(st)
	st.open = true
	st.open_sp = spring_init(1.0)
	// Populate 14 candidates across 3 sections so content overflows MENTION_POPUP_MAX_H.
	st.candidate_count = 14
	for i in 0 ..< 14 {
		if i < 4 {
			st.candidates[i] = Mention_Candidate{payload = Mention_Agent{}}
		} else if i < 9 {
			st.candidates[i] = Mention_Candidate{payload = Mention_Thread{}}
		} else {
			st.candidates[i] = Mention_Candidate{payload = Mention_Project{}}
		}
		lbl := fmt.tprintf("item-%d", i)
		st.candidates[i].handle_len = copy(st.candidates[i].handle_buf[:], lbl)
	}
	th := theme_dark()
	quads := make([]Quad, 2048)
	defer delete(quads)
	anchor := Rect{300, 680, 640, 80}

	// Initial draw sets fixed height (capped at MENTION_POPUP_MAX_H) and scroll_max > 0.
	dl := Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	_, _ = draw_mention_autocomplete_popup(&dl, st, anchor, &th, -100, -100, 1.0 / 60.0)
	base_h := st.popup_rect.h
	testing.expect(t, st.scroll_max > 40.0, "14 multi-section candidates must overflow and enable scrolling")
	testing.expect_value(t, base_h, MENTION_POPUP_MAX_H)

	// Mouse wheel inside popup scrolls down & consumes; outside does not.
	testing.expect(t, !mention_popup_scroll(st, 50, 50, -40), "scroll outside popup must not be consumed")
	testing.expect(t, mention_popup_scroll(st, st.popup_rect.x + 20, st.popup_rect.y + 40, -64), "scroll inside popup must be consumed")
	testing.expect_value(t, st.scroll_y, f32(64.0))

	// Park stationary mouse over row 0, then arrow down repeatedly: highlight snaps immediately,
	// popup height never jitters, and scroll follows selection to the bottom.
	f: Text_Field
	parked_x := st.popup_rect.x + 40
	parked_y := st.popup_rect.y + 40
	dl = Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
	_, _ = draw_mention_autocomplete_popup(&dl, st, anchor, &th, parked_x, parked_y, 1.0 / 60.0)
	st.selected = 0
	st.scroll_y = 0
	for step in 1 ..= 12 {
		testing.expect(t, mention_popup_handle_key(st, &f, .Down))
		dl = Draw_List{quads = raw_data(quads), cap = i32(len(quads))}
		_, _ = draw_mention_autocomplete_popup(&dl, st, anchor, &th, parked_x, parked_y, 1.0 / 60.0)
		testing.expect_value(t, st.selected, step)
		testing.expect_value(t, st.popup_rect.h, base_h)
		testing.expect_value(t, st.hover.y.value, st.item_rects[step].y)
	}
	testing.expect(t, st.scroll_y > 0.0, "arrowing down past viewport must scroll selected row into view")
}
