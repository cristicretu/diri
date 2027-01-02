package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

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
	cli_effort:     Effort_Level, // level the CLI picks when Diri sends none (Codex's per-model default), else Default
	effort:   Effort_Level, // requested level for a run (set per send; catalog entries keep Default)
	tiers:    []Model_Tier, // speeds the CLI offers besides its standard one (codex_modes.odin), in its order
	supports: Model_Supports, // what else the CLI reports for this model (claude_modes.odin)
	modes:    Claude_Modes,   // requested for a run, like effort
	speed:    string,         // likewise, one of `tiers` (codex_modes.odin); "" = the chat's
	more:           bool, // under "More models" in the pickers (model_catalog.odin)
}

DEFAULT_MODEL_ID :: CLAUDE_DEFAULT_MODEL_ID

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
	Whatsapp_Reply,
	Imessage_Reply,
	Telegram_Reply,
}

@(rodata)
OUTBOUND_ACTION_WIRE := [Outbound_Action]string {
	.Webhook_Post   = "webhook_post",
	.Slack_Reply    = "slack_reply",
	.Github_Comment = "github_comment",
	.Linear_Comment = "linear_comment",
	.Whatsapp_Reply = "whatsapp_reply",
	.Imessage_Reply = "imessage_reply",
	.Telegram_Reply = "telegram_reply",
}

outbound_action_parse :: proc(s: string) -> Outbound_Action {
	for w, a in OUTBOUND_ACTION_WIRE do if w == s do return a
	return .Webhook_Post
}

Followup_Mode :: enum {
	Queue, // Enter while the agent works: goes when it is done
	Steer, // ⌘Enter: goes now
}

// A send's "mode". nil = queue; the key is then left out, or says "auto".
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
	skin:                  Skin_Id, // OS skin (skin.odin; 0 = Default)
	skin_plugin:           string,  // plugin id when skin == .Plugin (skin_plugin.odin)
	tint_surfaces:         bool,
	full_width:            bool,
	ui_zoom:               f32, // [UI_ZOOM_MIN, UI_ZOOM_MAX]
	sidebar_side:          Sidebar_Side,
	sidebar_width:         f32, // [SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX]
	size_tier:             Size_Tier,
	locale:                Locale,
	alerts_on:             bool,
	sounds_on:             bool,
	followup_mode:         Followup_Mode, // read and kept for older versions; nothing follows it
	default_model:         string,
	last_active_thread_id: string,
	auto_speak:            bool, // compat mirror: true when speak_mode == "all_chats"
	speak_mode:            string, // "per_chat" (default), "all_chats", or "off"
	tts_voice:             string, // "" = System, or "pocket:<slug>" (pocket_tts.odin)
	theme_auto:            bool,   // built-in themes follow the macOS appearance (themes.odin)
	theme_id:              string, // selected custom theme id; empty = built-in preset
	notify_bg_only:        bool,   // alerts only while Diri is in the background (alerts.odin)
	notify_quiet:          Quiet_Hours,
	notify_sounds:         string, // "Glass,Basso,Ping": finished, failed, needs input; "" name = none
	working_mark:          Mark_Pattern, // how working marks move (mark_patterns.odin)
	term_font_pt:          f32,            // terminal text size (term_font.odin); 0 = the default
	term_font_family:      string,         // custom terminal font family (term_font.odin); "" = system monospace
	code_font_family:      string,         // custom code/diff monospace font family (term_font.odin); "" = system monospace
	chat_text_size:        Chat_Text_Size, // independent chat transcript text size (term_font.odin)
	preferred_editor:      string,         // explicit preferred editor id (workspace_panel.odin); "" = Automatic
	christmas_off:         bool,           // Settings › Appearance › Snow and lights turned off (christmas.odin)
	surprises_off:         bool,           // Settings › Appearance › Surprise animations turned off (surprise.odin)
	surprises_seen:        int,            // which of them have been, a bit each (surprise.odin)
	screensaver_off:       bool,           // Settings › Appearance › Screensaver turned off (screensaver.odin)
	pages_stay_closed:     bool,           // Settings › Browser › Open pages agents write, turned off (browser_written.odin)
	cookies_until_quit:    bool,           // Settings › Browser › Keep cookies after quitting, turned off (browser_cookies.odin)
	prompt_suggestions:    bool,   // Settings › General › Agents › Claude: Suggest next message (prompt_suggestion.odin; default true)
	codex_suggestions_off: bool,   // Settings › General › Agents › Codex: no thread/sample after a turn (prompt_suggestion.odin)
	auto_resume_turns:     bool,   // Settings › General › Resume interrupted sessions (turn_resume.odin; default true)
	keep_awake:            bool,   // Settings › General › Prevent sleep while running (keep_awake.odin; default false)
}

Store_Group :: struct {
	name: string,
	path: string,
	perm_mode: Perm_Mode, // default for new chats in this project (approvals.odin)
}

