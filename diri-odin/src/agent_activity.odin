package diri

import "core:fmt"
import "core:hash"
import "core:strings"
import "core:testing"

// ── Agent activity ───────────────────────────────────────────────────────────
//
// What a running agent is doing right now, derived from the real stream the daemon
// forwards (`step`, `replace_step`, `delta`, `replace_text`, `done` events applied to
// the client's Store_Thread), never from a timer.
//
//   Thinking             running, nothing streamed yet, or the newest step is reasoning
//   Command/Reading/...  the newest step is a tool call ("Running `pnpm test`")
//   Writing              reply text is the newest thing that streamed
//   Awaiting_Approval    the thread has a pending outbound approval
//   Awaiting_Input       a terminal agent is blocked on the user
//
// The steps the daemon records are completion-agnostic: there is no tool_result event,
// so a tool stays the current activity until the next step or reply text arrives.
//
// Use `agent_activity(app, agent_idx)`. It is cached per agent slot and only recomputed
// when the daemon stream changes (`client.dirty_version`), so it is safe to call every
// frame for every sidebar row.

Activity_Kind :: enum {
	Idle, // not running, nothing to show
	Thinking,
	Writing,
	Working, // running, activity unknown (terminal agents, unrecognized provider steps)
	Command,
	Reading,
	Editing,
	Searching,
	Web,
	Tool,
	Awaiting_Approval,
	Awaiting_Input,
}

Agent_Activity :: struct {
	kind:       Activity_Kind,
	// Short present-tense label ("Reading 3 files"). Points into the cache (or a static
	// string); valid until the next call for the same agent after the stream changes.
	// Copy it if you need to keep it.
	label:      string,
	// Unix seconds when the current run started (the streaming assistant message's
	// `started_at`), 0 when unknown. Use `activity_elapsed_label` to render it.
	started_at: i64,
}

// Which part of the streaming message changed most recently.
Activity_Source :: enum u8 {
	None,
	Step,
	Text,
}

ACTIVITY_LABEL_CAP :: 160

Agent_Activity_Slot :: struct {
	valid:          bool,
	id_buf:         [64]u8,
	id_len:         int,
	version:        u64,
	locale:         Locale,
	optimistic:     bool,
	// Observation of the streaming assistant message, to tell which part changed last
	msg_count:      int,
	steps_len:      int,
	last_step_hash: u64,
	text_len:       int,
	source:         Activity_Source,
	// Result
	kind:           Activity_Kind,
	started_at:     i64,
	label_buf:      [ACTIVITY_LABEL_CAP]u8,
	label_len:      int,
}

// Returns the current activity of `app.agents[agent_idx]`. Cheap: cached per slot.
agent_activity :: proc(app: ^App_State, agent_idx: int) -> Agent_Activity {
	if agent_idx < 0 || agent_idx >= app.agent_count || agent_idx >= len(app.activity_cache) do return {}
	a := &app.agents[agent_idx]

	switch row_kind(a) {
	case .Terminal:
		// Terminal agents expose only the reducer status; no per-tool detail.
		if a.needs_attention do return {kind = .Awaiting_Input, label = tr(app.locale, .Activity_Needs_Input)}
		if row_working(a) do return {kind = .Working, label = tr(app.locale, .Activity_Working)}
		return {}
	case .Chat:
		// Waiting on the person (an agent question or an approval) outranks the running turn.
		if a.needs_attention do return {kind = .Awaiting_Input, label = tr(app.locale, .Activity_Needs_Input)}
	case .Browser, .Phone, .Note, .Diff, .Plugin:
		return {}
	}

	slot := &app.activity_cache[agent_idx]
	aid := agent_id(a)
	if slot.valid && slot.version == app.client.dirty_version && slot.locale == app.locale &&
	   slot.optimistic == row_working(a) && string(slot.id_buf[:slot.id_len]) == aid {
		return {kind = slot.kind, label = string(slot.label_buf[:slot.label_len]), started_at = slot.started_at}
	}

	same_agent := slot.valid && string(slot.id_buf[:slot.id_len]) == aid
	if !same_agent do slot^ = {}
	slot.valid = true
	n := min(len(aid), len(slot.id_buf))
	copy(slot.id_buf[:n], aid[:n])
	slot.id_len = n
	slot.version = app.client.dirty_version
	slot.locale = app.locale
	slot.optimistic = row_working(a)

	t := app_store_thread_for_agent(app, agent_idx)
	awaiting := t != nil && store_thread_has_pending_approval(&app.client.state, t.id)
	activity_slot_update(slot, t, row_working(a), awaiting, app.locale)
	return {kind = slot.kind, label = string(slot.label_buf[:slot.label_len]), started_at = slot.started_at}
}

