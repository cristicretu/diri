package diri

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// ── Diri 1.0 Canonical 22-Manifest Agent Catalog & Screen Rule Engine ────────
//
// Direct Odin port of:
//   - `diri/crates/diri-engine/src/detect/regions.rs`
//   - `diri/crates/diri-engine/src/detect/mod.rs`
//   - All 22 manifests in `diri/crates/diri-engine/manifests/*.json`
//
// Zero permanent heap allocations during evaluation (uses context.temp_allocator).

Manifest_State :: enum {
	None,
	Working,
	Idle,
	Blocked_Permission,
	Blocked_Question,
	Skip,
}

Manifest_Authority :: enum {
	Hooks_Primary,  // Claude Code
	Screen_Primary, // Codex, Cursor, Gemini, Amp, OpenCode, etc.
	Process_Only,   // Pi, Shell, Generic
}

Screen_Observation :: struct {
	state:           Manifest_State,
	matched_rule_id: string,
	priority:        int,
	content_seq:     u64,
}

// ── Region Extraction (exact port of `diri-engine/src/detect/regions.rs`) ────

WHOLE_RECENT_MAX_LINES :: 60

term_is_border_rune :: proc(r: rune) -> bool {
	switch r {
	case '╭', '╮', '╰', '╯', '│', '─', '┌', '┐', '└', '┘',
	     '┃', '┏', '┓', '┗', '┛', '━', '┤', '├', '┬', '┴', '┼':
		return true
	}
	return false
}

term_is_prompt_start_rune :: proc(r: rune) -> bool {
	switch r {
	case '╭', '│', '╰', '❯', '›', '»':
		return true
	}
	return false
}

term_line_has_border :: proc(line: string) -> bool {
	for r in line {
		if term_is_border_rune(r) do return true
	}
	return false
}

term_strip_box_line :: proc(line: string) -> (string, bool) {
	trimmed := strings.trim_space(line)
	// Trim leading border runes
	s := trimmed
	for len(s) > 0 {
		r, sz := utf8.decode_rune_in_string(s)
		if sz <= 0 || !term_is_border_rune(r) do break
		s = s[sz:]
	}
	// Trim trailing border runes
	for len(s) > 0 {
		r, sz := utf8.decode_last_rune_in_string(s)
		if sz <= 0 || !term_is_border_rune(r) do break
		s = s[:len(s) - sz]
	}
	if len(strings.trim_space(s)) == 0 do return "", false
	return s, true
}

// Extract plain-text lines from the active terminal screen (trims trailing spaces per row)
term_extract_screen_lines :: proc(ts: ^Term_Session, sc: ^Term_Screen, allocator := context.temp_allocator) -> []string {
	if sc == nil || sc.rows <= 0 || sc.cols <= 0 do return nil
	lines := make([dynamic]string, 0, sc.rows, allocator)
	for y in 0 ..< sc.rows {
		row_base := y * sc.cols
		end_x := sc.cols
		for end_x > 0 {
			c := sc.cells[row_base + end_x - 1]
			if c.ch == ' ' || c.ch == 0 || c.wide_cont {
				end_x -= 1
			} else {
				break
			}
		}
		if end_x == 0 {
			append(&lines, "")
			continue
		}
		sb: strings.Builder
		strings.builder_init_len_cap(&sb, 0, end_x * 2, allocator)
		for x in 0 ..< end_x {
			c := sc.cells[row_base + x]
			if c.wide_cont do continue
			r := c.ch
			if r == 0 do r = ' '
			term_write_cell_rune(&sb, ts, r)
		}
		append(&lines, strings.to_string(sb))
	}
	return lines[:]
}

term_region_non_blank :: proc(lines: []string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, len(lines), allocator)
	for ln in lines {
		if len(strings.trim_space(ln)) > 0 {
			append(&out, ln)
		}
	}
	return out[:]
}

term_region_whole_recent :: proc(lines: []string, allocator := context.temp_allocator) -> []string {
	nb := term_region_non_blank(lines, allocator)
	if len(nb) <= WHOLE_RECENT_MAX_LINES do return nb
	return nb[len(nb) - WHOLE_RECENT_MAX_LINES:]
}

term_region_bottom_non_empty :: proc(lines: []string, n: int, allocator := context.temp_allocator) -> []string {
	if n <= 0 do return nil
	nb := term_region_non_blank(lines, allocator)
	if len(nb) <= n do return nb
	return nb[len(nb) - n:]
}

term_region_prompt_box_body :: proc(lines: []string, allocator := context.temp_allocator) -> []string {
	// 1. Find bottom-most bordered box containing '│'
	last_bar := -1
	for i := len(lines) - 1; i >= 0; i -= 1 {
		if strings.contains_rune(lines[i], '│') {
			last_bar = i
			break
		}
	}
	if last_bar >= 0 {
		start := last_bar
		end := last_bar
		for start > 0 && term_line_has_border(lines[start - 1]) do start -= 1
		for end + 1 < len(lines) && term_line_has_border(lines[end + 1]) do end += 1
		out := make([dynamic]string, 0, end - start + 1, allocator)
		for i in start ..= end {
			if inner, ok := term_strip_box_line(lines[i]); ok {
				append(&out, inner)
			}
		}
		return out[:]
	}
	// 2. Fallback: tail starting at last line beginning with a prompt marker
	for i := len(lines) - 1; i >= 0; i -= 1 {
		tr := strings.trim_space(lines[i])
		if len(tr) == 0 do continue
		r, _ := utf8.decode_rune_in_string(tr)
		if term_is_prompt_start_rune(r) {
			return term_region_non_blank(lines[i:], allocator)
		}
	}
	return nil
}

// ── Pattern Helpers (mirrors regex predicates without heavy regex engine) ────

term_is_braille :: proc(r: rune) -> bool {
	return r >= 0x2800 && r <= 0x28FF
}

term_starts_with_braille :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	r, _ := utf8.decode_rune_in_string(s)
	return term_is_braille(r)
}

term_contains_braille :: proc(s: string) -> bool {
	for r in s {
		if term_is_braille(r) do return true
	}
	return false
}

// Matches `^\s*[❯>]?\s*1\.\s*yes` (case-insensitive)
term_line_is_option_1_yes :: proc(line: string) -> bool {
	s := strings.trim_left_space(line)
	if len(s) == 0 do return false
	r, sz := utf8.decode_rune_in_string(s)
	if r == '❯' || r == '>' {
		s = strings.trim_left_space(s[sz:])
	}
	if !strings.has_prefix(s, "1.") do return false
	s = strings.trim_left_space(s[2:])
	low := strings.to_lower(s, context.temp_allocator)
	return strings.has_prefix(low, "yes")
}