Store_Message :: struct {
	from_user:          bool,
	from_note:          bool, // a to-do's text, sent as it was reviewed: no mentions or skills in it, and only in its folder (notes_chat.odin). For the daemon alone
	// Keep the runtime flags together. Every message in a loaded history has this header.
	undo_first:         bool,
	undo_tool_started:  bool, // a Codex execution or edit, distinct from the work log saying it is under review
	steps_user_toggled: bool,
	steps_expanded:     bool,
	user_open:          bool, // a long sent message shown whole (user_fold.odin)
	model_id:           string,
	text:               string,
	steps:              [dynamic]string,
	step_meta:          [dynamic]Step_Meta, // each step's kind, parallel to steps, may be shorter (work_log.odin)
	attachments:        [dynamic]string,
	att_refs:           int, // ATT_REFS_V*: which of "[Image N]" and "[File N]" in text is attachment N, drawn in place (inline_images.odin); 0 = text as typed
	started_at:         i64,
	worked_secs:        int,
	mention:            Message_Mention_Info,
	// Runtime-only UI state (not serialized to disk; finished chats default collapsed!)
	steps_scroll_y:     f32,
	quotes_open:        u32, // numbers of its quotes shown whole (composer_quotes.odin)
	fold:               Fold_Motion, // and on its way there or back
	asked:              [dynamic]Message_Ask_Answer, // answered agent questions (ask_user.odin)
	undo_since:         time.Tick, // only the daemon that accepted this send can take it back (undo_send.odin)
	claude_uuid:        string, // last native assistant block for this reply, while this daemon lives
	jid:                string, // journal id (thread_journal.odin); "" for messages older than the journal
	codex_turn_id:      string, // native Codex turn id on completed Codex replies (codex_server.odin, thread_branch.odin)
	// Runtime-only amortized append state for streaming deltas (turns O(N^2) concat into O(N)).
	stream_buf_ptr:     rawptr,
	stream_buf_len:     int,
	stream_buf_cap:     int,
	// Runtime-only (state_save.odin): its text, steps and time as the journal last recorded them, and
	// for a message the journal can bring back whole, everything else about it. 0 = the journal hasn't got it.
	journal_sum:        u64,
	journal_shell:      u64,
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

Event_Turn_Reply :: struct {
	armed:      bool, // true only for turns dispatched by a messaging event route
	auto_reply: bool,
	provider:   string,
	server:     string,
	target:     string,
	ref:        string,
	prefix:     string,
	hop:        int,
	is_group:   bool,
}

event_turn_reply_clone :: proc(src: ^Event_Turn_Reply) -> Event_Turn_Reply {
	if src == nil || !src.armed do return {}
	return Event_Turn_Reply{
		armed      = src.armed,
		auto_reply = src.auto_reply,
		provider   = strings.clone(src.provider),
		server     = strings.clone(src.server),
		target     = strings.clone(src.target),
		ref        = strings.clone(src.ref),
		prefix     = strings.clone(src.prefix),
		hop        = src.hop,
		is_group   = src.is_group,
	}
}

event_turn_reply_destroy :: proc(r: ^Event_Turn_Reply) {
	delete(r.provider)
	delete(r.server)
	delete(r.target)
	delete(r.ref)
	delete(r.prefix)
	r^ = {}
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
	jid:           string, // journal id of the prompt (thread_journal.odin)
	by:            string, // session that queued it; "" = the person (term_family.odin)
	steer:         bool,   // Next: the person pressed Steer and it could not go yet (followup_queue.odin)
	is_tag_prompt: bool,   // queued via @tag: compute fresh parent context delta on drain (group_chat.odin)
	event_reply:   Event_Turn_Reply, // per-turn messaging origin (events_chat_guard.odin)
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
	event_turn_reply_destroy(&q.event_reply)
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
	sending:          bool, // on its way now: only in what clients are told, never saved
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
	efforts:                 string, // the level it runs each of its models at (chat_effort.odin)
	extra_args:              string, // optional per-session/per-schedule CLI launch arguments
	last_provider:           Maybe(Agent_Provider),
	claude_sid:              string,
	claude_resume_at:        string, // after Undo Send, the last block kept, "" = not seen. A hint: claude_undo_point decides
	undone_sid:              string, // Gemini, Grok or ACP session that still holds a message taken back (undo_send.odin)
	claude_drop_turn:        string, // journal ids of the messages taken back, newest first; only these may be discarded
	fork_from_sid:           string, // Claude: the conversation the next turn branches off (thread_branch.odin); not this chat's own
	codex_sid:               string,
	codex_revert_to_turn_id: string, // Codex: native turn id to keep on next resume; newer turns are reverted via thread/revert
	codex_revert_turns:      int,    // Codex: dropped turns count (page-size hint or legacy fallback when revert_to_turn_id is empty)
	codex_fork_from_sid:     string, // Codex: parent thread id to branch via thread/fork on next turn; not this chat's own
	codex_fork_last_turn_id: string, // Codex: inclusive lastTurnId for thread/fork, when known
	suggestion:              string, // client only, for the last completed reply
	gemini_sid:              string,
	grok_sid:                string,
	running:                 bool,
	pinned:                  bool,
	archived:                bool,
	named:                   bool, // the person chose the title (session_rename.odin): nothing else changes it
	gemini_retrying:         bool, // waiting for Gemini to resume
	last_error:              string,
	updated_at:              i64,
	parent_synced_msg_count: int,
	parent_pending_idxs:     [dynamic]int, // unsettled parent msg indices < parent_synced_msg_count (group_chat.odin)
	main_synced_msg_count:   int,          // how far the main agent has seen group-chat updates (group_chat.odin)
	main_pending_idxs:       [dynamic]int, // unsettled tagged blocks < main_synced_msg_count (group_chat.odin)
	// Reactive Event Engine routing & provenance taint state
	event_route_id:          string,
	event_thread_key:        string,
	event_reply_provider:    string, // "whatsapp" | "imessage" | "telegram"
	event_reply_server:      string, // Originating MCP server_id
	event_reply_target:      string, // Originating chat_jid / chat_id
	event_reply_ref:         string, // Latest message_id to quote-reply to
	event_auto_reply:        bool,   // Auto-post final answer strictly back to origin chat
	event_turn_armed:        bool,   // One-shot per-turn latch armed only for event-dispatched turns
	event_reply_is_group:    bool,   // True when originating chat is a multi-user group
	tainted:                 bool,
	event_reply_prefix:      string, // Optional "[Diri · Name]" tag
	event_reply_hop:         int,    // Consecutive multi-agent hop counter
	taint_source:            string,
	taint_since_ms:          i64,
	messages:                [dynamic]Store_Message,
	queued:                  [dynamic]Queued_Message,
	// Context window usage reported by the agent CLI (limits.odin); 0 = unknown
	ctx_used_tokens:         i64,
	ctx_window_tokens:       i64,
	ctx_model:               string,
	ctx_parts:               string, // what fills it, as Claude last said (context_usage.odin)
	// Runtime-only per-provider native context snapshots for round-trip handoff budgeting (handoff.odin)
	provider_ctx_used:       [Agent_Provider]i64,
	provider_ctx_window:     [Agent_Provider]i64,
	// Chat on a host (remote_chat.odin): ssh target, host-side checkout ("" = the host finds
	// the clone of `origin` under $HOME)
	host:                    string,
	remote_cwd:              string,
	origin:                  string,
	worktree_repo:           string, // common Git directory a worktree chat stays tied to after moving within its repo
	pending_ask:             Pending_Ask, // question waiting for the person (ask_user.odin)
	cwd_fixed:               bool, // after a move (machine_move.odin, chat_project.odin): turns run in `cwd`, not the folder a send names
	closed_bg:               bool, // closed while its agent works: hidden from apps, finishes into history (thread_journal.odin)
	relay_held:              bool, // the person stopped it: replies for its agent wait for their next message (group_chat.odin)
	stopped:                 bool, // the person stopped its last turn (family.odin)
	relay_check:             bool, // daemon only, never saved: look for replies to give its agent (daemon_relay_pump)
	codex_plan:              string, // daemon only, never saved: an approved Codex plan its next turn implements (codex_server.odin)
	limit:                   Thread_Limit, // paused for a usage limit (usage_limit.odin)
	auto:                    Auto_Resume,  // its agent was killed: continues by itself (auto_resume.odin)
	turn_resume:             Thread_Turn_Resume, // crash/reboot/OOM/update auto-resume state (turn_resume.odin)
	pr:                      Thread_PR_Link,     // auto-linked PR metadata & Watch PR state (pr_watch.odin)
	acp_agent:               string, // ACP agent model ID that owns acp_sid (acp_driver.odin)
	acp_sid:                 string, // that agent's ACP sessionId, for session/load
	perm_mode:               Perm_Mode,             // approvals.odin; Unset = project default
	code_mode:               bool,                  // Claude Code Mode, fixed once its session starts (code_mode.odin)
	speed:                   string,                // the Codex tier it runs at, "" = no Codex turn yet (codex_modes.odin)
	codex_persistent:        bool,                  // Codex Persistent: each message is the thread's goal (codex_modes.odin)
	codex_goal:              Codex_Goal,            // the goal's status as Codex last reported it
	claude_modes:            Claude_Modes,          // Ultracode and Fast, from the next message (claude_modes.odin)
	fast_off:                Fast_Off,              // why Claude turned Fast off
	claude_style:            string,                // the output style and
	claude_sandbox:          Claude_Sandbox,        // sandbox its Claude session started with (claude_cli.odin)
	tool_approvals:          [dynamic]Tool_Approval, // queued permission requests (approvals.odin)
	setup_cards:             [dynamic]Setup_Card,    // inline integration setup cards (setup_card.odin)
	links:                   [dynamic]Thread_Link,   // linked forge MRs/PRs and tracker issues (forge_links.odin)
	// From the daemon only, never saved (live_turns.odin); `running` = the main agent is in a turn
	background:              bool, // ... it is not, but subagents or commands it started are
	only_commands:           bool, // ... and those are commands only: its turn is over, something was left on
	live_ok:                 bool, // a message goes into the running process
	steer_ok:                bool, // a steer would not have to wait
	queue_held:              bool, // queued messages wait for the person (followup_queue.odin)
	live_from:               int,  // first message of the running process, -1 = none
	live_pid:                i32,  // local daemon agent process pid (transient, never saved; memory_pressure.odin)
	res_rss_bytes:           u64,                 // live process tree RSS bytes (transient, never saved; proc_resources.odin)
	res_cpu_pct:             f32,                 // live process tree CPU% (transient, never saved)
	res_proc_count:          i32,                 // live process count in job subtree (transient, never saved)
	res_runaway:             bool,                // crossed runaway RSS/CPU threshold (transient, never saved)
	res_runaway_kind:        Proc_Runaway_Reason, // .Rss / .Cpu / .Both (transient, never saved)
	commands:                string, // commands its agent left running (live_commands_write)
	turn_by:                 string, // session that started the latest turn; "" = the person, a schedule or an event (term_family.odin)
	waits_on:                string, // the sessions whose replies its agent waits for, commas between (group_wait.odin)
	tagged_turn:             bool, // the work it is on came from a tag in its parent's chat: what it says belongs there (group_wait.odin)
	task_by:                 string, // who gave its agent the work it is on: "" = the person, or its parent session (group_chat.odin)
	turn_reported_targets:   [dynamic]string, // daemon only, never saved: targets that already got a terminal report_to_parent this turn (term_family.odin)
	result_schema:           string, // JSON Schema its result must match, "" = none asked for (session_result.odin)
	result:                  string, // the JSON it handed in, "" = not yet
	notify_on_completion:    bool,   // diri_open_session(notify_on_completion=true): wake notify_caller_id when run finishes
	notify_completion_sent:  bool,   // idempotency guard: true once completion notice has been queued
	notify_caller_id:        string, // caller session id to notify when this child session finishes
	// Brought over from T3 Code (t3_import.odin)
	from_id:                 string, // T3 Code's id for this chat, "" = started here
	from_at:                 i64,    // T3 Code's time for what is here; -1 = written in here since, it no longer follows
	elsewhere:               bool,   // T3 Code's agent is in a turn on it: messages wait
	// In the app only: what of `messages` has arrived (state_tail.odin)
	wire:                    Thread_Wire,
	load_from:               int, // messages below this are still to be fetched
	load_hash:               State_Chain,
	blank:                   int, // messages below this have nothing to show yet
	saved_msgs:              int, // daemon only, never saved: how many of `messages` state.json has (state_save.odin)
}

Store_State :: struct {
	prefs:             Store_Prefs,
	groups:            [dynamic]Store_Group,
	threads:           [dynamic]Store_Thread,
	pending_approvals: [dynamic]Pending_Approval,
	approval_rules:    [dynamic]Approval_Rule, // "Allow always" per project (approvals.odin)
	perm_default:      Perm_Mode,              // Settings > New chats start in; Unset = PERM_MODE_DEFAULT (approvals.odin)
	journal_at:        Journal_At,             // how long the journal was when this was written (state_save.odin)
}

store_prefs_default :: proc() -> Store_Prefs {
	return Store_Prefs{
		onboarding_completed = false,
		dark_mode            = true,
		ui_zoom              = 1.0,
		sidebar_width        = 244.0,
		alerts_on            = true,
		sounds_on            = true,
		notify_quiet         = QUIET_DEFAULT,
		auto_resume_turns    = true,
		prompt_suggestions   = true,
		default_model        = strings.clone(model_default_id()),
	}
}

store_prefs_destroy :: proc(p: ^Store_Prefs) {
	delete(p.default_model)
	p.default_model = ""
	delete(p.last_active_thread_id)
	p.last_active_thread_id = ""
	delete(p.theme_id)
	p.theme_id = ""
	delete(p.skin_plugin)
	p.skin_plugin = ""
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
	delete(m.codex_turn_id)
	delete(m.claude_uuid)
	m^ = {}
}

store_thread_destroy :: proc(t: ^Store_Thread) {
	delete(t.id)
	delete(t.parent_id)
	delete(t.title)
	delete(t.cwd)
	delete(t.worktree_repo)
	delete(t.model_id)
	delete(t.efforts)
	delete(t.speed)
	delete(t.extra_args)
	delete(t.claude_sid)
	delete(t.claude_resume_at)
	delete(t.claude_drop_turn)
	delete(t.undone_sid)
	delete(t.codex_sid)
	delete(t.codex_revert_to_turn_id)
	delete(t.codex_fork_from_sid)
	delete(t.codex_fork_last_turn_id)
	delete(t.codex_plan)
	delete(t.suggestion)
	delete(t.gemini_sid)
	delete(t.grok_sid)
	delete(t.fork_from_sid)
	delete(t.last_error)
	delete(t.event_route_id)
	delete(t.event_thread_key)
	delete(t.event_reply_provider)
	delete(t.event_reply_server)
	delete(t.event_reply_target)
	delete(t.event_reply_ref)
	delete(t.event_reply_prefix)
	delete(t.taint_source)
	delete(t.ctx_model)
	delete(t.ctx_parts)
	delete(t.host)
	delete(t.remote_cwd)
	delete(t.origin)
	delete(t.acp_agent)
	delete(t.acp_sid)
	delete(t.commands)
	delete(t.turn_by)
	delete(t.task_by)
	delete(t.waits_on)
	for s in t.turn_reported_targets do delete(s)
	delete(t.turn_reported_targets)
	delete(t.result_schema)
	delete(t.claude_style)
	delete(t.result)
	delete(t.notify_caller_id)
	delete(t.parent_pending_idxs)
	delete(t.main_pending_idxs)
	delete(t.from_id)
	pending_ask_destroy(&t.pending_ask)
	pr_link_destroy(&t.pr)
	approvals_thread_destroy(t)
	setup_cards_thread_destroy(t)
	thread_links_destroy(t)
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
		if pa.thread_id == thread_id && pa.status == .Pending && !pa.sending do return true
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
	if env_dir := os.get_env("DIRI_DATA_DIR", context.temp_allocator); len(env_dir) > 0 {
		return strings.clone(strings.trim_right(env_dir, "/\\"), allocator)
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
	fmt.sbprintf(sb, ",\"skin\":%d", int(p.skin)) // Default too, or the last skin comes back
	if len(p.skin_plugin) > 0 {
		strings.write_string(sb, ",\"skin_plugin\":")
		json_write_str(sb, p.skin_plugin)
	}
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
	json_write_str(sb, len(p.default_model) > 0 ? p.default_model : model_default_id())
	if len(p.last_active_thread_id) > 0 {
		strings.write_string(sb, ",\"last_active_thread_id\":")
		json_write_str(sb, p.last_active_thread_id)
	}
	if p.theme_auto do strings.write_string(sb, ",\"theme_auto\":true")
	// Always written: a client's save_prefs leaves a missing key as it was, so "off" must be said.
	fmt.sbprintf(sb, `,"start_in_terminal":%t,"confirm_close":%t,"christmas_off":%t,"surprises_off":%t,"surprises_seen":%d`, p.start_in_terminal, p.confirm_close, p.christmas_off, p.surprises_off, p.surprises_seen)
	fmt.sbprintf(sb, `,"screensaver_off":%t,"pages_stay_closed":%t,"cookies_until_quit":%t`, p.screensaver_off, p.pages_stay_closed, p.cookies_until_quit)
	strings.write_string(sb, ",\"prompt_suggestions\":")
	strings.write_string(sb, p.prompt_suggestions ? "true" : "false")
	strings.write_string(sb, ",\"codex_suggestions_off\":")
	strings.write_string(sb, p.codex_suggestions_off ? "true" : "false")
	strings.write_string(sb, ",\"auto_resume_turns\":")
	strings.write_string(sb, p.auto_resume_turns ? "true" : "false")
	// Always written: save_prefs merges, so a missing key would leave the daemon's copy on.
	strings.write_string(sb, ",\"keep_awake\":")
	strings.write_string(sb, p.keep_awake ? "true" : "false")
	if len(p.theme_id) > 0 {
		strings.write_string(sb, ",\"theme_id\":")
		json_write_str(sb, p.theme_id)
	}
	if p.notify_bg_only do strings.write_string(sb, ",\"notify_bg_only\":true")
	fmt.sbprintf(sb, `,"notify_quiet":%t,"notify_quiet_start":%d,"notify_quiet_end":%d`, p.notify_quiet.enabled, p.notify_quiet.start, p.notify_quiet.end)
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
	return m.mention.is_cross_agent || len(m.mention.child_thread_id) > 0 || len(m.mention.reply_to_sender) > 0 || m.mention.direct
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
	if m.from_note do strings.write_string(sb, ",\"from_note\":true")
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
	if len(m.codex_turn_id) > 0 {
		strings.write_string(sb, ",\"codex_turn_id\":")
		json_write_str(sb, m.codex_turn_id)
	}
	strings.write_byte(sb, '}')
}

store_state_write_json :: proc(sb: ^strings.Builder, s: ^Store_State, include_running: bool = true, for_clients := false, tail: ^State_Tail = nil) {
	strings.write_string(sb, "{\"version\":")
	fmt.sbprintf(sb, "%d,\"prefs\":", STORE_VERSION[.State])
	part := tail != nil ? tail.part : nil // state_part.odin
	if part == nil do json_write_prefs(sb, &s.prefs)
	else do strings.write_string(sb, "{}")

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
		if part != nil && !state_part_wants(part, t.id) do continue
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
		json_write_str(sb, len(t.model_id) > 0 ? t.model_id : model_default_id())
		if len(t.efforts) > 0 {
			strings.write_string(sb, ",\"efforts\":")
			json_write_str(sb, t.efforts)
		}
		if len(t.extra_args) > 0 {
			strings.write_string(sb, ",\"extra_args\":")
			json_write_str(sb, t.extra_args)
		}
		strings.write_string(sb, ",\"last_provider\":")
		json_write_str(sb, provider_wire(t.last_provider))
		strings.write_string(sb, ",\"claude_sid\":")
		json_write_str(sb, t.claude_sid)
		if len(t.claude_drop_turn) > 0 {
			strings.write_string(sb, `,"claude_resume_at":`)
			json_write_str(sb, t.claude_resume_at)
			strings.write_string(sb, `,"claude_drop_turn":`)
			json_write_str(sb, t.claude_drop_turn)
		}
		if len(t.undone_sid) > 0 {
			strings.write_string(sb, `,"undone_sid":`)
			json_write_str(sb, t.undone_sid)
		}
		strings.write_string(sb, ",\"codex_sid\":")
		json_write_str(sb, t.codex_sid)
		strings.write_string(sb, ",\"gemini_sid\":")
		json_write_str(sb, t.gemini_sid)
		if len(t.grok_sid) > 0 {
			strings.write_string(sb, ",\"grok_sid\":")
			json_write_str(sb, t.grok_sid)
		}
		if len(t.fork_from_sid) > 0 {
			strings.write_string(sb, ",\"fork_from_sid\":")
			json_write_str(sb, t.fork_from_sid)
		}
		if len(t.codex_revert_to_turn_id) > 0 {
			strings.write_string(sb, ",\"codex_revert_to_turn_id\":")
			json_write_str(sb, t.codex_revert_to_turn_id)
		}
		if t.codex_revert_turns > 0 {
			fmt.sbprintf(sb, ",\"codex_revert_turns\":%d", t.codex_revert_turns)
		}
		if len(t.codex_fork_from_sid) > 0 {
			strings.write_string(sb, ",\"codex_fork_from_sid\":")
			json_write_str(sb, t.codex_fork_from_sid)
		}
		if len(t.codex_fork_last_turn_id) > 0 {
			strings.write_string(sb, ",\"codex_fork_last_turn_id\":")
			json_write_str(sb, t.codex_fork_last_turn_id)
		}
		strings.write_string(sb, ",\"running\":")
		strings.write_string(sb, (include_running && t.running) ? "true" : "false")
		if include_running && thread_working(&t) {
			fmt.sbprintf(sb, ",\"background\":%v,\"live_ok\":%v,\"steer_ok\":%v,\"live_from\":%d,\"queue_held\":%v", t.background, t.live_ok, t.steer_ok, t.live_from, t.queue_held)
			if t.live_pid > 0 do fmt.sbprintf(sb, ",\"live_pid\":%d", t.live_pid)
			if t.res_rss_bytes > 0 || t.res_proc_count > 0 {
				fmt.sbprintf(sb, ",\"res_rss_bytes\":%d,\"res_cpu_pct\":%.1f,\"res_proc_count\":%d", t.res_rss_bytes, t.res_cpu_pct, t.res_proc_count)
				if t.res_runaway do fmt.sbprintf(sb, ",\"res_runaway\":true,\"res_runaway_kind\":%d", int(t.res_runaway_kind))
			}
			if t.only_commands do strings.write_string(sb, ",\"only_commands\":true")
			if len(t.commands) > 0 {
				strings.write_string(sb, ",\"commands\":")
				json_write_str(sb, t.commands)
			}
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
		if len(t.parent_pending_idxs) > 0 {
			strings.write_string(sb, ",\"parent_pending_idxs\":[")
			for idx, ii in t.parent_pending_idxs {
				if ii > 0 do strings.write_byte(sb, ',')
				fmt.sbprintf(sb, "%d", idx)
			}
			strings.write_byte(sb, ']')
		}
		if t.main_synced_msg_count > 0 {
			fmt.sbprintf(sb, ",\"main_synced_msg_count\":%d", t.main_synced_msg_count)
		}
		if len(t.main_pending_idxs) > 0 {
			strings.write_string(sb, ",\"main_pending_idxs\":[")
			for idx, ii in t.main_pending_idxs {
				if ii > 0 do strings.write_byte(sb, ',')
				fmt.sbprintf(sb, "%d", idx)
			}
			strings.write_byte(sb, ']')
		}
		if len(t.event_route_id) > 0 {
			strings.write_string(sb, ",\"event_route_id\":")
			json_write_str(sb, t.event_route_id)
		}
		if len(t.event_thread_key) > 0 {
			strings.write_string(sb, ",\"event_thread_key\":")
			json_write_str(sb, t.event_thread_key)
		}
		if len(t.event_reply_provider) > 0 {
			strings.write_string(sb, ",\"event_reply_provider\":")
			json_write_str(sb, t.event_reply_provider)
		}
		if len(t.event_reply_server) > 0 {
			strings.write_string(sb, ",\"event_reply_server\":")
			json_write_str(sb, t.event_reply_server)
		}
		if len(t.event_reply_target) > 0 {
			strings.write_string(sb, ",\"event_reply_target\":")
			json_write_str(sb, t.event_reply_target)
		}
		if len(t.event_reply_ref) > 0 {
			strings.write_string(sb, ",\"event_reply_ref\":")
			json_write_str(sb, t.event_reply_ref)
		}
		if t.event_auto_reply {
			strings.write_string(sb, ",\"event_auto_reply\":true")
		}
		if len(t.event_reply_prefix) > 0 {
			strings.write_string(sb, ",\"event_reply_prefix\":")
			json_write_str(sb, t.event_reply_prefix)
		}
		if t.event_reply_hop > 0 {
			fmt.sbprintf(sb, ",\"event_reply_hop\":%d", t.event_reply_hop)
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
			if len(t.ctx_parts) > 0 {
				strings.write_string(sb, ",\"ctx_parts\":")
				json_write_str(sb, t.ctx_parts)
			}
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
		if t.stopped do strings.write_string(sb, ",\"stopped\":true")
		if t.cwd_fixed do strings.write_string(sb, ",\"cwd_fixed\":true")
		if len(t.worktree_repo) > 0 {
			strings.write_string(sb, ",\"worktree_repo\":")
			json_write_str(sb, t.worktree_repo)
		}
		if len(t.from_id) > 0 {
			strings.write_string(sb, ",\"from_id\":")
			json_write_str(sb, t.from_id)
			fmt.sbprintf(sb, ",\"from_at\":%d", t.from_at)
			if t.elsewhere do strings.write_string(sb, ",\"elsewhere\":true")
		}
		if len(t.turn_by) > 0 {
			strings.write_string(sb, ",\"turn_by\":")
			json_write_str(sb, t.turn_by)
		}
		if len(t.waits_on) > 0 {
			strings.write_string(sb, ",\"waits_on\":")
			json_write_str(sb, t.waits_on)
		}
		if t.tagged_turn do strings.write_string(sb, ",\"tagged_turn\":true")
		if len(t.task_by) > 0 {
			strings.write_string(sb, ",\"task_by\":")
			json_write_str(sb, t.task_by)
		}
		if len(t.result_schema) > 0 {
			strings.write_string(sb, ",\"result_schema\":")
			json_write_str(sb, t.result_schema)
		}
		if len(t.result) > 0 {
			strings.write_string(sb, ",\"result\":")
			json_write_str(sb, t.result)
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
		ask_write_thread_json(sb, &t)
		limit_write_thread_json(sb, &t) // usage_limit.odin
		turn_resume_write_thread_json(sb, &t) // turn_resume.odin
		pr_link_write_thread_json(sb, &t) // pr_watch.odin
		acp_write_thread_json(sb, &t) // acp_driver.odin
		approvals_write_thread_json(sb, &t, for_clients)
		code_mode_write_thread_json(sb, &t)
		codex_modes_write_thread_json(sb, &t) // codex_modes.odin
		claude_modes_write_thread_json(sb, &t)
		claude_launch_write_thread_json(sb, &t)
		setup_cards_write_thread_json(sb, &t)
		thread_links_write_json(sb, &t)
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
				if q.is_tag_prompt do strings.write_string(sb, ",\"is_tag_prompt\":true")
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
			if for_clients && events_outbound_busy(pa.id) do strings.write_string(sb, ",\"sending\":true")
			fmt.sbprintf(sb, ",\"created_ms\":%d}", pa.created_ms)
		}
		strings.write_byte(sb, ']')
	}
	approvals_write_state_json(sb, s)
	if !for_clients && s.journal_at != {} do fmt.sbprintf(sb, `,"journal_threads_at":%d,"journal_stream_at":%d`, s.journal_at.threads, s.journal_at.stream)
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
	p.pages_stay_closed = json_obj_bool(obj, "pages_stay_closed", p.pages_stay_closed)
	p.cookies_until_quit = json_obj_bool(obj, "cookies_until_quit", p.cookies_until_quit)
	p.christmas_off = json_obj_bool(obj, "christmas_off", p.christmas_off)
	p.surprises_off = json_obj_bool(obj, "surprises_off", p.surprises_off)
	p.surprises_seen = json_obj_int(obj, "surprises_seen", p.surprises_seen)
	p.screensaver_off = json_obj_bool(obj, "screensaver_off", p.screensaver_off)
	p.prompt_suggestions = json_obj_bool(obj, "prompt_suggestions", p.prompt_suggestions)
	p.codex_suggestions_off = json_obj_bool(obj, "codex_suggestions_off", p.codex_suggestions_off)
	p.auto_resume_turns = json_obj_bool(obj, "auto_resume_turns", p.auto_resume_turns)
	p.keep_awake = json_obj_bool(obj, "keep_awake", p.keep_awake)
	p.dark_mode = json_obj_bool(obj, "dark_mode", p.dark_mode)
	p.theme_preset = json_obj_enum(obj, "theme_preset", p.theme_preset)
	p.skin = json_obj_enum(obj, "skin", p.skin)
	sp_id := json_obj_str(obj, "skin_plugin", "")
	if sp_id != p.skin_plugin {
		delete(p.skin_plugin)
		p.skin_plugin = strings.clone(sp_id)
	}
	if len(p.skin_plugin) > 0 do p.skin = .Plugin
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
	q := &p.notify_quiet
	q.enabled = json_obj_bool(obj, "notify_quiet", q.enabled)
	q.start = clamp(json_obj_int(obj, "notify_quiet_start", q.start), 0, 1439)
	q.end = clamp(json_obj_int(obj, "notify_quiet_end", q.end), 0, 1439)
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
		att_refs      = json_obj_int(mobj, "att_refs", 0),
		from_note     = json_obj_bool(mobj, "from_note", false),
		jid           = strings.clone(json_obj_str(mobj, "jid", "")),
		codex_turn_id = strings.clone(json_obj_str(mobj, "codex_turn_id", "")),
	}
	if sv, sok := mobj["steps"]; sok {
		if sarr, is_sa := sv.(json.Array); is_sa {
			reserve(&msg.steps, len(sarr))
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
			reserve(&msg.attachments, len(aarr))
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
	out.journal_at = {json_obj_i64(root, "journal_threads_at", 0), json_obj_i64(root, "journal_stream_at", 0)}

	if pv, ok := root["prefs"]; ok {
		if pobj, is_o := pv.(json.Object); is_o {
			store_prefs_from_json(pobj, &out.prefs)
		}
	}

	if gv, ok := root["groups"]; ok {
		if garr, is_a := gv.(json.Array); is_a {
			reserve(&out.groups, len(garr))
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
			reserve(&out.threads, len(tarr))
			for item in tarr {
				if tobj, is_o := item.(json.Object); is_o {
					th := Store_Thread{
						id            = strings.clone(json_obj_str(tobj, "id", "")),
						parent_id     = strings.clone(json_obj_str(tobj, "parent_id", "")),
						kind          = thread_kind_parse(json_obj_str(tobj, "kind", "")),
						group_idx     = json_obj_int(tobj, "group_idx", 0),
						title         = strings.clone(json_obj_str(tobj, "title", "")),
						cwd           = strings.clone(json_obj_str(tobj, "cwd", "")),
						model_id      = strings.clone(json_obj_str(tobj, "model_id", model_default_id())),
						efforts       = strings.clone(json_obj_str(tobj, "efforts", "")),
						extra_args    = strings.clone(json_obj_str(tobj, "extra_args", "")),
						last_provider = provider_parse(json_obj_str(tobj, "last_provider", "")),
						claude_sid    = strings.clone(json_obj_str(tobj, "claude_sid", "")),
						claude_resume_at = strings.clone(json_obj_str(tobj, "claude_resume_at", "")),
						claude_drop_turn = strings.clone(json_obj_str(tobj, "claude_drop_turn", "")),
						undone_sid = strings.clone(json_obj_str(tobj, "undone_sid", "")),
						codex_sid     = strings.clone(json_obj_str(tobj, "codex_sid", "")),
						gemini_sid    = strings.clone(json_obj_str(tobj, "gemini_sid", "")),
						grok_sid                = strings.clone(json_obj_str(tobj, "grok_sid", "")),
						fork_from_sid           = strings.clone(json_obj_str(tobj, "fork_from_sid", "")),
						codex_revert_to_turn_id = strings.clone(json_obj_str(tobj, "codex_revert_to_turn_id", "")),
						codex_revert_turns      = max(0, json_obj_int(tobj, "codex_revert_turns", 0)),
						codex_fork_from_sid     = strings.clone(json_obj_str(tobj, "codex_fork_from_sid", "")),
						codex_fork_last_turn_id = strings.clone(json_obj_str(tobj, "codex_fork_last_turn_id", "")),
						running       = json_obj_bool(tobj, "running", false),
						background    = json_obj_bool(tobj, "background", false),
						only_commands = json_obj_bool(tobj, "only_commands", false),
						live_ok       = json_obj_bool(tobj, "live_ok", false),
						steer_ok      = json_obj_bool(tobj, "steer_ok", true),
						queue_held    = json_obj_bool(tobj, "queue_held", false),
						live_from     = json_obj_int(tobj, "live_from", -1),
						live_pid      = i32(json_obj_i64(tobj, "live_pid", 0)),
						res_rss_bytes = u64(max(i64(0), json_obj_i64(tobj, "res_rss_bytes", 0))),
						res_cpu_pct   = json_obj_f32(tobj, "res_cpu_pct", 0),
						res_proc_count = i32(max(i64(0), json_obj_i64(tobj, "res_proc_count", 0))),
						res_runaway   = json_obj_bool(tobj, "res_runaway", false),
						res_runaway_kind = Proc_Runaway_Reason(clamp(json_obj_int(tobj, "res_runaway_kind", 0), 0, int(Proc_Runaway_Reason.Both))),
						commands      = strings.clone(json_obj_str(tobj, "commands", "")),
						pinned        = json_obj_bool(tobj, "pinned", false),
						archived      = json_obj_bool(tobj, "archived", false),
						named         = json_obj_bool(tobj, "named", false),
						gemini_retrying         = json_obj_bool(tobj, "gemini_retrying", false),
						last_error              = strings.clone(json_obj_str(tobj, "last_error", "")),
						updated_at              = json_obj_i64(tobj, "updated_at", 0),
						parent_synced_msg_count = json_obj_int(tobj, "parent_synced_msg_count", 0),
						main_synced_msg_count   = json_obj_int(tobj, "main_synced_msg_count", 0),
						event_route_id          = strings.clone(json_obj_str(tobj, "event_route_id", "")),
						event_thread_key        = strings.clone(json_obj_str(tobj, "event_thread_key", "")),
						event_reply_provider    = strings.clone(json_obj_str(tobj, "event_reply_provider", "")),
						event_reply_server      = strings.clone(json_obj_str(tobj, "event_reply_server", "")),
						event_reply_target      = strings.clone(json_obj_str(tobj, "event_reply_target", "")),
						event_reply_ref         = strings.clone(json_obj_str(tobj, "event_reply_ref", "")),
						event_auto_reply        = json_obj_bool(tobj, "event_auto_reply", false),
						event_reply_prefix      = strings.clone(json_obj_str(tobj, "event_reply_prefix", "")),
						event_reply_hop         = json_obj_int(tobj, "event_reply_hop", 0),
						tainted                 = json_obj_bool(tobj, "tainted", false),
						taint_source            = strings.clone(json_obj_str(tobj, "taint_source", "")),
						taint_since_ms          = json_obj_i64(tobj, "taint_since_ms", 0),
						ctx_used_tokens         = json_obj_i64(tobj, "ctx_used", 0),
						ctx_window_tokens       = json_obj_i64(tobj, "ctx_window", 0),
						ctx_model               = strings.clone(json_obj_str(tobj, "ctx_model", "")),
						ctx_parts               = strings.clone(json_obj_str(tobj, "ctx_parts", "")),
						host                    = strings.clone(json_obj_str(tobj, "host", "")),
						remote_cwd              = strings.clone(json_obj_str(tobj, "remote_cwd", "")),
						origin                  = strings.clone(json_obj_str(tobj, "origin", "")),
						closed_bg               = json_obj_bool(tobj, "closed_bg", false),
						relay_held              = json_obj_bool(tobj, "relay_held", false),
						stopped                 = json_obj_bool(tobj, "stopped", false),
						cwd_fixed               = json_obj_bool(tobj, "cwd_fixed", false),
						worktree_repo           = strings.clone(json_obj_str(tobj, "worktree_repo", "")),
						turn_by                 = strings.clone(json_obj_str(tobj, "turn_by", "")),
						task_by                 = strings.clone(json_obj_str(tobj, "task_by", "")),
						waits_on                = strings.clone(json_obj_str(tobj, "waits_on", "")),
						tagged_turn             = json_obj_bool(tobj, "tagged_turn", false),
						result_schema           = strings.clone(json_obj_str(tobj, "result_schema", "")),
						result                  = strings.clone(json_obj_str(tobj, "result", "")),
						notify_on_completion    = json_obj_bool(tobj, "notify_on_completion", false),
						notify_caller_id        = strings.clone(json_obj_str(tobj, "notify_caller_id", "")),
						notify_completion_sent  = json_obj_bool(tobj, "notify_completion_sent", false),
						from_id                 = strings.clone(json_obj_str(tobj, "from_id", "")),
						from_at                 = json_obj_i64(tobj, "from_at", 0),
						elsewhere               = json_obj_bool(tobj, "elsewhere", false),
					}
					ask_parse_thread_json(tobj, &th)
					limit_parse_thread_json(tobj, &th) // usage_limit.odin
					turn_resume_parse_thread_json(tobj, &th) // turn_resume.odin
					pr_link_parse_thread_json(tobj, &th) // pr_watch.odin
					acp_parse_thread_json(tobj, &th) // acp_driver.odin
					approvals_parse_thread_json(tobj, &th)
					code_mode_parse_thread_json(tobj, &th)
					codex_modes_parse_thread_json(tobj, &th) // codex_modes.odin
					claude_modes_parse_thread_json(tobj, &th)
					claude_launch_parse_thread_json(tobj, &th)
					setup_cards_parse_thread_json(tobj, &th)
					thread_links_parse_json(tobj, &th)
					state_tail_parse_thread(tobj, &th) // state_tail.odin
					if pv, pok := tobj["parent_pending_idxs"]; pok {
						if parr, is_pa := pv.(json.Array); is_pa {
							for pitem in parr {
								#partial switch iv in pitem {
								case json.Integer: append(&th.parent_pending_idxs, int(iv))
								case json.Float:   append(&th.parent_pending_idxs, int(iv))
								}
							}
						}
					}
					if mv2, mok2 := tobj["main_pending_idxs"]; mok2 {
						if marr2, is_ma2 := mv2.(json.Array); is_ma2 {
							for mitem2 in marr2 {
								#partial switch iv in mitem2 {
								case json.Integer: append(&th.main_pending_idxs, int(iv))
								case json.Float:   append(&th.main_pending_idxs, int(iv))
								}
							}
						}
					}
					if mv, mok := tobj["messages"]; mok {
						if marr, is_ma := mv.(json.Array); is_ma {
							reserve(&th.messages, len(marr))
							for mitem in marr {
								if mobj, is_mo := mitem.(json.Object); is_mo {
									append(&th.messages, store_message_from_json(mobj))
								}
							}
						}
					}
					if qv, qok := tobj["queued"]; qok {
						if qarr, is_qa := qv.(json.Array); is_qa {
							reserve(&th.queued, len(qarr))
							for qitem in qarr {
								if qobj, is_qo := qitem.(json.Object); is_qo {
									qm := Queued_Message{
										id        = strings.clone(json_obj_str(qobj, "id", "")),
										prompt    = strings.clone(json_obj_str(qobj, "prompt", "")),
										model_id  = strings.clone(json_obj_str(qobj, "model_id", "")),
										cwd        = strings.clone(json_obj_str(qobj, "cwd", "")),
										extra_args = strings.clone(json_obj_str(qobj, "extra_args", "")),
										queued_at  = json_obj_i64(qobj, "queued_at", 0),
										jid           = strings.clone(json_obj_str(qobj, "jid", "")),
										by            = strings.clone(json_obj_str(qobj, "by", "")),
										steer         = json_obj_bool(qobj, "steer", false),
										is_tag_prompt = json_obj_bool(qobj, "is_tag_prompt", false),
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
			reserve(&out.pending_approvals, len(paarr))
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
						sending          = json_obj_bool(pao, "sending", false),
					})
				}
			}
		}
	}
	approvals_parse_state_json(root, out)
	return true
}

// ── Direct Streaming JSON Parser for Store_State ─────────────────────────────
// Parses `state.json` straight into `Store_State` with zero intermediate json.Value DOM,
// zero hash maps, and single-copy string decoding.

@(private = "file")
Store_Json_Parser :: struct {
	data: []u8,
	pos:  int,
}

@(private = "file")
sjp_ws :: #force_inline proc(p: ^Store_Json_Parser) {
	d := p.data
	n := len(d)
	i := p.pos
	if i < n && d[i] > ' ' do return
	for i < n {
		c := d[i]
		if c != ' ' && c != '\n' && c != '\r' && c != '\t' do break
		i += 1
	}
	p.pos = i
}

@(private = "file")
sjp_hex4 :: proc(d: []u8, pos: int) -> (val: u32, ok: bool) {
	if pos + 4 > len(d) do return 0, false
	v: u32 = 0
	for k in 0 ..< 4 {
		c := d[pos + k]
		h: u32
		switch c {
		case '0' ..= '9': h = u32(c - '0')
		case 'a' ..= 'f': h = u32(c - 'a' + 10)
		case 'A' ..= 'F': h = u32(c - 'A' + 10)
		case: return 0, false
		}
		v = (v << 4) | h
	}
	return v, true
}

// Scans a JSON string starting at `"`. Returns raw slice inside quotes and whether it contains `\`.
@(private = "file")
sjp_scan_str :: proc(p: ^Store_Json_Parser) -> (raw: string, has_esc: bool, ok: bool) {
	d := p.data
	n := len(d)
	i := p.pos
	if i >= n || d[i] != '"' do return "", false, false
	i += 1
	start := i
	for i < n {
		c := d[i]
		if c >= 0x20 && c != '"' && c != '\\' {
			i += 1
			continue
		}
		if c == '"' {
			p.pos = i + 1
			return string(d[start:i]), has_esc, true
		}
		if c == '\\' {
			has_esc = true
			i += 2
			if i > n do return "", false, false
			continue
		}
		return "", false, false
	}
	return "", false, false
}

// Unescapes `raw` (already known to contain `\` and no unescaped control chars) into `allocator`.
@(private = "file")
sjp_unescape :: proc(raw: string, allocator := context.allocator) -> (out: string, ok: bool) {
	d := transmute([]u8)raw
	n := len(d)
	buf, aerr := mem.alloc_bytes_non_zeroed(n, 1, allocator)
	if aerr != .None do return "", false
	w := 0
	i := 0
	for i < n {
		run := i
		for i < n && d[i] != '\\' do i += 1
		if i > run {
			copy(buf[w:], d[run:i])
			w += i - run
		}
		if i >= n do break
		if i + 1 >= n {
			delete(buf, allocator)
			return "", false
		}
		i += 1
		esc := d[i]
		i += 1
		switch esc {
		case '"', '\\', '/': buf[w] = esc; w += 1
		case 'b': buf[w] = '\b'; w += 1
		case 'f': buf[w] = '\f'; w += 1
		case 'n': buf[w] = '\n'; w += 1
		case 'r': buf[w] = '\r'; w += 1
		case 't': buf[w] = '\t'; w += 1
		case 'u':
			u1, hok := sjp_hex4(d, i)
			if !hok {
				delete(buf, allocator)
				return "", false
			}
			i += 4
			r := rune(u1)
			if u1 >= 0xD800 && u1 <= 0xDBFF {
				if i + 6 <= n && d[i] == '\\' && d[i + 1] == 'u' {
					if u2, hok2 := sjp_hex4(d, i + 2); hok2 && u2 >= 0xDC00 && u2 <= 0xDFFF {
						r = rune(0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00))
						i += 6
					}
				}
			}
			rb, rsz := utf8.encode_rune(r)
			for k in 0 ..< rsz {
				buf[w] = rb[k]
				w += 1
			}
		case:
			delete(buf, allocator)
			return "", false
		}
	}
	return string(buf[:w]), true
}

// Reads a JSON string: for keys/temp uses, zero-alloc when no escapes exist.
@(private = "file")
sjp_read_str_tmp :: proc(p: ^Store_Json_Parser) -> (s: string, ok: bool) {
	raw, has_esc, sok := sjp_scan_str(p)
	if !sok do return "", false
	if !has_esc do return raw, true
	return sjp_unescape(raw, context.temp_allocator)
}

// Reads a JSON string into a freshly heap-allocated string (empty string returns "" without allocating).
@(private = "file")
sjp_read_str_alloc :: proc(p: ^Store_Json_Parser) -> (s: string, ok: bool) {
	raw, has_esc, sok := sjp_scan_str(p)
	if !sok do return "", false
	if len(raw) == 0 do return "", true
	if !has_esc do return strings.clone(raw), true
	return sjp_unescape(raw, context.allocator)
}

// Skips any valid JSON value (with depth guard).
@(private = "file")
sjp_skip_value :: proc(p: ^Store_Json_Parser, depth := 0) -> bool {
	if depth > 128 do return false
	sjp_ws(p)
	if p.pos >= len(p.data) do return false
	switch p.data[p.pos] {
	case '"':
		raw, has_esc, ok := sjp_scan_str(p)
		if !ok do return false
		if has_esc {
			_, uok := sjp_unescape(raw, context.temp_allocator)
			return uok
		}
		return true
	case '{':
		p.pos += 1
		sjp_ws(p)
		if p.pos < len(p.data) && p.data[p.pos] == '}' {
			p.pos += 1
			return true
		}
		for {
			sjp_ws(p)
			if _, ok := sjp_read_str_tmp(p); !ok do return false
			sjp_ws(p)
			if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false
			p.pos += 1
			if !sjp_skip_value(p, depth + 1) do return false
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.data[p.pos] == '}' {
				p.pos += 1
				return true
			}
			return false
		}
	case '[':
		p.pos += 1
		sjp_ws(p)
		if p.pos < len(p.data) && p.data[p.pos] == ']' {
			p.pos += 1
			return true
		}
		for {
			if !sjp_skip_value(p, depth + 1) do return false
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] == ',' {
				p.pos += 1
				continue
			}
			if p.data[p.pos] == ']' {
				p.pos += 1
				return true
			}
			return false
		}
	case 't':
		if p.pos + 4 <= len(p.data) && string(p.data[p.pos:p.pos + 4]) == "true" {
			p.pos += 4
			return true
		}
		return false
	case 'f':
		if p.pos + 5 <= len(p.data) && string(p.data[p.pos:p.pos + 5]) == "false" {
			p.pos += 5
			return true
		}
		return false
	case 'n':
		if p.pos + 4 <= len(p.data) && string(p.data[p.pos:p.pos + 4]) == "null" {
			p.pos += 4
			return true
		}
		return false
	case '-', '0' ..= '9':
		_, _, _, ok := sjp_scan_number(p)
		return ok
	}
	return false
}

// Scans a JSON number, validating syntax and returning fast integer value when possible.
@(private = "file")
sjp_scan_number :: proc(p: ^Store_Json_Parser) -> (raw: string, iv: i64, is_int: bool, ok: bool) {
	d := p.data
	n := len(d)
	i := p.pos
	start := i
	neg := false
	if i < n && d[i] == '-' {
		neg = true
		i += 1
	}
	if i >= n do return "", 0, false, false
	uval: u64 = 0
	overflow := false
	if d[i] == '0' {
		i += 1
	} else if d[i] >= '1' && d[i] <= '9' {
		for i < n && d[i] >= '0' && d[i] <= '9' {
			dig := u64(d[i] - '0')
			if uval > (max(u64) - dig) / 10 {
				overflow = true
			} else {
				uval = uval * 10 + dig
			}
			i += 1
		}
	} else {
		return "", 0, false, false
	}
	is_float := false
	if i < n && d[i] == '.' {
		is_float = true
		i += 1
		if i >= n || d[i] < '0' || d[i] > '9' do return "", 0, false, false
		for i < n && d[i] >= '0' && d[i] <= '9' do i += 1
	}
	if i < n && (d[i] == 'e' || d[i] == 'E') {
		is_float = true
		i += 1
		if i < n && (d[i] == '+' || d[i] == '-') do i += 1
		if i >= n || d[i] < '0' || d[i] > '9' do return "", 0, false, false
		for i < n && d[i] >= '0' && d[i] <= '9' do i += 1
	}
	p.pos = i
	raw = string(d[start:i])
	if !is_float && !overflow {
		if neg {
			if uval <= u64(max(i64)) {
				return raw, -i64(uval), true, true
			} else if uval == u64(max(i64)) + 1 {
				return raw, min(i64), true, true
			}
		} else if uval <= u64(max(i64)) {
			return raw, i64(uval), true, true
		}
	}
	return raw, 0, false, true
}

@(private = "file")
sjp_val_str :: proc(p: ^Store_Json_Parser, dst: ^string) -> bool {
	sjp_ws(p)
	if p.pos >= len(p.data) do return false
	if p.data[p.pos] != '"' do return sjp_skip_value(p)
	s, ok := sjp_read_str_alloc(p)
	if !ok do return false
	delete(dst^)
	dst^ = s
	return true
}

@(private = "file")
sjp_val_str_tmp :: proc(p: ^Store_Json_Parser) -> (s: string, is_str: bool, ok: bool) {
	sjp_ws(p)
	if p.pos >= len(p.data) do return "", false, false
	if p.data[p.pos] != '"' do return "", false, sjp_skip_value(p)
	v, sok := sjp_read_str_tmp(p)
	return v, sok, sok
}

@(private = "file")
sjp_val_bool :: proc(p: ^Store_Json_Parser, fallback: bool) -> (val: bool, ok: bool) {
	sjp_ws(p)
	if p.pos >= len(p.data) do return fallback, false
	c := p.data[p.pos]
	if c == 't' && p.pos + 4 <= len(p.data) && string(p.data[p.pos:p.pos + 4]) == "true" {
		p.pos += 4
		return true, true
	}
	if c == 'f' && p.pos + 5 <= len(p.data) && string(p.data[p.pos:p.pos + 5]) == "false" {
		p.pos += 5
		return false, true
	}
	return fallback, sjp_skip_value(p)
}

@(private = "file")
sjp_val_i64 :: proc(p: ^Store_Json_Parser, fallback: i64) -> (val: i64, ok: bool) {
	sjp_ws(p)
	if p.pos >= len(p.data) do return fallback, false
	c := p.data[p.pos]
	if (c >= '0' && c <= '9') || c == '-' {
		raw, iv, is_int, nok := sjp_scan_number(p)
		if !nok do return fallback, false
		if is_int do return iv, true
		if f, fok := strconv.parse_f64(raw); fok do return i64(f), true
		return fallback, true
	}
	return fallback, sjp_skip_value(p)
}

@(private = "file")
sjp_val_int :: proc(p: ^Store_Json_Parser, fallback: int) -> (val: int, ok: bool) {
	v, nok := sjp_val_i64(p, i64(fallback))
	return int(v), nok
}

@(private = "file")
sjp_val_enum :: proc(p: ^Store_Json_Parser, fallback: $T) -> (val: T, ok: bool) {
	n, nok := sjp_val_int(p, int(fallback))
	return n >= int(min(T)) && n <= int(max(T)) ? T(n) : fallback, nok
}

@(private = "file")
sjp_val_f32 :: proc(p: ^Store_Json_Parser, fallback: f32) -> (val: f32, ok: bool) {
	sjp_ws(p)
	if p.pos >= len(p.data) do return fallback, false
	c := p.data[p.pos]
	if (c >= '0' && c <= '9') || c == '-' {
		raw, iv, is_int, nok := sjp_scan_number(p)
		if !nok do return fallback, false
		if is_int do return f32(iv), true
		if f, fok := strconv.parse_f64(raw); fok do return f32(f), true
		return fallback, true
	}
	return fallback, sjp_skip_value(p)
}

@(private = "file")
sjp_parse_prefs :: proc(p: ^Store_Json_Parser, pr: ^Store_Prefs) -> bool {
	sjp_ws(p)
	if p.pos >= len(p.data) do return false
	if p.data[p.pos] != '{' do return sjp_skip_value(p)
	p.pos += 1
	sjp_ws(p)
	if p.pos < len(p.data) && p.data[p.pos] == '}' {
		p.pos += 1
		return true
	}
	for {
		sjp_ws(p)
		key, kok := sjp_read_str_tmp(p)
		if !kok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false
		p.pos += 1
		vok := true
		switch key {
		case "onboarding_completed": pr.onboarding_completed, vok = sjp_val_bool(p, pr.onboarding_completed)
		case "start_in_terminal":    pr.start_in_terminal, vok = sjp_val_bool(p, pr.start_in_terminal)
		case "confirm_close":        pr.confirm_close, vok = sjp_val_bool(p, pr.confirm_close)
		case "christmas_off":        pr.christmas_off, vok = sjp_val_bool(p, pr.christmas_off)
		case "surprises_off":        pr.surprises_off, vok = sjp_val_bool(p, pr.surprises_off)
		case "surprises_seen":
			v: f32
			v, vok = sjp_val_f32(p, f32(pr.surprises_seen))
			pr.surprises_seen = int(v)
		case "screensaver_off":      pr.screensaver_off, vok = sjp_val_bool(p, pr.screensaver_off)
		case "pages_stay_closed":    pr.pages_stay_closed, vok = sjp_val_bool(p, pr.pages_stay_closed)
		case "cookies_until_quit":   pr.cookies_until_quit, vok = sjp_val_bool(p, pr.cookies_until_quit)
		case "prompt_suggestions":   pr.prompt_suggestions, vok = sjp_val_bool(p, pr.prompt_suggestions)
		case "codex_suggestions_off": pr.codex_suggestions_off, vok = sjp_val_bool(p, pr.codex_suggestions_off)
		case "auto_resume_turns":    pr.auto_resume_turns, vok = sjp_val_bool(p, pr.auto_resume_turns)
		case "keep_awake":           pr.keep_awake, vok = sjp_val_bool(p, pr.keep_awake)
		case "dark_mode":            pr.dark_mode, vok = sjp_val_bool(p, pr.dark_mode)
		case "theme_preset":         pr.theme_preset, vok = sjp_val_enum(p, pr.theme_preset)
		case "skin":                 pr.skin, vok = sjp_val_enum(p, pr.skin)
		case "skin_plugin":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			sp_id := is_s ? s : ""
			if sp_id != pr.skin_plugin {
				delete(pr.skin_plugin)
				pr.skin_plugin = strings.clone(sp_id)
			}
			if len(pr.skin_plugin) > 0 do pr.skin = .Plugin
		case "tint_surfaces":        pr.tint_surfaces, vok = sjp_val_bool(p, pr.tint_surfaces)
		case "full_width":           pr.full_width, vok = sjp_val_bool(p, pr.full_width)
		case "ui_zoom":
			v: f32
			v, vok = sjp_val_f32(p, pr.ui_zoom)
			pr.ui_zoom = v > 0 ? clamp(v, UI_ZOOM_MIN, UI_ZOOM_MAX) : 1.0
		case "sidebar_side":         pr.sidebar_side, vok = sjp_val_enum(p, pr.sidebar_side)
		case "sidebar_width":
			v: f32
			v, vok = sjp_val_f32(p, pr.sidebar_width)
			pr.sidebar_width = clamp(v, SIDEBAR_WIDTH_MIN, SIDEBAR_WIDTH_MAX)
		case "size_tier":            pr.size_tier, vok = sjp_val_enum(p, pr.size_tier)
		case "locale":               pr.locale, vok = sjp_val_enum(p, pr.locale)
		case "alerts_on":            pr.alerts_on, vok = sjp_val_bool(p, pr.alerts_on)
		case "sounds_on":            pr.sounds_on, vok = sjp_val_bool(p, pr.sounds_on)
		case "auto_speak":           pr.auto_speak, vok = sjp_val_bool(p, pr.auto_speak)
		case "followup_mode":        pr.followup_mode, vok = sjp_val_enum(p, pr.followup_mode)
		case "default_model":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			if is_s && len(s) > 0 {
				delete(pr.default_model)
				pr.default_model = strings.clone(s)
			}
		case "last_active_thread_id":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			delete(pr.last_active_thread_id)
			pr.last_active_thread_id = is_s ? strings.clone(s) : ""
		case "theme_auto":           pr.theme_auto, vok = sjp_val_bool(p, false)
		case "theme_id":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			tid := is_s ? s : ""
			if tid != pr.theme_id {
				delete(pr.theme_id)
				pr.theme_id = strings.clone(tid)
			}
		case "notify_bg_only":       pr.notify_bg_only, vok = sjp_val_bool(p, false)
		case "notify_quiet":         pr.notify_quiet.enabled, vok = sjp_val_bool(p, false)
		case "notify_quiet_start":
			pr.notify_quiet.start, vok = sjp_val_int(p, QUIET_DEFAULT.start)
			pr.notify_quiet.start = clamp(pr.notify_quiet.start, 0, 1439)
		case "notify_quiet_end":
			pr.notify_quiet.end, vok = sjp_val_int(p, QUIET_DEFAULT.end)
			pr.notify_quiet.end = clamp(pr.notify_quiet.end, 0, 1439)
		case "notify_sounds":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			ns := is_s ? s : ""
			if ns != pr.notify_sounds {
				delete(pr.notify_sounds)
				pr.notify_sounds = strings.clone(ns)
			}
		case "working_mark":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			pr.working_mark = mark_pattern_from_id(is_s ? s : "")
		case "term_font_pt":
			v: f32
			v, vok = sjp_val_f32(p, 0)
			pr.term_font_pt = term_font_clamp(v)
		case "term_font_family":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			tf := term_font_normalize_family(is_s ? s : "")
			if tf != pr.term_font_family {
				delete(pr.term_font_family)
				pr.term_font_family = strings.clone(tf)
			}
		case "code_font_family":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			cf := term_font_normalize_family(is_s ? s : "")
			if cf != pr.code_font_family {
				delete(pr.code_font_family)
				pr.code_font_family = strings.clone(cf)
			}
		case "chat_text_size":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			pr.chat_text_size = chat_text_size_from_id(is_s ? s : "")
		case "preferred_editor":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			pe := preferred_editor_normalize(is_s ? s : "")
			if pe != pr.preferred_editor {
				delete(pr.preferred_editor)
				pr.preferred_editor = strings.clone(pe)
			}
		case "tts_voice":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			tv := pocket_voice_normalize_id(is_s ? s : "", context.temp_allocator)
			if tv != pr.tts_voice {
				delete(pr.tts_voice)
				pr.tts_voice = strings.clone(tv)
			}
		case "speak_mode":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			sm := is_s ? s : ""
			if sm != pr.speak_mode {
				delete(pr.speak_mode)
				pr.speak_mode = strings.clone(sm)
			}
		case:
			vok = sjp_skip_value(p)
		}
		if !vok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) do return false
		if p.data[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.data[p.pos] == '}' {
			p.pos += 1
			return true
		}
		return false
	}
}

@(private = "file")
sjp_parse_mention :: proc(p: ^Store_Json_Parser, out: ^Message_Mention_Info) -> bool {
	sjp_ws(p)
	if p.pos >= len(p.data) do return false
	if p.data[p.pos] != '{' do return sjp_skip_value(p)
	p.pos += 1
	sjp_ws(p)
	if p.pos < len(p.data) && p.data[p.pos] == '}' {
		p.pos += 1
		return true
	}
	for {
		sjp_ws(p)
		key, kok := sjp_read_str_tmp(p)
		if !kok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false
		p.pos += 1
		vok := true
		switch key {
		case "is_cross_agent":   out.is_cross_agent, vok = sjp_val_bool(p, false)
		case "sender_model_id":  vok = sjp_val_str(p, &out.sender_model_id)
		case "target_model_id":  vok = sjp_val_str(p, &out.target_model_id)
		case "reply_to_sender":  vok = sjp_val_str(p, &out.reply_to_sender)
		case "reply_to_preview": vok = sjp_val_str(p, &out.reply_to_preview)
		case "child_thread_id":  vok = sjp_val_str(p, &out.child_thread_id)
		case "parent_thread_id": vok = sjp_val_str(p, &out.parent_thread_id)
		case "pending":          out.pending, vok = sjp_val_bool(p, false)
		case "failed":           out.failed, vok = sjp_val_bool(p, false)
		case "error_text":       vok = sjp_val_str(p, &out.error_text)
		case "relay":            out.relay, vok = sjp_val_bool(p, false)
		case "agent_only":       out.agent_only, vok = sjp_val_bool(p, false)
		case "direct":           out.direct, vok = sjp_val_bool(p, false)
		case "taken":            out.taken, vok = sjp_val_bool(p, false)
		case:                    vok = sjp_skip_value(p)
		}
		if !vok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) do return false
		if p.data[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.data[p.pos] == '}' {
			p.pos += 1
			return true
		}
		return false
	}
}

@(private = "file")
sjp_parse_turn_resume :: proc(p: ^Store_Json_Parser, tr: ^Thread_Turn_Resume) -> bool {
	sjp_ws(p)
	if p.pos >= len(p.data) do return false
	if p.data[p.pos] != '{' do return sjp_skip_value(p)
	p.pos += 1
	tr^ = {}
	sjp_ws(p)
	if p.pos < len(p.data) && p.data[p.pos] == '}' {
		p.pos += 1
		return true
	}
	for {
		sjp_ws(p)
		key, kok := sjp_read_str_tmp(p)
		if !kok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false
		p.pos += 1
		vok := true
		switch key {
		case "status":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			tr.status = turn_resume_status_parse(is_s ? s : "")
		case "reason":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			tr.reason = interrupt_reason_parse(is_s ? s : "")
		case "pause_cause":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			tr.pause_cause = turn_pause_cause_parse(is_s ? s : "")
		case "interrupted_at":  tr.interrupted_at, vok = sjp_val_i64(p, 0)
		case "resumed_at":      tr.resumed_at, vok = sjp_val_i64(p, 0)
		case "resume_attempts": tr.resume_attempts, vok = sjp_val_int(p, 0)
		case "last_resume_at":  tr.last_resume_at, vok = sjp_val_i64(p, 0)
		case "dismissed":       tr.dismissed, vok = sjp_val_bool(p, false)
		case:                   vok = sjp_skip_value(p)
		}
		if !vok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) do return false
		if p.data[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.data[p.pos] == '}' {
			p.pos += 1
			return true
		}
		return false
	}
}

@(private = "file")
sjp_parse_message :: proc(p: ^Store_Json_Parser, msg: ^Store_Message) -> bool {
	sjp_ws(p)
	if p.pos >= len(p.data) || p.data[p.pos] != '{' do return false
	p.pos += 1
	sjp_ws(p)
	if p.pos < len(p.data) && p.data[p.pos] == '}' {
		p.pos += 1
		return true
	}
	for {
		sjp_ws(p)
		key, kok := sjp_read_str_tmp(p)
		if !kok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false
		p.pos += 1
		vok := true
		switch key {
		case "from_user":   msg.from_user, vok = sjp_val_bool(p, false)
		case "model_id":    vok = sjp_val_str(p, &msg.model_id)
		case "text":        vok = sjp_val_str(p, &msg.text)
		case "jid":           vok = sjp_val_str(p, &msg.jid)
		case "codex_turn_id": vok = sjp_val_str(p, &msg.codex_turn_id)
		case "started_at":  msg.started_at, vok = sjp_val_i64(p, 0)
		case "worked_secs": msg.worked_secs, vok = sjp_val_int(p, 0)
		case "att_refs":    msg.att_refs, vok = sjp_val_int(p, 0)
		case "from_note":   msg.from_note, vok = sjp_val_bool(p, false)
		case "steps":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == '"' {
							s, sok := sjp_read_str_alloc(p)
							if !sok do return false
							append(&msg.steps, s)
						} else if !sjp_skip_value(p) {
							return false
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' {
							p.pos += 1
							continue
						}
						if p.data[p.pos] == ']' {
							p.pos += 1
							break
						}
						return false
					}
				}
			}
		case "step_meta":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				clear(&msg.step_meta)
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						s, is_s, sok := sjp_val_str_tmp(p)
						if !sok do return false
						append(&msg.step_meta, step_meta_parse(is_s ? s : ""))
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' {
							p.pos += 1
							continue
						}
						if p.data[p.pos] == ']' {
							p.pos += 1
							break
						}
						return false
					}
				}
			}
		case "attachments":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == '"' {
							s, sok := sjp_read_str_alloc(p)
							if !sok do return false
							if len(s) > 0 do append(&msg.attachments, s)
						} else if !sjp_skip_value(p) {
							return false
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' {
							p.pos += 1
							continue
						}
						if p.data[p.pos] == ']' {
							p.pos += 1
							break
						}
						return false
					}
				}
			}
		case "mention":
			message_mention_info_destroy(&msg.mention)
			vok = sjp_parse_mention(p, &msg.mention)
		case "asked":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(p) do return false
						} else {
							p.pos += 1
							sjp_ws(p)
							aa: Message_Ask_Answer
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(p)
									ak, akok := sjp_read_str_tmp(p)
									if !akok {
										ask_answer_destroy(&aa)
										return false
									}
									sjp_ws(p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' {
										ask_answer_destroy(&aa)
										return false
									}
									p.pos += 1
									aok := true
									switch ak {
									case "h": aok = sjp_val_str(p, &aa.header)
									case "q": aok = sjp_val_str(p, &aa.question)
									case "a": aok = sjp_val_str(p, &aa.answer)
									case "d": aa.denied, aok = sjp_val_bool(p, false)
									case "p": aa.approval, aok = sjp_val_bool(p, false)
									case "s":
										si: i64
										si, aok = sjp_val_i64(p, 0)
										aa.step = max(0, int(si))
									case "atts":
										sjp_ws(p)
										if p.pos >= len(p.data) {
											aok = false
										} else if p.data[p.pos] != '[' {
											aok = sjp_skip_value(p)
										} else {
											p.pos += 1
											sjp_ws(p)
											if p.pos < len(p.data) && p.data[p.pos] == ']' {
												p.pos += 1
											} else {
												for {
													sjp_ws(p)
													if p.pos >= len(p.data) {
														aok = false
														break
													}
													if p.data[p.pos] == '"' {
														s, sok := sjp_read_str_alloc(p)
														if !sok {
															aok = false
															break
														}
														if len(s) > 0 do append(&aa.attachments, s)
													} else if !sjp_skip_value(p) {
														aok = false
														break
													}
													sjp_ws(p)
													if p.pos >= len(p.data) {
														aok = false
														break
													}
													if p.data[p.pos] == ',' {
														p.pos += 1
														continue
													}
													if p.data[p.pos] == ']' {
														p.pos += 1
														break
													}
													aok = false
													break
												}
											}
										}
									case:     aok = sjp_skip_value(p)
									}
									if !aok {
										ask_answer_destroy(&aa)
										return false
									}
									sjp_ws(p)
									if p.pos >= len(p.data) {
										ask_answer_destroy(&aa)
										return false
									}
									if p.data[p.pos] == ',' {
										p.pos += 1
										continue
									}
									if p.data[p.pos] == '}' {
										p.pos += 1
										break
									}
									ask_answer_destroy(&aa)
									return false
								}
							}
							if len(aa.question) > 0 || len(aa.answer) > 0 || len(aa.attachments) > 0 {
								append(&msg.asked, aa)
							} else {
								ask_answer_destroy(&aa)
							}
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' {
							p.pos += 1
							continue
						}
						if p.data[p.pos] == ']' {
							p.pos += 1
							break
						}
						return false
					}
				}
			}
		case:
			vok = sjp_skip_value(p)
		}
		if !vok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) do return false
		if p.data[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.data[p.pos] == '}' {
			p.pos += 1
			if len(msg.step_meta) > len(msg.steps) do resize(&msg.step_meta, len(msg.steps))
			return true
		}
		return false
	}
}