// Recomputes `slot` from thread `t` (may be nil). `optimistic` is the row's
// row_working, which flips on at send time before the daemon echoes `running`.
activity_slot_update :: proc(slot: ^Agent_Activity_Slot, t: ^Store_Thread, optimistic, awaiting_approval: bool, loc: Locale) {
	slot.kind = .Idle
	slot.label_len = 0
	slot.started_at = 0

	running := t != nil && t.running
	if awaiting_approval {
		activity_slot_set(slot, .Awaiting_Approval, tr(loc, .Activity_Awaiting_Approval))
		if running do slot.started_at = activity_run_started_at(t)
		return
	}
	if !running {
		slot.msg_count = 0
		slot.source = .None
		if t != nil && (t.background || t.elsewhere) {
			activity_slot_set(slot, .Working, tr(loc, .Activity_Working)) // subagents, background commands, or T3 Code
			return
		}
		if optimistic do activity_slot_set(slot, .Thinking, tr(loc, .Activity_Thinking))
		return
	}

	m := &t.messages[len(t.messages) - 1] if len(t.messages) > 0 else nil
	if m == nil || m.from_user {
		activity_slot_set(slot, .Thinking, tr(loc, .Activity_Thinking))
		return
	}
	slot.started_at = m.started_at

	last_hash: u64 = 0
	if len(m.steps) > 0 do last_hash = hash.fnv64a(transmute([]u8)m.steps[len(m.steps) - 1])
	slot.source = activity_observe(slot, len(t.messages), len(m.steps), last_hash, len(m.text))

	provider := model_spec_by_id(len(m.model_id) > 0 ? m.model_id : t.model_id).provider
	kind, label := activity_derive(provider, m.steps[:], m.text, slot.source, loc, slot.label_buf[:])
	slot.kind = kind
	slot.label_len = len(label)
	if raw_data(label) != raw_data(slot.label_buf[:]) {
		activity_slot_set(slot, kind, label)
	}
}

// Updates the observation and returns which part of the message changed most recently.
// On the first look at a message (app start mid-run, new turn) it falls back to the
// daemon's invariant: tool steps clear the reply text, so non-empty text is newer.
activity_observe :: proc(slot: ^Agent_Activity_Slot, msg_count, steps_len: int, last_step_hash: u64, text_len: int) -> Activity_Source {
	src := slot.source
	first := slot.msg_count != msg_count
	if first {
		src = .None
		if text_len > 0 do src = .Text
		else if steps_len > 0 do src = .Step
	} else if steps_len != slot.steps_len || last_step_hash != slot.last_step_hash {
		src = .Step
	} else if text_len > slot.text_len {
		src = .Text
	}
	slot.msg_count = msg_count
	slot.steps_len = steps_len
	slot.last_step_hash = last_step_hash
	slot.text_len = text_len
	return src
}

// Pure mapping from the streaming message to (kind, label). `buf` backs formatted labels.
activity_derive :: proc(provider: Agent_Provider, steps: []string, text: string, source: Activity_Source, loc: Locale, buf: []u8) -> (Activity_Kind, string) {
	switch source {
	case .Text:
		if len(text) > 0 do return .Writing, tr(loc, .Activity_Writing)
		if len(steps) > 0 do return activity_from_steps(provider, steps, loc, buf)
	case .Step:
		if len(steps) > 0 do return activity_from_steps(provider, steps, loc, buf)
	case .None:
	}
	return .Thinking, tr(loc, .Activity_Thinking)
}

