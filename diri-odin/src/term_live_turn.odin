package diri

// A turn in progress read from the bottom of the screen, as Diri 1.0's manifests do. A resumed
// Claude (and Codex with a custom title) often sets no spinner in the window title, so the title
// alone showed a working agent as idle.

import "core:strings"

@(private = "file")
LIVE_STARS :: "*·✢✶✻✽"

// Claude: "⏵⏵ accept edits on · esc to interrupt", "✻ Thinking… (12s · …)", and the two lines it
// shows while background work keeps the turn open. Empty when no turn is running.
term_claude_live_rule :: proc(lines: []string) -> string {
	bottom := term_region_bottom_non_empty(lines, 12)
	for raw, i in bottom {
		ln := strings.trim_space(raw)
		if len(ln) == 0 do continue
		if strings.has_prefix(ln, "⏸") || strings.has_prefix(ln, "⏵") {
			if live_phrase(ln, "esc to interrupt") do return "working-live-turn"
			continue
		}
		first, n := live_first(ln)
		if !strings.contains_rune(LIVE_STARS, first) do continue
		rest := ln[n:]
		if len(rest) == 0 || (rest[0] != ' ' && rest[0] != '\t') do continue
		rest = strings.trim_left_space(rest)
		if strings.has_suffix(rest, "…") && len(rest) > len("…") do return "working-live-turn"
		if k := strings.index(rest, "…"); k > 0 && live_timer(rest[k + len("…"):]) do return "working-live-turn"
		// These two stay in the transcript once the work ends; only the one just above the prompt is live.
		if strings.has_prefix(rest, "Waiting for ") && strings.has_suffix(rest, " to finish") &&
		   (strings.contains(rest, " background agent ") || strings.contains(rest, " background agents ")) {
			if live_above_prompt(bottom[i + 1:]) do return "working-background-agents"
			continue
		}
		// "✻ Worked for 3s · 1 MCP task still running", which may wrap.
		joined := strings.join(bottom[i:min(i + 4, len(bottom))], " ", context.temp_allocator)
		words := strings.join(strings.fields(joined, context.temp_allocator), " ", context.temp_allocator)
		if (strings.contains(words, " MCP task still running") || strings.contains(words, " MCP tasks still running")) && live_above_prompt(bottom[i + 1:]) do return "working-background-mcp"
	}
	return ""
}

// Codex: 1 = its footer says the turn can be interrupted, 0 = it just finished one and shows its
// prompt, -1 = neither.
term_codex_live :: proc(lines: []string) -> int {
	bottom := term_region_bottom_non_empty(lines, 12)
	worked, prompt := false, false
	for raw in bottom {
		ln := strings.trim_space(raw)
		if strings.contains(strings.to_lower(ln, context.temp_allocator), "esc to interrupt") do return 1
		if strings.has_prefix(ln, "─") && strings.has_suffix(ln, "─") && strings.contains(ln, "─ Worked for ") do worked = true
		if strings.has_prefix(ln, "❯") || strings.has_prefix(ln, "›") do prompt = true
	}
	return worked && prompt ? 0 : -1
}

// ◐ ◑ ◒ ◓, the other spinner Claude puts in the window title.
term_starts_with_half_circle :: proc(s: string) -> bool {
	r, _ := live_first(s)
	return r >= '◐' && r <= '◓'
}

@(private = "file")
live_first :: proc(s: string) -> (rune, int) {
	for r, i in s {
		if i > 0 do break
		n := 1
		for n < len(s) && (s[n] & 0xC0) == 0x80 do n += 1
		return r, n
	}
	return 0, 0
}

@(private = "file")
live_phrase :: proc(ln, phrase: string) -> bool {
	k := strings.index(ln, phrase)
	if k < 0 do return false
	rest := ln[k + len(phrase):]
	return len(rest) == 0 || rest[0] == ' ' || strings.has_prefix(rest, "·")
}

// Only indented lines (a wrap, a "⎿ Tip") lie between a status line and the prompt box's top border.
@(private = "file")
live_above_prompt :: proc(below: []string) -> bool {
	for raw in below {
		ln := strings.trim_space(raw)
		if strings.has_prefix(ln, "─") do return true
		if len(raw) > 0 && raw[0] != ' ' && raw[0] != '\t' do return false
	}
	return false
}

// " (12s · …", " (2m …"
@(private = "file")
live_timer :: proc(s: string) -> bool {
	t := strings.trim_left_space(s)
	if len(t) == len(s) || len(t) < 4 || t[0] != '(' do return false
	k := 1
	for k < len(t) && t[k] >= '0' && t[k] <= '9' do k += 1
	if k == 1 || k + 1 >= len(t) do return false
	if t[k] != 's' && t[k] != 'm' && t[k] != 'h' do return false
	return t[k + 1] == ' ' || strings.has_prefix(t[k + 1:], "·")
}