@(private = "file")
sjp_parse_thread :: proc(p: ^Store_Json_Parser, th: ^Store_Thread) -> bool {
	sjp_ws(p)
	if p.pos >= len(p.data) || p.data[p.pos] != '{' do return false
	p.pos += 1
	th.steer_ok = true
	th.live_from = -1
	has_model_id := false
	has_msg_all := false
	wire_from := 0
	wire_prefix, wire_all: State_Chain
	sjp_ws(p)
	if p.pos < len(p.data) && p.data[p.pos] == '}' {
		p.pos += 1
		th.model_id = strings.clone(model_default_id())
		return true
	}
	for {
		sjp_ws(p)
		key, kok := sjp_read_str_tmp(p)
		if !kok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false
		p.pos += 1
		vok := true
		switch key {
		case "id":                      vok = sjp_val_str(p, &th.id)
		case "parent_id":               vok = sjp_val_str(p, &th.parent_id)
		case "kind":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.kind = thread_kind_parse(is_s ? s : "")
		case "group_idx":               th.group_idx, vok = sjp_val_int(p, 0)
		case "title":                   vok = sjp_val_str(p, &th.title)
		case "cwd":                     vok = sjp_val_str(p, &th.cwd)
		case "model_id":
			sjp_ws(p)
			if p.pos < len(p.data) && p.data[p.pos] == '"' {
				vok = sjp_val_str(p, &th.model_id)
				has_model_id = true
			} else {
				vok = sjp_skip_value(p)
			}
		case "extra_args":              vok = sjp_val_str(p, &th.extra_args)
		case "last_provider":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.last_provider = provider_parse(is_s ? s : "")
		case "claude_sid":              vok = sjp_val_str(p, &th.claude_sid)
		case "claude_resume_at":        vok = sjp_val_str(p, &th.claude_resume_at)
		case "claude_drop_turn":        vok = sjp_val_str(p, &th.claude_drop_turn)
		case "undone_sid":              vok = sjp_val_str(p, &th.undone_sid)
		case "codex_sid":               vok = sjp_val_str(p, &th.codex_sid)
		case "gemini_sid":              vok = sjp_val_str(p, &th.gemini_sid)
		case "grok_sid":                vok = sjp_val_str(p, &th.grok_sid)
		case "fork_from_sid":           vok = sjp_val_str(p, &th.fork_from_sid)
		case "codex_revert_to_turn_id": vok = sjp_val_str(p, &th.codex_revert_to_turn_id)
		case "codex_revert_turns":
			v: int
			v, vok = sjp_val_int(p, 0)
			th.codex_revert_turns = max(0, v)
		case "codex_fork_from_sid":     vok = sjp_val_str(p, &th.codex_fork_from_sid)
		case "codex_fork_last_turn_id": vok = sjp_val_str(p, &th.codex_fork_last_turn_id)
		case "running":                 th.running, vok = sjp_val_bool(p, false)
		case "background":              th.background, vok = sjp_val_bool(p, false)
		case "only_commands":           th.only_commands, vok = sjp_val_bool(p, false)
		case "live_ok":                 th.live_ok, vok = sjp_val_bool(p, false)
		case "steer_ok":                th.steer_ok, vok = sjp_val_bool(p, true)
		case "queue_held":              th.queue_held, vok = sjp_val_bool(p, false)
		case "live_from":               th.live_from, vok = sjp_val_int(p, -1)
		case "live_pid":
			v: i64
			v, vok = sjp_val_i64(p, 0)
			th.live_pid = i32(v)
		case "res_rss_bytes":
			v: i64
			v, vok = sjp_val_i64(p, 0)
			th.res_rss_bytes = u64(max(i64(0), v))
		case "res_cpu_pct":
			th.res_cpu_pct, vok = sjp_val_f32(p, 0)
		case "res_proc_count":
			v: i64
			v, vok = sjp_val_i64(p, 0)
			th.res_proc_count = i32(max(i64(0), v))
		case "res_runaway":
			th.res_runaway, vok = sjp_val_bool(p, false)
		case "res_runaway_kind":
			v: int
			v, vok = sjp_val_int(p, 0)
			th.res_runaway_kind = Proc_Runaway_Reason(clamp(v, 0, int(Proc_Runaway_Reason.Both)))
		case "commands":                vok = sjp_val_str(p, &th.commands)
		case "pinned":                  th.pinned, vok = sjp_val_bool(p, false)
		case "archived":                th.archived, vok = sjp_val_bool(p, false)
		case "named":                   th.named, vok = sjp_val_bool(p, false)
		case "gemini_retrying":         th.gemini_retrying, vok = sjp_val_bool(p, false)
		case "last_error":              vok = sjp_val_str(p, &th.last_error)
		case "updated_at":              th.updated_at, vok = sjp_val_i64(p, 0)
		case "parent_synced_msg_count": th.parent_synced_msg_count, vok = sjp_val_int(p, 0)
		case "main_synced_msg_count":   th.main_synced_msg_count, vok = sjp_val_int(p, 0)
		case "parent_pending_idxs":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						iv, iok := sjp_val_int(p, -1)
						if !iok do return false
						if iv >= 0 do append(&th.parent_pending_idxs, iv)
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		case "main_pending_idxs":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						iv, iok := sjp_val_int(p, -1)
						if !iok do return false
						if iv >= 0 do append(&th.main_pending_idxs, iv)
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		case "event_route_id":          vok = sjp_val_str(p, &th.event_route_id)
		case "event_thread_key":        vok = sjp_val_str(p, &th.event_thread_key)
		case "event_reply_provider":    vok = sjp_val_str(p, &th.event_reply_provider)
		case "event_reply_server":      vok = sjp_val_str(p, &th.event_reply_server)
		case "event_reply_target":      vok = sjp_val_str(p, &th.event_reply_target)
		case "event_reply_ref":         vok = sjp_val_str(p, &th.event_reply_ref)
		case "event_auto_reply":        th.event_auto_reply, vok = sjp_val_bool(p, false)
		case "event_reply_prefix":      vok = sjp_val_str(p, &th.event_reply_prefix)
		case "event_reply_hop":         th.event_reply_hop, vok = sjp_val_int(p, 0)
		case "tainted":                 th.tainted, vok = sjp_val_bool(p, false)
		case "taint_source":            vok = sjp_val_str(p, &th.taint_source)
		case "taint_since_ms":          th.taint_since_ms, vok = sjp_val_i64(p, 0)
		case "ctx_used":                th.ctx_used_tokens, vok = sjp_val_i64(p, 0)
		case "ctx_window":              th.ctx_window_tokens, vok = sjp_val_i64(p, 0)
		case "ctx_model":               vok = sjp_val_str(p, &th.ctx_model)
		case "ctx_parts":               vok = sjp_val_str(p, &th.ctx_parts)
		case "host":                    vok = sjp_val_str(p, &th.host)
		case "remote_cwd":              vok = sjp_val_str(p, &th.remote_cwd)
		case "origin":                  vok = sjp_val_str(p, &th.origin)
		case "closed_bg":               th.closed_bg, vok = sjp_val_bool(p, false)
		case "relay_held":              th.relay_held, vok = sjp_val_bool(p, false)
		case "stopped":                 th.stopped, vok = sjp_val_bool(p, false)
		case "cwd_fixed":               th.cwd_fixed, vok = sjp_val_bool(p, false)
		case "worktree_repo":           vok = sjp_val_str(p, &th.worktree_repo)
		case "turn_by":                 vok = sjp_val_str(p, &th.turn_by)
		case "task_by":                 vok = sjp_val_str(p, &th.task_by)
		case "waits_on":                vok = sjp_val_str(p, &th.waits_on)
		case "tagged_turn":             th.tagged_turn, vok = sjp_val_bool(p, false)
		case "efforts":                 vok = sjp_val_str(p, &th.efforts)
		case "result_schema":           vok = sjp_val_str(p, &th.result_schema)
		case "result":                  vok = sjp_val_str(p, &th.result)
		case "notify_on_completion":    th.notify_on_completion, vok = sjp_val_bool(p, false)
		case "notify_caller_id":        vok = sjp_val_str(p, &th.notify_caller_id)
		case "notify_completion_sent":  th.notify_completion_sent, vok = sjp_val_bool(p, false)
		case "from_id":                 vok = sjp_val_str(p, &th.from_id)
		case "from_at":                 th.from_at, vok = sjp_val_i64(p, 0)
		case "elsewhere":               th.elsewhere, vok = sjp_val_bool(p, false)
		// limit_parse_thread_json
		case "limit_at":                th.limit.resume_at, vok = sjp_val_i64(p, 0)
		case "network_at":              th.auto.at, vok = sjp_val_i64(p, 0); th.auto.network = true
		case "network_n":               th.auto.n, vok = sjp_val_int(p, 0)
		case "limit_known":             th.limit.reset_known, vok = sjp_val_bool(p, false)
		case "limit_switch":            th.limit.switching, vok = sjp_val_bool(p, false)
		case "limit_resumed":           th.limit.resumed_at, vok = sjp_val_i64(p, 0)
		case "limit_rotated":           th.limit.rotated_at, vok = sjp_val_i64(p, 0)
		case "limit_to":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.limit.rotated_len = copy(th.limit.rotated_buf[:], is_s ? s : "")
		// turn_resume_parse_thread_json
		case "turn_resume":             vok = sjp_parse_turn_resume(p, &th.turn_resume)
		// pr_link_parse_thread_json (pr_watch.odin)
		case "pr_number":               th.pr.number, vok = sjp_val_int(p, 0)
		case "pr_url":                  vok = sjp_val_str(p, &th.pr.url)
		case "pr_title":                vok = sjp_val_str(p, &th.pr.title)
		case "pr_branch":               vok = sjp_val_str(p, &th.pr.branch)
		case "pr_head_sha":             vok = sjp_val_str(p, &th.pr.head_sha)
		case "pr_state":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.pr.state = pr_state_parse(is_s ? s : "")
		case "pr_checks":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.pr.checks = pr_checks_state_parse(is_s ? s : "")
		case "pr_review":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.pr.review = pr_review_state_parse(is_s ? s : "")
		case "pr_checks_failed":        th.pr.checks_failed, vok = sjp_val_int(p, 0)
		case "pr_checks_passed":        th.pr.checks_passed, vok = sjp_val_int(p, 0)
		case "pr_checks_pending":       th.pr.checks_pending, vok = sjp_val_int(p, 0)
		case "pr_watch":                th.pr.watch, vok = sjp_val_bool(p, false)
		case "pr_watch_handled_sha":    vok = sjp_val_str(p, &th.pr.watch_handled_sha)
		case "pr_watch_handled_checks": vok = sjp_val_str(p, &th.pr.watch_handled_checks)
		case "pr_watch_handled_review_id": vok = sjp_val_str(p, &th.pr.watch_handled_review_id)
		case "pr_watch_wake_count":     th.pr.watch_wake_count, vok = sjp_val_int(p, 0)
		case "pr_polled_at":            th.pr.polled_at, vok = sjp_val_i64(p, 0)
		// acp_parse_thread_json
		case "acp_agent":               vok = sjp_val_str(p, &th.acp_agent)
		case "acp_sid":                 vok = sjp_val_str(p, &th.acp_sid)
		// code_mode_parse_thread_json
		case "code_mode":               th.code_mode, vok = sjp_val_bool(p, false)
		// codex_modes_parse_thread_json
		case "speed":                   vok = sjp_val_str(p, &th.speed)
		case "codex_persistent":        th.codex_persistent, vok = sjp_val_bool(p, false)
		case "codex_goal":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.codex_goal = codex_goal_parse(is_s ? s : "")
		// claude_modes_parse_thread_json
		case "ultracode", "fast_mode":
			on, bok := sjp_val_bool(p, false)
			vok = bok
			mode: Claude_Mode = key == "fast_mode" ? .Fast : .Ultracode
			if on do th.claude_modes += {mode}
			else do th.claude_modes -= {mode}
		case "fast_off":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.fast_off = fast_off_parse(is_s ? s : "")
		// claude_launch_parse_thread_json
		case "claude_style":            vok = sjp_val_str(p, &th.claude_style)
		case "claude_sandbox":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.claude_sandbox = claude_sandbox_parse(is_s ? s : "")
		// approvals_parse_thread_json
		case "perm_mode":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			th.perm_mode = perm_mode_parse(is_s ? s : "")
		case "tool_approvals":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(p) do return false
						} else {
							p.pos += 1
							sjp_ws(p)
							ta := Tool_Approval{msg_idx = -1}
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(p)
									tk, tkok := sjp_read_str_tmp(p)
									if !tkok { tool_approval_destroy(&ta); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { tool_approval_destroy(&ta); return false }
									p.pos += 1
									tok := true
									switch tk {
									case "id":           tok = sjp_val_str(p, &ta.id)
									case "tool_use_id":  tok = sjp_val_str(p, &ta.tool_use_id)
									case "tool":         tok = sjp_val_str(p, &ta.tool)
									case "title":        tok = sjp_val_str(p, &ta.title)
									case "detail":       tok = sjp_val_str(p, &ta.detail)
									case "reason":       tok = sjp_val_str(p, &ta.reason)
									case "rule":         tok = sjp_val_str(p, &ta.rule_label)
									case "preview":      tok = sjp_val_str(p, &ta.preview)
									case "preview_path": tok = sjp_val_str(p, &ta.preview_path)
									case "input":        tok = sjp_val_str(p, &ta.input)
									case "msg_idx":      ta.msg_idx, tok = sjp_val_int(p, -1)
									case "at":           ta.created_at, tok = sjp_val_i64(p, 0)
									case "slept":        ta.slept, tok = sjp_val_i64(p, 0)
									case "acp":          ta.acp, tok = sjp_val_bool(p, false)
									case:                tok = sjp_skip_value(p)
									}
									if !tok { tool_approval_destroy(&ta); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) { tool_approval_destroy(&ta); return false }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									tool_approval_destroy(&ta)
									return false
								}
							}
							if len(ta.id) > 0 {
								append(&th.tool_approvals, ta)
							} else {
								tool_approval_destroy(&ta)
							}
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		// setup_cards_parse_thread_json
		case "setup_cards":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(p) do return false
						} else {
							p.pos += 1
							sjp_ws(p)
							sc := Setup_Card{
								needs     = setup_card_needs_from_str("install"),
								state     = setup_card_state_from_str("pending"),
								after_msg = -1,
							}
							has_kind := false
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(p)
									sk, skok := sjp_read_str_tmp(p)
									if !skok { setup_card_destroy(&sc); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { setup_card_destroy(&sc); return false }
									p.pos += 1
									sok := true
									switch sk {
									case "id":             sok = sjp_val_str(p, &sc.id)
									case "integration_id": sok = sjp_val_str(p, &sc.integration_id)
									case "name":           sok = sjp_val_str(p, &sc.name)
									case "kind":
										sjp_ws(p)
										if p.pos < len(p.data) && p.data[p.pos] == '"' {
											sok = sjp_val_str(p, &sc.kind)
											has_kind = true
										} else {
											sok = sjp_skip_value(p)
										}
									case "server_id":      sok = sjp_val_str(p, &sc.server_id)
									case "source_name":    sok = sjp_val_str(p, &sc.source_name)
									case "needs":
										s, is_s, st_ok := sjp_val_str_tmp(p)
										sok = st_ok
										sc.needs = setup_card_needs_from_str(is_s ? s : "install")
									case "oauth":          sc.oauth, sok = sjp_val_bool(p, false)
									case "reason":         sok = sjp_val_str(p, &sc.reason)
									case "state":
										s, is_s, st_ok := sjp_val_str_tmp(p)
										sok = st_ok
										sc.state = setup_card_state_from_str(is_s ? s : "pending")
									case "error_msg":      sok = sjp_val_str(p, &sc.error_msg)
									case "after_msg":      sc.after_msg, sok = sjp_val_int(p, -1)
									case "created_at":     sc.created_at, sok = sjp_val_i64(p, 0)
									case "resumed":        sc.resumed, sok = sjp_val_bool(p, false)
									case:                  sok = sjp_skip_value(p)
									}
									if !sok { setup_card_destroy(&sc); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) { setup_card_destroy(&sc); return false }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									setup_card_destroy(&sc)
									return false
								}
							}
							if len(sc.id) > 0 {
								if !has_kind do sc.kind = strings.clone("mcp")
								append(&th.setup_cards, sc)
							} else {
								setup_card_destroy(&sc)
							}
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		// thread_links_parse_json
		case "links":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(p) do return false
						} else {
							p.pos += 1
							sjp_ws(p)
							lk := Thread_Link{}
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(p)
									sk, skok := sjp_read_str_tmp(p)
									if !skok { thread_link_destroy(&lk); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { thread_link_destroy(&lk); return false }
									p.pos += 1
									sok := true
									switch sk {
									case "kind":
										s, is_s, st_ok := sjp_val_str_tmp(p)
										sok = st_ok
										lk.kind = forge_link_kind_parse(is_s ? s : "")
									case "host":        sok = sjp_val_str(p, &lk.host)
									case "scope":       sok = sjp_val_str(p, &lk.scope)
									case "key":         sok = sjp_val_str(p, &lk.key)
									case "display_key": sok = sjp_val_str(p, &lk.display_key)
									case "title":       sok = sjp_val_str(p, &lk.title)
									case "status":      sok = sjp_val_str(p, &lk.status)
									case "url":         sok = sjp_val_str(p, &lk.url)
									case:               sok = sjp_skip_value(p)
									}
									if !sok { thread_link_destroy(&lk); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) { thread_link_destroy(&lk); return false }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									thread_link_destroy(&lk)
									return false
								}
							}
							if lk.kind != .Unknown && len(lk.key) > 0 {
								if len(lk.display_key) == 0 do lk.display_key = strings.clone(lk.key)
								append(&th.links, lk)
							} else {
								thread_link_destroy(&lk)
							}
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		// ask_parse_thread_json (rare: delegate sub-value to existing helper via temp json.parse)
		case "pending_ask":
			sjp_ws(p)
			v0 := p.pos
			if !sjp_skip_value(p) do return false
			raw := p.data[v0:p.pos]
			if pv, perr := json.parse(raw, allocator = context.temp_allocator); perr == .None {
				wrap := make(json.Object, 1, context.temp_allocator)
				wrap["pending_ask"] = pv
				pending_ask_destroy(&th.pending_ask)
				ask_parse_thread_json(wrap, th)
			}
		// state_tail_parse_thread
		case "msg_all":
			has_msg_all = true
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			if is_s do wire_all.msgs, _ = strconv.parse_u64_of_base(s, 16)
		case "refs_all":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			if is_s {
				if r, rok := strconv.parse_u64_of_base(s, 16); rok do wire_all.refs = r
			}
		case "msg_from":
			v: int
			v, vok = sjp_val_int(p, 0)
			wire_from = max(0, v)
		case "msg_prefix":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			if is_s do wire_prefix.msgs, _ = strconv.parse_u64_of_base(s, 16)
		case "refs_prefix":
			s, is_s, sok := sjp_val_str_tmp(p)
			vok = sok
			if is_s {
				if r, rok := strconv.parse_u64_of_base(s, 16); rok do wire_prefix.refs = r
			}
		case "messages":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					if cap(th.messages) == 0 do reserve(&th.messages, 16)
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == '{' {
							msg: Store_Message
							if !sjp_parse_message(p, &msg) {
								store_message_destroy(&msg)
								return false
							}
							append(&th.messages, msg)
						} else if !sjp_skip_value(p) {
							return false
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		case "queued":
			sjp_ws(p)
			if p.pos >= len(p.data) do return false
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(p)
			} else {
				p.pos += 1
				sjp_ws(p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(p) do return false
						} else {
							p.pos += 1
							sjp_ws(p)
							qm: Queued_Message
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(p)
									qk, qkok := sjp_read_str_tmp(p)
									if !qkok { queued_message_destroy(&qm); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { queued_message_destroy(&qm); return false }
									p.pos += 1
									qok := true
									switch qk {
									case "id":         qok = sjp_val_str(p, &qm.id)
									case "prompt":     qok = sjp_val_str(p, &qm.prompt)
									case "model_id":   qok = sjp_val_str(p, &qm.model_id)
									case "cwd":        qok = sjp_val_str(p, &qm.cwd)
									case "extra_args": qok = sjp_val_str(p, &qm.extra_args)
									case "queued_at":  qm.queued_at, qok = sjp_val_i64(p, 0)
									case "jid":        qok = sjp_val_str(p, &qm.jid)
									case "by":         qok = sjp_val_str(p, &qm.by)
									case "steer":         qm.steer, qok = sjp_val_bool(p, false)
									case "is_tag_prompt": qm.is_tag_prompt, qok = sjp_val_bool(p, false)
									case "effort":
										s, is_s, sok := sjp_val_str_tmp(p)
										qok = sok
										qm.effort, _ = effort_parse(is_s ? s : "")
									case "attachments":
										sjp_ws(p)
										if p.pos >= len(p.data) { queued_message_destroy(&qm); return false }
										if p.data[p.pos] != '[' {
											qok = sjp_skip_value(p)
										} else {
											p.pos += 1
											sjp_ws(p)
											if p.pos < len(p.data) && p.data[p.pos] == ']' {
												p.pos += 1
											} else {
												for {
													sjp_ws(p)
													if p.pos >= len(p.data) { queued_message_destroy(&qm); return false }
													if p.data[p.pos] == '"' {
														s, sok := sjp_read_str_alloc(p)
														if !sok { queued_message_destroy(&qm); return false }
														if len(s) > 0 do append(&qm.attachments, s)
													} else if !sjp_skip_value(p) {
														queued_message_destroy(&qm); return false
													}
													sjp_ws(p)
													if p.pos >= len(p.data) { queued_message_destroy(&qm); return false }
													if p.data[p.pos] == ',' { p.pos += 1; continue }
													if p.data[p.pos] == ']' { p.pos += 1; break }
													queued_message_destroy(&qm); return false
												}
											}
										}
									case:
										qok = sjp_skip_value(p)
									}
									if !qok { queued_message_destroy(&qm); return false }
									sjp_ws(p)
									if p.pos >= len(p.data) { queued_message_destroy(&qm); return false }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									queued_message_destroy(&qm); return false
								}
							}
							if len(qm.prompt) > 0 || len(qm.attachments) > 0 {
								append(&th.queued, qm)
							} else {
								queued_message_destroy(&qm)
							}
						}
						sjp_ws(p)
						if p.pos >= len(p.data) do return false
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false
					}
				}
			}
		case:
			vok = sjp_skip_value(p)
		}
		if !vok do return false
		sjp_ws(p)
		if p.pos >= len(p.data) do return false
		if p.data[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.data[p.pos] == '}' {
			p.pos += 1
			if !has_model_id do th.model_id = strings.clone(model_default_id())
			if has_msg_all do th.wire = Thread_Wire{tailed = true, from = wire_from, prefix = wire_prefix, all = wire_all}
			return true
		}
		return false
	}
}

