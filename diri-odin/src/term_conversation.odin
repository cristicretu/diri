package diri

// Which conversation an agent in a terminal is in right now. Codex names its own, and Claude starts
// another on /clear, so the id a terminal was started with isn't enough to resume it later. Read
// when a turn ends and when the daemon stops: one small file for Claude, the open files of the
// terminal's own processes for Codex. Other agents keep the id they were started with.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// "019a…-…" from "…/rollout-2026-12-11T09-00-00-019a….jsonl".
codex_rollout_id :: proc(path: string) -> string {
	name := path[strings.last_index_byte(path, '/') + 1:]
	if !strings.has_prefix(name, "rollout-") || !strings.has_suffix(name, ".jsonl") do return ""
	name = strings.trim_suffix(name, ".jsonl")
	if len(name) < 36 + len("rollout-") do return ""
	id := name[len(name) - 36:]
	for c, i in transmute([]u8)id {
		dash := i == 8 || i == 13 || i == 18 || i == 23
		hex := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')
		if dash != (c == '-') || (!dash && !hex) do return ""
	}
	return id
}

// Terminal thread (or after it ended): takes over the id the running agent is at.
dterm_conversation_update :: proc(t: ^Dterm) {
	if !t.running || t.d1 != nil || t.ts == nil || t.ts.master_fd < 0 || (t.agent != .Claude && t.agent != .Codex) do return
	home := len(g_dup_claude_home) > 0 ? g_dup_claude_home : fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
	if l, _, has := d1_launch_from_meta(t.meta); has && len(l.cfg) > 0 do home = l.cfg
	id := tc_conversation(t.agent, tn_tcgetpgrp(t.ts.master_fd), home)
	if len(id) == 0 || id == t.resume do return
	// Claude writes a conversation down at its first message: until then the old one is worth more.
	if t.agent == .Claude && len(t.resume) > 0 && !dterm_claude_transcript_exists(id, home) do return
	delete(t.resume)
	t.resume = strings.clone(id)
	g_dterm.index_dirty = true
	fam_touch()
}
