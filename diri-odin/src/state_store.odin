package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

Agent_Provider :: enum {
	Claude,
	Codex,
	Gemini,
	Grok,
	Acp, // any Agent Client Protocol agent (acp_driver.odin); the agent is in the model ID
}

Model_Spec :: struct {
	id:       string,
	label:    string,
	short:    string,
	provider: Agent_Provider,
	logo_id:  Logo_Kind,
	efforts:  Effort_Set,   // reasoning levels the CLI reports for this model (empty = none)
	default_effort: Effort_Level, // level the plain ID runs at (agy effort variants), else Default
	effort:   Effort_Level, // requested level for a run (set per send; catalog entries keep Default)
}

MAX_MODELS :: 40 // 5 providers * MODEL_LISTED_PER_PROVIDER

Model_Str_Storage :: struct {
	id:    [64]u8,
	label: [64]u8,
	short: [48]u8,
}

DEFAULT_MODEL_ID :: "claude-haiku-4-5"

// The model catalog (real models reported by the installed CLIs) lives in model_catalog.odin.

provider_name :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "claude"
	case .Codex:  return "codex"
	case .Gemini: return "gemini"
	case .Grok:   return "grok"
	case .Acp:    return "acp"
	}
	return "claude"
}

// state.json and the app name providers with provider_name; "" = none has answered yet.
provider_from_name :: proc(s: string) -> (Agent_Provider, bool) {
	switch s {
	case "claude": return .Claude, true
	case "codex":  return .Codex, true
	case "gemini": return .Gemini, true
	case "grok", "grok-build", "cursor": return .Grok, true
	case "acp":    return .Acp, true
	}
	return .Claude, false
}

provider_parse :: proc(s: string) -> Maybe(Agent_Provider) {
	if p, ok := provider_from_name(s); ok do return p
	return nil
}

provider_wire :: proc(p: Maybe(Agent_Provider)) -> string {
	if v, ok := p.?; ok do return provider_name(v)
	return ""
}

Thread_Kind :: enum u8 {
	Unset, // sent from the composer; the key is left out of state.json
	Chat,  // opened by an agent, a tag or a branch
	Other, // a kind this version doesn't know: kept out of the lists of chats
}

thread_kind_parse :: proc(s: string) -> Thread_Kind {
	switch s {
	case "":     return .Unset
	case "chat": return .Chat
	}
	return .Other
}

thread_kind_wire :: proc(k: Thread_Kind) -> string {
	switch k {
	case .Unset: return ""
	case .Chat:  return "chat"
	case .Other: return "other"
	}
	return ""
}

// Where a reply an agent drafted goes (events.odin).
Outbound_Action :: enum u8 {
	Webhook_Post, // also anything unnamed or unknown
	Slack_Reply,
	Github_Comment,
	Linear_Comment,
}

@(rodata)
OUTBOUND_ACTION_WIRE := [Outbound_Action]string {
	.Webhook_Post   = "webhook_post",
	.Slack_Reply    = "slack_reply",
	.Github_Comment = "github_comment",
	.Linear_Comment = "linear_comment",
}

outbound_action_parse :: proc(s: string) -> Outbound_Action {
	for w, a in OUTBOUND_ACTION_WIRE do if w == s do return a
	return .Webhook_Post
}

Followup_Mode :: enum {
	Queue, // Default: Enter queues while running, ⌘Enter steers!
	Steer, // Enter steers immediately while running, ⌘Enter queues!
}

// What ⌘Enter does: the opposite of plain Enter.
followup_other :: proc(m: Followup_Mode) -> Followup_Mode {
	switch m {
	case .Queue: return .Steer
	case .Steer: return .Queue
	}
	return .Queue
}

// A send's "mode". nil = follow the setting; the key is then left out, or says "auto".
send_mode_wire :: proc(m: Followup_Mode) -> string {
	switch m {
	case .Queue: return "queue"
	case .Steer: return "steer"
	}
	return "queue"
}

send_mode_parse :: proc(s: string) -> Maybe(Followup_Mode) {
	switch s {
	case "queue": return .Queue
	case "steer": return .Steer
	}
	return nil
}

Store_Prefs :: struct {
	onboarding_completed:  bool,
	start_in_terminal:     bool, // ⌘N opens a terminal (Settings › General › Start in)
	confirm_close:         bool, // Settings › General › Ask before closing a session
	dark_mode:             bool,
	theme_preset:          Theme_Preset,
	tint_surfaces:         bool,
	full_width:            bool,
	ui_zoom:               f32, // [UI_ZOOM_MIN, UI_ZOOM_MAX]
	sidebar_side:          Sidebar_Side,
	sidebar_width:         f32, // [SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX]
	size_tier:             Size_Tier,
	locale:                Locale,
	alerts_on:             bool,
	sounds_on:             bool,
	followup_mode:         Followup_Mode,
	default_model:         string,
	last_active_thread_id: string,
	auto_speak:            bool, // compat mirror: true when speak_mode == "all_chats"
	speak_mode:            string, // "per_chat" (default), "all_chats", or "off"
	tts_voice:             string, // "" = System, or "pocket:<slug>" (pocket_tts.odin)
	theme_auto:            bool,   // built-in themes follow the macOS appearance (themes.odin)
	theme_id:              string, // selected custom theme id; empty = built-in preset
	notify_bg_only:        bool,   // alerts only while Diri is in the background (alerts.odin)
	notify_sounds:         string, // "Glass,Basso,Ping": finished, failed, needs input; "" name = none
	working_mark:          Mark_Pattern, // how working marks move (mark_patterns.odin)
	term_font_pt:          f32,            // terminal text size (term_font.odin); 0 = the default
	term_font_family:      string,         // custom terminal font family (term_font.odin); "" = system monospace
	code_font_family:      string,         // custom code/diff monospace font family (term_font.odin); "" = system monospace
	chat_text_size:        Chat_Text_Size, // independent chat transcript text size (term_font.odin)
	preferred_editor:      string,         // explicit preferred editor id (workspace_panel.odin); "" = Automatic
	screensaver_off:       bool,           // Settings › Appearance › Screensaver turned off (screensaver.odin)
	prompt_suggestions:    bool,   // Opt-in follow-up predictions for Claude (off by default: adds a full-context turn)
	auto_resume_turns:     bool,   // Settings › General › Resume interrupted sessions (turn_resume.odin; default true)
}

Store_Group :: struct {
	name: string,
	path: string,
	perm_mode: Perm_Mode, // default for new chats in this project (approvals.odin)
}

Store_Message :: struct {
	from_user:          bool,
	model_id:           string,
	text:               string,
	steps:              [dynamic]string,
	step_meta:          [dynamic]Step_Meta, // each step's kind, parallel to steps, may be shorter (work_log.odin)
	attachments:        [dynamic]string,
	att_refs:           int, // ATT_REFS_V1: "[Image N]" in text is attachment N, drawn in place (inline_images.odin); 0 = text as typed
	started_at:         i64,
	worked_secs:        int,
	mention:            Message_Mention_Info,
	// Runtime-only UI state (not serialized to disk; finished chats default collapsed!)
	steps_user_toggled: bool,
	steps_expanded:     bool,
	steps_scroll_y:     f32,
	user_open:          bool, // a long sent message shown whole (user_fold.odin)
	fold:               Fold_Motion, // and on its way there or back
	asked:              [dynamic]Message_Ask_Answer, // answered agent questions (ask_user.odin)
	jid:                string, // journal id (thread_journal.odin); "" for messages older than the journal
	// Runtime-only amortized append state for streaming deltas (turns O(N^2) concat into O(N)).
	stream_buf_ptr:     rawptr,
	stream_buf_len:     int,
	stream_buf_cap:     int,
}

