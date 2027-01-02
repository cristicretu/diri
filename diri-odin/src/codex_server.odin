package diri

// Codex chats over `codex app-server` (JSON-RPC over stdio, protocol v2, codex-cli 0.172).
// `codex exec` could neither stop mid-turn to ask nor take
// an answer, so Ask ran read-only and MCP tools such as computer use ran unasked. Remote Codex
// turns (remote_chat.odin) still run `codex exec`.
//
// One app-server process per turn, started with the turn and closed when it ends, so nothing stays
// resident while a chat is idle and Stop, steering, queueing, the daemon handoff and app quit work
// as for the other drivers:
//   initialize -> initialized -> thread/resume (saved id, exec ids too) | thread/start
//   -> turn/start -> notifications -> turn/completed -> optional thread/sample -> close stdin (kill after a grace period).
// A saved thread Codex no longer has gets a new thread with the recent turns (build_effective_prompt).
// Persistent (codex_modes.odin): turn/start is followed by thread/goal/set with the message, and the
// process stays open while the goal is active, since Codex starts the next turn itself; the replies of
// those turns go into the same message. The chosen speed goes as serviceTier.
//
// Modes (approvals.odin) become the thread's approval policy, sandbox and reviewer (on thread/start,
// thread/resume and turn/start):
//   Ask        untrusted   + read-only          reviewer user
//   Auto-edit  on-request  + workspace-write    reviewer user
//   Auto       on-request  + workspace-write    reviewer guardian_subagent ("Approve for me")
//   Full       never       + danger-full-access reviewer user
//   Plan       on-request  + read-only (every escalation is denied by the approval seam), and
//              Codex's own Plan collaboration mode on turn/start
// Diri's own MCP servers (diri, diri_computer_use) get default_tools_approval_mode "prompt"
// ("approve" in Full), so each MCP call asks like any other tool (in Auto: asks the reviewer).
//
// Auto's reviewer (item/autoApprovalReview/started|completed, codex-cli 0.172, "[UNSTABLE]"):
// the reviewed call's step reads "Reviewing …" while the reviewer works. Approved, the call goes on as usual.
// Denied or timed out, the step is refused ("Didn't run …") and the call becomes an approval card with the
// reviewer's rationale (Allow once / Deny, never answered by a saved rule). Allow once sends
// thread/approveGuardianDeniedAction with the review as Codex's core GuardianAssessmentEvent
// (snake_case, codex_server_guardian_event), and once Codex has it, "Approved. Try it again." goes
// in as the person's message (a steer, or the next turn): the model sees the approval and tries
// again, through the reviewer again. A turn that ends with a card open keeps the server for it
// (until the card is answered or times out). guardianWarning is a step; strictReviewRequired names
// no call (its reviews follow as item/autoApprovalReview/*), so it shows nothing.
//
// Server requests -> the approval card (approval_hook.odin, approvals_acp.odin):
//   item/commandExecution/requestApproval  "Bash" + {command}: no Always for destructive or
//                                          chained commands (approval_rule_for)
//   item/fileChange/requestApproval        "Edit" + {file_path}
//   mcpServer/elicitation/request          codex_approval_kind "mcp_tool_call": mcp__<server>__<tool>,
//                                          Always per tool; other forms: Allow once / Deny
//   item/permissions/requestApproval       extra sandbox access for this turn: Allow once / Deny
// A denial with a note sends the note into the running turn with turn/steer.
// item/tool/requestUserInput is declined, as `exec` did: the model asks with
// request_user_input_async and its questions arrive on the agentMessage item (ask_user.odin).
//
// Plan mode (collaborationMode/list, sent after `initialized`): turn/start carries
// collaborationMode {mode:"plan", settings:{model, reasoning_effort}}; a resumed thread still in
// plan mode gets mode "default" once the chat leaves Plan. The proposed plan streams as
// item/plan/delta into the plan card (agent_events.odin, "proposed_plan" items), published a line
// at a time; item/completed carries the authoritative text. Approving it (codex_server_approve_plan)
// takes the chat out of Plan mode, and the next turn runs on a fresh thread:
//   thread/start -> thread/prepareApprovedPlan {threadId, markdown} -> turn/start with its prompt
// (the plan inline when the server cannot prepare it), collaborationMode "default".
//
// Notifications -> the thread: agentMessage deltas are the reply; reasoning summaries, commands,
// file changes, MCP calls and searches are steps (relabelled "Failed:" / "Denied:" in place);
// turn/plan/updated is the todos card; thread/tokenUsage/updated the context gauge;
// account/rateLimits/updated the limits display; `error` and a failed turn feed usage_limit.odin.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

CODEX_SERVER_CANCEL_GRACE_MS :: 4000
CODEX_SERVER_CLOSE_GRACE_MS  :: 2000
// How long a finished turn's thread/sample may take. Measured on codex-cli 0.177: 2.9 to 6.3 s, so
// 5 s threw away answers whose tokens were already spent. The turn is settled meanwhile: the composer
// is free and a new message supersedes the sample; only the idle app-server stays up.
CODEX_SAMPLE_WAIT_MS         :: 10_000
CODEX_SERVER_MAX_ITEMS       :: 128
CODEX_REVERT_MAX_PAGES       :: 64   // safety cap on thread/turns/list pagination during revert
CODEX_WRITER_RETRY_MS        :: 150  // wait for a superseded app-server to drop its thread-store writer lock
CODEX_WRITER_MAX_RETRIES     :: 40 // 6 s: giving up starts a new thread, without the conversation
CODEX_SERVER_GOAL_WAIT_MS    :: 5000 // a turn ended with the goal active: the next one starts by then
CODEX_SERVER_THOUGHT_LABEL   :: 72
CODEX_CUA_SERVER             :: "diri_computer_use" // computer_use_codex_cli_flags
CODEX_DIRI_SERVER            :: "diri"              // mcp_build_codex_override_args

Codex_Phase :: enum u8 {
	Init,        // initialize sent
	Resume,      // thread/resume sent
	Fork,        // thread/fork sent
	Revert_List, // thread/turns/list sent (paginating to locate beforeTurnId)
	Revert,      // thread/revert sent
	Start,       // thread/start sent
	Turn,        // turn/start sent: notifications are the turn
	Closing,     // turn over, stdin closed
}

Codex_Item :: struct {
	id, kind, base, path: string, // base: the step label without "Failed:" / "Denied:"
	adds, dels, files:    int,
	streamed:             bool, // agentMessage text arrived as deltas
	failed, denied:       bool,
	reviewing, blocked:   bool, // Auto's reviewer is checking it / refused it
}

Codex_Ask_Kind :: enum u8 {
	Command,
	File_Change,
	Mcp,
	Permissions,
	Guardian, // a call Auto's reviewer refused: no request to answer, echo = the review event
}

Codex_Pending :: struct {
	rpc_id:     string, // the server's request id, as raw JSON
	request_id: string, // Diri's id for the approval seam
	item_id:    string,
	echo:       string, // MCP form content / requested permissions, sent back on allow
	kind:       Codex_Ask_Kind,
}

Codex_Run :: struct {
	phase:         Codex_Phase,
	next_id:       int,
	init_id:       int,
	thread_req_id: int,
	turn_req_id:   int,
	thread_id:     string, // Codex's thread id (Store_Thread.codex_sid)
	turn_id:       string,
	load_sid:      string, // saved thread to resume; "" = new
	fork_from_sid:         string, // parent thread id to branch via thread/fork; "" = none
	fork_last_turn_id:     string, // optional inclusive lastTurnId for thread/fork
	revert_to_turn_id:     string, // kept turn id; turns newer than this are reverted before turn/start
	revert_before_turn_id: string, // oldest turn id excluded by thread/revert
	revert_turns:          int,    // expected dropped turns (page-size hint or count fallback)
	revert_remaining:      int,    // remaining count during count-based pagination
	revert_req_id:         int,    // in-flight thread/turns/list or thread/revert request id
	revert_cursors:        [dynamic]string, // visited pagination cursors (loop guard)
	writer_retry_at_ms:    i64,    // retry thread/resume|thread/fork after superseded app-server releases writer lock
	writer_retries:        int,
	cwd:           string,
	model:         string, // "" = Codex's default
	effort:        string,
	prompt:        string, // for a resumed thread
	fresh_prompt:  string, // for a new thread (carries the recent turns when resuming failed)
	images:        string, // image attachments, one path per line
	audio:         string, // audio attachments, one path per line
	error:         string,
	mode:          Perm_Mode,
	use_fresh:     bool,
	completed:     bool, // turn/completed seen
	killed:        bool,
	denied:        bool, // a request was refused this turn
	cancel_at_ms:  i64,
	close_at_ms:   i64,
	thought_item:  string,
	thought_step:  int, // step index of the open reasoning summary, -1 = none
	thought:       [dynamic]u8,
	items:         [dynamic]Codex_Item,
	perms:         [dynamic]Codex_Pending,
	perm_seq:      int,
	ask_id:        string, // async question item (request_user_input_async)
	ask_json:      string, // its questions array
	turn_open:     bool, // a turn runs on the main thread
	steer_ids:     [dynamic]int, // turn/steer requests waiting for an answer (live_turns.odin)
	resend_at_ms:  i64, // a steer the ended turn never read goes out as a new turn then
	sample_id:     int, // optional thread/sample while the finished turn is idle
	sample_until:  i64,
	skills_id:       int, // skills/list request, for the "/" menu (agent_commands.odin)
	last_subagent:   string, // most recent collabAgentToolCall id for parentless subAgentActivity
	service_tier:    string, // serviceTier for the turns; "" = none sent (codex_modes.odin)
	persistent:      bool,   // each message becomes the thread's goal
	goal:            Codex_Goal, // the goal as Codex last reported it in this run
	goal_clear:      bool,   // the thread has a goal Persistent no longer wants: cleared before the next turn
	goal_wait_ms:    i64,    // a turn ended with the goal active: Codex starts the next one by then
	goal_req_id:     int,    // thread/goal/set waiting for its answer
	// Plan mode
	modes_id:        int,    // collaborationMode/list request, 0 = answered
	has_plan_mode:   bool,   // the server lists a "plan" collaboration mode
	plan_effort:     string, // its preset reasoning effort
	thread_model:    string, // the model thread/start or thread/resume reported
	thread_collab:   string, // the thread's collaboration mode as last set or reported ("" = unknown)
	turn_wait:       bool,   // turn/start waits for the collaborationMode/list answer
	approved_plan:   string, // the plan this turn implements on a fresh thread
	prepare_id:      int,    // thread/prepareApprovedPlan request
	plan_item:       string, // the plan item streaming
	plan_text:       [dynamic]u8,
	plan_shown:      int,    // bytes of plan_text the card has
	approve_ids:     [dynamic]int, // thread/approveGuardianDeniedAction requests waiting for Codex
	retry:           bool, // an approval is in: codex_server_retry_pump sends the retry message
}

@(private = "file")
cx_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// ── Lifetime ─────────────────────────────────────────────────────────────────

@(private = "file")
cx_item_destroy :: proc(it: ^Codex_Item) {
	delete(it.id); delete(it.kind); delete(it.base); delete(it.path)
	it^ = {}
}

@(private = "file")
cx_pending_destroy :: proc(p: ^Codex_Pending) {
	delete(p.rpc_id); delete(p.request_id); delete(p.item_id); delete(p.echo)
	p^ = {}
}

codex_server_run_free :: proc(j: ^Daemon_Job) {
	r := j.codex
	if r == nil do return
	delete(r.thread_id); delete(r.turn_id); delete(r.load_sid); delete(r.cwd); delete(r.model)
	delete(r.fork_from_sid); delete(r.fork_last_turn_id); delete(r.revert_to_turn_id); delete(r.revert_before_turn_id)
	for c in r.revert_cursors do delete(c)
	delete(r.revert_cursors)
	delete(r.effort); delete(r.prompt); delete(r.fresh_prompt); delete(r.images); delete(r.audio); delete(r.error)
	delete(r.service_tier)
	delete(r.thought_item); delete(r.thought); delete(r.ask_id); delete(r.ask_json); delete(r.last_subagent)
	delete(r.plan_effort); delete(r.thread_model); delete(r.thread_collab); delete(r.approved_plan); delete(r.plan_item); delete(r.plan_text)
	for &it in r.items do cx_item_destroy(&it)
	delete(r.items)
	for &p in r.perms do cx_pending_destroy(&p)
	delete(r.perms)
	delete(r.steer_ids)
	delete(r.approve_ids)
	free(r)
	j.codex = nil
}

@(private = "file")
cx_set :: proc(dst: ^string, v: string) {
	if dst^ == v do return
	delete(dst^)
	dst^ = strings.clone(v)
}

// ── Launch ───────────────────────────────────────────────────────────────────

// Before a turn's prompt is built (acp_launch_prepare): the prompt to use if the saved thread
// cannot be resumed, reverted, or forked ("" = same as the normal prompt).
codex_server_launch_prepare :: proc(th: ^Store_Thread, spec: Model_Spec, prompt: string, attachments: []string) -> string {
	if len(th.host) > 0 || (len(th.codex_sid) == 0 && len(th.codex_fork_from_sid) == 0) do return ""
	saved_sid, saved_fork := th.codex_sid, th.codex_fork_from_sid
	th.codex_sid, th.codex_fork_from_sid = "", ""
	fresh := build_effective_prompt(th, .Codex, prompt, context.temp_allocator, attachments, target_model_id = spec.id)
	th.codex_sid, th.codex_fork_from_sid = saved_sid, saved_fork
	return fresh
}

// `codex app-server` with the MCP servers the daemon injects (`-c mcp_servers.…`) and their
// approval mode. Temp-allocated, nil-terminated.
codex_server_argv :: proc(extra: []string, mode: Perm_Mode) -> [dynamic]cstring {
	argv := make([dynamic]cstring, 0, len(extra) + 8, context.temp_allocator)
	append(&argv, cstring("codex"), cstring("app-server"))
	has_diri, has_cua := false, false
	for ea in extra {
		if len(ea) == 0 do continue
		if strings.has_prefix(ea, CODEX_CUA_SERVER + ".") || strings.has_prefix(ea, "mcp_servers." + CODEX_CUA_SERVER + ".") do has_cua = true
		if strings.has_prefix(ea, "mcp_servers." + CODEX_DIRI_SERVER + ".") do has_diri = true
		append(&argv, strings.clone_to_cstring(ea, context.temp_allocator))
	}
	am := perm_mode_effective(.Codex, mode) == .Full ? "approve" : "prompt"
	if has_diri do append(&argv, cstring("-c"), strings.clone_to_cstring(fmt.tprintf(`mcp_servers.%s.default_tools_approval_mode="%s"`, CODEX_DIRI_SERVER, am), context.temp_allocator))
	if has_cua do append(&argv, cstring("-c"), strings.clone_to_cstring(fmt.tprintf(`mcp_servers.%s.default_tools_approval_mode="%s"`, CODEX_CUA_SERVER, am), context.temp_allocator))
	append(&argv, nil)
	return argv
}

// The approval policy and sandbox for a mode (see the table at the top).
codex_server_policy :: proc(m: Perm_Mode) -> (approval, sandbox: string) {
	switch perm_mode_effective(.Codex, m) {
	case .Ask:               return "untrusted", "read-only"
	case .Full:              return "never", "danger-full-access"
	case .Plan:              return "on-request", "read-only"
	case .Unset, .Auto_Edit, .Auto: return "on-request", "workspace-write"
	}
	return "on-request", "workspace-write"
}

// Who answers the thread's escalations: Codex's own reviewer in Auto ("Approve for me"), else the
// person (through the approval card). guardian_subagent is the name every Codex with a reviewer
// accepts (0.172 reads it as auto_review).
codex_server_reviewer :: proc(m: Perm_Mode) -> string {
	return perm_mode_effective(.Codex, m) == .Auto ? "guardian_subagent" : "user"
}

// ── Wire ─────────────────────────────────────────────────────────────────────

