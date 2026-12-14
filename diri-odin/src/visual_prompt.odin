package diri

// ═════════════════════════════════════════════════════════════════════════════
// VISUAL_PROMPT — On-Demand MCP Visual Guide (zero system-prompt injection)
//
// Returned by the read-only `diri_visual_guide` MCP tool when an agent chooses
// to emit a ```visual block. Keeping this out of provider system/developer
// prompts preserves 100% KV prompt-cache hits across resumed/CLI sessions and
// never overrides user-configured Codex `developer_instructions`.
// ═════════════════════════════════════════════════════════════════════════════

VISUAL_PROMPT_MAX_BYTES :: 900

VISUAL_AGENT_PROMPT :: `Diri renders inline visuals from ` + "```visual" + ` fences. Use only when a chart, KPIs, comparison, timeline, or flow beats prose; skip simple replies. Never nest <card>. tone=good|warn|bad|info|neutral. Optional <card title="" subtitle="">. Tags: <metrics><stat label="" value="" delta="" tone=""/></metrics> <bars title="" unit=""><bar label="" value="42" max="100" tone=""/></bars> <line title="" unit="" labels="a,b"><series label="" values="1,2"/></line> <spark label="" values="1,3,2" unit="ms"/> <progress label="" value="84" max="100"/> <kv><item key="" value=""/></kv> <steps><step label="" detail="" state="done|active|pending|failed"/></steps> <flow><node id="a" label="" sub=""/><edge from="a" to="b" label=""/></flow> <compare left="" right=""><diff label="" before="" after="" tone=""/></compare> <callout tone="info" title="">text</callout>`

visual_prompt_text :: proc() -> string {
	return VISUAL_AGENT_PROMPT
}