@(private = "file")
sjp_parse_state_bytes :: proc(data: []u8, out: ^Store_State, check_version: bool) -> (ok: bool, st: Store_Read) {
	p := Store_Json_Parser{data = data}
	sjp_ws(&p)
	if p.pos >= len(p.data) || p.data[p.pos] != '{' do return false, .Corrupt
	p.pos += 1
	tmp: Store_State
	store_state_init(&tmp)
	defer if !ok do store_state_destroy(&tmp)

	version_val := 1
	version_valid := true

	sjp_ws(&p)
	if p.pos < len(p.data) && p.data[p.pos] == '}' {
		p.pos += 1
		sjp_ws(&p)
		if p.pos != len(p.data) do return false, .Corrupt
		if check_version && version_val != STORE_VERSION[.State] {
			return false, version_val > STORE_VERSION[.State] ? .Newer : .Migrated
		}
		ok = true
		store_state_destroy(out)
		out^ = tmp
		return true, .Ok
	}

	for {
		sjp_ws(&p)
		key, kok := sjp_read_str_tmp(&p)
		if !kok do return false, .Corrupt
		sjp_ws(&p)
		if p.pos >= len(p.data) || p.data[p.pos] != ':' do return false, .Corrupt
		p.pos += 1
		vok := true
		switch key {
		case "version":
			if check_version {
				sjp_ws(&p)
				if p.pos >= len(p.data) do return false, .Corrupt
				c := p.data[p.pos]
				if (c >= '0' && c <= '9') || c == '-' {
					raw, iv, is_int, nok := sjp_scan_number(&p)
					vok = nok
					if nok {
						if is_int {
							version_val = int(iv)
							version_valid = version_val >= 1
						} else if f, fok := strconv.parse_f64(raw); fok {
							from := int(f)
							version_val = from
							version_valid = from >= 1 && f64(from) == f
						} else {
							version_valid = false
						}
					}
				} else {
					version_valid = false
					vok = sjp_skip_value(&p)
				}
			} else {
				vok = sjp_skip_value(&p)
			}
		case "prefs":
			vok = sjp_parse_prefs(&p, &tmp.prefs)
		case "groups":
			sjp_ws(&p)
			if p.pos >= len(p.data) do return false, .Corrupt
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(&p)
			} else {
				p.pos += 1
				sjp_ws(&p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(&p) do return false, .Corrupt
						} else {
							p.pos += 1
							sjp_ws(&p)
							g: Store_Group
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(&p)
									gk, gkok := sjp_read_str_tmp(&p)
									if !gkok { delete(g.name); delete(g.path); return false, .Corrupt }
									sjp_ws(&p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { delete(g.name); delete(g.path); return false, .Corrupt }
									p.pos += 1
									gok := true
									switch gk {
									case "name": gok = sjp_val_str(&p, &g.name)
									case "path":
										s, is_s, sok := sjp_val_str_tmp(&p)
										gok = sok
										if is_s {
											delete(g.path)
											g.path = strings.clone(path_clean(s))
										}
									case "perm_mode":
										s, is_s, sok := sjp_val_str_tmp(&p)
										gok = sok
										g.perm_mode = perm_mode_parse(is_s ? s : "")
									case:
										gok = sjp_skip_value(&p)
									}
									if !gok { delete(g.name); delete(g.path); return false, .Corrupt }
									sjp_ws(&p)
									if p.pos >= len(p.data) { delete(g.name); delete(g.path); return false, .Corrupt }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									delete(g.name); delete(g.path); return false, .Corrupt
								}
							}
							append(&tmp.groups, g)
						}
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false, .Corrupt
					}
				}
			}
		case "threads":
			sjp_ws(&p)
			if p.pos >= len(p.data) do return false, .Corrupt
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(&p)
			} else {
				p.pos += 1
				sjp_ws(&p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					if cap(tmp.threads) == 0 do reserve(&tmp.threads, 16)
					for {
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] == '{' {
							th: Store_Thread
							if !sjp_parse_thread(&p, &th) {
								store_thread_destroy(&th)
								return false, .Corrupt
							}
							append(&tmp.threads, th)
						} else if !sjp_skip_value(&p) {
							return false, .Corrupt
						}
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false, .Corrupt
					}
				}
			}
		case "pending_approvals":
			sjp_ws(&p)
			if p.pos >= len(p.data) do return false, .Corrupt
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(&p)
			} else {
				p.pos += 1
				sjp_ws(&p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(&p) do return false, .Corrupt
						} else {
							p.pos += 1
							sjp_ws(&p)
							pa := Pending_Approval{status = .Pending}
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(&p)
									pk, pkok := sjp_read_str_tmp(&p)
									if !pkok { pending_approval_destroy(&pa); return false, .Corrupt }
									sjp_ws(&p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { pending_approval_destroy(&pa); return false, .Corrupt }
									p.pos += 1
									pok := true
									switch pk {
									case "id":               pok = sjp_val_str(&p, &pa.id)
									case "thread_id":        pok = sjp_val_str(&p, &pa.thread_id)
									case "source_name":      pok = sjp_val_str(&p, &pa.source_name)
									case "action_kind":
										s, is_s, sok := sjp_val_str_tmp(&p)
										pok = sok
										pa.action_kind = outbound_action_parse(is_s ? s : "")
									case "target_label":     pok = sjp_val_str(&p, &pa.target_label)
									case "channel_or_url":   pok = sjp_val_str(&p, &pa.channel_or_url)
									case "thread_ts_or_ref": pok = sjp_val_str(&p, &pa.thread_ts_or_ref)
									case "draft_text":       pok = sjp_val_str(&p, &pa.draft_text)
									case "status":
										s, is_s, sok := sjp_val_str_tmp(&p)
										pok = sok
										pa.status = approval_status_from_str(is_s ? s : "pending")
									case "error_msg":        pok = sjp_val_str(&p, &pa.error_msg)
									case "created_ms":       pa.created_ms, pok = sjp_val_i64(&p, 0)
									case "sending":          pa.sending, pok = sjp_val_bool(&p, false)
									case:                    pok = sjp_skip_value(&p)
									}
									if !pok { pending_approval_destroy(&pa); return false, .Corrupt }
									sjp_ws(&p)
									if p.pos >= len(p.data) { pending_approval_destroy(&pa); return false, .Corrupt }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									pending_approval_destroy(&pa); return false, .Corrupt
								}
							}
							append(&tmp.pending_approvals, pa)
						}
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false, .Corrupt
					}
				}
			}
		case "journal_threads_at":
			tmp.journal_at.threads, vok = sjp_val_i64(&p, 0)
		case "journal_stream_at":
			tmp.journal_at.stream, vok = sjp_val_i64(&p, 0)
		case "perm_default":
			s, is_s, sok := sjp_val_str_tmp(&p)
			vok = sok
			tmp.perm_default = perm_mode_parse(is_s ? s : "")
		case "approval_rules":
			sjp_ws(&p)
			if p.pos >= len(p.data) do return false, .Corrupt
			if p.data[p.pos] != '[' {
				vok = sjp_skip_value(&p)
			} else {
				p.pos += 1
				sjp_ws(&p)
				if p.pos < len(p.data) && p.data[p.pos] == ']' {
					p.pos += 1
				} else {
					for {
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] != '{' {
							if !sjp_skip_value(&p) do return false, .Corrupt
						} else {
							p.pos += 1
							sjp_ws(&p)
							r: Approval_Rule
							if p.pos < len(p.data) && p.data[p.pos] == '}' {
								p.pos += 1
							} else {
								for {
									sjp_ws(&p)
									rk, rkok := sjp_read_str_tmp(&p)
									if !rkok { delete(r.project); delete(r.tool); delete(r.pattern); return false, .Corrupt }
									sjp_ws(&p)
									if p.pos >= len(p.data) || p.data[p.pos] != ':' { delete(r.project); delete(r.tool); delete(r.pattern); return false, .Corrupt }
									p.pos += 1
									rok := true
									switch rk {
									case "project": rok = sjp_val_str(&p, &r.project)
									case "tool":    rok = sjp_val_str(&p, &r.tool)
									case "pattern": rok = sjp_val_str(&p, &r.pattern)
									case "exact":   r.exact, rok = sjp_val_bool(&p, false)
									case:           rok = sjp_skip_value(&p)
									}
									if !rok { delete(r.project); delete(r.tool); delete(r.pattern); return false, .Corrupt }
									sjp_ws(&p)
									if p.pos >= len(p.data) { delete(r.project); delete(r.tool); delete(r.pattern); return false, .Corrupt }
									if p.data[p.pos] == ',' { p.pos += 1; continue }
									if p.data[p.pos] == '}' { p.pos += 1; break }
									delete(r.project); delete(r.tool); delete(r.pattern); return false, .Corrupt
								}
							}
							if len(r.project) > 0 && len(r.tool) > 0 && approval_rule_valid(&r) {
								append(&tmp.approval_rules, r)
							} else {
								delete(r.project); delete(r.tool); delete(r.pattern)
							}
						}
						sjp_ws(&p)
						if p.pos >= len(p.data) do return false, .Corrupt
						if p.data[p.pos] == ',' { p.pos += 1; continue }
						if p.data[p.pos] == ']' { p.pos += 1; break }
						return false, .Corrupt
					}
				}
			}
		case:
			vok = sjp_skip_value(&p)
		}
		if !vok do return false, .Corrupt
		sjp_ws(&p)
		if p.pos >= len(p.data) do return false, .Corrupt
		if p.data[p.pos] == ',' {
			p.pos += 1
			continue
		}
		if p.data[p.pos] == '}' {
			p.pos += 1
			sjp_ws(&p)
			if p.pos != len(p.data) do return false, .Corrupt
			if check_version {
				if !version_valid do return false, .Corrupt
				if version_val > STORE_VERSION[.State] do return false, .Newer
				if version_val < STORE_VERSION[.State] do return false, .Migrated
			}
			for &th in tmp.threads do if th.group_idx < 0 || th.group_idx >= len(tmp.groups) do th.group_idx = -1
			ok = true
			store_state_destroy(out)
			out^ = tmp
			return true, .Ok
		}
		return false, .Corrupt
	}
}