// Appends `delta` onto `m.text` in amortized O(1) time without leaking or breaking callers that
// replace `m.text` directly: capacity is reused only when `raw_data(m.text)` and `len(m.text)`
// match the last buffer we allocated.
store_message_append_text :: proc(m: ^Store_Message, delta: string) {
	if m == nil || len(delta) == 0 do return
	cur_len := len(m.text)
	if len(delta) > max(int) - cur_len do return
	new_len := cur_len + len(delta)
	owned := m.stream_buf_ptr != nil && raw_data(m.text) == m.stream_buf_ptr && cur_len == m.stream_buf_len
	if owned && new_len <= m.stream_buf_cap {
		dst := ([^]u8)(m.stream_buf_ptr)
		copy(dst[cur_len:new_len], delta)
		m.text = string(dst[:new_len])
		m.stream_buf_len = new_len
		return
	}
	// If another caller replaced or cleared `m.text` (e.g. daemon_demote_text_into_steps),
	// `m.stream_buf_cap` is stale and must not be doubled repeatedly across tool calls.
	base_cap := owned ? m.stream_buf_cap : 0
	doubled := base_cap <= max(int) / 2 ? base_cap * 2 : new_len
	new_cap := max(256, max(doubled, new_len))
	buf, alloc_err := make([]u8, new_cap)
	if alloc_err != nil || len(buf) < new_len {
		if new_cap > new_len {
			buf, alloc_err = make([]u8, new_len)
			new_cap = len(buf)
		}
		if alloc_err != nil || len(buf) < new_len do return
	}
	if cur_len > 0 do copy(buf[:cur_len], m.text)
	copy(buf[cur_len:new_len], delta)
	delete(m.text)
	m.text = string(buf[:new_len])
	m.stream_buf_ptr = raw_data(buf)
	m.stream_buf_len = new_len
	m.stream_buf_cap = new_cap
}

Queued_Message :: struct {
	id:          string,
	prompt:      string,
	model_id:    string,
	cwd:         string,
	attachments: [dynamic]string,
	queued_at:   i64,
	effort:      Effort_Level,
	extra_args:  string,
	jid:         string, // journal id of the prompt (thread_journal.odin)
	by:          string, // session that queued it; "" = the person (term_family.odin)
	steer:       bool, // Next: the person pressed Steer and it could not go yet (followup_queue.odin)
}

queued_message_destroy :: proc(q: ^Queued_Message) {
	delete(q.jid)
	delete(q.by)
	delete(q.extra_args)
	delete(q.id)
	delete(q.prompt)
	delete(q.model_id)
	delete(q.cwd)
	for a in q.attachments do delete(a)
	delete(q.attachments)
	q^ = {}
}

Approval_Status :: enum {
	Pending,
	Approved,
	Dismissed,
	Failed,
}

approval_status_str :: proc(st: Approval_Status) -> string {
	switch st {
	case .Pending:   return "pending"
	case .Approved:  return "approved"
	case .Dismissed: return "dismissed"
	case .Failed:    return "failed"
	}
	return "pending"
}

approval_status_from_str :: proc(s: string) -> Approval_Status {
	switch s {
	case "approved":  return .Approved
	case "dismissed": return .Dismissed
	case "failed":    return .Failed
	}
	return .Pending
}

Pending_Approval :: struct {
	id:               string,
	thread_id:        string,
	source_name:      string,
	action_kind:      Outbound_Action,
	target_label:     string,
	channel_or_url:   string,
	thread_ts_or_ref: string,
	draft_text:       string,
	status:           Approval_Status,
	error_msg:        string,
	created_ms:       i64,
}

pending_approval_destroy :: proc(a: ^Pending_Approval) {
	delete(a.id)
	delete(a.thread_id)
	delete(a.source_name)
	delete(a.target_label)
	delete(a.channel_or_url)
	delete(a.thread_ts_or_ref)
	delete(a.draft_text)
	delete(a.error_msg)
	a^ = {}
}

pending_approval_clone :: proc(a: ^Pending_Approval, allocator := context.allocator) -> Pending_Approval {
	return Pending_Approval{
		id               = strings.clone(a.id, allocator),
		thread_id        = strings.clone(a.thread_id, allocator),
		source_name      = strings.clone(a.source_name, allocator),
		action_kind      = a.action_kind,
		target_label     = strings.clone(a.target_label, allocator),
		channel_or_url   = strings.clone(a.channel_or_url, allocator),
		thread_ts_or_ref = strings.clone(a.thread_ts_or_ref, allocator),
		draft_text       = strings.clone(a.draft_text, allocator),
		status           = a.status,
		error_msg        = strings.clone(a.error_msg, allocator),
		created_ms       = a.created_ms,
	}
}

Store_Thread :: struct {
	id:                      string,
	parent_id:               string,
	kind:                    Thread_Kind,
	group_idx:               int, // into Store_State.groups, -1 = no project
	title:                   string,
	cwd:                     string,
	model_id:                string,
	extra_args:              string, // optional per-session/per-schedule CLI launch arguments
	last_provider:           Maybe(Agent_Provider),
	claude_sid:              string,
	codex_sid:               string,
	suggestion:              string, // client only, for the last completed reply
	gemini_sid:              string,
	grok_sid:                string,
	running:                 bool,
	pinned:                  bool,
	archived:                bool,
	named:                   bool, // the person chose the title (session_rename.odin): nothing else changes it
	last_error:              string,
	gemini_retrying:         bool, // waiting for Gemini to resume
	updated_at:              i64,
	parent_synced_msg_count: int,
	// Reactive Event Engine routing & provenance taint state
	event_route_id:          string,
	event_thread_key:        string,
	tainted:                 bool,
	taint_source:            string,
	taint_since_ms:          i64,
	messages:                [dynamic]Store_Message,
	queued:                  [dynamic]Queued_Message,
	// Context window usage reported by the agent CLI (limits.odin); 0 = unknown
	ctx_used_tokens:         i64,
	ctx_window_tokens:       i64,
	ctx_model:               string,
	// Chat on a host (remote_chat.odin): ssh target, host-side checkout ("" = the host finds
	// the clone of `origin` under $HOME)
	host:                    string,
	remote_cwd:              string,
	origin:                  string,
	cwd_fixed:               bool, // moved to this Mac (machine_move.odin): turns run in `cwd`, not the folder a send names
	pending_ask:             Pending_Ask, // question waiting for the person (ask_user.odin)
	closed_bg:               bool, // closed while its agent works: hidden from apps, finishes into history (thread_journal.odin)
	relay_held:              bool, // the person stopped it: replies for its agent wait for their next message (group_chat.odin)
	relay_check:             bool, // daemon only, never saved: look for replies to give its agent (daemon_relay_pump)
	limit:                   Thread_Limit, // paused for a usage limit (usage_limit.odin)
	auto:                    Auto_Resume,  // its agent was killed: continues by itself (auto_resume.odin)
	turn_resume:             Thread_Turn_Resume, // crash/reboot/OOM/update auto-resume state (turn_resume.odin)
	acp_agent:               string, // ACP agent model ID that owns acp_sid (acp_driver.odin)
	acp_sid:                 string, // that agent's ACP sessionId, for session/load
	perm_mode:               Perm_Mode,             // approvals.odin; Unset = project default
	code_mode:               bool,                  // Claude Code Mode, fixed once its session starts (code_mode.odin)
	tool_approvals:          [dynamic]Tool_Approval, // queued permission requests (approvals.odin)
	setup_cards:             [dynamic]Setup_Card,    // inline integration setup cards (setup_card.odin)
	// From the daemon only, never saved (live_turns.odin); `running` = the main agent is in a turn
	background:              bool, // ... it is not, but subagents or commands it started are
	live_ok:                 bool, // a message goes into the running process
	steer_ok:                bool, // a steer would not have to wait
	queue_held:              bool, // queued messages wait for the person (followup_queue.odin)
	live_from:               int,  // first message of the running process, -1 = none
	live_pid:                i32,  // local daemon agent process pid (transient, never saved; memory_pressure.odin)
	turn_by:                 string, // session that started the latest turn; "" = the person, a schedule or an event (term_family.odin)
	task_by:                 string, // who gave its agent the work it is on: "" = the person, or its parent session (group_chat.odin)
	notify_on_completion:    bool,   // diri_open_session(notify_on_completion=true): wake notify_caller_id when run finishes
	notify_caller_id:        string, // caller session id to notify when this child session finishes
	notify_completion_sent:  bool,   // idempotency guard: true once completion notice has been queued
	// Team workflow metadata (additive; omitted when empty, team_workflow.odin)
	team_id:                 string,
	team_role:               string, // "lead" | "worker" | "reviewer" | "tester" | ""
	owned_worktree:          string, // worktree path owned by this thread/worker
	// In the app only: what of `messages` has arrived (state_tail.odin)
	wire:                    Thread_Wire,
	load_from:               int, // messages below this are still to be fetched
	load_hash:               State_Chain,
	blank:                   int, // messages below this have nothing to show yet
}