@(private = "file")
cx_send :: proc(job: ^Daemon_Job, line: string) -> bool {
	if job.stdin_fd <= 0 do return false
	if !daemon_job_send_line(job.stdin_fd, line) { // daemon_out.odin: queued, never waits for the agent
		diri_fd_close(job.stdin_fd)
		job.stdin_fd = -1
		return false
	}
	return true
}

@(private = "file")
cx_request :: proc(job: ^Daemon_Job, method, params: string) -> int {
	r := job.codex
	r.next_id += 1
	_ = cx_send(job, fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}}`, r.next_id, method, params))
	return r.next_id
}

cx_reply :: proc(job: ^Daemon_Job, raw_id, result: string) {
	_ = cx_send(job, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, raw_id, result))
}

@(private = "file")
cx_reply_error :: proc(job: ^Daemon_Job, raw_id: string, code: int, msg: string) {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":`, raw_id, code)
	json_write_str(&sb, msg)
	strings.write_string(&sb, "}}")
	_ = cx_send(job, strings.to_string(sb))
}

@(private = "file")
cx_raw_id :: proc(v: json.Value) -> (string, bool) {
	#partial switch x in v {
	case json.Integer: return fmt.tprintf("%d", x), true
	case json.Float:   return fmt.tprintf("%d", i64(x)), true
	case json.String:
		sb := strings.builder_make(context.temp_allocator)
		json_write_str(&sb, x)
		return strings.to_string(sb), true
	}
	return "", false
}

@(private = "file")
cx_obj :: proc(o: json.Object, key: string) -> (json.Object, bool) {
	v, has := o[key]
	if !has do return nil, false
	r, ok := v.(json.Object)
	return r, ok
}

@(private = "file")
cx_arr :: proc(o: json.Object, key: string) -> (json.Array, bool) {
	v, has := o[key]
	if !has do return nil, false
	r, ok := v.(json.Array)
	return r, ok
}

@(private = "file")
cx_marshal :: proc(v: json.Value, fallback := "{}") -> string {
	b, err := json.marshal(v, allocator = context.temp_allocator)
	if err != nil do return fallback
	return string(b)
}

// ── Turn ─────────────────────────────────────────────────────────────────────

// JSON-RPC `initialize` request (id=1) shared by cold start and speculative prewarm.
codex_server_initialize_line :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		`{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"clientInfo":{{"name":"diri","title":"Diri","version":"%s"}},"capabilities":{{"experimentalApi":true,"optOutNotificationMethods":["remoteControl/status/changed"]}}}}}}`,
		len(DIRI_BUILD_TAG) > 0 ? DIRI_BUILD_TAG : "dev",
		allocator = allocator,
	)
}

// Starts the handshake on a freshly spawned `codex app-server` (or adopts a prewarmed server
// that already sent `initialize` with id=1 when `init_sent` is true). `fresh_prompt` (may be "")
// is the prompt to use if the saved thread cannot be resumed.
codex_server_job_begin :: proc(d: ^Daemon, job: ^Daemon_Job, spec: Model_Spec, prompt, fresh_prompt, cwd: string, attachments: []string, mode: Perm_Mode, init_sent: bool = false) {
	r := new(Codex_Run)
	job.codex = r
	r.thought_step = -1
	r.cwd = strings.clone(cwd)
	r.prompt = strings.clone(prompt)
	r.fresh_prompt = strings.clone(len(fresh_prompt) > 0 ? fresh_prompt : prompt)
	if len(spec.id) > 0 && !model_is_cli_default(spec.id) do r.model = strings.clone(spec.id)
	if spec.effort != .Default do r.effort = strings.clone(effort_wire(spec.effort))
	r.mode = perm_mode_effective(.Codex, mode)
	r.images = codex_server_images(attachments)
	r.audio = codex_server_audio(attachments)
	if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
		th := &d.state.threads[tidx]
		r.load_sid = strings.clone(th.codex_sid)
		r.fork_from_sid = strings.clone(th.codex_fork_from_sid)
		r.fork_last_turn_id = strings.clone(th.codex_fork_last_turn_id)
		r.revert_to_turn_id = strings.clone(th.codex_revert_to_turn_id)
		r.revert_turns = max(0, th.codex_revert_turns)
		r.revert_remaining = r.revert_turns
		r.persistent = th.codex_persistent
		r.goal = th.codex_goal
		r.goal_clear = !th.codex_persistent && codex_goal_open(th.codex_goal)
		// An approved plan is this turn's: it runs on a fresh thread (codex_server_approve_plan).
		r.approved_plan, th.codex_plan = th.codex_plan, ""
		r.service_tier = strings.clone(speed_wire_for_model(r.model, th)) // the chat's speed
	}
	// Keep output and reasoning deltas enabled so expanded tool cards stream live output & diffs.
	r.next_id = 1
	r.init_id = 1
	r.phase = .Init
	if !init_sent {
		_ = cx_send(job, codex_server_initialize_line())
	}
}

@(private = "file")
cx_thread_params :: proc(r: ^Codex_Run, resume: bool) -> string {
	approval, sandbox := codex_server_policy(r.mode)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	if resume {
		strings.write_string(&sb, `"threadId":`)
		json_write_str(&sb, r.load_sid)
		strings.write_string(&sb, `,"excludeTurns":true,`)
	}
	if len(r.cwd) > 0 {
		strings.write_string(&sb, `"cwd":`)
		json_write_str(&sb, r.cwd)
		strings.write_byte(&sb, ',')
	}
	if len(r.model) > 0 {
		strings.write_string(&sb, `"model":`)
		json_write_str(&sb, r.model)
		strings.write_byte(&sb, ',')
	}
	if len(r.service_tier) > 0 && (resume || r.service_tier != SPEED_STANDARD) { // a new thread is standard already
		strings.write_string(&sb, `"serviceTier":`)
		json_write_str(&sb, r.service_tier)
		strings.write_byte(&sb, ',')
	}
	fmt.sbprintf(&sb, `"approvalPolicy":"%s","approvalsReviewer":"%s","sandbox":"%s"}}`, approval, codex_server_reviewer(r.mode), sandbox)
	return strings.to_string(sb)
}

@(private = "file")
cx_fork_params :: proc(r: ^Codex_Run) -> string {
	approval, sandbox := codex_server_policy(r.mode)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.fork_from_sid)
	strings.write_string(&sb, `,"excludeTurns":true,`)
	if len(r.fork_last_turn_id) > 0 {
		strings.write_string(&sb, `"lastTurnId":`)
		json_write_str(&sb, r.fork_last_turn_id)
		strings.write_byte(&sb, ',')
	}
	if len(r.cwd) > 0 {
		strings.write_string(&sb, `"cwd":`)
		json_write_str(&sb, r.cwd)
		strings.write_byte(&sb, ',')
	}
	if len(r.model) > 0 {
		strings.write_string(&sb, `"model":`)
		json_write_str(&sb, r.model)
		strings.write_byte(&sb, ',')
	}
	if len(r.service_tier) > 0 {
		strings.write_string(&sb, `"serviceTier":`)
		json_write_str(&sb, r.service_tier)
		strings.write_byte(&sb, ',')
	}
	fmt.sbprintf(&sb, `"approvalPolicy":"%s","approvalsReviewer":"%s","sandbox":"%s"}}`, approval, codex_server_reviewer(r.mode), sandbox)
	return strings.to_string(sb)
}

@(private = "file")
cx_revert_reset :: proc(r: ^Codex_Run) {
	cx_set(&r.revert_to_turn_id, "")
	cx_set(&r.revert_before_turn_id, "")
	r.revert_turns = 0
	r.revert_remaining = 0
	r.revert_req_id = 0
	for c in r.revert_cursors do delete(c)
	clear(&r.revert_cursors)
}

@(private = "file")
cx_needs_revert :: proc(r: ^Codex_Run) -> bool {
	return len(r.revert_to_turn_id) > 0 || r.revert_remaining > 0
}

@(private = "file")
cx_cursor_seen :: proc(r: ^Codex_Run, cursor: string) -> bool {
	for c in r.revert_cursors do if c == cursor do return true
	return false
}

@(private = "file")
cx_is_writer_conflict :: proc(eo: json.Object) -> bool {
	msg := strings.to_lower(json_obj_str(eo, "message", ""), context.temp_allocator)
	return strings.contains(msg, "already has an active writer") || strings.contains(msg, "thread-store conflict")
}

@(private = "file")
cx_fallback_fresh :: proc(job: ^Daemon_Job) {
	r := job.codex
	cx_revert_reset(r)
	cx_set(&r.fork_from_sid, "")
	cx_set(&r.fork_last_turn_id, "")
	cx_set(&r.thread_id, "")
	r.writer_retry_at_ms = 0
	r.writer_retries = 0
	cx_start_thread(job)
}

@(private = "file")
cx_revert_list_next :: proc(job: ^Daemon_Job, cursor: string) {
	r := job.codex
	limit := 100
	if len(r.revert_to_turn_id) > 0 {
		limit = clamp(r.revert_turns > 0 ? r.revert_turns + 1 : 20, 1, 100)
	} else {
		limit = clamp(r.revert_remaining, 1, 100)
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	strings.write_string(&sb, `,"cursor":`)
	if len(cursor) > 0 do json_write_str(&sb, cursor)
	else do strings.write_string(&sb, "null")
	fmt.sbprintf(&sb, `,"limit":%d,"sortDirection":"desc","itemsView":"summary"}}`, limit)
	r.phase = .Revert_List
	r.revert_req_id = cx_request(job, "thread/turns/list", strings.to_string(sb))
}

@(private = "file")
cx_revert_send :: proc(job: ^Daemon_Job) {
	r := job.codex
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	strings.write_string(&sb, `,"beforeTurnId":`)
	json_write_str(&sb, r.revert_before_turn_id)
	strings.write_byte(&sb, '}')
	r.phase = .Revert
	r.revert_req_id = cx_request(job, "thread/revert", strings.to_string(sb))
}

@(private = "file")
cx_revert_finish :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.codex
	cx_revert_reset(r)
	if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
		th := &d.state.threads[tidx]
		if len(r.thread_id) > 0 {
			thread_set_provider_sid(th, .Codex, r.thread_id)
			turn_resume_on_sid(d, th, .Codex, r.thread_id)
		}
		codex_revert_clear(th)
	}
}

@(private = "file")
cx_on_revert_list :: proc(d: ^Daemon, job: ^Daemon_Job, res: json.Object, is_err: bool) {
	r := job.codex
	if is_err {
		cx_fallback_fresh(job)
		return
	}
	data, _ := cx_arr(res, "data")
	if len(r.revert_to_turn_id) > 0 {
		for tv in data {
			to := tv.(json.Object) or_continue
			tid := json_obj_str(to, "id", "")
			if len(tid) == 0 do continue
			if tid == r.revert_to_turn_id {
				if len(r.revert_before_turn_id) == 0 {
					// Already at kept_turn_id (idempotent on retry): nothing more to revert.
					cx_revert_finish(d, job)
					cx_start_turn(job)
					return
				}
				cx_revert_send(job)
				return
			}
			cx_set(&r.revert_before_turn_id, tid)
		}
		next := json_obj_str(res, "nextCursor", "")
		if len(next) == 0 || len(r.revert_cursors) >= CODEX_REVERT_MAX_PAGES || cx_cursor_seen(r, next) {
			cx_fallback_fresh(job)
			return
		}
		append(&r.revert_cursors, strings.clone(next))
		cx_revert_list_next(job, next)
		return
	}
	// Count-based fallback for pre-upgrade threads without recorded codex_turn_id.
	for tv in data {
		to := tv.(json.Object) or_continue
		tid := json_obj_str(to, "id", "")
		if len(tid) == 0 do continue
		cx_set(&r.revert_before_turn_id, tid)
		r.revert_remaining -= 1
		if r.revert_remaining == 0 do break
	}
	if r.revert_remaining == 0 {
		if len(r.revert_before_turn_id) > 0 {
			cx_revert_send(job)
		} else {
			cx_revert_finish(d, job)
			cx_start_turn(job)
		}
		return
	}
	next := json_obj_str(res, "nextCursor", "")
	if len(next) == 0 || len(r.revert_cursors) >= CODEX_REVERT_MAX_PAGES || cx_cursor_seen(r, next) {
		cx_fallback_fresh(job)
		return
	}
	append(&r.revert_cursors, strings.clone(next))
	cx_revert_list_next(job, next)
}

@(private = "file")
cx_start_thread :: proc(job: ^Daemon_Job) {
	r := job.codex
	r.phase = .Start
	r.use_fresh = true
	r.thread_req_id = cx_request(job, "thread/start", cx_thread_params(r, false))
}

// Image attachments, one path per line.
codex_server_images :: proc(attachments: []string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for p in attachments do if attachment_is_image(p) {
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, p)
	}
	return strings.clone(strings.to_string(sb))
}

// Audio attachments, one path per line.
codex_server_audio :: proc(attachments: []string) -> string {
	return prompt_codex_audio_paths_nl(attachments, context.allocator)
}

@(private = "file")
cx_start_turn :: proc(job: ^Daemon_Job) {
	r := job.codex
	if r.modes_id > 0 && (r.mode == .Plan || r.thread_collab == "plan" || len(r.approved_plan) > 0) {
		r.turn_wait = true // the collaboration mode decides how this turn runs
		return
	}
	job.live.ready = true
	for &m in job.live.msgs do m.taken = true
	_ = cx_send_input(job, "turn/start", r.use_fresh ? r.fresh_prompt : r.prompt, r.images, r.audio)
	cx_set(&r.approved_plan, "") // handed over: the thread has it now
}

// turn/start went out: Codex has the message in its history.
codex_server_turn_asked :: proc(r: ^Codex_Run) -> bool {
	return r.phase == .Turn || r.phase == .Closing
}

// The whole message is "/compact" (Codex's command takes no instructions).
codex_is_compact_command :: proc(text: string) -> bool {
	return strings.equal_fold(strings.trim_space(text), "/compact")
}

// ── Plan mode ────────────────────────────────────────────────────────────────

// collaborationMode/list: whether the server has a Plan mode, and its preset effort.
codex_server_read_modes :: proc(r: ^Codex_Run, res: json.Object) {
	modes, _ := cx_arr(res, "data")
	for mv in modes {
		mo := mv.(json.Object) or_continue
		if json_obj_str(mo, "mode", "") != "plan" do continue
		r.has_plan_mode = true
		cx_set(&r.plan_effort, json_obj_str(mo, "reasoning_effort", ""))
	}
}

// thread/start and thread/resume report the model the thread runs, and (resume) its mode.
@(private = "file")
cx_thread_settings :: proc(r: ^Codex_Run, res: json.Object) {
	cx_set(&r.thread_model, json_obj_str(res, "model", ""))
	if cm, ok := cx_obj(res, "collaborationMode"); ok do cx_set(&r.thread_collab, json_obj_str(cm, "mode", ""))
}