store_state_parse_json :: proc(data: []u8, out: ^Store_State) -> bool {
	ok, _ := sjp_parse_state_bytes(data, out, check_version = false)
	return ok
}

// `keep`: what can't be written now is written as soon as it can be (save_keep.odin).
store_state_save_atomic :: proc(path: string, s: ^Store_State, include_running := false, keep := false) -> bool {
	@(static) last: int
	sb: strings.Builder
	strings.builder_init(&sb, 0, sync.atomic_load(&last) * 9 / 8 + 4096, bg_page_allocator()) // megabytes, many times a minute: never malloc's to keep (bg_temp.odin)
	defer strings.builder_destroy(&sb)
	defer sync.atomic_store(&last, strings.builder_len(sb))
	// On disk, never persist `running = true` so after a Mac reboot threads load cleanly ready to resume!
	store_state_write_json(&sb, s, include_running)
	bytes := transmute([]u8)strings.to_string(sb)
	return keep ? save_or_keep(path, string(bytes)) : store_save(path, string(bytes))
}

// For anyone but the daemon: what the file says, or false.
store_state_load :: proc(path: string, out: ^Store_State) -> bool {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	ok, st := sjp_parse_state_bytes(data, out, check_version = true)
	if ok do return true
	if st == .Migrated {
		root, _ := store_parse(.State, data, "", context.allocator)
		defer json.destroy_value(root)
		return root != nil && store_state_parse_whole(root, out)
	}
	return false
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

@(test)
test_state_store_streaming_parity_and_edges :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)

	s.prefs.onboarding_completed = true
	s.prefs.dark_mode = false
	s.prefs.theme_preset = .Tokyo_Night
	s.prefs.tint_surfaces = true
	s.prefs.full_width = true
	s.prefs.ui_zoom = 1.25
	s.prefs.sidebar_side = .Right
	s.prefs.sidebar_width = 280.5
	s.prefs.size_tier = .Compact
	s.prefs.locale = .ZH
	s.prefs.auto_speak = true
	s.prefs.speak_mode = strings.clone("all_chats")
	s.prefs.tts_voice = strings.clone("pocket:alba")
	s.prefs.followup_mode = .Steer
	s.prefs.theme_auto = true
	s.prefs.start_in_terminal = true
	s.prefs.confirm_close = true
	s.prefs.pages_stay_closed = true
	s.prefs.cookies_until_quit = true
	s.prefs.screensaver_off = true
	s.prefs.christmas_off = true
	s.prefs.surprises_off = true
	s.prefs.surprises_seen = 0x2a5
	s.prefs.prompt_suggestions = false
	s.prefs.codex_suggestions_off = true
	s.prefs.auto_resume_turns = false
	s.prefs.keep_awake = true
	s.prefs.notify_bg_only = true
	s.prefs.notify_quiet = {true, 23 * 60 + 15, 0}
	delete(s.prefs.default_model)
	s.prefs.default_model = strings.clone("claude-opus-5-5")
	s.prefs.last_active_thread_id = strings.clone("t-rich")
	s.prefs.theme_id = strings.clone("custom-theme")
	s.prefs.notify_sounds = strings.clone("Glass,Basso,Ping")
	s.prefs.term_font_pt = 14.5
	s.prefs.term_font_family = strings.clone("JetBrains Mono")
	s.prefs.code_font_family = strings.clone("Fira Code")
	s.prefs.chat_text_size = .Large
	s.prefs.preferred_editor = strings.clone("cursor")
	s.perm_default = .Auto_Edit

	append(&s.groups, Store_Group{name = strings.clone("api"), path = strings.clone("/tmp//api/"), perm_mode = .Plan})
	append(&s.approval_rules, Approval_Rule{project = strings.clone("/tmp/api"), tool = strings.clone("Bash"), pattern = strings.clone("git status"), exact = true})

	th := Store_Thread{
		id                     = strings.clone("t-rich"),
		parent_id              = strings.clone("t-parent"),
		kind                   = .Chat,
		group_idx              = 0,
		title                  = strings.clone("Quote \"hi\"\t\\path\nemoji \U0001F680"),
		cwd                    = strings.clone("/tmp/api"),
		model_id               = strings.clone("claude-opus-5-5"),
		efforts                = strings.clone("claude-opus-5-5\tmax\nclaude-haiku-4-5\tdefault\n"),
		extra_args             = strings.clone("--verbose"),
		last_provider          = .Grok,
		claude_sid             = strings.clone("csid"),
		claude_resume_at       = strings.clone("assistant-uuid"),
		claude_drop_turn       = strings.clone("m-removed"),
		undone_sid             = strings.clone("g-removed"),
		codex_sid              = strings.clone("xsid"),
		gemini_sid             = strings.clone("gsid"),
		grok_sid                = strings.clone("ksid"),
		fork_from_sid           = strings.clone("fsid"),
		codex_revert_to_turn_id = strings.clone("turn-2"),
		codex_revert_turns      = 1,
		codex_fork_from_sid     = strings.clone("xparent"),
		codex_fork_last_turn_id = strings.clone("turn-1"),
		running                = true,
		background             = true,
		live_ok                = true,
		steer_ok               = false,
		queue_held             = true,
		live_from              = 1,
		live_pid               = 4242,
		commands               = strings.clone("1796218000\x1fBuild the \"Mac\" app\x1e0\x1f"),
		pinned                 = true,
		named                  = true,
		tainted                = true,
		taint_source           = strings.clone("slack"),
		taint_since_ms         = 123456,
		ctx_used_tokens        = 4200,
		ctx_window_tokens      = 200000,
		ctx_model              = strings.clone("claude-opus-5-5"),
		ctx_parts              = strings.clone("total\t4200\t200000\t0\nused\tmessages\t4200\t0\tMessages"),
		host                   = strings.clone("devbox"),
		remote_cwd             = strings.clone("/home/u/api"),
		origin                 = strings.clone("git@example:api.git"),
		cwd_fixed              = true,
		relay_held             = true,
		stopped                = true,
		acp_agent              = strings.clone("acp-1"),
		acp_sid                = strings.clone("asid-1"),
		perm_mode              = .Plan,
		code_mode              = true,
		codex_persistent       = true,
		speed                  = strings.clone("priority"),
		codex_goal             = .Paused,
		claude_modes           = {.Ultracode, .Fast},
		fast_off               = .Credits,
		claude_style           = strings.clone("Concise"),
		claude_sandbox         = .Strict,
		turn_by                = strings.clone("t-parent"),
		task_by                = strings.clone("t-parent"),
		waits_on               = strings.clone("t-a,t-b"),
		tagged_turn            = true,
		result_schema          = strings.clone(`{"type":"object"}`),
		result                 = strings.clone(`{"ok":true}`),
		notify_on_completion   = true,
		notify_caller_id       = strings.clone("t-caller"),
		notify_completion_sent = true,
		updated_at             = 1796218000,
		turn_resume            = Thread_Turn_Resume{
			status          = .Resumed,
			reason          = .Unexpected,
			pause_cause     = .Crash_Loop,
			interrupted_at  = 1796217000,
			resumed_at      = 1796217100,
			resume_attempts = 2,
			last_resume_at  = 1796217090,
			dismissed       = true,
		},
	}
	th.limit.resume_at = 1800000000
	th.limit.reset_known = true
	th.limit.resumed_at = 1799999999
	th.limit.rotated_at = 1799999000
	th.limit.rotated_len = copy(th.limit.rotated_buf[:], "acct-2")
	append(&th.tool_approvals, Tool_Approval{
		id = strings.clone("ta-1"), tool_use_id = strings.clone("tu-1"),
		tool = strings.clone("Bash"), title = strings.clone("Run test"),
		detail = strings.clone("odin test"), reason = strings.clone("verify"),
		rule_label = strings.clone("odin test"), preview = strings.clone("+line\n-old"),
		preview_path = strings.clone("src/main.odin"), input = strings.clone("{}"),
		msg_idx = 0, created_at = 1796218001, acp = true,
	})
	append(&th.setup_cards, Setup_Card{
		id = strings.clone("sc-1"), integration_id = strings.clone("slack"),
		name = strings.clone("Slack"), kind = strings.clone("both"),
		server_id = strings.clone("srv-1"), source_name = strings.clone("slack-events"),
		needs = .Connect, oauth = true, reason = strings.clone("Read channel"),
		state = .Pending, error_msg = strings.clone("auth needed"),
		after_msg = 0, created_at = 1796218003, resumed = true,
	})
	append(&th.links, Thread_Link{
		kind        = .GitLab_MR,
		host        = strings.clone("gitlab.com"),
		scope       = strings.clone("acme/platform/api"),
		key         = strings.clone("123"),
		display_key = strings.clone("!123"),
		title       = strings.clone("Tighten retry backoff"),
		status      = strings.clone("Open"),
		url         = strings.clone("https://gitlab.com/acme/platform/api/-/merge_requests/123"),
	})
	append(&th.links, Thread_Link{
		kind        = .Linear_Issue,
		host        = strings.clone("linear.app"),
		scope       = strings.clone("ENG"),
		key         = strings.clone("ENG-412"),
		display_key = strings.clone("ENG-412"),
		title       = strings.clone("Fix offline sync"),
		status      = strings.clone("In Progress"),
		url         = strings.clone("https://linear.app/acme/issue/ENG-412"),
	})
	m := Store_Message{
		from_user   = false,
		model_id    = strings.clone("claude-opus-5-5"),
		text        = strings.clone("Hello \"world\"\nline2\t\b\f\r\\slash \u00e9 \U0001F600"),
		started_at  = 1796218002,
		worked_secs = 12,
		att_refs      = 1,
		jid           = strings.clone("j-1"),
		codex_turn_id = strings.clone("turn-9"),
		mention     = Message_Mention_Info{
			is_cross_agent   = true,
			sender_model_id  = strings.clone("claude-opus-5-5"),
			target_model_id  = strings.clone("codex"),
			child_thread_id  = strings.clone("t-child"),
			relay            = true,
			taken            = true,
		},
	}
	append(&m.steps, strings.clone("Read a.odin"), strings.clone("Edit b.odin"))
	append(&m.step_meta, Step_Meta{kind = .Narration}, Step_Meta{kind = .Edit, add = 5, del = 2})
	append(&m.attachments, strings.clone("/tmp/img.png"))
	append(&m.asked, Message_Ask_Answer{header = strings.clone("H"), question = strings.clone("Q?"), answer = strings.clone("A!"), denied = false})
	append(&th.messages, m)
	qm := Queued_Message{
		id = strings.clone("q-1"), prompt = strings.clone("next prompt"),
		model_id = strings.clone("claude-opus-5-5"), cwd = strings.clone("/tmp/api"),
		extra_args = strings.clone("--fast"), queued_at = 1796218010, effort = .High,
		jid = strings.clone("jq-1"), by = strings.clone("t-parent"), steer = true,
	}
	append(&qm.attachments, strings.clone("/tmp/q.png"))
	append(&th.queued, qm)
	append(&s.threads, th)
	append(&s.pending_approvals, Pending_Approval{
		id = strings.clone("pa-1"), thread_id = strings.clone("t-rich"),
		source_name = strings.clone("slack"), action_kind = .Slack_Reply,
		target_label = strings.clone("#dev"), channel_or_url = strings.clone("C123"),
		thread_ts_or_ref = strings.clone("123.456"), draft_text = strings.clone("LGTM"),
		status = .Approved, error_msg = strings.clone("none"), created_ms = 999999,
	})

	sb := strings.builder_make(context.temp_allocator)
	tail := State_Tail{}
	store_state_write_json(&sb, &s, include_running = true, for_clients = false, tail = &tail)
	raw := transmute([]u8)strings.to_string(sb)

	// Reference parse via core:encoding/json + store_state_parse_whole
	ref_val, ref_err := json.parse(raw)
	testing.expect_value(t, ref_err, json.Error.None)
	defer json.destroy_value(ref_val)
	ref_state: Store_State
	defer store_state_destroy(&ref_state)
	testing.expect(t, store_state_parse_whole(ref_val.(json.Object), &ref_state))

	// Streaming parse via store_state_parse_json
	fast_state: Store_State
	defer store_state_destroy(&fast_state)
	testing.expect(t, store_state_parse_json(raw, &fast_state))

	sb_ref := strings.builder_make(context.temp_allocator)
	sb_fast := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sb_ref, &ref_state, include_running = true)
	store_state_write_json(&sb_fast, &fast_state, include_running = true)
	testing.expect_value(t, strings.to_string(sb_fast), strings.to_string(sb_ref))
	testing.expect_value(t, fast_state.prefs.notify_quiet, s.prefs.notify_quiet)
	testing.expect_value(t, fast_state.threads[0].wire, ref_state.threads[0].wire)
	testing.expect_value(t, fast_state.groups[0].path, ref_state.groups[0].path)

	// Unicode surrogate pairs & escapes (\uD83D\uDE80 == 🚀), step_meta before steps, wrong-typed fields, out-of-range group_idx.
	tricky := `{"version":2,"prefs":{"ui_zoom":1.1,"last_active_thread_id":null},"threads":[{"id":"t1","group_idx":99,"title":"rocket \uD83D\uDE80 \u0041","messages":[{"step_meta":["n","e+3-1","c"],"steps":["s1","s2"],"text":"ok","started_at":"not-an-int"}]}]}`
	ref2_val, ref2_err := json.parse(transmute([]u8)tricky)
	testing.expect_value(t, ref2_err, json.Error.None)
	defer json.destroy_value(ref2_val)
	r2, f2: Store_State
	defer { store_state_destroy(&r2); store_state_destroy(&f2) }
	testing.expect(t, store_state_parse_whole(ref2_val.(json.Object), &r2))
	testing.expect(t, store_state_parse_json(transmute([]u8)tricky, &f2))
	testing.expect_value(t, f2.prefs.notify_quiet, QUIET_DEFAULT)
	testing.expect_value(t, f2.threads[0].title, "rocket \U0001F680 A")
	testing.expect_value(t, f2.threads[0].group_idx, -1)
	testing.expect_value(t, len(f2.threads[0].messages[0].step_meta), 2)
	sbr2 := strings.builder_make(context.temp_allocator)
	sbf2 := strings.builder_make(context.temp_allocator)
	store_state_write_json(&sbr2, &r2, true)
	store_state_write_json(&sbf2, &f2, true)
	testing.expect_value(t, strings.to_string(sbf2), strings.to_string(sbr2))

	// Invalid JSON must return false without clobbering `out` or leaking.
	bad_inputs := []string{"", "[]", "{", `{"version":1} trailing`, `{"version":1,}`, `{"threads":[{"id":"bad\xescape"}]}`, `{"version":1e}`, "{\"a\":\"\n\"}"}
	for bad in bad_inputs {
		testing.expectf(t, !store_state_parse_json(transmute([]u8)bad, &f2), "must reject invalid JSON: %q", bad)
	}
	testing.expect_value(t, len(f2.threads), 1)

	// Version check parity on store_state_load (newer / corrupt version rejected).
	{
		tmp_dir := fmt.tprintf("/tmp/diri-sjp-ver-%d", time.time_to_unix_nano(time.now()))
		_ = os.make_directory(tmp_dir)
		defer os.remove_all(tmp_dir)
		p_newer := fmt.tprintf("%s/newer.json", tmp_dir)
		p_badv := fmt.tprintf("%s/badv.json", tmp_dir)
		_ = os.write_entire_file(p_newer, transmute([]u8)string(`{"version":99,"threads":"moved"}`))
		_ = os.write_entire_file(p_badv, transmute([]u8)string(`{"version":1.5}`))
		sv: Store_State
		defer store_state_destroy(&sv)
		testing.expect(t, !store_state_load(p_newer, &sv), "newer version must fail store_state_load")
		testing.expect(t, !store_state_load(p_badv, &sv), "non-integer version must fail store_state_load")
	}

	if _, bench := os.lookup_env("DIRI_MICROBENCH", context.temp_allocator); bench {
		// Microbenchmark on synthetic 300KB (~2000 msgs) and 10MB (~65000 msgs) states.
		for target_msgs in ([]int{2000, 65000}) {
			b := strings.builder_make(context.allocator)
			defer strings.builder_destroy(&b)
			strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true},"groups":[{"name":"api","path":"/tmp/api"}],"threads":[{"id":"t-big","group_idx":0,"title":"Long thread","model_id":"claude-opus-5-5","messages":[`)
			for mi in 0 ..< target_msgs {
				if mi > 0 do strings.write_byte(&b, ',')
				fmt.sbprintf(&b, `{{"from_user":%s,"model_id":"claude-opus-5-5","text":"Message %d line 1\\nline 2 with \"quotes\" and code ` + "`sum()`" + `","steps":["Read src/main.odin","Edit src/canvas.odin"],"started_at":%d,"worked_secs":3}}`,
					mi % 2 == 0 ? "true" : "false", mi, 1796000000 + mi)
			}
			strings.write_string(&b, `]}]}`)
			payload := transmute([]u8)strings.to_string(b)

			reps := target_msgs <= 2000 ? 10 : 1
			t0 := time.tick_now()
			for _ in 0 ..< reps {
				val, err := json.parse(payload)
				testing.expect_value(t, err, json.Error.None)
				st: Store_State
				_ = store_state_parse_whole(val.(json.Object), &st)
				store_state_destroy(&st)
				json.destroy_value(val)
			}
			ref_ms := time.duration_milliseconds(time.tick_since(t0)) / f64(reps)

			t1 := time.tick_now()
			for _ in 0 ..< reps {
				st: Store_State
				ok := store_state_parse_json(payload, &st)
				testing.expect(t, ok)
				store_state_destroy(&st)
			}
			opt_ms := time.duration_milliseconds(time.tick_since(t1)) / f64(reps)

			fmt.eprintfln("MICROBENCH store_state_parse_json (%d msgs, %.2f MB): baseline=%.2f ms, streaming=%.2f ms (%.2fx speedup)",
				target_msgs, f64(len(payload)) / (1024 * 1024), ref_ms, opt_ms, ref_ms / max(opt_ms, 0.001))
		}
	}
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