Store_State :: struct {
	prefs:             Store_Prefs,
	groups:            [dynamic]Store_Group,
	threads:           [dynamic]Store_Thread,
	pending_approvals: [dynamic]Pending_Approval,
	approval_rules:    [dynamic]Approval_Rule, // "Allow always" per project (approvals.odin)
	perm_default:      Perm_Mode,              // Settings > New chats start in; Unset = PERM_MODE_DEFAULT (approvals.odin)
}

store_prefs_default :: proc() -> Store_Prefs {
	return Store_Prefs{
		onboarding_completed = false,
		dark_mode            = true,
		ui_zoom              = 1.0,
		sidebar_width        = 244.0,
		alerts_on            = true,
		sounds_on            = true,
		auto_resume_turns    = true,
		default_model        = strings.clone(DEFAULT_MODEL_ID),
	}
}

store_prefs_destroy :: proc(p: ^Store_Prefs) {
	delete(p.default_model)
	p.default_model = ""
	delete(p.last_active_thread_id)
	p.last_active_thread_id = ""
	delete(p.theme_id)
	p.theme_id = ""
	delete(p.notify_sounds)
	p.notify_sounds = ""
	delete(p.term_font_family)
	p.term_font_family = ""
	delete(p.code_font_family)
	p.code_font_family = ""
	delete(p.preferred_editor)
	p.preferred_editor = ""
	delete(p.tts_voice)
	p.tts_voice = ""
	delete(p.speak_mode)
	p.speak_mode = ""
}

store_message_destroy :: proc(m: ^Store_Message) {
	delete(m.model_id)
	delete(m.text)
	for s in m.steps do delete(s)
	delete(m.steps)
	delete(m.step_meta)
	for a in m.attachments do delete(a)
	delete(m.attachments)
	message_mention_info_destroy(&m.mention)
	ask_message_destroy(m)
	delete(m.jid)
	m^ = {}
}

store_thread_destroy :: proc(t: ^Store_Thread) {
	delete(t.id)
	delete(t.parent_id)
	delete(t.title)
	delete(t.cwd)
	delete(t.model_id)
	delete(t.extra_args)
	delete(t.claude_sid)
	delete(t.codex_sid)
	delete(t.suggestion)
	delete(t.gemini_sid)
	delete(t.grok_sid)
	delete(t.last_error)
	delete(t.event_route_id)
	delete(t.event_thread_key)
	delete(t.taint_source)
	delete(t.ctx_model)
	delete(t.host)
	delete(t.remote_cwd)
	delete(t.origin)
	delete(t.acp_agent)
	delete(t.acp_sid)
	delete(t.turn_by)
	delete(t.task_by)
	delete(t.notify_caller_id)
	delete(t.team_id)
	delete(t.team_role)
	delete(t.owned_worktree)
	pending_ask_destroy(&t.pending_ask)
	approvals_thread_destroy(t)
	setup_cards_thread_destroy(t)
	for &m in t.messages do store_message_destroy(&m)
	delete(t.messages)
	for &q in t.queued do queued_message_destroy(&q)
	delete(t.queued)
	t^ = {}
}

store_state_init :: proc(s: ^Store_State) {
	s^ = Store_State{
		prefs = store_prefs_default(),
	}
}

store_state_destroy :: proc(s: ^Store_State) {
	store_prefs_destroy(&s.prefs)
	for &g in s.groups {
		delete(g.name)
		delete(g.path)
	}
	delete(s.groups)
	for &t in s.threads {
		store_thread_destroy(&t)
	}
	delete(s.threads)
	for &pa in s.pending_approvals {
		pending_approval_destroy(&pa)
	}
	delete(s.pending_approvals)
	approvals_state_destroy(s)
	s^ = {}
}

store_find_pending_approval :: proc(s: ^Store_State, approval_id: string) -> int {
	for &pa, idx in s.pending_approvals {
		if pa.id == approval_id do return idx
	}
	return -1
}

store_thread_has_pending_approval :: proc(s: ^Store_State, thread_id: string) -> bool {
	if len(thread_id) == 0 do return false
	for &pa in s.pending_approvals {
		if pa.thread_id == thread_id && pa.status == .Pending do return true
	}
	return false
}

store_find_thread :: proc(s: ^Store_State, thread_id: string) -> int {
	for &t, idx in s.threads {
		if t.id == thread_id do return idx
	}
	return -1
}

// As store_find_thread, trying where it was last time first: tokens arrive many to one reply.
store_find_thread_near :: proc(s: ^Store_State, thread_id: string, at: ^int) -> int {
	if at^ < 0 || at^ >= len(s.threads) || s.threads[at^].id != thread_id do at^ = store_find_thread(s, thread_id)
	return at^
}

// Thread id -> index, for a pass that looks up many. Keys point into `s`: use it before `s` changes.
store_thread_index :: proc(s: ^Store_State) -> map[string]int {
	m := make(map[string]int, len(s.threads), context.temp_allocator)
	for &t, i in s.threads do if t.id not_in m do m[t.id] = i
	return m
}

// ── Isolated Storage Paths (~/.diri-odin/) ───────────────────────────────────

@(thread_local)
g_test_data_dir: string // one test's own ~/.diri-odin; only read in tests

diri_data_dir :: proc(allocator := context.allocator) -> string {
	when ODIN_TEST { // tests never touch the person's ~/.diri-odin (MCP configs, journal, state)
		if len(g_test_data_dir) > 0 do return strings.clone(g_test_data_dir, allocator)
		tmp := strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/")
		return fmt.aprintf("%s/diri-odin-test-data", len(tmp) > 0 ? tmp : "/tmp", allocator = allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return strings.clone("/tmp/.diri-odin", allocator)
	return fmt.aprintf("%s/.diri-odin", home, allocator = allocator)
}

diri_ensure_data_dir :: proc() -> string {
	dir := diri_data_dir(context.temp_allocator)
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	diri_posix_mkdir_0700(cdir)
	return dir
}

diri_default_sock_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/daemon.sock", diri_ensure_data_dir(), allocator = allocator)
}

diri_default_state_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/state.json", diri_ensure_data_dir(), allocator = allocator)
}

diri_default_log_path :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("%s/daemon.log", diri_ensure_data_dir(), allocator = allocator)
}

// ── Clean JSON Encoder Helpers ───────────────────────────────────────────────

json_write_str :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	run := 0
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b >= 0x20 && b != '"' && b != '\\' do continue
		strings.write_string(sb, s[run:i])
		run = i + 1
		switch b {
		case '"':  strings.write_string(sb, "\\\"")
		case '\\': strings.write_string(sb, "\\\\")
		case '\n': strings.write_string(sb, "\\n")
		case '\r': strings.write_string(sb, "\\r")
		case '\t': strings.write_string(sb, "\\t")
		case '\b': strings.write_string(sb, "\\b")
		case '\f': strings.write_string(sb, "\\f")
		case:      fmt.sbprintf(sb, "\\u%04x", int(b))
		}
	}
	strings.write_string(sb, s[run:])
	strings.write_byte(sb, '"')
}