// Maps the newest step label (as written by `format_claude_tool_step` and the Codex /
// Gemini parsers in agent_runner.odin) to a present-tense activity.
activity_from_steps :: proc(provider: Agent_Provider, steps: []string, loc: Locale, buf: []u8) -> (Activity_Kind, string) {
	s := steps[len(steps) - 1]
	if subagent_record_kind(s) != 0 do return subagent_activity(steps, loc, buf) // subagents.odin

	if s == "Run command" do return .Command, "Running a command"
	if rest, ok := activity_cut(s, "Run "); ok {
		if provider == .Codex {
			return .Command, fmt.bprintf(buf, "Running `%s`", activity_unwrap_shell(rest))
		}
		// Claude: either the Bash description or the raw command; both read naturally.
		return .Command, fmt.bprintf(buf, "Running %s", rest)
	}
	if s == "Read file" || strings.has_prefix(s, "Read ") {
		reads := 0
		for i := len(steps) - 1; i >= 0 && (steps[i] == "Read file" || strings.has_prefix(steps[i], "Read ")); i -= 1 {
			reads += 1
		}
		if reads > 1 do return .Reading, fmt.bprintf(buf, "Reading %d files", reads)
		if s == "Read file" do return .Reading, "Reading a file"
		return .Reading, fmt.bprintf(buf, "Reading %s", s[len("Read "):])
	}
	if s == "Edited file" do return .Editing, "Editing a file"
	if s == "Edited files" do return .Editing, "Editing files"
	if rest, ok := activity_cut(s, "Edited "); ok do return .Editing, fmt.bprintf(buf, "Editing %s", rest)
	if s == "Wrote file" do return .Editing, "Writing a file"
	if rest, ok := activity_cut(s, "Wrote "); ok do return .Editing, fmt.bprintf(buf, "Writing %s", rest)
	if s == "Search codebase" do return .Searching, "Searching the codebase"
	if s == "Find files" do return .Searching, "Finding files"
	if s == "Web search" do return .Web, "Searching the web"
	if rest, ok := activity_cut(s, "Web search: "); ok do return .Web, fmt.bprintf(buf, "Searching the web for %s", rest)
	if rest, ok := activity_cut(s, "Search "); ok do return .Searching, fmt.bprintf(buf, "Searching for %s", rest)
	if rest, ok := activity_cut(s, "Find "); ok do return .Searching, fmt.bprintf(buf, "Finding %s", rest)
	if s == "Fetch web page" do return .Web, "Fetching a web page"
	if rest, ok := activity_cut(s, "Fetch "); ok do return .Web, fmt.bprintf(buf, "Fetching %s", rest)
	if s == "Updated plan" do return .Tool, "Updating the plan"
	if s == "Subagent task" do return .Tool, "Running a subagent"
	if strings.has_prefix(s, "Using ") || strings.contains(s, " · ") do return .Tool, s

	switch provider {
	case .Claude:
		// Claude narration is folded into steps only right before a tool step, so a
		// free-text newest step is a Bash or subagent description.
		return .Tool, s
	case .Codex:
		// Codex free-text steps are reasoning summaries.
		return .Thinking, tr(loc, .Activity_Thinking)
	case .Gemini:
		// Raw agy step types; not meaningful to show.
		return .Working, tr(loc, .Activity_Working)
	case .Grok, .Acp:
		// Free-text ACP steps are the agent's thought summaries (acp_driver.odin).
		return .Thinking, tr(loc, .Activity_Thinking)
	}
	return .Working, tr(loc, .Activity_Working)
}

// Live label + elapsed meta for a running agent, ready to draw. `buf` backs the meta.
// Falls back to "Thinking" when the caller knows the agent runs but no thread is synced yet.
agent_activity_display :: proc(app: ^App_State, agent_idx: int, buf: []u8) -> (label: string, meta: string) {
	act := agent_activity(app, agent_idx)
	label = act.label
	if act.kind == .Idle || len(label) == 0 do label = tr(app.locale, .Activity_Thinking)
	meta = activity_elapsed_label(act.started_at, diri_now_unix(), buf)
	return
}

// A chat waiting on the person already shows its question or approval card above the composer,
// so the transcript's working line stays quiet instead of repeating it.
agent_activity_card_shown :: proc(app: ^App_State, agent_idx: int) -> bool {
	return agent_idx >= 0 && agent_idx < app.agent_count && row_kind(&app.agents[agent_idx]) == .Chat && app.agents[agent_idx].needs_attention
}

// Draws the running-agent indicator row (matrix loader, activity label, elapsed time).
// Returns the row height.
draw_agent_activity_row :: proc(dl: ^Draw_List, x, y, max_w: f32, app: ^App_State, agent_idx: int, th: ^Theme) -> f32 {
	if agent_activity_card_shown(app, agent_idx) do return 0
	ebuf: [32]u8
	mbuf: [40]u8
	label, elapsed := agent_activity_display(app, agent_idx, ebuf[:])
	meta := len(elapsed) > 0 ? fmt.bprintf(mbuf[:], "· %s", elapsed) : ""
	return draw_ff_thinking_indicator(dl, x, y, max_w, app.elapsed_sec, label, meta, th, app.size_tier)
}

