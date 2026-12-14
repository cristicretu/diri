package diri

import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// VISUAL_PROMPT — Ultra-Compact Agent Instruction Contract (~150 tokens)
//
// Teaches every agent (Claude, Codex, Gemini, ACP) how to emit native inline
// GPU visuals via ```visual fenced blocks, and when NOT to use them.
// Kept strictly under 900 bytes so prompt-prefix token overhead stays tiny.
// ═════════════════════════════════════════════════════════════════════════════

VISUAL_PROMPT_MAX_BYTES :: 900

// Single-line by design so CLI argv logs, remote SSH execs, and JSON/TOML quoting stay one line.
VISUAL_AGENT_PROMPT :: `Diri renders inline visuals from ` + "```visual" + ` fences. Use only when a chart, KPIs, comparison, timeline, or flow beats prose; skip simple replies. Never nest <card>. tone=good|warn|bad|info|neutral. Optional <card title="" subtitle="">. Tags: <metrics><stat label="" value="" delta="" tone=""/></metrics> <bars title="" unit=""><bar label="" value="42" max="100" tone=""/></bars> <line title="" unit="" labels="a,b"><series label="" values="1,2"/></line> <spark label="" values="1,3,2" unit="ms"/> <progress label="" value="84" max="100"/> <kv><item key="" value=""/></kv> <steps><step label="" detail="" state="done|active|pending|failed"/></steps> <flow><node id="a" label="" sub=""/><edge from="a" to="b" label=""/></flow> <compare left="" right=""><diff label="" before="" after="" tone=""/></compare> <callout tone="info" title="">text</callout>`

visual_prompt_text :: proc() -> string {
	return VISUAL_AGENT_PROMPT
}

// Formats `developer_instructions="..."` as a valid TOML key=value for `codex exec -c`.
visual_prompt_codex_toml_arg :: proc(allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `developer_instructions="`)
	src := VISUAL_AGENT_PROMPT
	for i := 0; i < len(src); i += 1 {
		b := src[i]
		switch b {
		case '\\': strings.write_string(&sb, `\\`)
		case '"':  strings.write_string(&sb, `\"`)
		case '\n': strings.write_string(&sb, `\n`)
		case '\r':
		case:      strings.write_byte(&sb, b)
		}
	}
	strings.write_byte(&sb, '"')
	return strings.to_string(sb)
}