json_write_prefs :: proc(sb: ^strings.Builder, p: ^Store_Prefs) {
	strings.write_string(sb, "{\"onboarding_completed\":")
	strings.write_string(sb, p.onboarding_completed ? "true" : "false")
	strings.write_string(sb, ",\"dark_mode\":")
	strings.write_string(sb, p.dark_mode ? "true" : "false")
	fmt.sbprintf(sb, ",\"theme_preset\":%d", int(p.theme_preset))
	strings.write_string(sb, ",\"tint_surfaces\":")
	strings.write_string(sb, p.tint_surfaces ? "true" : "false")
	strings.write_string(sb, ",\"full_width\":")
	strings.write_string(sb, p.full_width ? "true" : "false")
	fmt.sbprintf(sb, ",\"ui_zoom\":%.2f", p.ui_zoom)
	fmt.sbprintf(sb, ",\"sidebar_side\":%d", int(p.sidebar_side))
	fmt.sbprintf(sb, ",\"sidebar_width\":%.1f", p.sidebar_width)
	fmt.sbprintf(sb, ",\"size_tier\":%d", int(p.size_tier))
	fmt.sbprintf(sb, ",\"locale\":%d", int(p.locale))
	strings.write_string(sb, ",\"alerts_on\":")
	strings.write_string(sb, p.alerts_on ? "true" : "false")
	strings.write_string(sb, ",\"sounds_on\":")
	strings.write_string(sb, p.sounds_on ? "true" : "false")
	strings.write_string(sb, ",\"auto_speak\":")
	strings.write_string(sb, p.auto_speak ? "true" : "false")
	fmt.sbprintf(sb, ",\"followup_mode\":%d", int(p.followup_mode))
	strings.write_string(sb, ",\"default_model\":")
	json_write_str(sb, len(p.default_model) > 0 ? p.default_model : DEFAULT_MODEL_ID)
	if len(p.last_active_thread_id) > 0 {
		strings.write_string(sb, ",\"last_active_thread_id\":")
		json_write_str(sb, p.last_active_thread_id)
	}
	if p.theme_auto do strings.write_string(sb, ",\"theme_auto\":true")
	if p.start_in_terminal do strings.write_string(sb, ",\"start_in_terminal\":true")
	if p.confirm_close do strings.write_string(sb, ",\"confirm_close\":true")
	if p.screensaver_off do strings.write_string(sb, ",\"screensaver_off\":true")
	if p.prompt_suggestions do strings.write_string(sb, ",\"prompt_suggestions\":true")
	strings.write_string(sb, ",\"auto_resume_turns\":")
	strings.write_string(sb, p.auto_resume_turns ? "true" : "false")
	if len(p.theme_id) > 0 {
		strings.write_string(sb, ",\"theme_id\":")
		json_write_str(sb, p.theme_id)
	}
	if p.notify_bg_only do strings.write_string(sb, ",\"notify_bg_only\":true")
	if len(p.notify_sounds) > 0 {
		strings.write_string(sb, ",\"notify_sounds\":")
		json_write_str(sb, p.notify_sounds)
	}
	if p.working_mark != .Wave do fmt.sbprintf(sb, ",\"working_mark\":\"%s\"", MARK_ID[p.working_mark])
	if p.term_font_pt > 0 do fmt.sbprintf(sb, ",\"term_font_pt\":%.1f", p.term_font_pt)
	if len(p.term_font_family) > 0 {
		strings.write_string(sb, ",\"term_font_family\":")
		json_write_str(sb, p.term_font_family)
	}
	if len(p.code_font_family) > 0 {
		strings.write_string(sb, ",\"code_font_family\":")
		json_write_str(sb, p.code_font_family)
	}
	if p.chat_text_size != .Default {
		strings.write_string(sb, ",\"chat_text_size\":")
		json_write_str(sb, chat_text_size_id(p.chat_text_size))
	}
	if len(p.preferred_editor) > 0 {
		strings.write_string(sb, ",\"preferred_editor\":")
		json_write_str(sb, p.preferred_editor)
	}
	if len(p.tts_voice) > 0 {
		strings.write_string(sb, ",\"tts_voice\":")
		json_write_str(sb, p.tts_voice)
	}
	if len(p.speak_mode) > 0 {
		strings.write_string(sb, ",\"speak_mode\":")
		json_write_str(sb, p.speak_mode)
	}
	strings.write_byte(sb, '}')
}

message_has_mention :: #force_inline proc(m: ^Store_Message) -> bool {
	return m.mention.is_cross_agent || len(m.mention.child_thread_id) > 0 || len(m.mention.reply_to_sender) > 0
}

store_message_write_json :: proc(sb: ^strings.Builder, m: ^Store_Message) {
	strings.write_string(sb, "{\"from_user\":")
	strings.write_string(sb, m.from_user ? "true" : "false")
	strings.write_string(sb, ",\"model_id\":")
	json_write_str(sb, m.model_id)
	strings.write_string(sb, ",\"text\":")
	json_write_str(sb, m.text)
	strings.write_string(sb, ",\"steps\":[")
	for st, si in m.steps {
		if si > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, st)
	}
	strings.write_byte(sb, ']')
	store_write_step_meta(sb, m.step_meta[:], len(m.steps))
	if len(m.attachments) > 0 {
		strings.write_string(sb, ",\"attachments\":[")
		for att, ai in m.attachments {
			if ai > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, att)
		}
		strings.write_byte(sb, ']')
	}
	if m.att_refs > 0 do fmt.sbprintf(sb, ",\"att_refs\":%d", m.att_refs)
	if m.started_at > 0 {
		fmt.sbprintf(sb, ",\"started_at\":%d", m.started_at)
	}
	if m.worked_secs > 0 {
		fmt.sbprintf(sb, ",\"worked_secs\":%d", m.worked_secs)
	}
	if message_has_mention(m) {
		strings.write_string(sb, ",\"mention\":")
		message_mention_info_write_json(sb, &m.mention)
	}
	ask_write_message_json(sb, m)
	if len(m.jid) > 0 {
		strings.write_string(sb, ",\"jid\":")
		json_write_str(sb, m.jid)
	}
	strings.write_byte(sb, '}')
}