// Matches `^\s*[❯>]?\s*\d+\.` (if require_chevron, requires ❯)
term_line_has_numbered_option :: proc(line: string, require_chevron: bool) -> bool {
	s := strings.trim_left_space(line)
	if len(s) == 0 do return false
	r, sz := utf8.decode_rune_in_string(s)
	if r == '❯' {
		s = strings.trim_left_space(s[sz:])
	} else if !require_chevron && r == '>' {
		s = strings.trim_left_space(s[sz:])
	} else if require_chevron {
		return false
	}
	digits := 0
	for len(s) > 0 && s[0] >= '0' && s[0] <= '9' {
		s = s[1:]
		digits += 1
	}
	return digits > 0 && len(s) > 0 && s[0] == '.'
}

// Matches `^\s*[\u2800-\u28FF]+\s+[A-Za-z]+\w*ing\b`
term_line_braille_verb_ing :: proc(line: string) -> bool {
	s := strings.trim_left_space(line)
	if len(s) == 0 do return false
	bcount := 0
	for len(s) > 0 {
		r, sz := utf8.decode_rune_in_string(s)
		if !term_is_braille(r) do break
		s = s[sz:]
		bcount += 1
	}
	if bcount == 0 do return false
	ws := 0
	for len(s) > 0 && (s[0] == ' ' || s[0] == '\t') {
		s = s[1:]
		ws += 1
	}
	if ws == 0 || len(s) == 0 do return false
	// Scan ASCII word
	wlen := 0
	for wlen < len(s) && ((s[wlen] >= 'a' && s[wlen] <= 'z') || (s[wlen] >= 'A' && s[wlen] <= 'Z') || (s[wlen] >= '0' && s[wlen] <= '9') || s[wlen] == '_') {
		wlen += 1
	}
	if wlen < 4 do return false
	word := s[:wlen]
	return strings.has_suffix(word, "ing")
}

// Matches `^\s*Question \d+/\d+: `, the head of agy's question dialog.
term_line_agy_question :: proc(line: string) -> bool {
	s := strings.trim_left_space(line)
	if !strings.has_prefix(s, "Question ") do return false
	s = s[len("Question "):]
	for sep in ([]string{"/", ": "}) {
		n := 0
		for n < len(s) && s[n] >= '0' && s[n] <= '9' do n += 1
		if n == 0 || !strings.has_prefix(s[n:], sep) do return false
		s = s[n + len(sep):]
	}
	return true
}