// turn/start's collaborationMode: "plan" in Plan mode; "default" to take a thread out of plan
// mode (an approved plan, a chat that left Plan). "" = leave the thread as it is: the server has
// no Plan mode, or nothing names a model.
codex_server_collab_json :: proc(r: ^Codex_Run) -> string {
	if !r.has_plan_mode do return ""
	mode := ""
	switch {
	case r.mode == .Plan:                                        mode = "plan"
	case len(r.approved_plan) > 0 || r.thread_collab == "plan": mode = "default"
	case:                                                        return ""
	}
	model := len(r.model) > 0 ? r.model : r.thread_model
	if len(model) == 0 do return ""
	effort := r.effort
	if len(effort) == 0 && mode == "plan" do effort = r.plan_effort
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"mode":"%s","settings":{{"model":`, mode)
	json_write_str(&sb, model)
	strings.write_string(&sb, `,"reasoning_effort":`)
	if len(effort) > 0 do json_write_str(&sb, effort)
	else do strings.write_string(&sb, "null")
	strings.write_string(&sb, `,"developer_instructions":null}}`)
	return strings.to_string(sb)
}

// The first message of an approved plan's thread: what thread/prepareApprovedPlan said to send,
// or the plan itself when it could not be prepared.
codex_server_plan_prompt :: proc(plan, prepared: string) -> string {
	if p := strings.trim_space(prepared); len(p) > 0 do return p
	return fmt.tprintf("Implement this plan:\n\n%s", strings.trim_space(plan))
}

// The person approved the plan card of a Codex chat (daemon_handle_send). The chat leaves Plan
// mode for its usual one (Auto-edit when that is Plan too), and a local chat's next turn implements
// the plan on a fresh thread. A chat on a host just gets the message, out of Plan mode.
codex_server_approve_plan :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec, plan: string) {
	md := strings.trim_space(plan)
	if len(md) == 0 || spec.provider != .Codex do return
	if perm_mode_effective(.Codex, perm_mode_for_thread(&d.state, th)) == .Plan {
		th.perm_mode = .Unset
		if perm_mode_effective(.Codex, perm_mode_for_thread(&d.state, th)) == .Plan do th.perm_mode = .Auto_Edit
	}
	if len(th.host) == 0 do cx_set(&th.codex_plan, md)
}

// The plan so far, or the finished one, into the plan card (agent_events.odin).
@(private = "file")
cx_show_plan :: proc(d: ^Daemon, job: ^Daemon_Job, text: string, done: bool) {
	r := job.codex
	tidx := store_find_thread_near(&d.state, job.thread_id, &job.thread_at)
	if tidx < 0 || len(strings.trim_space(text)) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, done ? `{"type":"item.completed","item":{"id":` : `{"type":"item.updated","item":{"id":`)
	json_write_str(&sb, r.plan_item)
	strings.write_string(&sb, `,"type":"proposed_plan","text":`)
	json_write_str(&sb, text)
	strings.write_string(&sb, "}}")
	agent_events_ingest_daemon(d, d.state.threads[tidx].id, .Codex, strings.to_string(sb))
}

// A plan delta: the card takes whole lines, not every token.
@(private = "file")
cx_plan_delta :: proc(d: ^Daemon, job: ^Daemon_Job, item_id, delta: string) {
	r := job.codex
	if len(delta) == 0 do return
	if r.plan_item != item_id {
		cx_set(&r.plan_item, item_id)
		clear(&r.plan_text)
		r.plan_shown = 0
	}
	append(&r.plan_text, ..transmute([]u8)delta)
	end := codex_server_plan_cut(string(r.plan_text[:]), r.plan_shown)
	if end <= r.plan_shown do return
	r.plan_shown = end
	cx_show_plan(d, job, string(r.plan_text[:end]), false)
}

// How much of a streaming plan the card shows: up to its last finished line, never less than
// `shown` already is.
codex_server_plan_cut :: proc(text: string, shown: int) -> int {
	end := strings.last_index_byte(text, '\n') + 1
	return max(end, shown)
}

// The finished plan as a step of the reply, so the chat keeps it after the card goes; it opens to
// the whole plan like a tool's output.
@(private = "file")
cx_plan_step :: proc(d: ^Daemon, job: ^Daemon_Job, item_id, text: string) {
	th, msg := cx_turn_msg(d, job)
	if msg == nil || len(text) == 0 do return
	if job.codex.thought_step >= 0 do cx_end_thought(job.codex)
	if len(msg.text) > 0 do daemon_demote_text_into_steps(d, th, job, msg)
	job.had_tool_steps = true
	meta := Step_Meta{kind = .Other, status = .Done}
	daemon_record_or_upgrade_tool_step(d, th, job, msg, Stream_Tool_Use{
		id         = item_id,
		label      = "Proposed a plan",
		meta       = meta,
		detail     = Tool_Detail{tool_id = item_id, tool_name = "plan", kind = .Other, status = .Done, output = text},
		has_detail = true,
	})
}

@(private = "file")
cx_model_supports_audio :: proc(r: ^Codex_Run) -> bool {
	model := len(r.model) > 0 ? r.model : r.thread_model
	if len(model) == 0 do return false
	return .Audio in model_spec_by_id(model).supports
}

// turn/start, or turn/steer into the turn that is running.
@(private = "file")
cx_send_input :: proc(job: ^Daemon_Job, method, text, images: string, audio := "") -> bool {
	r := job.codex
	steer := method == "turn/steer"
	if !steer && len(r.thread_id) > 0 && len(images) == 0 && len(audio) == 0 && codex_is_compact_command(text) {
		// /compact is Codex's own command, not a prompt: it runs as a turn of its own.
		ps := strings.builder_make(context.temp_allocator)
		strings.write_string(&ps, `{"threadId":`)
		json_write_str(&ps, r.thread_id)
		strings.write_byte(&ps, '}')
		id := cx_request(job, "thread/compact/start", strings.to_string(ps))
		if job.stdin_fd <= 0 do return false
		r.phase = .Turn
		r.turn_open = true
		r.sample_id = 0
		r.turn_req_id = id
		return true
	}
	if !steer && r.goal_clear && !r.persistent do cx_goal_clear(job)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	if steer {
		strings.write_string(&sb, `,"expectedTurnId":`)
		json_write_str(&sb, r.turn_id)
	}
	strings.write_string(&sb, `,"input":[{"type":"text","text":`)
	json_write_str(&sb, text)
	strings.write_byte(&sb, '}')
	if len(job.remote_host) == 0 {
		for sk in cmd_codex_skills_in(text, r.cwd) { // each "/name" of a skill: run it (agent_commands.odin)
			strings.write_string(&sb, `,{"type":"skill","name":`)
			json_write_str(&sb, sk.name)
			strings.write_string(&sb, `,"path":`)
			json_write_str(&sb, sk.path)
			strings.write_byte(&sb, '}')
		}
	}
	if len(job.remote_host) > 0 {
		// Remote SSH Codex turns cannot open local Mac paths; inline images as data URLs instead.
		img_budget := PROMPT_IMAGE_MAX_B64_BYTES
		_ = prompt_images_write_codex_data_urls_nl(&sb, images, &img_budget)
	} else {
		rest := images
		for p in strings.split_lines_iterator(&rest) {
			if len(p) == 0 do continue
			strings.write_string(&sb, `,{"type":"localImage","path":`)
			json_write_str(&sb, p)
			strings.write_byte(&sb, '}')
		}
		if len(audio) > 0 && cx_model_supports_audio(r) {
			_ = prompt_audio_write_codex_nl(&sb, audio)
		}
	}
	strings.write_byte(&sb, ']')
	if !steer && len(r.effort) > 0 {
		strings.write_string(&sb, `,"effort":`)
		json_write_str(&sb, r.effort)
	}
	if !steer && len(r.model) > 0 {
		strings.write_string(&sb, `,"model":`)
		json_write_str(&sb, r.model)
	}
	if !steer && len(r.service_tier) > 0 { // for this turn and the next ones, a goal's too
		strings.write_string(&sb, `,"serviceTier":`)
		json_write_str(&sb, r.service_tier)
	}
	if !steer {
		if collab := codex_server_collab_json(r); len(collab) > 0 {
			strings.write_string(&sb, `,"collaborationMode":`)
			strings.write_string(&sb, collab)
			cx_set(&r.thread_collab, r.mode == .Plan ? "plan" : "default")
		}
		approval, _ := codex_server_policy(r.mode)
		fmt.sbprintf(&sb, `,"approvalPolicy":"%s","approvalsReviewer":"%s"`, approval, codex_server_reviewer(r.mode))
	}
	strings.write_byte(&sb, '}')
	id := cx_request(job, method, strings.to_string(sb))
	if job.stdin_fd <= 0 do return false
	if steer {
		append(&r.steer_ids, id)
	} else {
		r.phase = .Turn
		r.turn_open = true
		r.sample_id = 0 // a new turn supersedes any prediction
		r.turn_req_id = id
		r.goal_wait_ms = 0
		if r.persistent do cx_goal_set(job, text, "active") // joins the turn just started
	}
	return true
}

// ── Goals (Persistent, codex_modes.odin) ─────────────────────────────────────

@(private = "file")
cx_goal_set :: proc(job: ^Daemon_Job, objective, status: string) {
	r := job.codex
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	if len(objective) > 0 {
		strings.write_string(&sb, `,"objective":`)
		json_write_str(&sb, objective)
	}
	strings.write_string(&sb, `,"status":`)
	json_write_str(&sb, status)
	strings.write_string(&sb, `,"origin":"user"}`)
	r.goal_req_id = cx_request(job, "thread/goal/set", strings.to_string(sb))
	r.goal = codex_goal_parse(status) // until Codex says otherwise
	r.goal_clear = false
}

@(private = "file")
cx_goal_clear :: proc(job: ^Daemon_Job) {
	r := job.codex
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	strings.write_string(&sb, `,"origin":"user"}`)
	_ = cx_request(job, "thread/goal/clear", strings.to_string(sb))
	r.goal = .None
	r.goal_clear = false
}

// The chat's setting changed while its process runs: the next message goes by it.
codex_server_set_persistent :: proc(job: ^Daemon_Job, on: bool) {
	r := job.codex
	if r == nil do return
	r.persistent = on
	if !on && codex_goal_open(r.goal) do r.goal_clear = true
}

// Codex's goal status, kept with the thread so a later run knows there is one to clear.
@(private = "file")
cx_goal_note :: proc(d: ^Daemon, job: ^Daemon_Job, g: Codex_Goal) {
	r := job.codex
	r.goal = g
	if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 do d.state.threads[tidx].codex_goal = g
	// Waiting for the next turn of a goal that is no longer going on: nothing more comes.
	if g != .Active && r.goal_wait_ms > 0 && !r.turn_open {
		r.goal_wait_ms = 0
		cx_close(job)
	}
}

// ── Messages into the running process (live_turns.odin) ──────────────────────

codex_server_takes_input :: proc(job: ^Daemon_Job) -> bool {
	return job.codex != nil && job.codex.phase == .Turn && (!job.codex.turn_open || len(job.codex.turn_id) > 0)
}

codex_server_live_send :: proc(d: ^Daemon, job: ^Daemon_Job, m: ^Live_Msg, busy: bool) -> bool {
	r := job.codex
	if r.turn_open && len(r.turn_id) > 0 {
		m.key = strings.clone("steer")
		return cx_send_input(job, "turn/steer", m.text, m.images, m.audio)
	}
	if busy do return false // between turns: the message before this one is starting it
	return cx_live_start(d, job, m)
}

@(private = "file")
cx_live_start :: proc(d: ^Daemon, job: ^Daemon_Job, m: ^Live_Msg) -> bool {
	cx_set(&m.key, "start")
	cx_set(&job.codex.model, model_is_cli_default(m.model) ? "" : m.model)
	cx_set(&job.codex.effort, effort_wire(m.effort))
	if ti := store_find_thread(&d.state, job.thread_id); ti >= 0 do cx_set(&job.codex.service_tier, speed_wire_for_model(job.codex.model, &d.state.threads[ti]))
	return cx_send_input(job, "turn/start", m.text, m.images, m.audio)
}

// Messages the ended turn never read start the next one. Tool steers (`no_resend`) are dropped
// instead so a late steer never opens a fresh turn (agent_send.odin).
@(private = "file")
cx_resend_unread :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.codex
	r.resend_at_ms = 0
	_ = live_drop_no_resend(d, job)
	for &m in job.live.msgs {
		if m.taken || m.own do continue
		if !cx_live_start(d, job, &m) do return
		return
	}
	if len(job.live.children) > 0 || codex_server_holds_open(job) do live_settle(d, job, true)
	else do cx_close(job)
}

// A blocked call's card is open, or its approval is on its way: the server stays for the retry.
codex_server_holds_open :: proc(job: ^Daemon_Job) -> bool {
	r := job.codex
	if r == nil do return false
	if r.retry || len(r.approve_ids) > 0 do return true
	for &p in r.perms do if p.kind == .Guardian do return true
	return false
}

// What belongs to one reply (live_point_at).
codex_server_new_turn :: proc(job: ^Daemon_Job) {
	r := job.codex
	if r == nil do return
	cx_set(&r.error, "")
	cx_set(&r.turn_id, "")
	r.completed, r.denied = false, false
	cx_end_thought(r)
}

codex_server_close :: proc(job: ^Daemon_Job) {
	if job.codex != nil do cx_close(job)
}

// A subagent is its own thread in the same server: its turns say whether it runs.
@(private = "file")
cx_on_child :: proc(job: ^Daemon_Job, tid, method: string, params: json.Object) {
	set := &job.live.children
	switch method {
	case "turn/started": live_set_add(set, tid)
	case "turn/completed", "thread/closed", "thread/archived": live_set_remove(set, tid)
	case "thread/status/changed":
		st, _ := cx_obj(params, "status")
		if json_obj_str(st, "type", "") == "active" do live_set_add(set, tid)
		else do live_set_remove(set, tid)
	case:
		return
	}
	job.live.idle_ms = 0
}

@(private = "file")
cx_close :: proc(job: ^Daemon_Job) {
	r := job.codex
	if r.phase == .Closing do return
	r.phase = .Closing
	r.close_at_ms = cx_now_ms()
	ask_job_close_stdin(job)
}

@(private = "file")
cx_fail :: proc(job: ^Daemon_Job, msg: string) {
	r := job.codex
	if len(r.error) == 0 do r.error = strings.clone(msg)
	cx_close(job)
}

@(private = "file")
cx_error_text :: proc(eo: json.Object) -> string {
	msg := strings.trim_space(json_obj_str(eo, "message", ""))
	low := strings.to_lower(msg, context.temp_allocator)
	if strings.contains(low, "not logged in") || strings.contains(low, "unauthorized") || strings.contains(low, "sign in") {
		return "Sign in to Codex in its own CLI first (codex login), then send again."
	}
	return len(msg) > 0 ? msg : "Codex returned an error"
}

@(private = "file")
cx_adopt_thread :: proc(d: ^Daemon, job: ^Daemon_Job, res: json.Object, clear_pending := false) -> bool {
	r := job.codex
	t, _ := cx_obj(res, "thread")
	id := json_obj_str(t, "id", "")
	if len(id) == 0 do return false
	cx_set(&r.thread_id, id)
	if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
		th := &d.state.threads[tidx]
		thread_set_provider_sid(th, .Codex, id)
		turn_resume_on_sid(d, th, .Codex, id)
		if clear_pending {
			codex_revert_clear(th)
			codex_fork_forget(th)
		}
	}
	return true
}

@(private = "file")
cx_on_response :: proc(d: ^Daemon, job: ^Daemon_Job, id: int, obj: json.Object) {
	r := job.codex
	eo, is_err := cx_obj(obj, "error")
	res, _ := cx_obj(obj, "result")
	switch {
	case r.sample_id > 0 && id == r.sample_id:
		r.sample_id = 0
		if !job.live.idle || r.phase != .Turn do return
		if !is_err && !job.stopped_by_user && cx_now_ms() < r.sample_until {
			prompt_suggestion_emit(d, job, json_obj_str(res, "text", ""))
		}
		if len(job.live.children) == 0 && !codex_server_holds_open(job) && !live_group_warm_keep(d, job) do cx_close(job)
	case r.goal_req_id > 0 && id == r.goal_req_id:
		r.goal_req_id = 0
		// Refused (goals off in Codex's config, an older CLI): the turn runs as any other.
		if is_err && r.goal == .Active do cx_goal_note(d, job, .None)
	case r.skills_id > 0 && id == r.skills_id:
		r.skills_id = 0
		if !is_err do cmd_codex_skills(d, job, res) // agent_commands.odin
	case r.modes_id > 0 && id == r.modes_id:
		r.modes_id = 0
		if !is_err do codex_server_read_modes(r, res)
		if r.turn_wait {
			r.turn_wait = false
			cx_start_turn(job)
		}
	case r.prepare_id > 0 && id == r.prepare_id:
		r.prepare_id = 0
		// The server holds the plan in the thread's context and says what to send; an older or
		// failing server gets the plan in the prompt itself.
		cx_set(&r.fresh_prompt, codex_server_plan_prompt(r.approved_plan, is_err ? "" : json_obj_str(res, "prompt", "")))
		r.use_fresh = true
		cx_start_turn(job)
	case id == r.init_id && r.phase == .Init:
		if is_err {
			cx_fail(job, cx_error_text(eo))
			return
		}
		_ = cx_send(job, `{"jsonrpc":"2.0","method":"initialized"}`)
		if len(job.remote_host) == 0 {
			sb := strings.builder_make(context.temp_allocator)
			if dirs := plugin_skill_dirs(); len(dirs) > 0 { // plugin_agents.odin; an older Codex answers with an error, which is fine
				strings.write_string(&sb, `{"extraRoots":[`)
				for dir, i in dirs {
					if i > 0 do strings.write_byte(&sb, ',')
					json_write_str(&sb, pjoin(dir, "skills"))
				}
				strings.write_string(&sb, "]}")
				_ = cx_request(job, "skills/extraRoots/set", strings.to_string(sb))
				strings.builder_reset(&sb)
			}
			if len(r.cwd) > 0 {
				strings.write_string(&sb, `{"cwds":[`)
				json_write_str(&sb, r.cwd)
				strings.write_string(&sb, `],"forceReload":true}`)
			} else {
				strings.write_string(&sb, `{"forceReload":true}`)
			}
			r.skills_id = cx_request(job, "skills/list", strings.to_string(sb))
		}
		r.modes_id = cx_request(job, "collaborationMode/list", "{}")
		if len(r.load_sid) > 0 && len(r.approved_plan) == 0 {
			r.phase = .Resume
			r.thread_req_id = cx_request(job, "thread/resume", cx_thread_params(r, true))
		} else if len(r.fork_from_sid) > 0 && len(r.approved_plan) == 0 {
			r.phase = .Fork
			r.thread_req_id = cx_request(job, "thread/fork", cx_fork_params(r))
		} else {
			cx_start_thread(job)
		}
	case id == r.thread_req_id && r.phase == .Resume:
		// A superseded app-server (e.g. running thread/sample) may take a moment to release its
		// thread-store writer lock; retry briefly before falling back to a fresh session.
		if is_err && cx_is_writer_conflict(eo) && r.writer_retries < CODEX_WRITER_MAX_RETRIES {
			r.writer_retries += 1
			r.thread_req_id = 0
			r.writer_retry_at_ms = cx_now_ms() + CODEX_WRITER_RETRY_MS
			return
		}
		// The saved thread is gone: a new one, with the recent turns as context.
		if is_err {
			cx_fallback_fresh(job)
			return
		}
		r.writer_retry_at_ms = 0
		r.writer_retries = 0
		t, _ := cx_obj(res, "thread")
		tid := json_obj_str(t, "id", "")
		if len(tid) == 0 {
			cx_fallback_fresh(job)
			return
		}
		cx_set(&r.thread_id, tid)
		cx_thread_settings(r, res)
		if cx_needs_revert(r) {
			cx_revert_list_next(job, "")
			return
		}
		_ = cx_adopt_thread(d, job, res)
		cx_start_turn(job)
	case id == r.thread_req_id && r.phase == .Fork:
		if is_err && cx_is_writer_conflict(eo) && r.writer_retries < CODEX_WRITER_MAX_RETRIES {
			r.writer_retries += 1
			r.thread_req_id = 0
			r.writer_retry_at_ms = cx_now_ms() + CODEX_WRITER_RETRY_MS
			return
		}
		// Native thread/fork failed or echoed parent id: fall back to fresh thread with handoff.
		if is_err {
			cx_fallback_fresh(job)
			return
		}
		r.writer_retry_at_ms = 0
		r.writer_retries = 0
		t, _ := cx_obj(res, "thread")
		tid := json_obj_str(t, "id", "")
		if len(tid) == 0 || tid == r.fork_from_sid {
			cx_fallback_fresh(job)
			return
		}
		cx_set(&r.thread_id, tid)
		cx_thread_settings(r, res)
		if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
			th := &d.state.threads[tidx]
			thread_set_provider_sid(th, .Codex, tid)
			turn_resume_on_sid(d, th, .Codex, tid)
			codex_fork_forget(th)
		}
		cx_set(&r.fork_from_sid, "")
		cx_set(&r.fork_last_turn_id, "")
		if cx_needs_revert(r) {
			cx_revert_list_next(job, "")
			return
		}
		cx_start_turn(job)
	case id == r.revert_req_id && r.phase == .Revert_List:
		cx_on_revert_list(d, job, res, is_err)
	case id == r.revert_req_id && r.phase == .Revert:
		if is_err {
			cx_fallback_fresh(job)
			return
		}
		if t, ok := cx_obj(res, "thread"); ok {
			if tid := json_obj_str(t, "id", ""); len(tid) > 0 do cx_set(&r.thread_id, tid)
		}
		cx_revert_finish(d, job)
		cx_start_turn(job)
	case id == r.thread_req_id && r.phase == .Start:
		if is_err {
			cx_fail(job, cx_error_text(eo))
			return
		}
		if !cx_adopt_thread(d, job, res, true) {
			cx_fail(job, "Codex did not start a thread.")
			return
		}
		cx_thread_settings(r, res)
		if len(r.approved_plan) > 0 {
			ps := strings.builder_make(context.temp_allocator)
			strings.write_string(&ps, `{"threadId":`)
			json_write_str(&ps, r.thread_id)
			strings.write_string(&ps, `,"markdown":`)
			json_write_str(&ps, r.approved_plan)
			strings.write_byte(&ps, '}')
			r.prepare_id = cx_request(job, "thread/prepareApprovedPlan", strings.to_string(ps))
			return
		}
		cx_start_turn(job)
	case id == r.turn_req_id && r.phase == .Turn:
		if is_err {
			live_take_all(d, job) // the error is this message's
			cx_note_error(d, job, cx_error_text(eo), false)
			r.completed = true
			r.turn_open = false
			cx_close(job)
			return
		}
		if t, ok := cx_obj(res, "turn"); ok do if tid := json_obj_str(t, "id", ""); len(tid) > 0 do cx_set(&r.turn_id, tid)
	case:
		for s, i in r.steer_ids {
			if s != id do continue
			ordered_remove(&r.steer_ids, i)
			if is_err && r.phase == .Turn && live_unread(job) > 0 do r.resend_at_ms = cx_now_ms() // the turn had just ended
			return
		}
		for s, i in r.approve_ids {
			if s != id do continue
			// Recorded (or refused: then the retry is reviewed afresh and may come back blocked).
			ordered_remove(&r.approve_ids, i)
			r.retry = true
			return
		}
	}
}

// One line from app-server. Anything that is not a JSON-RPC object is ignored.
codex_server_job_line :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) {
	r := job.codex
	if r == nil do return
	trimmed := strings.trim_space(line)
	if len(trimmed) < 2 || trimmed[0] != '{' do return
	val, err := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_obj := val.(json.Object)
	if !is_obj do return
	method := json_obj_str(obj, "method", "")
	idv, has_id := obj["id"]
	if len(method) == 0 {
		if !has_id do return
		id := -1
		#partial switch x in idv {
		case json.Integer: id = int(x)
		case json.Float:   id = int(x)
		}
		if id >= 0 do cx_on_response(d, job, id, obj)
		return
	}
	params, _ := cx_obj(obj, "params")
	if has_id {
		raw, ok := cx_raw_id(idv)
		if !ok do return
		cx_on_server_request(d, job, raw, method, params)
		return
	}
	// The work log presents a review as a command, and some shell commands as reads.
	// Only a real tool item closes undo, including one run by a child. MCP tools count: they can
	// post or change things elsewhere. Remember it even if the first batch of output arrives
	// before daemon_handle_send finishes.
	if (r.phase == .Turn || r.phase == .Closing) && (method == "item/started" || method == "item/completed") {
		if item, ok := cx_obj(params, "item"); ok {
			kind := json_obj_str(item, "type", "")
			switch kind {
			case "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall":
				if json_obj_str(item, "status", "") == "declined" do break
				if _, msg := cx_turn_msg(d, job); msg != nil do msg.undo_tool_started = true
			}
		}
	}
	// Notifications of other threads (subagents) and of the resumed history are not this turn's.
	if tid := json_obj_str(params, "threadId", ""); len(tid) > 0 && len(r.thread_id) > 0 && tid != r.thread_id {
		cx_on_child(job, tid, method, params)
		return
	}
	if r.phase == .Turn || r.phase == .Closing do cx_on_notification(d, job, method, params)
}

// ── Notifications ────────────────────────────────────────────────────────────

@(private = "file")
cx_clip :: proc(s: string, max_len: int) -> string {
	tr := strings.trim_space(s)
	if nl := strings.index_byte(tr, '\n'); nl >= 0 do tr = strings.trim_space(tr[:nl])
	if len(tr) <= max_len do return tr
	k := max_len
	for k > 0 && (tr[k] & 0xC0) == 0x80 do k -= 1
	return tr[:k]
}

@(private = "file")
cx_short_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	last := strings.last_index_byte(p, '/')
	if last < 0 do return p
	if prev := strings.last_index_byte(p[:last], '/'); prev >= 0 && prev + 1 < len(p) do return p[prev + 1:]
	return p[last + 1:]
}

// `/bin/zsh -lc 'git status'` -> `git status`: the command the model wrote.
codex_server_unwrap_command :: proc(cmd: string) -> string {
	c := strings.trim_space(cmd)
	for flag in ([?]string{" -lc ", " -c "}) {
		i := strings.index(c, flag)
		if i <= 0 do continue
		shell := c[:i]
		if strings.contains_any(shell, " '\"") do continue
		base := shell
		if s := strings.last_index_byte(base, '/'); s >= 0 do base = base[s + 1:]
		if base != "bash" && base != "zsh" && base != "sh" && base != "fish" do continue
		inner := strings.trim_space(c[i + len(flag):])
		if len(inner) >= 2 && (inner[0] == '\'' || inner[0] == '"') && inner[len(inner) - 1] == inner[0] {
			inner = inner[1:len(inner) - 1]
			if c[i + len(flag)] == '\'' {
				out, _ := strings.replace_all(inner, `'\''`, "'", context.temp_allocator)
				inner = out
			}
		}
		return inner
	}
	return c
}

@(private = "file")
cx_diff_counts :: proc(diff: string) -> (adds, dels: int) {
	rest := diff
	for l in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(l, "+++") || strings.has_prefix(l, "---") do continue
		if strings.has_prefix(l, "+") do adds += 1
		else if strings.has_prefix(l, "-") do dels += 1
	}
	return
}

@(private = "file")
cx_mcp_server :: proc(name: string) -> string {
	return name == CODEX_CUA_SERVER ? CUA_MCP_SERVER_NAME : name
}

// The step label for a tool-like item, worded like the other drivers ("" = not a step).
@(private = "file")
cx_item_label :: proc(it: ^Codex_Item, item: json.Object) -> string {
	switch it.kind {
	case "commandExecution":
		if acts, ok := cx_arr(item, "commandActions"); ok && len(acts) == 1 {
			if a, is_o := acts[0].(json.Object); is_o {
				switch json_obj_str(a, "type", "") {
				case "read":
					if p := cx_short_path(json_obj_str(a, "path", json_obj_str(a, "name", ""))); len(p) > 0 do return fmt.tprintf("Read %s", p)
				case "search":
					if q := cx_clip(json_obj_str(a, "query", ""), 56); len(q) > 0 do return fmt.tprintf("Search %s", q)
				case "listFiles":
					if p := cx_short_path(json_obj_str(a, "path", "")); len(p) > 0 do return fmt.tprintf("List %s", p)
				}
			}
		}
		cmd := cx_clip(codex_server_unwrap_command(json_obj_str(item, "command", "")), 66)
		return len(cmd) > 0 ? fmt.tprintf("Run %s", cmd) : "Run command"
	case "fileChange":
		changes, _ := cx_arr(item, "changes")
		adds, dels, verb := 0, 0, "Edited"
		path := ""
		for cv in changes {
			co := cv.(json.Object) or_continue
			if len(path) == 0 do path = json_obj_str(co, "path", "")
			a, dd := cx_diff_counts(json_obj_str(co, "diff", ""))
			adds += a
			dels += dd
			if k, ok := cx_obj(co, "kind"); ok {
				switch json_obj_str(k, "type", "") {
				case "add":    verb = len(changes) == 1 ? "Wrote" : verb
				case "delete": verb = len(changes) == 1 ? "Deleted" : verb
				}
			}
		}
		if len(changes) > 0 {
			cx_set(&it.path, path)
			it.adds, it.dels, it.files = adds, dels, len(changes)
		}
		if len(changes) > 1 do return fmt.tprintf("Edited %d files", len(changes))
		if p := cx_short_path(it.path); len(p) > 0 do return fmt.tprintf("%s %s", verb, p)
		return "Edited files"
	case "mcpToolCall":
		return mcp_tool_display(cx_mcp_server(json_obj_str(item, "server", "")), json_obj_str(item, "tool", ""))
	case "webSearch":
		if q := cx_clip(json_obj_str(item, "query", ""), 58); len(q) > 0 do return fmt.tprintf("Web search: %s", q)
		return "Web search"
	case "imageView":
		if p := cx_short_path(json_obj_str(item, "path", "")); len(p) > 0 do return fmt.tprintf("Viewed %s", p)
		return "Viewed an image"
	case "dynamicToolCall":
		return fmt.tprintf("Using %s", json_obj_str(item, "tool", "a tool"))
	case "collabAgentToolCall":
		return "Subagent task"
	case "imageGeneration":
		return "Generated an image"
	}
	return ""
}

@(private = "file")
cx_item_find :: proc(r: ^Codex_Run, id: string) -> ^Codex_Item {
	for &it in r.items do if it.id == id do return &it
	if len(r.items) >= CODEX_SERVER_MAX_ITEMS {
		cx_item_destroy(&r.items[0])
		ordered_remove(&r.items, 0)
	}
	append(&r.items, Codex_Item{id = strings.clone(id)})
	return &r.items[len(r.items) - 1]
}

@(private = "file")
cx_item_step :: proc(it: ^Codex_Item) -> string {
	// A blocked call reads like any refused one ("Didn't run …", work_log.odin); its card says why.
	if it.denied || it.blocked do return fmt.tprintf("Denied: %s", it.base)
	if it.reviewing do return cx_review_step(it.base)
	if it.failed do return fmt.tprintf("Failed: %s", it.base)
	return it.base
}

// A call under review, worded so the work log reads "Reviewing rm -rf build" (turn_pages.odin
// conjugates the verb): the call has not run yet.
@(private = "file")
cx_review_step :: proc(base: string) -> string {
	for pre in ([?][2]string{{"Run ", "Review "}, {"Edited ", "Review edits to "}, {"Reach ", "Review access to "}}) {
		if strings.has_prefix(base, pre[0]) do return fmt.tprintf("%s%s", pre[1], base[len(pre[0]):])
	}
	switch base {
	case "Asked for more access":        return "Review a request for more access"
	case "Typed into a running command": return "Review typing into a running command"
	}
	return fmt.tprintf("Review %s", base)
}

// The item's kind for the work log (work_log.odin); a command Codex read as a read or search
// keeps the label's verb.
@(private = "file")
cx_item_meta :: proc(it: ^Codex_Item, completed := false, exit_code: i32 = 0, has_exit := false) -> Step_Meta {
	st := Step_Status.Running
	if it.denied || it.blocked do st = .Denied
	else if it.failed || (has_exit && exit_code != 0) do st = .Failed
	else if completed do st = .Done
	if it.reviewing do return {kind = .Command, status = .Running} // worded as an action: "Reviewing …"
	switch it.kind {
	case "commandExecution":
		k := step_tool_kind_from_label(it.base)
		return {kind = k == .Read || k == .Search ? k : .Command, status = st, exit_code = exit_code, has_exit = has_exit}
	case "fileChange":
		return {kind = .Edit, add = i32(it.adds), del = i32(it.dels), status = st}
	case "webSearch":
		return {kind = .Web, status = st}
	case "imageView":
		return {kind = .Read, status = st}
	}
	return {kind = .Other, status = st}
}

@(private = "file")
cx_item_detail :: proc(it: ^Codex_Item, item: json.Object, meta: Step_Meta) -> (d: Tool_Detail, ok: bool) {
	a := context.temp_allocator
	d.tool_id = strings.clone(it.id, a)
	d.tool_name = strings.clone(it.kind, a)
	d.kind = meta.kind
	d.status = meta.status
	d.add = meta.add
	d.del = meta.del
	d.exit_code = meta.exit_code
	d.has_exit = meta.has_exit
	switch it.kind {
	case "commandExecution":
		raw_cmd := codex_server_unwrap_command(json_obj_str(item, "command", ""))
		if len(raw_cmd) > 0 do d.command = strings.clone(raw_cmd, a)
		if raw_out := json_obj_str(item, "aggregatedOutput", ""); len(raw_out) > 0 {
			c, tr, _, _ := tool_output_clean(raw_out, a)
			d.output = c
			d.output_truncated = tr
		}
		if acts, has_a := cx_arr(item, "commandActions"); has_a && len(acts) == 1 {
			if ao, is_o := acts[0].(json.Object); is_o {
				if p := json_obj_str(ao, "path", ""); len(p) > 0 do d.file_path = strings.clone(p, a)
				if q := json_obj_str(ao, "query", ""); len(q) > 0 do d.pattern = strings.clone(q, a)
			}
		}
		return d, true
	case "fileChange":
		if len(it.path) > 0 do d.file_path = strings.clone(it.path, a)
		if changes, has_c := cx_arr(item, "changes"); has_c && len(changes) > 0 {
			sb := strings.builder_make(a)
			for cv, ci in changes {
				co := cv.(json.Object) or_continue
				df := json_obj_str(co, "diff", "")
				if len(df) == 0 do continue
				if ci > 0 && len(changes) > 1 {
					fmt.sbprintf(&sb, "@@ %s @@\n", json_obj_str(co, "path", ""))
				}
				strings.write_string(&sb, df)
				if df[len(df) - 1] != '\n' do strings.write_byte(&sb, '\n')
			}
			d.diff_text = strings.to_string(sb)
		}
		return d, true
	case "webSearch":
		if q := json_obj_str(item, "query", ""); len(q) > 0 do d.pattern = strings.clone(q, a)
		return d, true
	case "mcpToolCall", "dynamicToolCall":
		if av, has_a := item["arguments"]; has_a {
			if ao, is_o := av.(json.Object); is_o {
				if b, err := json.marshal(ao, json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2}, a); err == nil {
					d.command = string(b)
				}
			} else if as, is_s := av.(json.String); is_s {
				d.command = strings.clone(as, a)
			}
		}
		if rv, has_r := item["result"]; has_r {
			if rs, is_s := rv.(json.String); is_s {
				c, tr, _, _ := tool_output_clean(rs, a)
				d.output = c
				d.output_truncated = tr
			} else if b, err := json.marshal(rv, json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2}, a); err == nil {
				c, tr, _, _ := tool_output_clean(string(b), a)
				d.output = c
				d.output_truncated = tr
			}
		}
		return d, true
	case "imageView":
		if p := json_obj_str(item, "path", ""); len(p) > 0 {
			d.file_path = strings.clone(p, a)
			d.images = make([dynamic]string, 0, 1, a)
			append(&d.images, strings.clone(p, a))
		}
		return d, true
	}
	return {}, false
}

@(private = "file")
cx_find_step_idx :: proc(job: ^Daemon_Job, item_id: string) -> int {
	if len(item_id) == 0 do return -1
	for i in 0 ..< job.tool_step_count {
		ref := &job.tool_steps[i]
		if ref.id_len == len(item_id) && string(ref.id_buf[:ref.id_len]) == item_id {
			return ref.step_idx
		}
	}
	return -1
}

@(private = "file")
cx_turn_msg :: proc(d: ^Daemon, job: ^Daemon_Job) -> (^Store_Thread, ^Store_Message) {
	tidx := store_find_thread_near(&d.state, job.thread_id, &job.thread_at)
	if tidx < 0 do return nil, nil
	th := &d.state.threads[tidx]
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return th, nil
	return th, &th.messages[job.msg_idx]
}

@(private = "file")
cx_show_item :: proc(d: ^Daemon, job: ^Daemon_Job, it: ^Codex_Item, item: json.Object = nil, completed := false) {
	th, msg := cx_turn_msg(d, job)
	if msg == nil || len(it.base) == 0 do return
	job.had_tool_steps = true
	if len(msg.text) > 0 do daemon_demote_text_into_steps(d, th, job, msg)
	has_ec := item != nil && ("exitCode" in item)
	ec := item != nil ? i32(json_obj_int(item, "exitCode", 0)) : 0
	meta := cx_item_meta(it, completed, ec, has_ec)
	det, has_det := Tool_Detail{}, false
	if item != nil do det, has_det = cx_item_detail(it, item, meta)
	daemon_record_or_upgrade_tool_step(d, th, job, msg, Stream_Tool_Use{
		id         = it.id,
		label      = cx_item_step(it),
		meta       = meta,
		detail     = det,
		has_detail = has_det,
	})
}

@(private = "file")
cx_append_text :: proc(d: ^Daemon, job: ^Daemon_Job, txt: string) {
	th, msg := cx_turn_msg(d, job)
	if msg == nil || len(txt) == 0 do return
	job.got_text_delta = true
	delta := txt
	if job.need_para_break && len(msg.text) > 0 && msg.text[len(msg.text) - 1] != '\n' && txt[0] != '\n' {
		delta = fmt.tprintf("\n\n%s", txt)
		job.turn_text_start = len(msg.text) + 2
	} else if job.need_para_break {
		job.turn_text_start = len(msg.text)
	}
	job.need_para_break = false
	store_message_append_text(msg, delta)
	daemon_broadcast_delta(d, th.id, job.msg_idx, delta)
}

@(private = "file")
cx_end_thought :: proc(r: ^Codex_Run) {
	r.thought_step = -1
	clear(&r.thought)
}

@(private = "file")
cx_thought_delta :: proc(d: ^Daemon, job: ^Daemon_Job, item_id, txt: string) {
	r := job.codex
	th, msg := cx_turn_msg(d, job)
	if msg == nil || len(txt) == 0 do return
	if r.thought_item != item_id {
		cx_set(&r.thought_item, item_id)
		cx_end_thought(r)
	}
	if len(msg.text) > 0 do job.need_para_break = true
	if r.thought_step >= 0 && len(r.thought) >= TOOL_DETAIL_MAX_OUTPUT do return
	append(&r.thought, ..transmute([]u8)txt)
	s, _ := strings.remove_all(string(r.thought[:]), "**", context.temp_allocator)
	label := cx_clip(s, CODEX_SERVER_THOUGHT_LABEL)
	if len(label) == 0 do return
	if r.thought_step >= 0 && r.thought_step < len(msg.steps) {
		if msg.steps[r.thought_step] != label && len(r.thought) <= CODEX_SERVER_THOUGHT_LABEL * 2 {
			delete(msg.steps[r.thought_step])
			msg.steps[r.thought_step] = strings.clone(label)
			daemon_broadcast_replace_step(d, th.id, job.msg_idx, r.thought_step, label, {kind = .Thinking})
		}
		if len(r.thought) > CODEX_SERVER_THOUGHT_LABEL {
			det := Tool_Detail{
				msg_idx   = job.msg_idx,
				step_idx  = r.thought_step,
				tool_name = "Thinking",
				kind      = .Thinking,
				status    = .Done,
				output    = string(r.thought[:]),
			}
			tool_detail_upsert(th.id, det, false)
			daemon_broadcast_tool_detail(d, th.id, det)
		}
	} else {
		r.thought_step = len(msg.steps)
		append(&msg.steps, strings.clone(label))
		msg_step_meta_set(msg, r.thought_step, {kind = .Thinking})
		daemon_broadcast_step(d, th.id, job.msg_idx, label, {kind = .Thinking})
	}
}

// The item in `exec --json` form, for the computer-use trace (cua_trace.odin).
@(private = "file")
cx_trace_item :: proc(job: ^Daemon_Job, it: ^Codex_Item, item: json.Object, completed: bool) {
	kind := ""
	switch it.kind {
	case "commandExecution": kind = "command_execution"
	case "mcpToolCall":      kind = "mcp_tool_call"
	case "fileChange":       kind = "file_change"
	case "webSearch":        kind = "web_search"
	case:                    return
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, completed ? `{"type":"item.completed","item":{"id":` : `{"type":"item.started","item":{"id":`)
	json_write_str(&sb, it.id)
	fmt.sbprintf(&sb, `,"type":"%s","tool":`, kind)
	json_write_str(&sb, json_obj_str(item, "tool", ""))
	strings.write_string(&sb, "}}")
	cua_turn_line(job, strings.to_string(sb))
}

@(private = "file")
cx_on_item :: proc(d: ^Daemon, job: ^Daemon_Job, params: json.Object, completed: bool) {
	r := job.codex
	item, ok := cx_obj(params, "item")
	if !ok do return
	id := json_obj_str(item, "id", "")
	kind := json_obj_str(item, "type", "")
	if len(id) == 0 do return
	switch kind {
	case "userMessage":
		if !completed do _ = live_taken(d, job, "steer") // in the order they were sent
		return
	case "hookPrompt", "functionCallOutput", "enteredReviewMode", "exitedReviewMode", "sleep":
		return
	case "plan": // Plan mode's proposed plan: the plan card, not the reply
		if r.plan_item != id {
			cx_set(&r.plan_item, id)
			clear(&r.plan_text)
			r.plan_shown = 0
		}
		if !completed do return
		text := strings.trim_space(json_obj_str(item, "text", ""))
		if len(text) == 0 do text = strings.trim_space(string(r.plan_text[:]))
		cx_show_plan(d, job, text, true)
		cx_plan_step(d, job, id, text)
		return
	case "subAgentActivity":
		// Codex subagent live child step -> attach to the parent collabAgentToolCall row.
		th, msg := cx_turn_msg(d, job)
		if th == nil || msg == nil do return
		pid := json_obj_str(item, "parentId", "")
		if len(pid) == 0 do pid = json_obj_str(item, "callId", "")
		if len(pid) == 0 do pid = json_obj_str(item, "collabCallId", "")
		if len(pid) == 0 do pid = r.last_subagent
		if len(pid) == 0 do return
		lbl := json_obj_str(item, "summary", "")
		if len(lbl) == 0 do lbl = json_obj_str(item, "title", "")
		if len(lbl) == 0 do lbl = json_obj_str(item, "label", "")
		if len(lbl) == 0 do lbl = json_obj_str(item, "action", "")
		if len(lbl) == 0 do lbl = json_obj_str(item, "text", "")
		lbl = strings.trim_space(lbl)
		if len(lbl) == 0 do return
		if nl := strings.index_byte(lbl, '\n'); nl >= 0 do lbl = strings.trim_space(lbl[:nl])
		rec := subagent_make_record('C', {pid, "", lbl}, context.temp_allocator)
		if msg_step_append(msg, rec, {}) {
			daemon_broadcast_step(d, th.id, job.msg_idx, rec)
		}
		return
	case "collabAgentToolCall":
		th, msg := cx_turn_msg(d, job)
		if th == nil || msg == nil do return
		if r.thought_step >= 0 do cx_end_thought(r)
		if len(msg.text) > 0 do daemon_demote_text_into_steps(d, th, job, msg)
		job.had_tool_steps = true
		if !completed {
			cx_set(&r.last_subagent, id)
			role := json_obj_str(item, "agent", "")
			if len(role) == 0 do role = json_obj_str(item, "role", "")
			if len(role) == 0 do role = json_obj_str(item, "agentType", "")
			if len(role) == 0 do role = "codex"
			desc := json_obj_str(item, "description", "")
			if len(desc) == 0 do desc = json_obj_str(item, "prompt", "")
			if len(desc) == 0 do desc = json_obj_str(item, "title", "")
			if len(desc) == 0 do desc = "Subagent task"
			desc = strings.trim_space(desc)
			if nl := strings.index_byte(desc, '\n'); nl >= 0 do desc = strings.trim_space(desc[:nl])
			if len(desc) > 160 do desc = desc[:160]
			rec := subagent_make_record('S', {id, fmt.tprintf("%d", diri_now_unix()), "0", role, desc}, context.temp_allocator)
			if msg_step_append(msg, rec, {}) {
				daemon_broadcast_step(d, th.id, job.msg_idx, rec)
			}
		} else {
			status := "done"
			switch json_obj_str(item, "status", "") {
			case "failed", "error": status = "failed"
			case "declined", "cancelled", "stopped": status = "stopped"
			}
			dur := json_obj_i64(item, "durationMs", 0)
			report := json_obj_str(item, "output", "")
			if len(report) == 0 do report = json_obj_str(item, "result", "")
			if len(report) == 0 do report = json_obj_str(item, "summary", "")
			if len(report) == 0 do report = json_obj_str(item, "text", "")
			rec := subagent_make_record('R', {id, status, fmt.tprintf("%d", dur), strings.trim_space(report)}, context.temp_allocator)
			if msg_step_append(msg, rec, {}) {
				daemon_broadcast_step(d, th.id, job.msg_idx, rec)
			}
		}
		return
	case "reasoning":
		if completed && r.thought_item == id do cx_end_thought(r)
		return
	case "contextCompaction": // compaction.odin
		th, msg := cx_turn_msg(d, job)
		if th == nil || msg == nil do return
		if r.thought_step >= 0 do cx_end_thought(r)
		if len(msg.text) > 0 do daemon_demote_text_into_steps(d, th, job, msg)
		job.had_tool_steps = true
		if completed do compaction_end(d, th, job.msg_idx, 0, 0, json_obj_str(item, "status", "") == "failed")
		else do compaction_begin(d, th, job.msg_idx)
		return
	case "agentMessage":
		it := cx_item_find(r, id)
		cx_set(&it.kind, kind)
		if !completed {
			_, msg := cx_turn_msg(d, job)
			if msg != nil && len(msg.text) > 0 do job.need_para_break = true
			return
		}
		if !it.streamed do cx_append_text(d, job, json_obj_str(item, "text", ""))
		if json_obj_str(item, "delivery", "") == "async" {
			if qs, has := cx_arr(item, "questions"); has && len(qs) > 0 {
				cx_set(&r.ask_id, id)
				cx_set(&r.ask_json, cx_marshal(qs, "[]"))
			}
		}
		return
	}
	if r.thought_step >= 0 do cx_end_thought(r)
	it := cx_item_find(r, id)
	cx_set(&it.kind, kind)
	if label := cx_item_label(it, item); len(label) > 0 do cx_set(&it.base, label)
	switch json_obj_str(item, "status", "") {
	case "failed":   it.failed = true
	case "declined": it.denied = true
	}
	cx_show_item(d, job, it, item, completed)
	cx_trace_item(job, it, item, completed)
}

// An error the turn reports: a usage limit pauses the session (usage_limit.odin), anything else
// becomes the turn's error line.
@(private = "file")
cx_note_error :: proc(d: ^Daemon, job: ^Daemon_Job, msg: string, is_limit: bool) {
	r := job.codex
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"type":"error","message":`)
	json_write_str(&sb, msg)
	strings.write_byte(&sb, '}')
	_ = limit_daemon_on_line(d, job, strings.to_string(sb))
	if is_limit do job.limit.hit = true
	if !job.limit.hit && len(r.error) == 0 && len(msg) > 0 do r.error = strings.clone(msg)
}

@(private = "file")
cx_error_is_limit :: proc(eo: json.Object) -> bool {
	v, has := eo["codexErrorInfo"]
	if !has do return false
	s, is_s := v.(json.String)
	return is_s && (s == "usageLimitExceeded" || s == "rateLimitExceeded")
}

// Codex moved this turn to another model (codex-cli 0.172: `{threadId, turnId, fromModel, toModel,
// reason}`, reason "highRiskCyberActivity"). The reply is then that model's: its logo tip, the
// "Switched to" line and the transcript name it. The session keeps the model the person picked, so
// the next turn asks for it again. A reroute of an earlier turn changes nothing.
@(private = "file")
cx_on_rerouted :: proc(d: ^Daemon, job: ^Daemon_Job, params: json.Object) {
	r := job.codex
	to := strings.trim_space(json_obj_str(params, "toModel", ""))
	if len(to) == 0 do return
	if tid := json_obj_str(params, "turnId", ""); len(tid) > 0 && len(r.turn_id) > 0 && tid != r.turn_id do return
	_, msg := cx_turn_msg(d, job)
	if msg == nil || msg.from_user || msg.model_id == to do return
	delete(msg.model_id)
	msg.model_id = strings.clone(to)
	daemon_broadcast_state(d)
}

@(private = "file")
cx_on_notification :: proc(d: ^Daemon, job: ^Daemon_Job, method: string, params: json.Object) {
	r := job.codex
	switch method {
	case "turn/started":
		r.turn_open = true
		r.goal_wait_ms = 0 // a goal's next turn: its reply goes on in the same message
		_ = live_taken(d, job, "start")
		if t, ok := cx_obj(params, "turn"); ok do if tid := json_obj_str(t, "id", ""); len(tid) > 0 do cx_set(&r.turn_id, tid)
	case "item/agentMessage/delta":
		it := cx_item_find(r, json_obj_str(params, "itemId", ""))
		it.streamed = true
		if r.thought_step >= 0 do cx_end_thought(r)
		cx_append_text(d, job, json_obj_str(params, "delta", ""))
	case "item/plan/delta":
		cx_plan_delta(d, job, json_obj_str(params, "itemId", ""), json_obj_str(params, "delta", ""))
	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		cx_thought_delta(d, job, json_obj_str(params, "itemId", ""), json_obj_str(params, "delta", ""))
	case "item/commandExecution/outputDelta":
		th, _ := cx_turn_msg(d, job)
		if th == nil do return
		sidx := cx_find_step_idx(job, json_obj_str(params, "itemId", ""))
		if delta := json_obj_str(params, "delta", ""); sidx >= 0 && len(delta) > 0 {
			if det, ok := tool_detail_append_output(th.id, job.msg_idx, sidx, delta); ok {
				daemon_broadcast_tool_detail(d, th.id, det)
			}
		}
	case "item/fileChange/outputDelta":
		th, _ := cx_turn_msg(d, job)
		if th == nil do return
		sidx := cx_find_step_idx(job, json_obj_str(params, "itemId", ""))
		if delta := json_obj_str(params, "delta", ""); sidx >= 0 && len(delta) > 0 {
			if det, ok := tool_detail_append_diff(th.id, job.msg_idx, sidx, delta); ok {
				daemon_broadcast_tool_detail(d, th.id, det)
			}
		}
	case "model/rerouted":
		cx_on_rerouted(d, job, params)
	case "item/reasoning/summaryPartAdded":
		cx_end_thought(r)
	case "item/started":
		cx_on_item(d, job, params, false)
	case "item/completed":
		cx_on_item(d, job, params, true)
	case "turn/plan/updated":
		th, msg := cx_turn_msg(d, job)
		if th == nil do return
		// The todos card reads Codex todo_list items (agent_events.odin).
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"type":"item.updated","item":{"id":"plan","type":"todo_list","items":[`)
		steps, _ := cx_arr(params, "plan")
		n := 0
		for sv in steps {
			so := sv.(json.Object) or_continue
			if n > 0 do strings.write_byte(&sb, ',')
			n += 1
			strings.write_string(&sb, `{"text":`)
			json_write_str(&sb, json_obj_str(so, "step", ""))
			fmt.sbprintf(&sb, `,"completed":%v}}`, json_obj_str(so, "status", "") == "completed")
		}
		strings.write_string(&sb, "]}}")
		agent_events_ingest_daemon(d, th.id, .Codex, strings.to_string(sb))
		if msg != nil && (len(msg.steps) == 0 || msg.steps[len(msg.steps) - 1] != "Updated plan") {
			append(&msg.steps, strings.clone("Updated plan"))
			msg_step_meta_set(msg, len(msg.steps) - 1, {kind = .Other})
			daemon_broadcast_step(d, th.id, job.msg_idx, "Updated plan", {kind = .Other})
		}
	case "thread/tokenUsage/updated":
		th, _ := cx_turn_msg(d, job)
		tu, ok := cx_obj(params, "tokenUsage")
		if th == nil || !ok do return
		last, _ := cx_obj(tu, "last")
		used := json_obj_i64(last, "totalTokens", 0)
		window := json_obj_i64(tu, "modelContextWindow", 0)
		if used <= 0 do return
		th.ctx_used_tokens = used
		if window > 0 do th.ctx_window_tokens = window
		thread_record_provider_ctx(th, .Codex, th.ctx_used_tokens, th.ctx_window_tokens)
		if th.ctx_model != "codex" {
			delete(th.ctx_model)
			th.ctx_model = strings.clone("codex")
		}
		daemon_broadcast_context(d, th)
	case "account/rateLimits/updated":
		rl, ok := cx_obj(params, "rateLimits")
		if !ok do return
		// The limits display reads Codex's token_count rate_limits (limits.odin); a sparse update
		// without a full window is left for the next probe.
		tmp: Provider_Limits
		if !limits_apply_codex_snapshot(&tmp, rl, diri_now_unix()) || tmp.count == 0 do return
		daemon_broadcast_rate_limit_line(d, "codex", fmt.tprintf(`{{"type":"event_msg","payload":{{"type":"token_count","rate_limits":%s}}}}`, cx_marshal(rl)), limit_job_account(&job.limit))
	case "error":
		if json_obj_bool(params, "willRetry", false) do return
		if eo, ok := cx_obj(params, "error"); ok do cx_note_error(d, job, strings.trim_space(json_obj_str(eo, "message", "")), cx_error_is_limit(eo))
	case "turn/completed":
		t, _ := cx_obj(params, "turn")
		if tid := json_obj_str(t, "id", ""); len(tid) > 0 && len(r.turn_id) > 0 && tid != r.turn_id do return
		r.completed = true
		r.turn_open = false
		if ms := json_obj_i64(t, "durationMs", 0); ms > 0 do job.duration_ms = ms
		status := json_obj_str(t, "status", "")
		if status != "failed" {
			turn_id := json_obj_str(t, "id", "")
			if len(turn_id) == 0 do turn_id = r.turn_id
			if len(turn_id) > 0 {
				if _, msg := cx_turn_msg(d, job); msg != nil && !msg.from_user {
					cx_set(&msg.codex_turn_id, turn_id)
				}
			}
		}
		if status == "failed" {
			eo, _ := cx_obj(t, "error")
			msg := strings.trim_space(json_obj_str(eo, "message", ""))
			if len(msg) == 0 do msg = "Codex could not finish this turn."
			cx_note_error(d, job, msg, cx_error_is_limit(eo))
		}
		if !job.stopped_by_user {
			_ = live_drop_no_resend(d, job)
			if live_unread(job) == 0 do r.resend_at_ms = 0
		}
		switch {
		case job.stopped_by_user || len(r.error) > 0 || job.limit.hit:
			cx_close(job)
		case live_unread(job) > 0:
			// A steer that came too late for this turn. Its refusal sends it again at once.
			if r.resend_at_ms == 0 do r.resend_at_ms = cx_now_ms() + (len(r.steer_ids) > 0 ? 2000 : 500)
		case r.goal == .Active && json_obj_str(t, "status", "") == "completed":
			r.goal_wait_ms = cx_now_ms() + CODEX_SERVER_GOAL_WAIT_MS // Codex goes on with the goal
		case len(job.live.children) > 0 || codex_server_holds_open(job):
			if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 do cx_raise_async_question(&d.state.threads[tidx], job)
			live_settle(d, job, true) // live_turns.odin: its subagents run on, or a blocked call's card waits
		case json_obj_str(t, "status", "") == "completed" && cx_sample_next(d, job, json_obj_str(t, "id", "")):
			live_settle(d, job, true) // release the composer immediately
		case json_obj_str(t, "status", "") == "completed" && live_group_warm_keep(d, job):
			live_settle(d, job, true) // keep codex app-server warm for instant group-chat follow-ups
		case:
			cx_close(job)
		}
	case "thread/goal/updated":
		g, _ := cx_obj(params, "goal")
		cx_goal_note(d, job, codex_goal_parse(json_obj_str(g, "status", "")))
	case "thread/goal/cleared":
		cx_goal_note(d, job, .None)
	case "item/autoApprovalReview/started":
		cx_on_review(d, job, params, false)
	case "item/autoApprovalReview/completed":
		cx_on_review(d, job, params, true)
	case "guardianWarning":
		th, msg := cx_turn_msg(d, job)
		label := cx_clip(json_obj_str(params, "message", ""), 120)
		if th == nil || msg == nil || len(label) == 0 do return
		if msg_step_append(msg, label, {kind = .Other, status = .Done}) do daemon_broadcast_step(d, th.id, job.msg_idx, label, {kind = .Other, status = .Done})
	case "autoApprovalReview/strictReviewRequired":
		// The turn's reviews run strict; each still arrives as item/autoApprovalReview/*.
	case "serverRequest/resolved":
		// Codex settled a request on its own (the turn ended or moved on): drop its card.
		raw, ok := cx_raw_id(params["requestId"] or_else nil)
		if !ok do return
		for &p, i in r.perms {
			if p.rpc_id != raw do continue
			if g_approval_hooks.withdraw != nil do g_approval_hooks.withdraw(d, job.thread_id, p.request_id)
			cx_pending_destroy(&p)
			ordered_remove(&r.perms, i)
			return
		}
	}
}

// ── Auto's reviewer ──────────────────────────────────────────────────────────

// What a reviewed call is, for its step and its card.
Cx_Review_Call :: struct {
	step, kind: string, // the step label; the Codex item kind it stands for ("" = its own step)
	ask:        Cx_Ask,
}

@(private = "file")
cx_review_call :: proc(action: json.Object) -> (c: Cx_Review_Call) {
	c.ask = Cx_Ask{kind = .Guardian, tool_kind = "other", no_always = true, always_ask = true}
	sb := strings.builder_make(context.temp_allocator)
	switch json_obj_str(action, "type", "") {
	case "command", "execve":
		cmd := codex_server_unwrap_command(json_obj_str(action, "command", ""))
		if len(cmd) == 0 {
			argv, _ := cx_arr(action, "argv")
			parts := make([dynamic]string, 0, len(argv), context.temp_allocator)
			for av in argv do if a, ok := av.(json.String); ok do append(&parts, a)
			cmd = len(parts) > 0 ? strings.join(parts[:], " ", context.temp_allocator) : json_obj_str(action, "program", "")
		}
		strings.write_string(&sb, `{"command":`)
		json_write_str(&sb, cmd)
		strings.write_byte(&sb, '}')
		c.kind = "commandExecution"
		c.step = len(cmd) > 0 ? fmt.tprintf("Run %s", cx_clip(cmd, 66)) : "Run command"
		c.ask.tool_kind, c.ask.title, c.ask.detail, c.ask.rule_tool, c.ask.rule_input = "execute", "Run a command", cmd, "Bash", strings.to_string(sb)
	case "writeStdin":
		c.step = "Typed into a running command"
		c.ask.tool_kind, c.ask.title, c.ask.detail, c.ask.rule_tool = "execute", "Type into a running command", cx_clip(json_obj_str(action, "stdin", ""), 120), "Stdin"
	case "applyPatch":
		files, _ := cx_arr(action, "files")
		paths := make([dynamic]string, 0, len(files), context.temp_allocator)
		for fv in files do if f, ok := fv.(json.String); ok do append(&paths, f)
		first := len(paths) > 0 ? paths[0] : ""
		strings.write_string(&sb, `{"file_path":`)
		json_write_str(&sb, first)
		strings.write_byte(&sb, '}')
		c.kind = "fileChange"
		c.step = len(paths) > 1 ? fmt.tprintf("Edited %d files", len(paths)) : len(first) > 0 ? fmt.tprintf("Edited %s", cx_short_path(first)) : "Edited files"
		c.ask.title = len(paths) > 1 ? fmt.tprintf("Edit %d files", len(paths)) : len(first) > 0 ? fmt.tprintf("Edit %s", cx_short_path(first)) : "Edit files"
		c.ask.tool_kind, c.ask.detail, c.ask.rule_tool, c.ask.rule_input = "edit", strings.join(paths[:], "\n", context.temp_allocator), "Edit", strings.to_string(sb)
	case "networkAccess":
		host := json_obj_str(action, "host", "")
		c.step = len(host) > 0 ? fmt.tprintf("Reach %s", host) : "Reach the network"
		c.ask.tool_kind, c.ask.title, c.ask.detail, c.ask.rule_tool = "fetch", "Reach the network", json_obj_str(action, "target", host), "Network"
	case "mcpToolCall":
		server := cx_mcp_server(json_obj_str(action, "server", ""))
		tool := json_obj_str(action, "toolName", "")
		c.kind = "mcpToolCall"
		c.step = mcp_tool_display(server, tool)
		c.ask.title, c.ask.detail, c.ask.rule_tool = c.step, mcp_server_display(server), mcp_claude_name(server, tool)
	case:
		c.step = "Asked for more access"
		c.ask.title, c.ask.detail, c.ask.rule_tool = "Allow more access", cx_clip(json_obj_str(action, "reason", ""), 160), "Permissions"
	}
	return
}

@(private = "file")
cx_snake :: proc(s: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch >= 'A' && ch <= 'Z' {
			if i > 0 do strings.write_byte(&sb, '_')
			strings.write_byte(&sb, ch + ('a' - 'A'))
		} else {
			strings.write_byte(&sb, ch)
		}
	}
	return strings.to_string(sb)
}

// v2 (camelCase keys and enum values) -> core protocol (snake_case). Only enum-valued strings are
// renamed; commands, paths and messages stay as they are.
@(private = "file")
cx_to_core :: proc(v: json.Value, key := "") -> json.Value {
	#partial switch x in v {
	case json.Object:
		o := make(json.Object, len(x), context.temp_allocator)
		for k, sv in x {
			sk := cx_snake(k)
			o[sk] = cx_to_core(sv, sk)
		}
		return o
	case json.Array:
		a := make(json.Array, len(x), context.temp_allocator)
		for e, i in x do a[i] = cx_to_core(e, key)
		return a
	case json.String:
		switch key {
		case "type", "status", "source", "protocol", "kind", "access", "decision_source", "risk_level", "user_authorization":
			return json.String(cx_snake(x))
		}
	case json.Float:
		// The daemon parses numbers as floats; Codex's are integers (ports, times, depths) and refuse "5.0".
		if x == f64(i64(x)) do return json.Integer(i64(x))
	}
	return v
}

// A path as the file: URI Codex's core wants for write_stdin's cwd.
@(private = "file")
cx_file_uri :: proc(path: string) -> string {
	if strings.contains(path, "://") do return path
	p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, strings.has_prefix(p, "/") ? "file://" : "file:///")
	for i in 0 ..< len(p) {
		ch := p[i]
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~', ':':
			strings.write_byte(&sb, ch)
		case:
			fmt.sbprintf(&sb, "%%%02X", ch)
		}
	}
	return strings.to_string(sb)
}

// The review from item/autoApprovalReview/completed as Codex's GuardianAssessmentEvent, the event
// thread/approveGuardianDeniedAction takes (checked against codex-cli 0.172: the core field names,
// snake_case variants and statuses, write_stdin's cwd as a URI; unknown fields are ignored).
codex_server_guardian_event :: proc(params: json.Object) -> string {
	review, _ := cx_obj(params, "review")
	ev := make(json.Object, 12, context.temp_allocator)
	ev["id"] = json.String(json_obj_str(params, "reviewId", ""))
	ev["turn_id"] = json.String(json_obj_str(params, "turnId", ""))
	ev["target_item_id"] = params["targetItemId"] or_else json.Null{}
	for pair in ([?][2]string{{"status", "status"}, {"riskLevel", "risk_level"}, {"userAuthorization", "user_authorization"}, {"rationale", "rationale"}}) {
		if v, has := review[pair[0]]; has do ev[pair[1]] = cx_to_core(v, pair[1])
	}
	for pair in ([?][2]string{{"decisionSource", "decision_source"}, {"startedAtMs", "started_at_ms"}, {"completedAtMs", "completed_at_ms"}}) {
		if v, has := params[pair[0]]; has do ev[pair[1]] = cx_to_core(v, pair[1])
	}
	if av, has := params["action"]; has {
		action := cx_to_core(av)
		if ao, ok := action.(json.Object); ok && json_obj_str(ao, "type", "") == "write_stdin" {
			if cwd := json_obj_str(ao, "cwd", ""); len(cwd) > 0 do ao["cwd"] = json.String(cx_file_uri(cwd))
		}
		ev["action"] = action
	}
	return cx_marshal(ev)
}

@(private = "file")
cx_on_review :: proc(d: ^Daemon, job: ^Daemon_Job, params: json.Object, completed: bool) {
	r := job.codex
	action, _ := cx_obj(params, "action")
	review, _ := cx_obj(params, "review")
	call := cx_review_call(action)
	target := json_obj_str(params, "targetItemId", "")
	own := len(target) == 0 // a network call has no item of its own: the review is its step
	id := own ? fmt.tprintf("review-%s", json_obj_str(params, "reviewId", "")) : target
	if r.thought_step >= 0 do cx_end_thought(r)
	it := cx_item_find(r, id)
	if len(it.kind) == 0 && len(call.kind) > 0 do cx_set(&it.kind, call.kind)
	if len(it.base) == 0 do cx_set(&it.base, call.step)
	if !completed {
		it.reviewing = true
		cx_show_item(d, job, it)
		return
	}
	it.reviewing = false
	status := json_obj_str(review, "status", "")
	if status != "denied" && status != "timedOut" {
		cx_show_item(d, job, it, nil, own) // approved: the call goes on (its own item reports it)
		return
	}
	it.blocked = true
	r.denied = true
	cx_show_item(d, job, it, nil, true)
	a := call.ask
	a.item_id = it.id
	a.echo = codex_server_guardian_event(params)
	why := strings.trim_space(json_obj_str(review, "rationale", ""))
	switch {
	case status == "timedOut": a.reason = "Blocked: the check took too long."
	case len(why) > 0:         a.reason = fmt.tprintf("Blocked: %s", why)
	case:                      a.reason = "Blocked as too risky."
	}
	cx_ask(d, job, "", a)
}

// Allow once on a blocked call: Codex records the approval; its answer lets the retry go.
@(private = "file")
cx_guardian_approve :: proc(job: ^Daemon_Job, event: string) {
	r := job.codex
	if len(event) == 0 || len(r.thread_id) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	strings.write_string(&sb, `,"event":`)
	strings.write_string(&sb, event)
	strings.write_byte(&sb, '}')
	id := cx_request(job, "thread/approveGuardianDeniedAction", strings.to_string(sb))
	if job.stdin_fd > 0 do append(&r.approve_ids, id)
}

CODEX_GUARDIAN_RETRY :: "Approved. Try it again."

// Daemon loop: an approved blocked call is retried as the person's message, into the running turn
// or as the next one on the same server. Outside the job loop, since sending may start a job.
codex_server_retry_pump :: proc(d: ^Daemon) {
	ids := make([dynamic]string, 0, 2, context.temp_allocator)
	for &j in d.jobs do if j.codex != nil && j.codex.retry {
		j.codex.retry = false
		append(&ids, strings.clone(j.thread_id, context.temp_allocator))
	}
	for id in ids {
		ti := store_find_thread(&d.state, id)
		if ti < 0 do continue
		_ = daemon_submit(d, ti, chat_spec(&d.state.threads[ti]), CODEX_GUARDIAN_RETRY, "", nil, steer = true)
	}
}

// Only predict for an interactive, successful local reply. Older servers can reject
// thread/sample without changing the outcome of the user's turn.
@(private = "file")
cx_sample_next :: proc(d: ^Daemon, job: ^Daemon_Job, turn: string) -> bool {
	r := job.codex
	if len(d.clients) == 0 || job.live.way != .Codex_Turn || job.live.idle || len(turn) == 0 || len(r.thread_id) == 0 || r.denied || len(r.ask_id) > 0 do return false
	i := store_find_thread(&d.state, job.thread_id)
	if i < 0 do return false
	th := &d.state.threads[i]
	if !prompt_suggestion_enabled(d, th, .Codex) do return false
	if job.msg_idx < 0 || job.msg_idx != len(th.messages)-1 || len(strings.trim_space(th.messages[job.msg_idx].text)) == 0 do return false

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	strings.write_string(&sb, `,"expectedTurnId":`)
	json_write_str(&sb, turn)
	strings.write_string(&sb, `,"effort":"low","prompt":"Write only the user's most likely next message in their language and style, under 20 words. Use no tools. Return empty text if the next step is unclear."}`)
	r.sample_id = cx_request(job, "thread/sample", strings.to_string(sb))
	r.sample_until = cx_now_ms() + CODEX_SAMPLE_WAIT_MS
	return job.stdin_fd > 0
}

// ── Approvals (approval_hook.odin) ───────────────────────────────────────────

@(private = "file")
cx_answer_line :: proc(kind: Codex_Ask_Kind, echo: string, allow, cancel: bool) -> string {
	switch kind {
	case .Command, .File_Change:
		if cancel do return `{"decision":"cancel"}`
		return allow ? `{"decision":"accept"}` : `{"decision":"decline"}`
	case .Mcp:
		if cancel do return `{"action":"cancel"}`
		if !allow do return `{"action":"decline"}`
		return fmt.tprintf(`{{"action":"accept","content":%s}}`, len(echo) > 0 ? echo : "{}")
	case .Permissions:
		if allow && len(echo) > 0 do return fmt.tprintf(`{{"permissions":%s,"scope":"turn"}}`, echo)
		return `{"permissions":{},"scope":"turn"}`
	case .Guardian: // no request to answer (cx_guardian_approve)
	}
	return `{"decision":"cancel"}`
}

@(private = "file")
cx_mark_denied :: proc(d: ^Daemon, job: ^Daemon_Job, item_id: string) {
	r := job.codex
	r.denied = true
	if len(item_id) == 0 do return
	for &it in r.items {
		if it.id != item_id || it.denied do continue
		it.denied = true
		cx_show_item(d, job, &it)
		return
	}
}

Cx_Ask :: struct {
	kind:       Codex_Ask_Kind,
	item_id:    string,
	echo:       string,
	tool_kind:  string,
	title:      string,
	detail:     string,
	reason:     string,
	rule_tool:  string,
	rule_input: string,
	no_always:  bool,
	always_ask: bool, // the reviewer refused it: a card even where a rule or the mode would answer
}

@(private = "file")
cx_ask :: proc(d: ^Daemon, job: ^Daemon_Job, raw_id: string, a: Cx_Ask) {
	r := job.codex
	r.perm_seq += 1
	req_id := fmt.tprintf("codex-%d", r.perm_seq)
	if g_approval_hooks.ask != nil {
		opts := make([dynamic]Approval_Hook_Option, 0, 3, context.temp_allocator)
		append(&opts, Approval_Hook_Option{id = "accept", label = "Allow once", choice = .Allow_Once})
		if !a.no_always do append(&opts, Approval_Hook_Option{id = "always", label = "Always allow", choice = .Allow_Always})
		append(&opts, Approval_Hook_Option{id = "decline", label = "Deny", choice = .Reject_Once})
		req := Approval_Hook_Request{
			thread_id = job.thread_id, request_id = req_id, provider = .Codex, agent = "Codex",
			tool_kind = a.tool_kind, title = a.title, detail = a.detail, options = opts[:],
			rule_tool = a.rule_tool, rule_input = a.rule_input, reason = a.reason, no_always = a.no_always, always_ask = a.always_ask,
		}
		if g_approval_hooks.ask(d, &req) {
			append(&r.perms, Codex_Pending{rpc_id = strings.clone(raw_id), request_id = strings.clone(req_id), item_id = strings.clone(a.item_id), echo = strings.clone(a.echo), kind = a.kind})
			return
		}
		if a.kind == .Guardian {
			if req.decided && (req.choice == .Allow_Once || req.choice == .Allow_Always) do cx_guardian_approve(job, a.echo)
			return
		}
		if req.decided {
			allow := req.choice == .Allow_Once || req.choice == .Allow_Always
			if !allow do cx_mark_denied(d, job, a.item_id)
			cx_reply(job, raw_id, cx_answer_line(a.kind, a.echo, allow, false))
			return
		}
	}
	// No approval UI took it (tests without hooks): allow once, as `exec` ran. A blocked call stays blocked.
	if a.kind != .Guardian do cx_reply(job, raw_id, cx_answer_line(a.kind, a.echo, true, false))
}

// The content an MCP form accepts with its defaults. ok=false: a required field has no default.
@(private = "file")
cx_form_content :: proc(schema: json.Object) -> (string, bool) {
	props, _ := cx_obj(schema, "properties")
	content := make(json.Object, len(props), context.temp_allocator)
	for k, v in props {
		f := v.(json.Object) or_continue
		if dv, has := f["default"]; has {
			if _, is_null := dv.(json.Null); !is_null do content[k] = dv
		}
	}
	if req, ok := cx_arr(schema, "required"); ok {
		for kv in req {
			k := kv.(json.String) or_continue
			if _, has := content[k]; !has do return "", false
		}
	}
	return cx_marshal(content), true
}

@(private = "file")
cx_on_server_request :: proc(d: ^Daemon, job: ^Daemon_Job, raw_id, method: string, params: json.Object) {
	r := job.codex
	sb := strings.builder_make(context.temp_allocator)
	switch method {
	case "item/commandExecution/requestApproval":
		item_id := json_obj_str(params, "itemId", "")
		cmd := codex_server_unwrap_command(json_obj_str(params, "command", ""))
		a := Cx_Ask{kind = .Command, item_id = item_id, tool_kind = "execute", reason = strings.trim_space(json_obj_str(params, "reason", ""))}
		if len(cmd) == 0 {
			nac, _ := cx_obj(params, "networkApprovalContext")
			a.title, a.detail, a.rule_tool, a.no_always = "Reach the network", json_obj_str(nac, "host", ""), "Network", true
		} else {
			strings.write_string(&sb, `{"command":`)
			json_write_str(&sb, cmd)
			strings.write_byte(&sb, '}')
			a.title, a.detail, a.rule_tool, a.rule_input = "Run a command", cmd, "Bash", strings.to_string(sb)
			it := cx_item_find(r, item_id)
			if len(it.kind) == 0 do cx_set(&it.kind, "commandExecution")
			if len(it.base) == 0 do cx_set(&it.base, fmt.tprintf("Run %s", cx_clip(cmd, 66)))
			cx_show_item(d, job, it)
		}
		cx_ask(d, job, raw_id, a)

	case "item/fileChange/requestApproval":
		item_id := json_obj_str(params, "itemId", "")
		it := cx_item_find(r, item_id)
		root := json_obj_str(params, "grantRoot", "")
		a := Cx_Ask{kind = .File_Change, item_id = item_id, tool_kind = "edit", reason = strings.trim_space(json_obj_str(params, "reason", ""))}
		switch {
		case len(root) > 0:
			a.title, a.detail, a.rule_tool, a.no_always = "Allow edits in a folder", root, "Edit", true
		case it.files > 1:
			a.title = fmt.tprintf("Edit %d files", it.files)
			a.detail = fmt.tprintf("%s and %d more  +%d −%d", it.path, it.files - 1, it.adds, it.dels)
		case:
			base := it.path
			if i := strings.last_index_byte(base, '/'); i >= 0 do base = base[i + 1:]
			a.title = len(base) > 0 ? fmt.tprintf("Edit %s", base) : "Edit files"
			a.detail = len(it.path) > 0 ? fmt.tprintf("%s  +%d −%d", it.path, it.adds, it.dels) : ""
		}
		if len(a.rule_tool) == 0 {
			strings.write_string(&sb, `{"file_path":`)
			json_write_str(&sb, it.path)
			strings.write_byte(&sb, '}')
			a.rule_tool, a.rule_input = "Edit", strings.to_string(sb)
		}
		cx_ask(d, job, raw_id, a)

	case "mcpServer/elicitation/request":
		if json_obj_str(params, "mode", "") == "url" {
			// A sign-in page Diri cannot open for the server: cancelled, never a saved denial.
			cx_reply(job, raw_id, `{"action":"cancel"}`)
			return
		}
		meta, _ := cx_obj(params, "_meta")
		server := cx_mcp_server(json_obj_str(params, "serverName", ""))
		schema, _ := cx_obj(params, "requestedSchema")
		is_tool_approval := json_obj_str(meta, "codex_approval_kind", "") == "mcp_tool_call"
		if !is_tool_approval {
			// Interactive MCP form elicitation: prompt the user in Diri's window when connected.
			schema_raw := mcpx_raw(params, "requestedSchema")
			if mcpx_elicit_from_codex(d, job, raw_id, mcp_server_display(server), json_obj_str(params, "message", ""), schema_raw) {
				return
			}
		}
		content, fillable := cx_form_content(schema)
		if !fillable {
			cx_reply(job, raw_id, `{"action":"cancel"}`)
			return
		}
		a := Cx_Ask{kind = .Mcp, echo = content, tool_kind = "other"}
		if is_tool_approval {
			tool := json_obj_str(meta, "tool_name", "")
			args, _ := cx_obj(meta, "tool_params")
			a.rule_tool = mcp_claude_name(server, tool)
			a.rule_input = cx_marshal(args)
			title, detail, _ := approval_describe(a.rule_tool, args, nil)
			a.title, a.detail = title, detail
		} else {
			a.title = cx_clip(json_obj_str(params, "message", ""), 120)
			a.detail = mcp_server_display(server)
			a.rule_tool = mcp_claude_name(server, "form")
			a.no_always = true
		}
		cx_ask(d, job, raw_id, a)

	case "item/permissions/requestApproval":
		perms, _ := cx_obj(params, "permissions")
		parts := make([dynamic]string, 0, 4, context.temp_allocator)
		if net, ok := cx_obj(perms, "network"); ok && json_obj_bool(net, "enabled", false) do append(&parts, "network access")
		if fs, ok := cx_obj(perms, "fileSystem"); ok {
			for key in ([2]string{"write", "read"}) {
				paths, _ := cx_arr(fs, key)
				for pv in paths do if p, is_s := pv.(json.String); is_s do append(&parts, fmt.tprintf("%s %s", key, p))
			}
		}
		a := Cx_Ask{
			kind = .Permissions, item_id = json_obj_str(params, "itemId", ""), echo = cx_marshal(perms), tool_kind = "other",
			title = "Allow more access for this turn", detail = strings.join(parts[:], ", ", context.temp_allocator),
			reason = strings.trim_space(json_obj_str(params, "reason", "")), rule_tool = "Permissions", no_always = true,
		}
		cx_ask(d, job, raw_id, a)

	case "item/tool/requestUserInput":
		cx_reply_error(job, raw_id, -32601, "Diri takes answers after the turn: use request_user_input_async.")

	case:
		cx_reply_error(job, raw_id, -32601, fmt.tprintf("Method not found: %s", method))
	}
}

// The person's answer from the approval card. False when the request is not this driver's.
codex_server_permission_answer :: proc(d: ^Daemon, thread_id, request_id: string, choice: Approval_Hook_Choice, note := "") -> bool {
	ji := daemon_find_job(d, thread_id)
	if ji < 0 || d.jobs[ji].codex == nil do return false
	job := &d.jobs[ji]
	r := job.codex
	for &p, i in r.perms {
		if p.request_id != request_id do continue
		allow := choice == .Allow_Once || choice == .Allow_Always
		if p.kind == .Guardian {
			if allow do cx_guardian_approve(job, p.echo) // Deny: it stays blocked, as Codex left it
		} else {
			if !allow do cx_mark_denied(d, job, p.item_id)
			cx_reply(job, p.rpc_id, cx_answer_line(p.kind, p.echo, allow, false))
		}
		// A denial's note goes into the running turn, as the person's next words.
		if n := strings.trim_space(note); !allow && len(n) > 0 && len(r.turn_id) > 0 && r.phase == .Turn {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"threadId":`)
			json_write_str(&sb, r.thread_id)
			strings.write_string(&sb, `,"expectedTurnId":`)
			json_write_str(&sb, r.turn_id)
			strings.write_string(&sb, `,"input":[{"type":"text","text":`)
			json_write_str(&sb, fmt.tprintf("The user denied this. Their note: %s", n))
			strings.write_string(&sb, "}]}")
			_ = cx_request(job, "turn/steer", strings.to_string(sb))
		}
		cx_pending_destroy(&p)
		ordered_remove(&r.perms, i)
		return true
	}
	return false
}

// Every open request ends without an answer: Codex is told "cancel", the card is dropped.
codex_server_job_withdraw :: proc(d: ^Daemon, job: ^Daemon_Job) {
	mcpx_elicit_withdraw_session(d, job.thread_id)
	r := job.codex
	if r == nil do return
	for &p in r.perms {
		if p.kind != .Guardian do cx_reply(job, p.rpc_id, cx_answer_line(p.kind, p.echo, false, true))
		if g_approval_hooks.withdraw != nil do g_approval_hooks.withdraw(d, job.thread_id, p.request_id)
		cx_pending_destroy(&p)
	}
	clear(&r.perms)
}

// ── Stop, timers, exit ───────────────────────────────────────────────────────

// Stop: interrupt the turn. False when there is no turn to interrupt (kill instead).
codex_server_job_cancel :: proc(d: ^Daemon, job: ^Daemon_Job) -> bool {
	r := job.codex
	if r == nil || r.phase != .Turn || job.stdin_fd <= 0 do return false
	// Stop holds a goal where it is, so Codex doesn't take it up again by itself.
	if r.goal == .Active {
		cx_goal_set(job, "", "paused")
		if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 do d.state.threads[tidx].codex_goal = .Paused
	}
	if r.goal_wait_ms > 0 && !r.turn_open { // between a goal's turns: nothing to interrupt
		r.goal_wait_ms = 0
		cx_close(job)
		return true
	}
	if len(r.turn_id) == 0 || !r.turn_open do return false
	codex_server_job_withdraw(d, job)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"threadId":`)
	json_write_str(&sb, r.thread_id)
	strings.write_string(&sb, `,"turnId":`)
	json_write_str(&sb, r.turn_id)
	strings.write_byte(&sb, '}')
	_ = cx_request(job, "turn/interrupt", strings.to_string(sb))
	if job.stdin_fd <= 0 do return false
	r.cancel_at_ms = cx_now_ms()
	return true
}

// Daemon loop: an interrupt or a closed turn the server does not finish in time is killed.
codex_server_job_tick :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.codex
	if r == nil || job.exited || job.pid <= 0 || r.killed do return
	now := cx_now_ms()
	if r.writer_retry_at_ms > 0 && now >= r.writer_retry_at_ms {
		r.writer_retry_at_ms = 0
		if r.phase == .Resume && len(r.load_sid) > 0 {
			r.thread_req_id = cx_request(job, "thread/resume", cx_thread_params(r, true))
		} else if r.phase == .Fork && len(r.fork_from_sid) > 0 {
			r.thread_req_id = cx_request(job, "thread/fork", cx_fork_params(r))
		}
	}
	if r.sample_id > 0 && now >= r.sample_until {
		r.sample_id = 0
		if job.live.idle && len(job.live.children) == 0 && !codex_server_holds_open(job) do cx_close(job)
	}
	if r.goal_wait_ms > 0 && now >= r.goal_wait_ms && r.phase == .Turn && !r.turn_open {
		r.goal_wait_ms = 0 // Codex didn't go on after all
		cx_close(job)
	}
	if r.resend_at_ms > 0 && now >= r.resend_at_ms && r.phase == .Turn && !r.turn_open {
		if live_unread(job) > 0 do cx_resend_unread(d, job)
		else do r.resend_at_ms = 0
	}
	late := (r.phase == .Closing && now - r.close_at_ms > CODEX_SERVER_CLOSE_GRACE_MS) ||
		(r.cancel_at_ms > 0 && !r.completed && now - r.cancel_at_ms > CODEX_SERVER_CANCEL_GRACE_MS)
	if late {
		r.killed = true
		daemon_job_term(job) // SIGKILL follows if a frozen server ignores it (daemon.odin)
	}
}

// Before daemon_finish_job reads the exit status: a completed turn ended well even if the server
// was killed after it; one that never got going says why.
codex_server_job_before_finish :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.codex
	if r == nil do return
	codex_server_job_withdraw(d, job)
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if job.stopped_by_user {
		job.exit_code = 0
		return
	}
	if job.limit.hit {
		if job.exit_code == 0 do job.exit_code = 1
		return // usage_limit.odin pauses the session; not an error
	}
	msg := ""
	switch {
	case len(r.error) > 0:
		msg = r.error
	case r.completed:
		job.exit_code = 0
		cx_raise_async_question(th, job)
		// A refused call and nothing said after it: not a silent success. A denial the person
		// made on the card already shows in history.
		if r.denied && job.msg_idx >= 0 && job.msg_idx < len(th.messages) && len(strings.trim_space(th.messages[job.msg_idx].text)) == 0 && len(th.last_error) == 0 {
			shown := false
			for &a in th.messages[job.msg_idx].asked do if a.denied do shown = true
			if !shown do th.last_error = strings.clone(tool_denied_line("Codex"))
		}
		return
	case job.exit_code == 127:
		msg = "Install the Codex CLI (npm install -g @openai/codex) to chat with Codex."
	case len(strings.trim_space(string(job.err_buf[:]))) == 0:
		msg = "Codex stopped before it answered."
	}
	if len(msg) > 0 && len(th.last_error) == 0 {
		delete(th.last_error)
		th.last_error = strings.clone(msg)
	}
	if job.exit_code == 0 do job.exit_code = 1
}

// A request_user_input_async question becomes the thread's pending question (ask_user.odin); its
// answer is the next turn.
@(private = "file")
cx_raise_async_question :: proc(th: ^Store_Thread, job: ^Daemon_Job) {
	r := job.codex
	if len(r.ask_id) == 0 || len(r.ask_json) == 0 do return
	v, err := json.parse(transmute([]u8)r.ask_json, allocator = context.temp_allocator)
	if err != .None do return
	arr, ok := v.(json.Array)
	if !ok do return
	qs := ask_questions_from_json(arr)
	if len(qs) == 0 {
		delete(qs)
		return
	}
	pending_ask_destroy(&th.pending_ask)
	th.pending_ask = Pending_Ask{id = strings.clone(r.ask_id), provider = strings.clone("codex"), msg_idx = job.msg_idx, questions = qs}
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

codex_server_handoff_write :: proc(sb: ^strings.Builder, j: ^Daemon_Job) {
	r := j.codex
	if r == nil do return
	fmt.sbprintf(sb, `,"codex_server":{{"phase":%d,"next_id":%d,"init_id":%d,"thread_req_id":%d,"turn_req_id":%d,"mode":%d`, int(r.phase), r.next_id, r.init_id, r.thread_req_id, r.turn_req_id, int(r.mode))
	fmt.sbprintf(sb, `,"use_fresh":%v,"completed":%v,"killed":%v,"denied":%v,"cancel_at":%d,"close_at":%d,"perm_seq":%d`, r.use_fresh, r.completed, r.killed, r.denied, r.cancel_at_ms, r.close_at_ms, r.perm_seq)
	fmt.sbprintf(sb, `,"turn_open":%v,"retry":%v,"persistent":%v,"goal":%d,"goal_clear":%v,"goal_wait":%d`, r.turn_open, r.retry || len(r.approve_ids) > 0, r.persistent, int(r.goal), r.goal_clear, r.goal_wait_ms)
	fmt.sbprintf(sb, `,"modes_id":%d,"has_plan_mode":%v,"turn_wait":%v,"prepare_id":%d,"plan_shown":%d`, r.modes_id, r.has_plan_mode, r.turn_wait, r.prepare_id, r.plan_shown)
	fmt.sbprintf(sb, `,"revert_turns":%d,"revert_remaining":%d,"revert_req_id":%d`, r.revert_turns, r.revert_remaining, r.revert_req_id)
	kv := [?][2]string{
		{"thread_id", r.thread_id}, {"turn_id", r.turn_id}, {"load_sid", r.load_sid}, {"cwd", r.cwd}, {"model", r.model},
		{"fork_from_sid", r.fork_from_sid}, {"fork_last_turn_id", r.fork_last_turn_id},
		{"revert_to_turn_id", r.revert_to_turn_id}, {"revert_before_turn_id", r.revert_before_turn_id},
		{"effort", r.effort}, {"prompt", r.prompt}, {"fresh_prompt", r.fresh_prompt}, {"images", r.images}, {"audio", r.audio}, {"error", r.error},
		{"ask_id", r.ask_id}, {"ask_json", r.ask_json}, {"service_tier", r.service_tier},
		{"plan_effort", r.plan_effort}, {"thread_model", r.thread_model}, {"thread_collab", r.thread_collab},
		{"approved_plan", r.approved_plan}, {"plan_item", r.plan_item}, {"plan_text", string(r.plan_text[:])},
	}
	for p in kv {
		fmt.sbprintf(sb, `,"%s":`, p[0])
		json_write_str(sb, p[1])
	}
	if len(r.revert_cursors) > 0 {
		strings.write_string(sb, `,"revert_cursors":[`)
		for c, i in r.revert_cursors {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, c)
		}
		strings.write_byte(sb, ']')
	}
	strings.write_string(sb, `,"items":[`)
	for &it, i in r.items {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"id":`)
		json_write_str(sb, it.id)
		strings.write_string(sb, `,"kind":`)
		json_write_str(sb, it.kind)
		strings.write_string(sb, `,"base":`)
		json_write_str(sb, it.base)
		strings.write_string(sb, `,"path":`)
		json_write_str(sb, it.path)
		fmt.sbprintf(sb, `,"adds":%d,"dels":%d,"files":%d,"streamed":%v,"failed":%v,"denied":%v,"reviewing":%v,"blocked":%v}}`, it.adds, it.dels, it.files, it.streamed, it.failed, it.denied, it.reviewing, it.blocked)
	}
	strings.write_string(sb, `],"perms":[`)
	for &p, i in r.perms {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"rpc_id":`)
		json_write_str(sb, p.rpc_id)
		strings.write_string(sb, `,"request_id":`)
		json_write_str(sb, p.request_id)
		strings.write_string(sb, `,"item_id":`)
		json_write_str(sb, p.item_id)
		strings.write_string(sb, `,"echo":`)
		json_write_str(sb, p.echo)
		fmt.sbprintf(sb, `,"kind":%d}}`, int(p.kind))
	}
	strings.write_string(sb, "]}")
}

codex_server_handoff_read :: proc(o: json.Object, j: ^Daemon_Job) {
	a, ok := cx_obj(o, "codex_server")
	if !ok do return
	r := new(Codex_Run)
	j.codex = r
	r.thought_step = -1
	r.phase = Codex_Phase(clamp(json_obj_int(a, "phase", 0), 0, int(max(Codex_Phase))))
	r.mode = Perm_Mode(clamp(json_obj_int(a, "mode", 0), 0, int(max(Perm_Mode))))
	r.next_id = json_obj_int(a, "next_id", 0)
	r.init_id = json_obj_int(a, "init_id", 0)
	r.thread_req_id = json_obj_int(a, "thread_req_id", 0)
	r.turn_req_id = json_obj_int(a, "turn_req_id", 0)
	r.use_fresh = json_obj_bool(a, "use_fresh", false)
	r.completed = json_obj_bool(a, "completed", false)
	r.killed = json_obj_bool(a, "killed", false)
	r.denied = json_obj_bool(a, "denied", false)
	r.turn_open = json_obj_bool(a, "turn_open", r.phase == .Turn && !r.completed)
	r.retry = json_obj_bool(a, "retry", false)
	if r.phase == .Turn && !r.turn_open do r.resend_at_ms = cx_now_ms() + 2000 // in case a steer's refusal was on its way
	r.cancel_at_ms = json_obj_i64(a, "cancel_at", 0)
	r.close_at_ms = json_obj_i64(a, "close_at", 0)
	r.perm_seq = json_obj_int(a, "perm_seq", 0)
	str :: proc(a: json.Object, k: string) -> string { return strings.clone(json_obj_str(a, k, "")) }
	r.thread_id = str(a, "thread_id"); r.turn_id = str(a, "turn_id"); r.load_sid = str(a, "load_sid")
	r.fork_from_sid = str(a, "fork_from_sid"); r.fork_last_turn_id = str(a, "fork_last_turn_id")
	r.revert_to_turn_id = str(a, "revert_to_turn_id"); r.revert_before_turn_id = str(a, "revert_before_turn_id")
	r.revert_turns = max(0, json_obj_int(a, "revert_turns", 0))
	r.revert_remaining = max(0, json_obj_int(a, "revert_remaining", 0))
	r.revert_req_id = json_obj_int(a, "revert_req_id", 0)
	if cv, has := cx_arr(a, "revert_cursors"); has {
		for v in cv do if s, is_s := v.(json.String); is_s && len(s) > 0 do append(&r.revert_cursors, strings.clone(s))
	}
	r.cwd = str(a, "cwd"); r.model = str(a, "model"); r.effort = str(a, "effort"); r.prompt = str(a, "prompt")
	r.fresh_prompt = str(a, "fresh_prompt"); r.images = str(a, "images"); r.audio = str(a, "audio"); r.error = str(a, "error")
	r.ask_id = str(a, "ask_id"); r.ask_json = str(a, "ask_json")
	r.service_tier = str(a, "service_tier")
	r.persistent = json_obj_bool(a, "persistent", false)
	r.goal = Codex_Goal(clamp(json_obj_int(a, "goal", 0), 0, int(max(Codex_Goal))))
	r.goal_clear = json_obj_bool(a, "goal_clear", false)
	r.goal_wait_ms = json_obj_i64(a, "goal_wait", 0)
	r.modes_id = json_obj_int(a, "modes_id", 0)
	r.has_plan_mode = json_obj_bool(a, "has_plan_mode", false)
	r.turn_wait = json_obj_bool(a, "turn_wait", false)
	r.prepare_id = json_obj_int(a, "prepare_id", 0)
	r.plan_effort = str(a, "plan_effort"); r.thread_model = str(a, "thread_model"); r.thread_collab = str(a, "thread_collab")
	r.approved_plan = str(a, "approved_plan"); r.plan_item = str(a, "plan_item")
	append(&r.plan_text, ..transmute([]u8)json_obj_str(a, "plan_text", ""))
	r.plan_shown = clamp(json_obj_int(a, "plan_shown", 0), 0, len(r.plan_text))
	if iv, has := cx_arr(a, "items"); has {
		for v in iv {
			io := v.(json.Object) or_continue
			append(&r.items, Codex_Item{
				id = str(io, "id"), kind = str(io, "kind"), base = str(io, "base"), path = str(io, "path"),
				adds = json_obj_int(io, "adds", 0), dels = json_obj_int(io, "dels", 0), files = json_obj_int(io, "files", 0),
				streamed = json_obj_bool(io, "streamed", false), failed = json_obj_bool(io, "failed", false), denied = json_obj_bool(io, "denied", false),
				reviewing = json_obj_bool(io, "reviewing", false), blocked = json_obj_bool(io, "blocked", false),
			})
		}
	}
	if pv, has := cx_arr(a, "perms"); has {
		for v in pv {
			po := v.(json.Object) or_continue
			append(&r.perms, Codex_Pending{
				rpc_id = str(po, "rpc_id"), request_id = str(po, "request_id"), item_id = str(po, "item_id"), echo = str(po, "echo"),
				kind = Codex_Ask_Kind(clamp(json_obj_int(po, "kind", 0), 0, int(max(Codex_Ask_Kind)))),
			})
		}
	}
}

// For codex_server_tests.odin: the step label an item shows.
cx_item_step_for_test :: proc(it: ^Codex_Item) -> string {return cx_item_step(it)}