store_state_write_json :: proc(sb: ^strings.Builder, s: ^Store_State, include_running: bool = true, for_clients := false, tail: ^State_Tail = nil) {
	strings.write_string(sb, "{\"version\":")
	fmt.sbprintf(sb, "%d,\"prefs\":", STORE_VERSION[.State])
	json_write_prefs(sb, &s.prefs)

	strings.write_string(sb, ",\"groups\":[")
	for &g, gi in s.groups {
		if gi > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"name\":")
		json_write_str(sb, g.name)
		strings.write_string(sb, ",\"path\":")
		json_write_str(sb, g.path)
		approvals_write_group_json(sb, &g)
		strings.write_byte(sb, '}')
	}

	strings.write_string(sb, "],\"threads\":[")
	n_written := 0
	for &t in s.threads {
		if for_clients && t.closed_bg do continue // closed: the apps no longer list it
		if n_written > 0 do strings.write_byte(sb, ',')
		n_written += 1
		strings.write_string(sb, t.closed_bg ? "{\"closed_bg\":true,\"id\":" : "{\"id\":")
		json_write_str(sb, t.id)
		if len(t.parent_id) > 0 {
			strings.write_string(sb, ",\"parent_id\":")
			json_write_str(sb, t.parent_id)
		}
		if t.kind != .Unset {
			strings.write_string(sb, ",\"kind\":")
			json_write_str(sb, thread_kind_wire(t.kind))
		}
		fmt.sbprintf(sb, ",\"group_idx\":%d", t.group_idx)
		strings.write_string(sb, ",\"title\":")
		json_write_str(sb, t.title)
		strings.write_string(sb, ",\"cwd\":")
		json_write_str(sb, t.cwd)
		strings.write_string(sb, ",\"model_id\":")
		json_write_str(sb, len(t.model_id) > 0 ? t.model_id : DEFAULT_MODEL_ID)
		if len(t.extra_args) > 0 {
			strings.write_string(sb, ",\"extra_args\":")
			json_write_str(sb, t.extra_args)
		}
		strings.write_string(sb, ",\"last_provider\":")
		json_write_str(sb, provider_wire(t.last_provider))
		strings.write_string(sb, ",\"claude_sid\":")
		json_write_str(sb, t.claude_sid)
		strings.write_string(sb, ",\"codex_sid\":")
		json_write_str(sb, t.codex_sid)
		strings.write_string(sb, ",\"gemini_sid\":")
		json_write_str(sb, t.gemini_sid)
		if len(t.grok_sid) > 0 {
			strings.write_string(sb, ",\"grok_sid\":")
			json_write_str(sb, t.grok_sid)
		}
		strings.write_string(sb, ",\"running\":")
		strings.write_string(sb, (include_running && t.running) ? "true" : "false")
		if include_running && thread_working(&t) {
			fmt.sbprintf(sb, ",\"background\":%v,\"live_ok\":%v,\"steer_ok\":%v,\"live_from\":%d,\"queue_held\":%v", t.background, t.live_ok, t.steer_ok, t.live_from, t.queue_held)
			if t.live_pid > 0 do fmt.sbprintf(sb, ",\"live_pid\":%d", t.live_pid)
		}
		strings.write_string(sb, ",\"pinned\":")
		strings.write_string(sb, t.pinned ? "true" : "false")
		strings.write_string(sb, ",\"archived\":")
		strings.write_string(sb, t.archived ? "true" : "false")
		if t.named do strings.write_string(sb, ",\"named\":true")
		strings.write_string(sb, ",\"last_error\":")
		json_write_str(sb, t.last_error)
		if include_running && t.gemini_retrying do strings.write_string(sb, `,"gemini_retrying":true`)
		fmt.sbprintf(sb, ",\"updated_at\":%d", t.updated_at)
		if t.parent_synced_msg_count > 0 {
			fmt.sbprintf(sb, ",\"parent_synced_msg_count\":%d", t.parent_synced_msg_count)
		}
		if len(t.event_route_id) > 0 {
			strings.write_string(sb, ",\"event_route_id\":")
			json_write_str(sb, t.event_route_id)
		}
		if len(t.event_thread_key) > 0 {
			strings.write_string(sb, ",\"event_thread_key\":")
			json_write_str(sb, t.event_thread_key)
		}
		if t.tainted {
			strings.write_string(sb, ",\"tainted\":true")
		}
		if len(t.taint_source) > 0 {
			strings.write_string(sb, ",\"taint_source\":")
			json_write_str(sb, t.taint_source)
		}
		if t.taint_since_ms > 0 {
			fmt.sbprintf(sb, ",\"taint_since_ms\":%d", t.taint_since_ms)
		}
		if t.ctx_used_tokens > 0 {
			fmt.sbprintf(sb, ",\"ctx_used\":%d,\"ctx_window\":%d", t.ctx_used_tokens, t.ctx_window_tokens)
			strings.write_string(sb, ",\"ctx_model\":")
			json_write_str(sb, t.ctx_model)
		}
		if len(t.host) > 0 {
			strings.write_string(sb, ",\"host\":")
			json_write_str(sb, t.host)
			strings.write_string(sb, ",\"remote_cwd\":")
			json_write_str(sb, t.remote_cwd)
			strings.write_string(sb, ",\"origin\":")
			json_write_str(sb, t.origin)
		}
		if t.relay_held do strings.write_string(sb, ",\"relay_held\":true")
		if t.cwd_fixed do strings.write_string(sb, ",\"cwd_fixed\":true")
		if len(t.turn_by) > 0 {
			strings.write_string(sb, ",\"turn_by\":")
			json_write_str(sb, t.turn_by)
		}
		if len(t.task_by) > 0 {
			strings.write_string(sb, ",\"task_by\":")
			json_write_str(sb, t.task_by)
		}
		if t.notify_on_completion {
			strings.write_string(sb, ",\"notify_on_completion\":true")
		}
		if len(t.notify_caller_id) > 0 {
			strings.write_string(sb, ",\"notify_caller_id\":")
			json_write_str(sb, t.notify_caller_id)
		}
		if t.notify_completion_sent {
			strings.write_string(sb, ",\"notify_completion_sent\":true")
		}
		if len(t.team_id) > 0 {
			strings.write_string(sb, ",\"team_id\":")
			json_write_str(sb, t.team_id)
		}
		if len(t.team_role) > 0 {
			strings.write_string(sb, ",\"team_role\":")
			json_write_str(sb, t.team_role)
		}
		if len(t.owned_worktree) > 0 {
			strings.write_string(sb, ",\"owned_worktree\":")
			json_write_str(sb, t.owned_worktree)
		}
		ask_write_thread_json(sb, &t)
		limit_write_thread_json(sb, &t) // usage_limit.odin
		turn_resume_write_thread_json(sb, &t) // turn_resume.odin
		acp_write_thread_json(sb, &t) // acp_driver.odin
		approvals_write_thread_json(sb, &t, for_clients)
		code_mode_write_thread_json(sb, &t)
		setup_cards_write_thread_json(sb, &t)
		msg_from := state_tail_write(sb, &t, tail) // state_tail.odin
		strings.write_string(sb, ",\"messages\":[")
		for &m, mi in t.messages[msg_from:] {
			if mi > 0 do strings.write_byte(sb, ',')
			store_message_write_json(sb, &m)
		}
		strings.write_byte(sb, ']')
		if len(t.queued) > 0 {
			strings.write_string(sb, ",\"queued\":[")
			for &q, qi in t.queued {
				if qi > 0 do strings.write_byte(sb, ',')
				strings.write_string(sb, "{\"id\":")
				json_write_str(sb, q.id)
				strings.write_string(sb, ",\"prompt\":")
				json_write_str(sb, q.prompt)
				strings.write_string(sb, ",\"model_id\":")
				json_write_str(sb, q.model_id)
				if len(q.cwd) > 0 {
					strings.write_string(sb, ",\"cwd\":")
					json_write_str(sb, q.cwd)
				}
				if len(q.attachments) > 0 {
					strings.write_string(sb, ",\"attachments\":[")
					for att, ai in q.attachments {
						if ai > 0 do strings.write_byte(sb, ',')
						json_write_str(sb, att)
					}
					strings.write_byte(sb, ']')
				}
				if q.effort != .Default {
					strings.write_string(sb, ",\"effort\":")
					json_write_str(sb, effort_wire(q.effort))
				}
				if len(q.extra_args) > 0 {
					strings.write_string(sb, ",\"extra_args\":")
					json_write_str(sb, q.extra_args)
				}
				if q.queued_at > 0 {
					fmt.sbprintf(sb, ",\"queued_at\":%d", q.queued_at)
				}
				if len(q.jid) > 0 {
					strings.write_string(sb, ",\"jid\":")
					json_write_str(sb, q.jid)
				}
				if len(q.by) > 0 {
					strings.write_string(sb, ",\"by\":")
					json_write_str(sb, q.by)
				}
				if q.steer do strings.write_string(sb, ",\"steer\":true")
				strings.write_byte(sb, '}')
			}
			strings.write_byte(sb, ']')
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]")
	if len(s.pending_approvals) > 0 {
		strings.write_string(sb, ",\"pending_approvals\":[")
		for &pa, pi in s.pending_approvals {
			if pi > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, "{\"id\":")
			json_write_str(sb, pa.id)
			strings.write_string(sb, ",\"thread_id\":")
			json_write_str(sb, pa.thread_id)
			strings.write_string(sb, ",\"source_name\":")
			json_write_str(sb, pa.source_name)
			strings.write_string(sb, ",\"action_kind\":")
			json_write_str(sb, OUTBOUND_ACTION_WIRE[pa.action_kind])
			strings.write_string(sb, ",\"target_label\":")
			json_write_str(sb, pa.target_label)
			strings.write_string(sb, ",\"channel_or_url\":")
			json_write_str(sb, pa.channel_or_url)
			strings.write_string(sb, ",\"thread_ts_or_ref\":")
			json_write_str(sb, pa.thread_ts_or_ref)
			strings.write_string(sb, ",\"draft_text\":")
			json_write_str(sb, pa.draft_text)
			strings.write_string(sb, ",\"status\":")
			json_write_str(sb, approval_status_str(pa.status))
			if len(pa.error_msg) > 0 {
				strings.write_string(sb, ",\"error_msg\":")
				json_write_str(sb, pa.error_msg)
			}
			fmt.sbprintf(sb, ",\"created_ms\":%d}", pa.created_ms)
		}
		strings.write_byte(sb, ']')
	}
	approvals_write_state_json(sb, s)
	strings.write_byte(sb, '}')
}