// Formats elapsed run time: "42s", "1m 12s",
// "1h 4m 2s". Returns "" when `started_at` is unknown.
activity_elapsed_label :: proc(started_at, now: i64, buf: []u8) -> string {
	if started_at <= 0 do return ""
	secs := max(0, now - started_at)
	if secs < 60 do return fmt.bprintf(buf, "%ds", secs)
	h := secs / 3600
	m := (secs % 3600) / 60
	s := secs % 60
	if h == 0 do return fmt.bprintf(buf, "%dm %ds", m, s)
	return fmt.bprintf(buf, "%dh %dm %ds", h, m, s)
}

@(private = "file")
activity_slot_set :: proc(slot: ^Agent_Activity_Slot, kind: Activity_Kind, label: string) {
	slot.kind = kind
	n := min(len(label), len(slot.label_buf))
	for n > 0 && n < len(label) && (label[n] & 0xC0) == 0x80 do n -= 1
	copy(slot.label_buf[:n], label[:n])
	slot.label_len = n
}

@(private = "file")
activity_run_started_at :: proc(t: ^Store_Thread) -> i64 {
	if len(t.messages) == 0 do return 0
	m := &t.messages[len(t.messages) - 1]
	return m.from_user ? 0 : m.started_at
}

@(private = "file")
activity_cut :: proc(s, prefix: string) -> (string, bool) {
	if !strings.has_prefix(s, prefix) || len(s) == len(prefix) do return "", false
	return s[len(prefix):], true
}