// Matches Cursor OSC title ` - [^A-Za-z]*(Working|Planning|Queued|Loading conversation|Reconnecting|Running shell command|Moving to cloud|Reviewing changes)`
term_cursor_osc_working :: proc(title: string) -> bool {
	s := title
	for {
		idx := strings.index(s, " - ")
		if idx < 0 do return false
		rest := s[idx + 3:]
		for len(rest) > 0 {
			r, sz := utf8.decode_rune_in_string(rest)
			if sz <= 0 do break
			if (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') do break
			rest = rest[sz:]
		}
		prefixes := [?]string{
			"Working", "Planning", "Queued", "Loading conversation",
			"Reconnecting", "Running shell command", "Moving to cloud", "Reviewing changes",
		}
		for p in prefixes {
			if strings.has_prefix(rest, p) do return true
		}
		s = s[idx + 3:]
	}
}

// Matches Cursor OSC title ` - [^A-Za-z]*Ready\s*$`
term_cursor_osc_ready :: proc(title: string) -> bool {
	trimmed := strings.trim_right_space(title)
	if !strings.has_suffix(trimmed, "Ready") do return false
	before := trimmed[:len(trimmed) - len("Ready")]
	idx := strings.last_index(before, " - ")
	if idx < 0 do return false
	mid := before[idx + 3:]
	for r in mid {
		if (r >= 'A' && r <= 'Z') || (r >= 'a' && r <= 'z') do return false
	}
	return true
}

// Matches Codex queued follow-up footer:
//   ^\s*•\s+Queued follow-up inputs\s*$
//   ^\s*\?\s+[1-9][0-9]* questions?\s*$
//   ^\s*[^\w\n]+to answer\s*$
term_codex_queued_follow_up :: proc(lines: []string) -> bool {
	has_hdr := false
	has_q := false
	has_hint := false
	for ln in lines {
		tr := strings.trim_space(ln)
		if strings.has_prefix(tr, "•") {
			rest := strings.trim_left_space(tr[len("•"):])
			if rest == "Queued follow-up inputs" do has_hdr = true
		}
		if strings.has_prefix(tr, "?") {
			rest := strings.trim_left_space(tr[1:])
			if len(rest) > 0 && rest[0] >= '1' && rest[0] <= '9' {
				i := 1
				for i < len(rest) && rest[i] >= '0' && rest[i] <= '9' do i += 1
				after := strings.trim_left_space(rest[i:])
				if after == "question" || after == "questions" do has_q = true
			}
		}
		if strings.has_suffix(tr, "to answer") {
			prefix := tr[:len(tr) - len("to answer")]
			if len(prefix) > 0 {
				all_non_word := true
				for r in prefix {
					if unicode.is_letter(r) || unicode.is_digit(r) || r == '_' {
						all_non_word = false
						break
					}
				}
				if all_non_word do has_hint = true
			}
		}
	}
	return has_hdr && has_q && has_hint
}

term_join_lower :: proc(lines: []string, allocator := context.temp_allocator) -> (string, string) {
	if len(lines) == 0 do return "", ""
	joined := strings.join(lines, "\n", allocator)
	lower := strings.to_lower(joined, allocator)
	return joined, lower
}

term_any_contains :: proc(haystack_lower: string, needles: []string) -> bool {
	for n in needles {
		if strings.contains(haystack_lower, n) do return true
	}
	return false
}

// ── Agent Metadata for All 22 Diri 1.0 Manifests ─────────────────────────────

term_manifest_authority :: proc(k: Tui_Agent_Kind) -> Manifest_Authority {
	switch k {
	case .Claude:
		return .Hooks_Primary
	case .Shell, .Pi, .Generic:
		return .Process_Only
	case .Codex, .Gemini, .Antigravity, .OpenCode, .Cursor, .Amp,
	     .Aider, .Cline, .Copilot, .Devin, .Droid, .Grok, .Hermes,
	     .Kilo, .Kimi, .Kiro, .Maki, .Qoder:
		return .Screen_Primary
	}
	return .Process_Only
}

term_manifest_binary :: proc(k: Tui_Agent_Kind) -> cstring {
	switch k {
	case .Shell, .Generic: return ""
	case .Claude:          return "claude"
	case .Codex:           return "codex"
	case .Pi:              return "pi"
	case .Gemini:          return "gemini"
	case .Antigravity:     return "agy"
	case .OpenCode:        return "opencode"
	case .Cursor:          return "cursor-agent"
	case .Amp:             return "amp"
	case .Aider:           return "aider"
	case .Cline:           return "cline"
	case .Copilot:         return "copilot"
	case .Devin:           return "devin"
	case .Droid:           return "droid"
	case .Grok:            return "grok"
	case .Hermes:          return "hermes"
	case .Kilo:            return "kilo"
	case .Kimi:            return "kimi"
	case .Kiro:            return "kiro-cli"
	case .Maki:            return "maki"
	case .Qoder:           return "qodercli"
	}
	return ""
}

// Identifies any of the 22 canonical Diri 1.0 agents from foreground process name, OSC title, or aliases.
term_identify_agent_from_str :: proc(s: string) -> (Tui_Agent_Kind, bool) {
	if len(s) == 0 do return .Shell, false
	low := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	if len(low) == 0 do return .Shell, false

	// Exact binary / foreground process / alias checks first
	if low == "claude" || low == "claude-code" || strings.contains(low, "claude") do return .Claude, true
	if low == "codex" || low == "openai-codex" || strings.contains(low, "codex") do return .Codex, true
	if low == "cursor-agent" || low == "cursor" || strings.contains(low, "cursor") do return .Cursor, true
	if low == "opencode" || low == "open-code" || strings.contains(low, "opencode") do return .OpenCode, true
	if low == "agy" || strings.has_prefix(low, "agy ") || strings.contains(low, "antigravity") do return .Antigravity, true
	if low == "gemini" || low == "gemini-cli" || strings.contains(low, "gemini") do return .Gemini, true
	if low == "amp" || strings.has_prefix(low, "amp ") || strings.contains(low, " - amp - ") || low == "sourcegraph-amp" do return .Amp, true
	if low == "pi" || strings.has_prefix(low, "pi ") || strings.contains(low, "pi-coding") do return .Pi, true
	if low == "aider" || low == "aider-chat" || strings.contains(low, "aider") do return .Aider, true
	if low == "cline" || low == "cline-cli" || strings.has_prefix(low, "cline ") do return .Cline, true
	if low == "copilot" || low == "github-copilot" || low == "ghcs" || strings.contains(low, "copilot") do return .Copilot, true
	if low == "devin" || low == "devin-cli" || strings.has_prefix(low, "devin ") do return .Devin, true
	if low == "droid" || low == "factory-droid" || strings.has_prefix(low, "droid ") do return .Droid, true
	if low == "grok" || low == "grok-cli" || low == "grok-build" || strings.has_suffix(low, " - grok") do return .Grok, true
	if low == "hermes" || low == "hermes-agent" || strings.contains(low, "hermes") do return .Hermes, true
	if low == "kilo" || low == "kilo-code" || strings.contains(low, "kilo code") do return .Kilo, true
	if low == "kimi" || low == "kimi-code" || low == "kimi-cli" || strings.has_prefix(low, "kimi") do return .Kimi, true
	if low == "kiro" || low == "kiro-cli" || strings.contains(low, "kiro") do return .Kiro, true
	if low == "maki" || strings.has_prefix(low, "maki ") do return .Maki, true
	if low == "qoder" || low == "qodercli" || low == "qoder-cli" || strings.contains(low, "qoder") do return .Qoder, true
	return .Shell, false
}

// Identifies an agent from visible screen text when fg_proc / OSC title is generic (e.g. `node`).
term_identify_agent_from_screen :: proc(whole_lower: string) -> (Tui_Agent_Kind, bool) {
	if len(whole_lower) == 0 do return .Shell, false
	if strings.contains(whole_lower, "claude code") do return .Claude, true
	if strings.contains(whole_lower, "openai codex") || strings.contains(whole_lower, "ask codex to do anything") do return .Codex, true
	if strings.contains(whole_lower, "opencode") do return .OpenCode, true
	if strings.contains(whole_lower, "type your message or @path/to/file") do return .Gemini, true
	if strings.contains(whole_lower, "ask devin to build") do return .Devin, true
	if strings.contains(whole_lower, "kiro is working") do return .Kiro, true
	if strings.contains(whole_lower, "hermes needs your") do return .Hermes, true
	return .Shell, false
}

// ── Manifest Rule Evaluation (exact priority order per Diri 1.0 JSONs) ───────

term_evaluate_manifest :: proc(
	agent: Tui_Agent_Kind,
	lines: []string,
	osc_title: string,
	osc_progress_state: int,
	has_osc_progress: bool,
	content_seq: u64,
) -> (Screen_Observation, bool) {
	title_lower := strings.to_lower(osc_title, context.temp_allocator)
	whole_lines := term_region_whole_recent(lines)
	_, whole_lower := term_join_lower(whole_lines)

	make_obs :: proc(st: Manifest_State, id: string, prio: int, seq: u64) -> (Screen_Observation, bool) {
		return Screen_Observation{state = st, matched_rule_id = id, priority = prio, content_seq = seq}, true
	}

	switch agent {
	case .Claude:
		// [1200] transcript-viewer -> skip (whole_recent)
		if strings.contains(whole_lower, "showing detailed transcript") {
			return make_obs(.Skip, "transcript-viewer", 1200, content_seq)
		}
		// [1000] permission-proceed -> blockedPermission (whole_recent)
		if strings.contains(whole_lower, "do you want to proceed?") && strings.contains(whole_lower, "esc to cancel") {
			return make_obs(.Blocked_Permission, "permission-proceed", 1000, content_seq)
		}
		// [990] permission-bash -> blockedPermission (whole_recent)
		if strings.contains(whole_lower, "bash command") && strings.contains(whole_lower, "esc to cancel") {
			for ln in whole_lines {
				if term_line_is_option_1_yes(ln) {
					return make_obs(.Blocked_Permission, "permission-bash", 990, content_seq)
				}
			}
		}
		// [980] question-select -> blockedQuestion (whole_recent)
		if strings.contains(whole_lower, "enter to select") {
			for ln in whole_lines {
				if term_line_has_numbered_option(ln, false) {
					return make_obs(.Blocked_Question, "question-select", 980, content_seq)
				}
			}
		}
		// [975] folder question, its options unnumbered (term_trust.odin)
		if strings.contains(whole_lower, "yes, i trust this folder") && term_claude_trust_key(lines) != .None {
			return make_obs(.Blocked_Question, "folder-trust", 975, content_seq)
		}
		// [970] question-confirm-dialog -> blockedQuestion (whole_recent)
		if strings.contains(whole_lower, "enter to confirm") || strings.contains(whole_lower, "enter to select") {
			for ln in whole_lines {
				if term_line_has_numbered_option(ln, true) {
					return make_obs(.Blocked_Question, "question-confirm-dialog", 970, content_seq)
				}
			}
		}
		// [900] working-spinner -> working (osc_title: ^[⠀-⣿])
		if term_starts_with_braille(osc_title) {
			return make_obs(.Working, "working-spinner", 900, content_seq)
		}
		// [900/890/880] a turn in progress without a title spinner (term_live_turn.odin)
		if term_starts_with_half_circle(osc_title) {
			return make_obs(.Working, "working-spinner", 900, content_seq)
		}
		if rule := term_claude_live_rule(lines); len(rule) > 0 {
			return make_obs(.Working, rule, rule == "working-live-turn" ? 890 : 880, content_seq)
		}
		// [500] idle-prompt-box -> idle (prompt_box_body: ^\s*❯)
		pbox := term_region_prompt_box_body(lines)
		for ln in pbox {
			tr := strings.trim_left_space(ln)
			if strings.has_prefix(tr, "❯") {
				return make_obs(.Idle, "idle-prompt-box", 500, content_seq)
			}
		}
		// [450] idle-title-star -> idle (osc_title: ^✳)
		if strings.has_prefix(osc_title, "✳") {
			return make_obs(.Idle, "idle-title-star", 450, content_seq)
		}
		// [400] idle-progress-zero -> idle (osc_progress: state == 0)
		if has_osc_progress && osc_progress_state == 0 {
			return make_obs(.Idle, "idle-progress-zero", 400, content_seq)
		}

	case .Codex:
		// [1000] confirm-prompt -> blockedPermission (whole_recent)
		if strings.contains(whole_lower, "press enter to confirm or esc to cancel") || strings.contains(whole_lower, "allow command?") {
			return make_obs(.Blocked_Permission, "confirm-prompt", 1000, content_seq)
		}
		// [950] submit-answer -> blockedQuestion (whole_recent)
		if strings.contains(whole_lower, "enter to submit answer") {
			return make_obs(.Blocked_Question, "submit-answer", 950, content_seq)
		}
		// [940] queued-follow-up-question -> working (bottom_non_empty_lines 12)
		if term_codex_queued_follow_up(term_region_bottom_non_empty(lines, 12)) {
			return make_obs(.Working, "queued-follow-up-question", 940, content_seq)
		}
		// [925] action-required-title -> blockedPermission (osc_title)
		if strings.contains(title_lower, "action required") {
			return make_obs(.Blocked_Permission, "action-required-title", 925, content_seq)
		}
		// [920/910] working-footer, completed-turn-prompt (term_live_turn.odin)
		switch term_codex_live(lines) {
		case 1: return make_obs(.Working, "working-footer", 920, content_seq)
		case 0: return make_obs(.Idle, "completed-turn-prompt", 910, content_seq)
		}
		// [900] working-spinner -> working (osc_title: ^[⠀-⣿])
		if term_starts_with_braille(osc_title) {
			return make_obs(.Working, "working-spinner", 900, content_seq)
		}
		// [500] idle-prompt-box -> idle (prompt_box_body: ^\s*[❯›])
		for ln in term_region_prompt_box_body(lines) {
			tr := strings.trim_left_space(ln)
			if strings.has_prefix(tr, "❯") || strings.has_prefix(tr, "›") {
				return make_obs(.Idle, "idle-prompt-box", 500, content_seq)
			}
		}

	case .Cursor:
		// [1300] blocked-osc-confirmation
		if strings.contains(title_lower, "waiting for confirmation") {
			return make_obs(.Blocked_Permission, "blocked-osc-confirmation", 1300, content_seq)
		}
		// [1250] blocked-osc-waiting-for-you
		if strings.contains(title_lower, "waiting for you") {
			return make_obs(.Blocked_Question, "blocked-osc-waiting-for-you", 1250, content_seq)
		}
		// [1200] working-osc-title
		if term_cursor_osc_working(osc_title) {
			return make_obs(.Working, "working-osc-title", 1200, content_seq)
		}
		// [1150] idle-osc-title
		if term_cursor_osc_ready(osc_title) {
			return make_obs(.Idle, "idle-osc-title", 1150, content_seq)
		}
		// [1000] confirm-dialog
		cursor_confirms := [?]string{
			"run this command?", "run this mcp tool?", "delete this file?",
			"write to this file?", "proceed with this http request?", "proceed with this edit?",
		}
		if term_any_contains(whole_lower, cursor_confirms[:]) {
			return make_obs(.Blocked_Permission, "confirm-dialog", 1000, content_seq)
		}
		// [950] plan-approval
		if strings.contains(whole_lower, "suggested plan") {
			return make_obs(.Blocked_Question, "plan-approval", 950, content_seq)
		}
		// [900] working-status-line (bottom 4)
		work_prefixes := [?]string{
			"Generating", "Thinking", "Responding", "Working", "Grep", "Read ",
			"Read file", "Edit ", "Delete ", "List ", "Glob ", "Search ",
			"Web search", "Fetch ", "Web fetch", "Subagent", "Running ",
			"Shell command", "Codebase search",
		}
		for ln in term_region_bottom_non_empty(lines, 4) {
			tr := strings.trim_left_space(ln)
			for p in work_prefixes {
				if strings.has_prefix(tr, p) {
					return make_obs(.Working, "working-status-line", 900, content_seq)
				}
			}
		}
		// [500] idle-prompt-arrow (bottom 8)
		for ln in term_region_bottom_non_empty(lines, 8) {
			tr := strings.trim_left_space(ln)
			if strings.has_prefix(tr, "→") {
				rest := strings.trim_left_space(tr[len("→"):])
				if strings.has_prefix(rest, "Add a follow-up") {
					return make_obs(.Idle, "idle-prompt-arrow", 500, content_seq)
				}
			}
		}
		// [450] idle-follow-up-placeholder
		if strings.contains(whole_lower, "add a follow-up") || strings.contains(whole_lower, "plan, search, build anything") {
			return make_obs(.Idle, "idle-follow-up-placeholder", 450, content_seq)
		}

	case .Amp:
		// [1100] blocked-osc-title
		if strings.contains(title_lower, "plugin confirmation needed") {
			return make_obs(.Blocked_Permission, "blocked-osc-title", 1100, content_seq)
		}
		// [1050] working-osc-spinner
		if term_starts_with_braille(osc_title) {
			return make_obs(.Working, "working-osc-spinner", 1050, content_seq)
		}
		// [300] blocked-approval
		amp_blocks := [?]string{
			"waiting for approval", "invoke tool", "run this command?",
			"allow editing file:", "allow creating file:", "confirm tool call",
			"allow all for this session", "allow all for every session", "deny with feedback",
		}
		if term_any_contains(whole_lower, amp_blocks[:]) {
			return make_obs(.Blocked_Permission, "blocked-approval", 300, content_seq)
		}
		// [200] working-status-rail: ^\s*╰\s+\S+\s+(thinking|streaming|running tools|waiting)\s+─
		for ln in whole_lines {
			tr := strings.trim_left_space(ln)
			if strings.has_prefix(tr, "╰") {
				low_ln := strings.to_lower(tr, context.temp_allocator)
				if strings.contains(low_ln, "─") && (strings.contains(low_ln, " thinking ") || strings.contains(low_ln, " streaming ") || strings.contains(low_ln, " running tools ") || strings.contains(low_ln, " waiting ")) {
					return make_obs(.Working, "working-status-rail", 200, content_seq)
				}
			}
		}
		// [100] working-esc-cancel
		if strings.contains(whole_lower, "esc to cancel") {
			return make_obs(.Working, "working-esc-cancel", 100, content_seq)
		}
		// [50] idle-osc-title
		if strings.contains(title_lower, " - amp - ") {
			return make_obs(.Idle, "idle-osc-title", 50, content_seq)
		}

	case .Gemini:
		// [1000] confirm-dialog
		gem_conf := [?]string{"apply this change?", "allow execution of", "do you want to proceed?"}
		if term_any_contains(whole_lower, gem_conf[:]) {
			return make_obs(.Blocked_Permission, "confirm-dialog", 1000, content_seq)
		}
		// [950] waiting-for-confirmation
		if strings.contains(whole_lower, "waiting for user confirmation") {
			return make_obs(.Blocked_Question, "waiting-for-confirmation", 950, content_seq)
		}
		// [900] working-cancel-timer (bottom 6)
		_, b6_low := term_join_lower(term_region_bottom_non_empty(lines, 6))
		if strings.contains(b6_low, "esc to cancel") {
			return make_obs(.Working, "working-cancel-timer", 900, content_seq)
		}
		// [500] idle-prompt-box (^\s*>)
		for ln in term_region_prompt_box_body(lines) {
			if strings.has_prefix(strings.trim_left_space(ln), ">") {
				return make_obs(.Idle, "idle-prompt-box", 500, content_seq)
			}
		}
		// [450] idle-placeholder
		if strings.contains(whole_lower, "type your message or @path/to/file") {
			return make_obs(.Idle, "idle-placeholder", 450, content_seq)
		}

	case .Antigravity:
		// [300] blocked-permission-request: "1. Yes, run command" under "Requesting permission for:"
		// (commands) or above "tab Amend" (file edits). The question itself changes between versions.
		bottom := term_region_bottom_non_empty(lines, 14)
		_, bottom_low := term_join_lower(bottom)
		if strings.contains(bottom_low, "requesting permission for:") || strings.contains(bottom_low, "tab amend") {
			for ln in bottom {
				choice := strings.trim_left_space(strings.trim_prefix(strings.trim_left_space(ln), ">"))
				if strings.has_prefix(choice, "1. Yes, ") do return make_obs(.Blocked_Permission, "blocked-permission-request", 300, content_seq)
			}
		}
		// [280-250] Its other dialogs: a question, folder trust, sign-in and the first-run pages. All of
		// them end in a "↑/↓ Navigate" line, which an answer quoting the same words does not.
		_, foot_low := term_join_lower(term_region_bottom_non_empty(lines, 3))
		if strings.contains(foot_low, "↑/↓ navigate") {
			if strings.contains(foot_low, "esc skip") {
				for ln in term_region_bottom_non_empty(lines, 12) {
					if term_line_agy_question(ln) do return make_obs(.Blocked_Question, "blocked-ask-question", 280, content_seq)
				}
			}
			if strings.contains(bottom_low, "do you trust the contents of this project?") && strings.contains(bottom_low, "yes, i trust this folder") {
				return make_obs(.Blocked_Question, "workspace-trust-dialog", 270, content_seq)
			}
			if strings.contains(bottom_low, "select login method:") && strings.contains(foot_low, "enter select") {
				return make_obs(.Blocked_Question, "login-method-dialog", 260, content_seq)
			}
			_, page_low := term_join_lower(term_region_bottom_non_empty(lines, 40))
			if strings.contains(page_low, "choose your color scheme:") || strings.contains(page_low, "terms of service & data use") {
				return make_obs(.Blocked_Question, "onboarding-dialog", 250, content_seq)
			}
		}
		// [100] working-spinner-verb
		for ln in whole_lines {
			if term_line_braille_verb_ing(ln) {
				return make_obs(.Working, "working-spinner-verb", 100, content_seq)
			}
		}
		// [50] idle-composer: the footer reads "esc to cancel" during a turn. Its "· 1 task(s) · /tasks"
		// only says a background command is still running (a dev server, say), after the reply too, so
		// it is not work: agy takes a prompt, and starts a turn by itself when the command ends.
		for ln in term_region_bottom_non_empty(lines, 3) {
			low := strings.to_lower(strings.trim_left_space(ln), context.temp_allocator)
			if strings.has_prefix(low, "? for shortcuts") || strings.has_prefix(low, "press ctrl+c again to exit") || strings.has_prefix(low, "press ctrl+d again to exit") {
				return make_obs(.Idle, "idle-composer", 50, content_seq)
			}
		}

	case .OpenCode, .Kilo:
		// [300] blocked-permission
		if strings.contains(whole_lower, "△ permission required") ||
		   (strings.contains(whole_lower, "esc dismiss") &&
		    (strings.contains(whole_lower, "enter confirm") || strings.contains(whole_lower, "enter submit") || strings.contains(whole_lower, "enter toggle")) &&
		    (strings.contains(whole_lower, "↑↓ select") || strings.contains(whole_lower, "⇆ tab"))) {
			return make_obs(.Blocked_Permission, "blocked-permission", 300, content_seq)
		}
		// [110/100] working-interrupt
		if strings.contains(whole_lower, "esc to interrupt") || strings.contains(whole_lower, "ctrl+c to interrupt") ||
		   strings.contains(whole_lower, "esc again to interrupt") || (agent == .Kilo && strings.contains(whole_lower, "esc interrupt")) {
			return make_obs(.Working, "working-interrupt", 110, content_seq)
		}
		// [100] working-progress-bar (OpenCode: (■|⬝){4,})
		if agent == .OpenCode {
			for ln in whole_lines {
				run := 0
				for r in ln {
					if r == '■' || r == '⬝' {
						run += 1
						if run >= 4 do return make_obs(.Working, "working-progress-bar", 100, content_seq)
					} else {
						run = 0
					}
				}
			}
		}

	case .Aider:
		b3 := term_region_bottom_non_empty(lines, 3)
		_, b3_low := term_join_lower(b3)
		// [1000] confirm-prompt: (?i)\(y\)es/\(n\)o[\s\S]*:\s*$
		if idx := strings.index(b3_low, "(y)es/(n)o"); idx >= 0 {
			if strings.has_suffix(strings.trim_right_space(b3_low[idx:]), ":") {
				return make_obs(.Blocked_Permission, "confirm-prompt", 1000, content_seq)
			}
		}
		// [900] working-spinner: ^\s*[░█]{2}
		for ln in b3 {
			tr := strings.trim_left_space(ln)
			cnt := 0
			for r in tr {
				if r == '░' || r == '█' {
					cnt += 1
					if cnt >= 2 do return make_obs(.Working, "working-spinner", 900, content_seq)
				} else {
					break
				}
			}
		}
		b1 := term_region_bottom_non_empty(lines, 1)
		if len(b1) > 0 {
			tr := strings.trim_left_space(b1[0])
			// [890] working-spinner-ascii
			if len(tr) > 2 && (tr[0] == '-' || tr[0] == '\\' || tr[0] == '|' || tr[0] == '/') {
				rest := strings.trim_left_space(tr[1:])
				if strings.has_prefix(rest, "Waiting for ") || strings.has_prefix(rest, "Generating commit message with ") {
					return make_obs(.Working, "working-spinner-ascii", 890, content_seq)
				}
			}
			// [500] idle-prompt: ^\s*[a-z]*>\s*$
			tr_full := strings.trim_space(b1[0])
			if strings.has_suffix(tr_full, ">") {
				ok := true
				for i in 0 ..< len(tr_full) - 1 {
					if tr_full[i] < 'a' || tr_full[i] > 'z' {
						ok = false
						break
					}
				}
				if ok do return make_obs(.Idle, "idle-prompt", 500, content_seq)
			}
		}

	case .Cline:
		// [1000] tool-permission
		if strings.contains(whole_lower, "approve tool call?") && strings.contains(whole_lower, "[y] approve") && strings.contains(whole_lower, "[n] deny") {
			return make_obs(.Blocked_Permission, "tool-permission", 1000, content_seq)
		}
		// [980] follow-up-question
		if strings.contains(whole_lower, "type a response...") && (strings.contains(whole_lower, "enter to select") || strings.contains(whole_lower, "enter to submit, esc to go back")) {
			return make_obs(.Blocked_Question, "follow-up-question", 980, content_seq)
		}
		// [900] thinking-cancel-hint
		if strings.contains(whole_lower, "thinking... (esc to cancel)") {
			return make_obs(.Working, "thinking-cancel-hint", 900, content_seq)
		}
		// [890] streaming-spinner
		for ln in whole_lines {
			if term_starts_with_braille(strings.trim_left_space(ln)) {
				return make_obs(.Working, "streaming-spinner", 890, content_seq)
			}
		}
		// [500] idle-input-placeholder (bottom 8)
		_, b8_low := term_join_lower(term_region_bottom_non_empty(lines, 8))
		if strings.contains(b8_low, "ask anything...") || strings.contains(b8_low, "plan something...") {
			return make_obs(.Idle, "idle-input-placeholder", 500, content_seq)
		}

	case .Copilot:
		// [300] blocked-confirm-dialog
		if (strings.contains(whole_lower, "esc to cancel") || strings.contains(whole_lower, "esc cancel")) &&
		   (strings.contains(whole_lower, "enter to select") || strings.contains(whole_lower, "enter to confirm") || strings.contains(whole_lower, "enter to submit") || strings.contains(whole_lower, "enter accept")) {
			return make_obs(.Blocked_Permission, "blocked-confirm-dialog", 300, content_seq)
		}
		// [100] working-cancel-hint
		if strings.contains(whole_lower, "esc to cancel") || strings.contains(whole_lower, "esc cancel") ||
		   strings.contains(whole_lower, "esc again to cancel") || strings.contains(whole_lower, "esc interrupt") {
			return make_obs(.Working, "working-cancel-hint", 100, content_seq)
		}

	case .Devin:
		// [300] blocked-workspace-trust
		if strings.contains(whole_lower, "do you trust the authors of this directory?") && strings.contains(whole_lower, "yes, trust ") {
			return make_obs(.Blocked_Permission, "blocked-workspace-trust", 300, content_seq)
		}
		// [290] blocked-approve-once
		if strings.contains(whole_lower, "approve once") && strings.contains(whole_lower, "confirm") &&
		   (strings.contains(whole_lower, "esc cancel") || strings.contains(whole_lower, "esc to cancel")) {
			return make_obs(.Blocked_Permission, "blocked-approve-once", 290, content_seq)
		}
		// [200] working-running-tools
		if strings.contains(whole_lower, "running tools") && strings.contains(whole_lower, "esc to interrupt") {
			return make_obs(.Working, "working-running-tools", 200, content_seq)
		}
		// [190] working-guide-hint
		if strings.contains(whole_lower, "guide devin while it works") {
			return make_obs(.Working, "working-guide-hint", 190, content_seq)
		}
		// [120] idle-empty-prompt
		for ln in whole_lines {
			if strings.has_prefix(strings.trim_left_space(ln), "❭ Ask Devin to build") {
				return make_obs(.Idle, "idle-empty-prompt", 120, content_seq)
			}
		}
		// [100] idle-prompt-context
		if strings.contains(whole_lower, "context:") {
			for ln in whole_lines {
				if strings.has_prefix(strings.trim_left_space(ln), "❭") {
					return make_obs(.Idle, "idle-prompt-context", 100, content_seq)
				}
			}
		}

	case .Droid:
		// [300] blocked-select-dialog
		if (strings.contains(whole_lower, "enter to select") || strings.contains(whole_lower, "enter select")) &&
		   (strings.contains(whole_lower, "esc to cancel") || strings.contains(whole_lower, "esc cancel")) {
			for ln in whole_lines {
				tr := strings.to_lower(strings.trim_left_space(ln), context.temp_allocator)
				if strings.has_prefix(tr, "❯") do tr = strings.trim_left_space(tr[len("❯"):])
				else if strings.has_prefix(tr, ">") do tr = strings.trim_left_space(tr[1:])
				if strings.has_prefix(tr, "yes, allow") || strings.has_prefix(tr, "no, cancel") {
					return make_obs(.Blocked_Permission, "blocked-select-dialog", 300, content_seq)
				}
			}
		}
		// [110] working-spinner-stop / [100] working-esc-stop
		if strings.contains(whole_lower, "esc to stop") {
			for ln in whole_lines {
				if term_starts_with_braille(strings.trim_left_space(ln)) {
					return make_obs(.Working, "working-spinner-stop", 110, content_seq)
				}
			}
			return make_obs(.Working, "working-esc-stop", 100, content_seq)
		}

	case .Grok:
		// [1300] blocked-osc-title
		if strings.contains(title_lower, "action required") {
			return make_obs(.Blocked_Permission, "blocked-osc-title", 1300, content_seq)
		}
		// [1200] blocked-option-dialog: ^\s*┃\s+[0-9a-z]+\s+\([●○]\)\s
		for ln in whole_lines {
			tr := strings.trim_left_space(ln)
			if strings.has_prefix(tr, "┃") && (strings.contains(tr, "(●) ") || strings.contains(tr, "(○) ")) {
				return make_obs(.Blocked_Question, "blocked-option-dialog", 1200, content_seq)
			}
		}
		// [1190] blocked-footer-select
		if strings.contains(whole_lower, ":select") && strings.contains(whole_lower, "ctrl+o:yolo") && strings.contains(whole_lower, "ctrl+c:cancel") {
			return make_obs(.Blocked_Permission, "blocked-footer-select", 1190, content_seq)
		}
		// [1185] blocked-question-dialog
		if strings.contains(whole_lower, "tab:scrollback") && strings.contains(whole_lower, "shift+x:dismiss") {
			return make_obs(.Blocked_Question, "blocked-question-dialog", 1185, content_seq)
		}
		// [1150] working-osc-progress
		if has_osc_progress && osc_progress_state == 1 {
			return make_obs(.Working, "working-osc-progress", 1150, content_seq)
		}
		// [1100] idle-osc-title-bare
		if (osc_title == "grok" || strings.has_suffix(osc_title, " - grok")) && !term_contains_braille(osc_title) {
			return make_obs(.Idle, "idle-osc-title-bare", 1100, content_seq)
		}
		// [1000] working-osc-title
		if len(strings.trim_space(osc_title)) > 0 {
			return make_obs(.Working, "working-osc-title", 1000, content_seq)
		}
		// [950] idle-osc-progress
		if has_osc_progress && osc_progress_state == 0 {
			return make_obs(.Idle, "idle-osc-progress", 950, content_seq)
		}
		// [200] working-stop-rail
		for ln in whole_lines {
			tr := strings.trim_space(ln)
			if term_starts_with_braille(tr) && strings.has_suffix(tr, "[stop]") {
				return make_obs(.Working, "working-stop-rail", 200, content_seq)
			}
		}
		// [190] working-cancel-hint
		if strings.contains(whole_lower, "esc:cancel") && strings.contains(whole_lower, "ctrl+.:shortcuts") {
			return make_obs(.Working, "working-cancel-hint", 190, content_seq)
		}
		// [100] idle-shortcut-hint
		if strings.contains(whole_lower, "ctrl+.:shortcuts") {
			return make_obs(.Idle, "idle-shortcut-hint", 100, content_seq)
		}

	case .Hermes:
		// [1100] blocked-osc-warning
		if strings.has_prefix(osc_title, "⚠") {
			return make_obs(.Blocked_Permission, "blocked-osc-warning", 1100, content_seq)
		}
		// [1050] working-osc-hourglass
		if strings.has_prefix(osc_title, "⏳") {
			return make_obs(.Working, "working-osc-hourglass", 1050, content_seq)
		}
		// [950] working-interrupt-hint
		if strings.contains(whole_lower, "msg=interrupt") || strings.contains(whole_lower, "ctrl+c to interrupt") {
			return make_obs(.Working, "working-interrupt-hint", 950, content_seq)
		}
		// [900] blocked-dangerous-command
		if (strings.contains(whole_lower, "dangerous") || strings.contains(whole_lower, "approval")) &&
		   (strings.contains(whole_lower, "enter confirm") || strings.contains(whole_lower, "↑/↓ to select") || strings.contains(whole_lower, "show full command")) {
			has_allow := strings.contains(whole_lower, "allow once")
			if !has_allow {
				for ln in whole_lines {
					tr := strings.to_lower(strings.trim_left_space(ln), context.temp_allocator)
					if strings.has_prefix(tr, "▸") do tr = strings.trim_left_space(tr[len("▸"):])
					else if strings.has_prefix(tr, ">") do tr = strings.trim_left_space(tr[1:])
					if strings.has_prefix(tr, "1.") && strings.has_prefix(strings.trim_left_space(tr[2:]), "allow") {
						has_allow = true
						break
					}
				}
			}
			if has_allow do return make_obs(.Blocked_Permission, "blocked-dangerous-command", 900, content_seq)
		}
		// [890] blocked-clarification
		if strings.contains(whole_lower, "hermes needs your") || strings.contains(whole_lower, "type your answer") ||
		   strings.contains(whole_lower, "sudo password") || strings.contains(whole_lower, "skill setup") {
			return make_obs(.Blocked_Question, "blocked-clarification", 890, content_seq)
		}
		// [500] working-cancel-hint
		if strings.contains(whole_lower, "ctrl+c cancel") {
			return make_obs(.Working, "working-cancel-hint", 500, content_seq)
		}
		// [100] idle-osc-check
		if strings.has_prefix(osc_title, "✓") {
			return make_obs(.Idle, "idle-osc-check", 100, content_seq)
		}

	case .Kimi:
		// [400] blocked-approval-panel
		kimi_prompts := [?]string{
			"run this command?", "write this file?", "apply these edits?",
			"stop this task?", "ready to build with this plan?",
		}
		if strings.contains(whole_lower, "↵ confirm") {
			if term_any_contains(whole_lower, kimi_prompts[:]) {
				return make_obs(.Blocked_Permission, "blocked-approval-panel", 400, content_seq)
			}
			for ln in whole_lines {
				tr := strings.to_lower(strings.trim_space(ln), context.temp_allocator)
				if strings.has_prefix(tr, "▶") do tr = strings.trim_left_space(tr[len("▶"):])
				if strings.has_prefix(tr, "approve ") && strings.has_suffix(tr, "?") {
					return make_obs(.Blocked_Permission, "blocked-approval-panel", 400, content_seq)
				}
			}
		}
		// [390] blocked-question-panel
		if strings.contains(whole_lower, "↑↓ select") && strings.contains(whole_lower, "esc cancel") {
			for ln in whole_lines {
				tr := strings.to_lower(strings.trim_space(ln), context.temp_allocator)
				if tr == "question" || strings.has_prefix(strings.trim_left_space(ln), "? ") {
					return make_obs(.Blocked_Question, "blocked-question-panel", 390, content_seq)
				}
			}
		}
		// [300] blocked-legacy-approval
		if strings.contains(whole_lower, "requesting approval") && strings.contains(whole_lower, "reject") &&
		   (strings.contains(whole_lower, "approve once") || strings.contains(whole_lower, "approve for this session")) {
			return make_obs(.Blocked_Permission, "blocked-legacy-approval", 300, content_seq)
		}
		// [120] working-thinking
		if strings.contains(whole_lower, "kimi") && strings.contains(whole_lower, " thinking") {
			return make_obs(.Working, "working-thinking", 120, content_seq)
		}
		// [100] working-moon-spinner
		for ln in whole_lines {
			tr := strings.trim_space(ln)
			if len(tr) > 0 {
				r, sz := utf8.decode_rune_in_string(tr)
				if sz == len(tr) && r >= 0x1F311 && r <= 0x1F318 {
					return make_obs(.Working, "working-moon-spinner", 100, content_seq)
				}
			}
		}
		// [90] working-spinner-verb
		if strings.contains(whole_lower, "thinking...") || strings.contains(whole_lower, "working...") || strings.contains(whole_lower, "using ") {
			for ln in whole_lines {
				if term_starts_with_braille(strings.trim_left_space(ln)) {
					return make_obs(.Working, "working-spinner-verb", 90, content_seq)
				}
			}
		}

	case .Kiro:
		// [300] blocked-requires-approval
		if strings.contains(whole_lower, "requires approval") &&
		   (strings.contains(whole_lower, "yes, single permission") || strings.contains(whole_lower, "trust, always allow") ||
		    strings.contains(whole_lower, "no (tab to edit)") || strings.contains(whole_lower, "esc to close")) {
			return make_obs(.Blocked_Permission, "blocked-requires-approval", 300, content_seq)
		}
		// [290] blocked-subagent-approvals
		if strings.contains(whole_lower, "pending from subagents") && strings.contains(whole_lower, "tool approval") &&
		   (strings.contains(whole_lower, "approve all pending") || strings.contains(whole_lower, "configure individually")) {
			return make_obs(.Blocked_Permission, "blocked-subagent-approvals", 290, content_seq)
		}
		// [100] working-banner
		if strings.contains(whole_lower, "kiro is working") {
			return make_obs(.Working, "working-banner", 100, content_seq)
		}
		// [90] working-spinner
		if strings.contains(whole_lower, "esc to cancel") {
			for ln in whole_lines {
				tr := strings.trim_left_space(ln)
				if len(tr) > 0 {
					r, sz := utf8.decode_rune_in_string(tr)
					if (r == '◔' || r == '◑' || r == '◕' || r == '●') && sz < len(tr) && tr[sz] == ' ' {
						return make_obs(.Working, "working-spinner", 90, content_seq)
					}
				}
			}
		}

	case .Maki:
		// [980] permission-prompt
		if strings.contains(whole_lower, "permission required") &&
		   ((strings.contains(whole_lower, "y allow") && strings.contains(whole_lower, "n deny")) ||
		    strings.contains(whole_lower, "confirm allow") || strings.contains(whole_lower, "confirm deny") ||
		    (strings.contains(whole_lower, "enter deny") && strings.contains(whole_lower, "esc cancel"))) {
			return make_obs(.Blocked_Permission, "permission-prompt", 980, content_seq)
		}
		// [970] plan-complete-form
		if strings.contains(whole_lower, "plan complete") && strings.contains(whole_lower, "enter confirm") &&
		   (strings.contains(whole_lower, "space toggle parallel") || strings.contains(whole_lower, "edit plan")) {
			return make_obs(.Blocked_Question, "plan-complete-form", 970, content_seq)
		}
		// [900] status-bar-spinner-working / [850] status-bar-idle (bottom 1)
		b1 := term_region_bottom_non_empty(lines, 1)
		if len(b1) > 0 {
			ln := b1[0]
			has_mode := strings.contains(ln, " [BUILD]") || strings.contains(ln, " [PLAN]") || strings.contains(ln, " [BASH]")
			if has_mode {
				if strings.has_prefix(ln, " ") && term_contains_braille(ln) {
					return make_obs(.Working, "status-bar-spinner-working", 900, content_seq)
				}
				if strings.has_prefix(ln, " [BUILD]") || strings.has_prefix(ln, " [PLAN]") || strings.has_prefix(ln, " [BASH]") {
					return make_obs(.Idle, "status-bar-idle", 850, content_seq)
				}
			}
		}
		// [840] prompt-box-idle (bottom 3)
		b3 := term_region_bottom_non_empty(lines, 3)
		_, b3_low := term_join_lower(b3)
		if !strings.contains(b3_low, "queue another prompt") {
			has_spin := false
			has_chev := false
			for ln in b3 {
				if strings.has_prefix(ln, " ") && term_contains_braille(ln) do has_spin = true
				if strings.has_prefix(ln, "❯ ") do has_chev = true
			}
			if has_chev && !has_spin {
				return make_obs(.Idle, "prompt-box-idle", 840, content_seq)
			}
		}

	case .Qoder:
		// [300] blocked-confirmation
		if (strings.contains(whole_lower, "waiting for user confirmation") && (strings.contains(whole_lower, "yes") || strings.contains(whole_lower, "no") || strings.contains(whole_lower, "allow") || strings.contains(whole_lower, "reject"))) ||
		   (strings.contains(whole_lower, "awaiting approval") && (strings.contains(whole_lower, "allow") || strings.contains(whole_lower, "reject"))) ||
		   strings.contains(whole_lower, "permission required") || strings.contains(whole_lower, "allow once or always?") {
			return make_obs(.Blocked_Permission, "blocked-confirmation", 300, content_seq)
		}
		// [290] blocked-question
		if strings.contains(whole_lower, "asking user") || strings.contains(whole_lower, "enter your response") ||
		   strings.contains(whole_lower, "review your answers:") || strings.contains(whole_lower, "shell awaiting input") {
			return make_obs(.Blocked_Question, "blocked-question", 290, content_seq)
		}
		// [100] working-cancel-hint
		if strings.contains(whole_lower, "(esc to cancel,") {
			return make_obs(.Working, "working-cancel-hint", 100, content_seq)
		}
		// [90] working-osc-spinner
		if term_starts_with_braille(osc_title) {
			return make_obs(.Working, "working-osc-spinner", 90, content_seq)
		}

	case .Shell, .Pi, .Generic:
		// ProcessOnly manifests have no screen rules (driven by OSC 9;4 / OSC 133 / title spinner)
	}

	return {}, false
}