// ── Clean JSON Decoder Helpers ───────────────────────────────────────────────

json_obj_str :: proc(obj: json.Object, key: string, fallback: string = "") -> string {
	v, ok := obj[key]
	if !ok do return fallback
	if s, is_s := v.(json.String); is_s do return s
	return fallback
}

json_obj_bool :: proc(obj: json.Object, key: string, fallback: bool = false) -> bool {
	v, ok := obj[key]
	if !ok do return fallback
	if b, is_b := v.(json.Boolean); is_b do return b
	return fallback
}

json_obj_int :: proc(obj: json.Object, key: string, fallback: int = 0) -> int {
	v, ok := obj[key]
	if !ok do return fallback
	if n, is_i := v.(json.Integer); is_i do return int(n)
	if f, is_f := v.(json.Float); is_f do return int(f)
	return fallback
}

json_obj_i64 :: proc(obj: json.Object, key: string, fallback: i64 = 0) -> i64 {
	v, ok := obj[key]
	if !ok do return fallback
	if n, is_i := v.(json.Integer); is_i do return i64(n)
	if f, is_f := v.(json.Float); is_f do return i64(f)
	return fallback
}

json_obj_f32 :: proc(obj: json.Object, key: string, fallback: f32 = 0) -> f32 {
	v, ok := obj[key]
	if !ok do return fallback
	if f, is_f := v.(json.Float); is_f do return f32(f)
	if n, is_i := v.(json.Integer); is_i do return f32(n)
	return fallback
}

// A number that names one of T's values; anything else leaves the setting as it is.
json_obj_enum :: proc(obj: json.Object, key: string, fallback: $T) -> T {
	n := json_obj_int(obj, key, int(fallback))
	return n >= int(min(T)) && n <= int(max(T)) ? T(n) : fallback
}

UI_ZOOM_MIN, UI_ZOOM_MAX :: f32(0.70), f32(1.60)
SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX :: f32(192), f32(360)

// The one place settings are checked, from disk and off the wire. Past here they are in range.
store_prefs_from_json :: proc(obj: json.Object, p: ^Store_Prefs) {
	p.onboarding_completed = json_obj_bool(obj, "onboarding_completed", p.onboarding_completed)
	p.start_in_terminal = json_obj_bool(obj, "start_in_terminal", p.start_in_terminal)
	p.confirm_close = json_obj_bool(obj, "confirm_close", p.confirm_close)
	p.screensaver_off = json_obj_bool(obj, "screensaver_off", p.screensaver_off)
	p.prompt_suggestions = json_obj_bool(obj, "prompt_suggestions", p.prompt_suggestions)
	p.auto_resume_turns = json_obj_bool(obj, "auto_resume_turns", p.auto_resume_turns)
	p.dark_mode = json_obj_bool(obj, "dark_mode", p.dark_mode)
	p.theme_preset = json_obj_enum(obj, "theme_preset", p.theme_preset)
	p.tint_surfaces = json_obj_bool(obj, "tint_surfaces", p.tint_surfaces)
	p.full_width = json_obj_bool(obj, "full_width", p.full_width)
	zoom := json_obj_f32(obj, "ui_zoom", p.ui_zoom)
	p.ui_zoom = zoom > 0 ? clamp(zoom, UI_ZOOM_MIN, UI_ZOOM_MAX) : 1.0
	p.sidebar_side = json_obj_enum(obj, "sidebar_side", p.sidebar_side)
	p.sidebar_width = clamp(json_obj_f32(obj, "sidebar_width", p.sidebar_width), SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX)
	p.size_tier = json_obj_enum(obj, "size_tier", p.size_tier)
	p.locale = json_obj_enum(obj, "locale", p.locale)
	p.alerts_on = json_obj_bool(obj, "alerts_on", p.alerts_on)
	p.sounds_on = json_obj_bool(obj, "sounds_on", p.sounds_on)
	p.auto_speak = json_obj_bool(obj, "auto_speak", p.auto_speak)
	p.followup_mode = json_obj_enum(obj, "followup_mode", p.followup_mode)
	dm := json_obj_str(obj, "default_model", "")
	if len(dm) > 0 {
		delete(p.default_model)
		p.default_model = strings.clone(dm)
	}
	if _, has_lat := obj["last_active_thread_id"]; has_lat {
		lat := json_obj_str(obj, "last_active_thread_id", "")
		delete(p.last_active_thread_id)
		p.last_active_thread_id = strings.clone(lat)
	}
	p.theme_auto = json_obj_bool(obj, "theme_auto", false)
	tid := json_obj_str(obj, "theme_id", "")
	if tid != p.theme_id {
		delete(p.theme_id)
		p.theme_id = strings.clone(tid)
	}
	p.notify_bg_only = json_obj_bool(obj, "notify_bg_only", false)
	ns := json_obj_str(obj, "notify_sounds", "")
	if ns != p.notify_sounds {
		delete(p.notify_sounds)
		p.notify_sounds = strings.clone(ns)
	}
	p.working_mark = mark_pattern_from_id(json_obj_str(obj, "working_mark", ""))
	p.term_font_pt = term_font_clamp(json_obj_f32(obj, "term_font_pt", 0))
	tf := term_font_normalize_family(json_obj_str(obj, "term_font_family", ""))
	if tf != p.term_font_family {
		delete(p.term_font_family)
		p.term_font_family = strings.clone(tf)
	}
	cf := term_font_normalize_family(json_obj_str(obj, "code_font_family", ""))
	if cf != p.code_font_family {
		delete(p.code_font_family)
		p.code_font_family = strings.clone(cf)
	}
	p.chat_text_size = chat_text_size_from_id(json_obj_str(obj, "chat_text_size", ""))
	pe := preferred_editor_normalize(json_obj_str(obj, "preferred_editor", ""))
	if pe != p.preferred_editor {
		delete(p.preferred_editor)
		p.preferred_editor = strings.clone(pe)
	}
	tv := pocket_voice_normalize_id(json_obj_str(obj, "tts_voice", ""), context.temp_allocator)
	if tv != p.tts_voice {
		delete(p.tts_voice)
		p.tts_voice = strings.clone(tv)
	}
	sm := json_obj_str(obj, "speak_mode", "")
	if sm != p.speak_mode {
		delete(p.speak_mode)
		p.speak_mode = strings.clone(sm)
	}
}