// Codex reports commands as run through a login shell (`/bin/zsh -lc 'pnpm test'`);
// show only the user-facing command.
activity_unwrap_shell :: proc(cmd: string) -> string {
	c := cmd
	for w in ([]string{"/bin/zsh -lc ", "/bin/bash -lc ", "bash -lc ", "zsh -lc ", "/bin/sh -c ", "sh -c "}) {
		if strings.has_prefix(c, w) {
			c = c[len(w):]
			if len(c) > 0 && (c[0] == '\'' || c[0] == '"') {
				q := c[0]
				c = c[1:]
				if len(c) > 0 && c[len(c) - 1] == q do c = c[:len(c) - 1]
			}
			break
		}
	}
	return c
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_agent_activity_step_labels :: proc(t: ^testing.T) {
	buf: [ACTIVITY_LABEL_CAP]u8
	Case :: struct {
		provider: Agent_Provider,
		steps:    []string,
		kind:     Activity_Kind,
		label:    string,
	}
	cases := []Case{
		{.Claude, {"Run pnpm test"}, .Command, "Running pnpm test"},
		{.Claude, {"Run command"}, .Command, "Running a command"},
		{.Codex, {"Run /bin/zsh -lc 'pnpm test'"}, .Command, "Running `pnpm test`"},
		{.Codex, {"Run cargo build"}, .Command, "Running `cargo build`"},
		{.Claude, {"Read main.odin"}, .Reading, "Reading main.odin"},
		{.Claude, {"Edited src/a.odin", "Read a.odin", "Read b.odin", "Read file"}, .Reading, "Reading 3 files"},
		{.Claude, {"Read file"}, .Reading, "Reading a file"},
		{.Claude, {"Edited src/main.odin"}, .Editing, "Editing src/main.odin"},
		{.Codex, {"Edited files"}, .Editing, "Editing files"},
		{.Claude, {"Wrote notes.md"}, .Editing, "Writing notes.md"},
		{.Claude, {"Search foo in src"}, .Searching, "Searching for foo in src"},
		{.Claude, {"Search codebase"}, .Searching, "Searching the codebase"},
		{.Claude, {"Find **/*.odin"}, .Searching, "Finding **/*.odin"},
		{.Claude, {"Web search"}, .Web, "Searching the web"},
		{.Claude, {"Web search: odin hash"}, .Web, "Searching the web for odin hash"},
		{.Claude, {"Fetch odin-lang.org"}, .Web, "Fetching odin-lang.org"},
		{.Claude, {"Updated plan"}, .Tool, "Updating the plan"},
		{.Claude, {"Dirijor · spawn agent"}, .Tool, "Dirijor · spawn agent"},
		{.Gemini, {"Using read_file"}, .Tool, "Using read_file"},
		{.Claude, {"Install dependencies"}, .Tool, "Install dependencies"},
		{.Codex, {"**Inspecting the sidebar code**"}, .Thinking, "Thinking"},
		{.Gemini, {"PLANNER_RESPONSE"}, .Working, "Working"},
	}
	for c in cases {
		kind, label := activity_derive(c.provider, c.steps, "", .Step, .EN, buf[:])
		testing.expectf(t, kind == c.kind && label == c.label, "%v: got (%v, %q), want (%v, %q)", c.steps, kind, label, c.kind, c.label)
	}
}

@(test)
test_agent_activity_stream_sequence :: proc(t: ^testing.T) {
	// Replays a Claude turn as the client sees it: placeholder, narration delta, tool
	// step (text demoted), upgraded tool label, then the reply streaming.
	th := Store_Thread{running = true, model_id = "claude-haiku-4-5"}
	defer delete(th.messages)
	append(&th.messages, Store_Message{from_user = true, text = "fix it"})
	append(&th.messages, Store_Message{from_user = false, model_id = "claude-haiku-4-5", started_at = 1000})
	defer delete(th.messages[1].steps)
	m := &th.messages[1]
	slot: Agent_Activity_Slot

	step :: proc(slot: ^Agent_Activity_Slot, th: ^Store_Thread) -> (Activity_Kind, string) {
		activity_slot_update(slot, th, true, false, .EN)
		return slot.kind, string(slot.label_buf[:slot.label_len])
	}

	k, l := step(&slot, &th)
	testing.expect_value(t, k, Activity_Kind.Thinking)
	testing.expect_value(t, l, "Thinking")
	testing.expect_value(t, slot.started_at, i64(1000))

	m.text = "Let me look."
	k, l = step(&slot, &th)
	testing.expect_value(t, k, Activity_Kind.Writing)

	m.text = ""
	append(&m.steps, "Let me look.", "Run command")
	k, l = step(&slot, &th)
	testing.expect_value(t, l, "Running a command")

	m.steps[1] = "Run pnpm test" // replace_step upgrade
	k, l = step(&slot, &th)
	testing.expect_value(t, k, Activity_Kind.Command)
	testing.expect_value(t, l, "Running pnpm test")

	m.text = "All green."
	k, l = step(&slot, &th)
	testing.expect_value(t, l, "Writing")

	// Codex reasoning arriving after text makes it Thinking again (text not cleared).
	th.model_id = "gpt-6.2-sol"
	m.model_id = ""
	append(&m.steps, "**Double-checking**")
	k, l = step(&slot, &th)
	testing.expect_value(t, k, Activity_Kind.Thinking)

	// Pending approval wins over everything.
	activity_slot_update(&slot, &th, true, true, .EN)
	testing.expect_value(t, slot.kind, Activity_Kind.Awaiting_Approval)
	testing.expect_value(t, string(slot.label_buf[:slot.label_len]), "Waiting for approval")

	// Done: idle, no label.
	th.running = false
	activity_slot_update(&slot, &th, false, false, .EN)
	testing.expect_value(t, slot.kind, Activity_Kind.Idle)
	testing.expect_value(t, slot.label_len, 0)

	// Sent but daemon has not echoed `running` yet: optimistic Thinking, no timer.
	activity_slot_update(&slot, &th, true, false, .EN)
	testing.expect_value(t, slot.kind, Activity_Kind.Thinking)
	testing.expect_value(t, slot.started_at, i64(0))

	// First look mid-run (app restarted): text present means Writing.
	th.running = true
	fresh: Agent_Activity_Slot
	activity_slot_update(&fresh, &th, true, false, .EN)
	testing.expect_value(t, fresh.kind, Activity_Kind.Writing)
}

@(test)
test_agent_activity_elapsed_label :: proc(t: ^testing.T) {
	buf: [32]u8
	testing.expect_value(t, activity_elapsed_label(0, 100, buf[:]), "")
	testing.expect_value(t, activity_elapsed_label(100, 142, buf[:]), "42s")
	testing.expect_value(t, activity_elapsed_label(100, 172, buf[:]), "1m 12s")
	testing.expect_value(t, activity_elapsed_label(100, 100 + 3600 + 240 + 2, buf[:]), "1h 4m 2s")
	testing.expect_value(t, activity_elapsed_label(200, 100, buf[:]), "0s")
}