store_message_from_json :: proc(mobj: json.Object) -> Store_Message {
	msg := Store_Message{
		from_user   = json_obj_bool(mobj, "from_user", false),
		model_id    = strings.clone(json_obj_str(mobj, "model_id", "")),
		text        = strings.clone(json_obj_str(mobj, "text", "")),
		started_at  = json_obj_i64(mobj, "started_at", 0),
		worked_secs = json_obj_int(mobj, "worked_secs", 0),
		att_refs    = json_obj_int(mobj, "att_refs", 0),
		jid         = strings.clone(json_obj_str(mobj, "jid", "")),
	}
	if sv, sok := mobj["steps"]; sok {
		if sarr, is_sa := sv.(json.Array); is_sa {
			for sitem in sarr {
				if ss, is_ss := sitem.(json.String); is_ss {
					append(&msg.steps, strings.clone(ss))
				}
			}
		}
	}
	store_read_step_meta(mobj, "step_meta", &msg)
	if av, aok := mobj["attachments"]; aok {
		if aarr, is_aa := av.(json.Array); is_aa {
			for aitem in aarr {
				if sa, is_sa := aitem.(json.String); is_sa && len(sa) > 0 {
					append(&msg.attachments, strings.clone(sa))
				}
			}
		}
	}
	if mnv, mnok := mobj["mention"]; mnok {
		if mnobj, is_mno := mnv.(json.Object); is_mno {
			msg.mention = message_mention_info_from_json(mnobj)
		}
	}
	ask_parse_message_json(mobj, &msg)
	return msg
}

// A whole state: its threads point into its own groups. (The journal and a handoff carry threads
// alone, whose group_idx means the daemon's list, so store_state_parse_obj leaves it as it is.)
store_state_parse_whole :: proc(root: json.Object, out: ^Store_State) -> bool {
	store_state_parse_obj(root, out) or_return
	for &th in out.threads do if th.group_idx < 0 || th.group_idx >= len(out.groups) do th.group_idx = -1
	return true
}

store_state_parse_obj :: proc(root: json.Object, out: ^Store_State) -> bool {
	store_state_destroy(out)
	store_state_init(out)

	if pv, ok := root["prefs"]; ok {
		if pobj, is_o := pv.(json.Object); is_o {
			store_prefs_from_json(pobj, &out.prefs)
		}
	}

	if gv, ok := root["groups"]; ok {
		if garr, is_a := gv.(json.Array); is_a {
			for item in garr {
				if gobj, is_o := item.(json.Object); is_o {
					append(&out.groups, Store_Group{
						name = strings.clone(json_obj_str(gobj, "name", "")),
						path = strings.clone(path_clean(json_obj_str(gobj, "path", ""))), // older builds stored "C://Users//x"
					})
				}
			}
		}
	}

	if tv, ok := root["threads"]; ok {
		if tarr, is_a := tv.(json.Array); is_a {
			for item in tarr {
				if tobj, is_o := item.(json.Object); is_o {
					th := Store_Thread{
						id            = strings.clone(json_obj_str(tobj, "id", "")),
						parent_id     = strings.clone(json_obj_str(tobj, "parent_id", "")),
						kind          = thread_kind_parse(json_obj_str(tobj, "kind", "")),
						group_idx     = json_obj_int(tobj, "group_idx", 0),
						title         = strings.clone(json_obj_str(tobj, "title", "")),
						cwd           = strings.clone(json_obj_str(tobj, "cwd", "")),
						model_id      = strings.clone(json_obj_str(tobj, "model_id", DEFAULT_MODEL_ID)),
						extra_args    = strings.clone(json_obj_str(tobj, "extra_args", "")),
						last_provider = provider_parse(json_obj_str(tobj, "last_provider", "")),
						claude_sid    = strings.clone(json_obj_str(tobj, "claude_sid", "")),
						codex_sid     = strings.clone(json_obj_str(tobj, "codex_sid", "")),
						gemini_sid    = strings.clone(json_obj_str(tobj, "gemini_sid", "")),
						grok_sid      = strings.clone(json_obj_str(tobj, "grok_sid", "")),
						running       = json_obj_bool(tobj, "running", false),
						background    = json_obj_bool(tobj, "background", false),
						live_ok       = json_obj_bool(tobj, "live_ok", false),
						steer_ok      = json_obj_bool(tobj, "steer_ok", true),
						queue_held    = json_obj_bool(tobj, "queue_held", false),
						live_from     = json_obj_int(tobj, "live_from", -1),
						live_pid      = i32(json_obj_i64(tobj, "live_pid", 0)),
						pinned        = json_obj_bool(tobj, "pinned", false),
						archived      = json_obj_bool(tobj, "archived", false),
						named         = json_obj_bool(tobj, "named", false),
						gemini_retrying         = json_obj_bool(tobj, "gemini_retrying", false),
						last_error              = strings.clone(json_obj_str(tobj, "last_error", "")),
						updated_at              = json_obj_i64(tobj, "updated_at", 0),
						parent_synced_msg_count = json_obj_int(tobj, "parent_synced_msg_count", 0),
						event_route_id          = strings.clone(json_obj_str(tobj, "event_route_id", "")),
						event_thread_key        = strings.clone(json_obj_str(tobj, "event_thread_key", "")),
						tainted                 = json_obj_bool(tobj, "tainted", false),
						taint_source            = strings.clone(json_obj_str(tobj, "taint_source", "")),
						taint_since_ms          = json_obj_i64(tobj, "taint_since_ms", 0),
						ctx_used_tokens         = json_obj_i64(tobj, "ctx_used", 0),
						ctx_window_tokens       = json_obj_i64(tobj, "ctx_window", 0),
						ctx_model               = strings.clone(json_obj_str(tobj, "ctx_model", "")),
						host                    = strings.clone(json_obj_str(tobj, "host", "")),
						remote_cwd              = strings.clone(json_obj_str(tobj, "remote_cwd", "")),
						origin                  = strings.clone(json_obj_str(tobj, "origin", "")),
						closed_bg               = json_obj_bool(tobj, "closed_bg", false),
						relay_held              = json_obj_bool(tobj, "relay_held", false),
						cwd_fixed               = json_obj_bool(tobj, "cwd_fixed", false),
						turn_by                 = strings.clone(json_obj_str(tobj, "turn_by", "")),
						task_by                 = strings.clone(json_obj_str(tobj, "task_by", "")),
						notify_on_completion    = json_obj_bool(tobj, "notify_on_completion", false),
						notify_caller_id        = strings.clone(json_obj_str(tobj, "notify_caller_id", "")),
						notify_completion_sent  = json_obj_bool(tobj, "notify_completion_sent", false),
						team_id                 = strings.clone(json_obj_str(tobj, "team_id", "")),
						team_role               = strings.clone(json_obj_str(tobj, "team_role", "")),
						owned_worktree          = strings.clone(json_obj_str(tobj, "owned_worktree", "")),
					}
					ask_parse_thread_json(tobj, &th)
					limit_parse_thread_json(tobj, &th) // usage_limit.odin
					turn_resume_parse_thread_json(tobj, &th) // turn_resume.odin
					acp_parse_thread_json(tobj, &th) // acp_driver.odin
					approvals_parse_thread_json(tobj, &th)
					code_mode_parse_thread_json(tobj, &th)
					setup_cards_parse_thread_json(tobj, &th)
					state_tail_parse_thread(tobj, &th) // state_tail.odin
					if mv, mok := tobj["messages"]; mok {
						if marr, is_ma := mv.(json.Array); is_ma {
							for mitem in marr {
								if mobj, is_mo := mitem.(json.Object); is_mo {
									append(&th.messages, store_message_from_json(mobj))
								}
							}
						}
					}
					if qv, qok := tobj["queued"]; qok {
						if qarr, is_qa := qv.(json.Array); is_qa {
							for qitem in qarr {
								if qobj, is_qo := qitem.(json.Object); is_qo {
									qm := Queued_Message{
										id        = strings.clone(json_obj_str(qobj, "id", "")),
										prompt    = strings.clone(json_obj_str(qobj, "prompt", "")),
										model_id  = strings.clone(json_obj_str(qobj, "model_id", "")),
										cwd        = strings.clone(json_obj_str(qobj, "cwd", "")),
										extra_args = strings.clone(json_obj_str(qobj, "extra_args", "")),
										queued_at  = json_obj_i64(qobj, "queued_at", 0),
										jid       = strings.clone(json_obj_str(qobj, "jid", "")),
										by        = strings.clone(json_obj_str(qobj, "by", "")),
										steer     = json_obj_bool(qobj, "steer", false),
									}
									qm.effort, _ = effort_parse(json_obj_str(qobj, "effort", ""))
									if av, aok := qobj["attachments"]; aok {
										if aarr, is_aa := av.(json.Array); is_aa {
											for aitem in aarr {
												if sa, is_sa := aitem.(json.String); is_sa && len(sa) > 0 {
													append(&qm.attachments, strings.clone(sa))
												}
											}
										}
									}
									if len(qm.prompt) > 0 || len(qm.attachments) > 0 {
										append(&th.queued, qm)
									} else {
										queued_message_destroy(&qm)
									}
								}
							}
						}
					}
					append(&out.threads, th)
				}
			}
		}
	}

	if pav, ok := root["pending_approvals"]; ok {
		if paarr, is_a := pav.(json.Array); is_a {
			for item in paarr {
				if pao, is_o := item.(json.Object); is_o {
					append(&out.pending_approvals, Pending_Approval{
						id               = strings.clone(json_obj_str(pao, "id", "")),
						thread_id        = strings.clone(json_obj_str(pao, "thread_id", "")),
						source_name      = strings.clone(json_obj_str(pao, "source_name", "")),
						action_kind      = outbound_action_parse(json_obj_str(pao, "action_kind", "")),
						target_label     = strings.clone(json_obj_str(pao, "target_label", "")),
						channel_or_url   = strings.clone(json_obj_str(pao, "channel_or_url", "")),
						thread_ts_or_ref = strings.clone(json_obj_str(pao, "thread_ts_or_ref", "")),
						draft_text       = strings.clone(json_obj_str(pao, "draft_text", "")),
						status           = approval_status_from_str(json_obj_str(pao, "status", "pending")),
						error_msg        = strings.clone(json_obj_str(pao, "error_msg", "")),
						created_ms       = json_obj_i64(pao, "created_ms", 0),
					})
				}
			}
		}
	}
	approvals_parse_state_json(root, out)
	return true
}

store_state_parse_json :: proc(data: []u8, out: ^Store_State) -> bool {
	val, err := json.parse(data)
	if err != .None do return false
	defer json.destroy_value(val)
	root, is_obj := val.(json.Object)
	if !is_obj do return false
	return store_state_parse_whole(root, out)
}

store_state_save_atomic :: proc(path: string, s: ^Store_State, include_running := false) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	// On disk, never persist `running = true` so after a Mac reboot threads load cleanly ready to resume!
	store_state_write_json(&sb, s, include_running)
	bytes := transmute([]u8)strings.to_string(sb)
	return store_save(path, string(bytes))
}

// For anyone but the daemon: what the file says, or false.
store_state_load :: proc(path: string, out: ^Store_State) -> bool {
	root, _ := store_read(.State, path, context.allocator)
	defer json.destroy_value(root)
	return root != nil && store_state_parse_whole(root, out)
}

// The daemon's own file, once at boot (store_file.odin).
store_state_open :: proc(path: string, out: ^Store_State) -> Store_Read {
	root, st := store_open(.State, path, context.allocator)
	defer json.destroy_value(root)
	if root != nil do _ = store_state_parse_whole(root, out)
	else if st != .Missing {
		out.prefs.onboarding_completed = true // someone was here: no welcome
		_ = store_state_save_atomic(path, out)
	}
	return st
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_state_store_roundtrip_and_atomic_save :: proc(t: ^testing.T) {
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)

	s.prefs.onboarding_completed = true
	s.prefs.theme_preset = .Rose_Pine
	s.prefs.tint_surfaces = true
	s.prefs.sidebar_width = 272.0
	delete(s.prefs.default_model)
	s.prefs.default_model = strings.clone("gemini-2.5-flash")

	append(&s.groups, Store_Group{name = strings.clone("diri"), path = strings.clone("/tmp/diri")})

	th := Store_Thread{
		id            = strings.clone("t-100"),
		group_idx     = 0,
		title         = strings.clone("Refactor \"quote\"\nnewline"),
		model_id      = strings.clone("claude-haiku-4-5"),
		last_provider = .Claude,
		claude_sid    = strings.clone("sid-claude-abc"),
		gemini_sid    = strings.clone("sid-gem-xyz"),
		running       = true,
		updated_at    = 1796218000,
	}
	msg := Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-haiku-4-5"),
		text      = strings.clone("Line 1\n```odin\nfmt.println(\"hi\")\n```"),
	}
	append(&msg.steps, strings.clone("Read src/main.odin"))
	append(&th.messages, msg)
	append(&s.threads, th)

	tmp_path := "/tmp/diri_odin_test_state.json"
	defer {
		cpath := strings.clone_to_cstring(tmp_path, context.temp_allocator)
		diri_unlink_file(cpath)
	}

	ok := store_state_save_atomic(tmp_path, &s)
	testing.expect(t, ok, "atomic save must succeed")

	loaded: Store_State
	defer store_state_destroy(&loaded)
	ok2 := store_state_load(tmp_path, &loaded)
	testing.expect(t, ok2, "load must succeed")
	if !ok2 do return
	testing.expect_value(t, loaded.prefs.onboarding_completed, true)
	testing.expect_value(t, loaded.prefs.theme_preset, Theme_Preset.Rose_Pine)
	testing.expect_value(t, loaded.prefs.default_model, "gemini-2.5-flash")
	testing.expect_value(t, len(loaded.groups), 1)
	testing.expect_value(t, loaded.groups[0].name, "diri")
	testing.expect_value(t, len(loaded.threads), 1)
	testing.expect_value(t, loaded.threads[0].claude_sid, "sid-claude-abc")
	testing.expect_value(t, loaded.threads[0].gemini_sid, "sid-gem-xyz")
	testing.expect_value(t, loaded.threads[0].running, false) // reboot safety!
	testing.expect_value(t, len(loaded.threads[0].messages), 1)
	testing.expect_value(t, len(loaded.threads[0].messages[0].steps), 1)
	testing.expect_value(t, loaded.threads[0].messages[0].steps[0], "Read src/main.odin")
}

// Reproduces the 2.0.10 daemon slice_bounds crash: clearing/replacing `m.text` between streaming
// deltas (e.g. daemon_demote_text_into_steps on each tool call) used to double stale stream_buf_cap
// every time until make([]u8, new_cap) hit OOM and copy(buf[cur_len:new_len], delta) trapped.
@(test)
test_store_message_append_text_after_replace_does_not_grow_cap_exponentially :: proc(t: ^testing.T) {
	m: Store_Message
	defer delete(m.text)
	for _ in 0 ..< 40 {
		store_message_append_text(&m, "hello ")
		store_message_append_text(&m, "world")
		testing.expect_value(t, m.text, "hello world")
		testing.expect_value(t, m.stream_buf_cap, 256)
		delete(m.text)
		m.text = ""
	}
	store_message_append_text(&m, "final")
	testing.expect_value(t, m.text, "final")
	testing.expect_value(t, m.stream_buf_cap, 256)
}

// `"step_meta":["n","c","e+12-3",…]`, one token per step, written only when some kind is known.
// Older builds ignore the key; a message without it reads kinds from labels (work_log.odin).
store_write_step_meta :: proc(sb: ^strings.Builder, metas: []Step_Meta, n_steps: int, key := "step_meta") {
	n := min(len(metas), n_steps)
	for n > 0 && metas[n - 1].kind == .Unknown do n -= 1
	if n == 0 do return
	fmt.sbprintf(sb, ",\"%s\":[", key)
	buf: [32]u8
	for m, i in metas[:n] {
		if i > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, step_meta_token(m, buf[:]))
	}
	strings.write_byte(sb, ']')
}

store_read_step_meta :: proc(obj: json.Object, key: string, msg: ^Store_Message) {
	arr, ok := obj[key].(json.Array)
	if !ok do return
	clear(&msg.step_meta)
	for v, i in arr {
		if i >= len(msg.steps) do break
		s, _ := v.(json.String)
		append(&msg.step_meta, step_meta_parse(s))
	}
}
