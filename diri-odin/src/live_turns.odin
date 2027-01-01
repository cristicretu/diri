package diri

// Sending into an agent that is already running.
//
// "Busy" means the main agent is in a turn. Background work it started (subagents, background
// shells) keeps its process alive after the turn, and does not make a message wait: it goes out at
// once, into the same process, and the background work goes on.
//
// Every message goes through one rule, send_choose, whoever sends it (the composer, the phone, the
// queue, an agent's diri_send_message, a schedule, an event, a tag). What an agent can do is one
// value, Steer_Way. An agent without a way in never loses running subagents: the message waits.
//
//   Claude       stdin, stream-json `user` with a uuid; --replay-user-messages says when it was read.
//                Mid-turn: `priority:"now"` while only text streams; with a tool open, the control
//                request `background_tasks` (the tool and its subagent go on in the background).
//                Never `interrupt` (ends background subagents) or `now` with a subagent in the
//                foreground (ends it).
//   Codex        app-server `turn/steer` in a turn, `turn/start` after it; children run on.
//   agy          a second `session/prompt`: agy answers the first at once and reads the new one after
//   OpenCode     its current step.
//   others       nothing documented and tested: wait, or restart when no subagent can be running.
//
// A process ends once its turn and its background work are done.

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

Steer_Way :: enum u8 {
	None,
	Claude_Stdin,
	Codex_Turn,
	Acp_Prompt,
	Pi_Rpc,
}

// How a message reaches a running agent of this kind. A new provider is .None until proven.
steer_way :: proc(p: Agent_Provider, model_id: string, remote: bool) -> Steer_Way {
	switch p {
	case .Claude: return .Claude_Stdin
	case .Codex:  return remote ? .None : .Codex_Turn // hosts run `codex exec`, without stdin
	case .Gemini: return remote ? .None : .Acp_Prompt // hosts run `agy -p`
	case .Grok:   return .None
	case .Acp:
		if pi_is_model(model_id) && !remote do return .Pi_Rpc
		if m, ok := acp_manifest_for_model(model_id); ok && m.steer && !remote do return .Acp_Prompt
	}
	return .None
}

Send_Choice :: enum u8 {
	Start,   // no process: launch one
	Live,    // into the running process
	Restart, // end the process, launch another (nothing of value is running in it)
	Queue,   // wait for the main agent's turn to end
}

// The rule. `may_lose` = ending the process could end a subagent or other background work.
send_choose :: proc(has_process, main_busy, steer, takes_input, may_lose: bool) -> Send_Choice {
	if main_busy && !steer do return .Queue
	if !has_process do return .Start
	if takes_input do return .Live
	return may_lose ? .Queue : .Restart
}

LIVE_IDLE_CLOSE_MS  :: 2000  // background work ended: how long the agent has to speak about it
LIVE_GROUP_WARM_MS  :: 90000 // warm standby for active group-chat participants (instant iMessage follow-ups)
LIVE_WARM_MAX       :: 4     // max concurrent warm standby processes (LRU evicted)
LIVE_CLOSE_GRACE_MS :: 4000  // a Claude turn ended and its process has not
LIVE_REPLAY_MS      :: 15000 // a host connects and sends the stream again
LIVE_QUIET_MS       :: 1500 // agy: no frame says "waiting for background work"; this much silence does

// One message the running process was given, in order.
Live_Msg :: struct {
	key:       string, // Claude: the uuid (the message's journal id); Codex: "start" or "steer"; ACP: the request id
	idx:       int,    // the reply's message index; the user's message is the one before
	taken:     bool,   // the agent has read it
	own:       bool,   // a turn the agent started itself
	replay:    bool,   // picked up after a restart: its output is coming again (remote_chat_adopt.odin)
	no_resend: bool,   // tool steer: never resend as a new turn if the running turn ended without reading it (agent_send.odin)
	by:        string, // with `no_resend`: the session that sent it, told when it wasn't read
	text:      string, // Codex: sent again when the turn ended before it was read
	images:    string,
	audio:     string,
	model:     string,
	effort:    Effort_Level,
}

// State of a job whose process can outlive its main turn. Zero value = it can't (older builds' jobs).
Live :: struct {
	way:       Steer_Way,
	ready:     bool, // the agent has shown it supports the way in
	idle:      bool, // main turn over, background work goes on
	warm:      bool, // warm standby for a group-chat participant (not background work; LRU-bounded)
	fresh:     bool, // the reply at job.msg_idx is finished: what comes next is a new message
	turn_ended: bool, // Claude: `result` arrived after stdin closed; settle after LIVE_CLOSE_GRACE_MS if process lingers
	drain:     bool, // the turn just ended: the next queued message may go
	want_bg:   bool, // Claude: move foreground tools to the background as they appear
	bg:        int,  // background tasks running (Claude)
	commands:  string, // those that are commands, as live_commands_write has them
	saw_sub:   bool, // a subagent was started (agents that don't report them)
	idle_ms:   i64,  // since when nothing is left to wait for; 0 = not waiting
	closed_ms: i64,  // since when its stdin is closed and it has said nothing
	replay_ms: i64,  // until when `replay` messages are waited for
	effort:    Effort_Level,
	modes:     Claude_Modes, // what the process was last told (claude_modes.odin)
	seq:       int,
	msgs:      [dynamic]Live_Msg,
	tools:     [dynamic]string, // the main agent's open tool calls (Claude)
	children:  [dynamic]string, // threads of running subagents (Codex)
	suggest: bool, // an ACP agent was asked for suggestions when it started
	suggestion: string, // from an ACP agent, pending until the reply is delivered
	steer_was: bool, // last `steer_ok` the apps were told
	auto_compact: i64, // Claude: the threshold its process was started with, 0 = Auto (context_usage.odin)
	self_sched:      Claude_Self_Schedule, // Claude: native ScheduleWakeup / CronCreate / CronDelete (claude_self_schedule.odin)
	self_sched_woke: bool,                 // autonomous wake already called woke() for the current wake turn
}

g_live_now_ms_override: i64 // tests only: when > 0, overrides live_now_ms()

live_now_ms :: proc() -> i64 {
	when ODIN_TEST {
		if g_live_now_ms_override > 0 do return g_live_now_ms_override
	}
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
live_msg_destroy :: proc(m: ^Live_Msg) {
	delete(m.key); delete(m.by); delete(m.text); delete(m.images); delete(m.audio); delete(m.model)
	m^ = {}
}

live_destroy :: proc(l: ^Live) {
	for &m in l.msgs do live_msg_destroy(&m)
	delete(l.msgs)
	delete(l.suggestion)
	delete(l.commands)
	for s in l.tools do delete(s)
	delete(l.tools)
	for s in l.children do delete(s)
	delete(l.children)
	claude_self_schedule_destroy(&l.self_sched)
	l^ = {}
}

live_set_add :: proc(set: ^[dynamic]string, id: string) {
	if len(id) == 0 do return
	for s in set do if s == id do return
	append(set, strings.clone(id))
}

live_set_remove :: proc(set: ^[dynamic]string, id: string) {
	for s, i in set {
		if s != id do continue
		delete(s)
		ordered_remove(set, i)
		return
	}
}

// At launch: the message the process starts with.
live_begin :: proc(job: ^Daemon_Job, key: string, spec: Model_Spec) {
	job.live.way = steer_way(job.provider, job.model_id, len(job.remote_host) > 0)
	job.live.effort = spec.effort
	job.live.modes = spec.modes
	append(&job.live.msgs, Live_Msg{key = strings.clone(key), idx = job.msg_idx, model = strings.clone(job.model_id), effort = spec.effort})
}

live_unread :: proc(job: ^Daemon_Job) -> int {
	n := 0
	for &m in job.live.msgs do if !m.own && (!m.taken || m.replay) do n += 1
	return job.live.ready ? n : 0
}

// ── What a job can do right now ──────────────────────────────────────────────

// The main agent is in a turn.
live_main_busy :: proc(job: ^Daemon_Job) -> bool {
	return !job.live.idle
}

// Message index the running process began with; its subagent rows are live from there on.
live_from :: proc(job: ^Daemon_Job) -> int {
	if len(job.live.msgs) > 0 do return job.live.msgs[0].idx
	return job.msg_idx
}

@(private = "file")
live_open_subagents :: proc(th: ^Store_Thread, from: int) -> bool {
	for i in max(from, 0) ..< len(th.messages) {
		steps := th.messages[i].steps[:]
		for s in steps {
			if subagent_record_kind(s) != 'S' do continue
			f: [2]string
			if subagent_fields(s, f[:]) < 1 do continue
			if ri, _ := subagent_result_slot(steps, subagent_make_record('R', {f[0], "done", "0", ""})); ri < 0 do return true
		}
	}
	return false
}

// Ending this process now could end a subagent's work. Unknown counts as yes.
live_may_lose :: proc(th: ^Store_Thread, job: ^Daemon_Job) -> bool {
	switch {
	case job.drain_only:             return true
	case job.exited:                 return false
	case job.provider == .Claude:    return job.live.bg > 0 || live_open_subagents(th, live_from(job)) || claude_self_schedule_pending(&job.live.self_sched, live_now_ms()) != .None
	case job.codex != nil:           return len(job.live.children) > 0
	case job.acp != nil:             return acp_may_have_subagents(job)
	case job.provider == .Codex:     return job.live.saw_sub // `codex exec` names its subagent calls
	}
	return true // `agy -p` on a host shows no subagents
}

// The same process can answer as `spec`. Claude and Codex change model between turns, Claude also in one.
live_same_agent :: proc(way: Steer_Way, from, to: Model_Spec, main_busy: bool) -> bool {
	if from.provider != to.provider do return false
	switch way {
	case .None:         return false
	case .Claude_Stdin:
		// Returning to CLI default model or effort starts fresh so earlier --model / --effort flags don't stick.
		if from.id != to.id && model_is_cli_default(to.id) do return false
		if from.effort != .Default && to.effort == .Default do return false
		return true
	case .Codex_Turn:   return !main_busy || from.id == to.id
	case .Acp_Prompt:   return from.id == to.id && from.effort == to.effort
	case .Pi_Rpc:       return from.id == to.id && from.effort == to.effort
	}
	return false
}

live_takes_input :: proc(th: ^Store_Thread, job: ^Daemon_Job, spec: Model_Spec, cwd: string) -> bool {
	l := &job.live
	if l.way == .None || !l.ready || job.stdin_fd <= 0 || job.exited || job.drain_only || job.stopped_by_user || job.limit.hit do return false
	if len(cwd) > 0 && len(th.cwd) > 0 && cwd != th.cwd do return false
	launch_spec := model_resolve_for_launch(spec)
	if job.extra_args != agent_defaults_effective_extra_key(launch_spec.provider, th.extra_args) do return false
	from := model_spec_by_id(job.model_id)
	from.effort = l.effort
	if !live_same_agent(l.way, from, launch_spec, live_main_busy(job)) do return false
	switch l.way {
	case .None:         return false
	case .Claude_Stdin: return true
	case .Codex_Turn:   return codex_server_takes_input(job) && len(th.codex_plan) == 0 // an approved plan starts afresh, out of Plan mode
	case .Acp_Prompt:   return acp_takes_input(job)
	case .Pi_Rpc:       return pi_takes_input(job)
	}
	return false
}

live_choose :: proc(d: ^Daemon, th: ^Store_Thread, spec: Model_Spec, cwd: string, steer: bool) -> Send_Choice {
	ji := daemon_find_job(d, th.id)
	if ji < 0 || !live_main_busy(&d.jobs[ji]) do if t3_has_it(d, th) do return .Queue // t3_import.odin: another app's agent is on this session
	if ji < 0 do return send_choose(false, th.running, steer, false, false)
	job := &d.jobs[ji]
	return send_choose(true, live_main_busy(job), steer, live_takes_input(th, job, spec, cwd), live_may_lose(th, job))
}

// What the apps see besides `running` (the main agent is in a turn). Derived, never stored.
live_sync_thread :: proc(d: ^Daemon, th: ^Store_Thread) {
	th.background, th.only_commands, th.only_scheduled, th.live_ok, th.steer_ok, th.live_from, th.live_pid = false, false, false, false, true, -1, 0
	th.wakeup_at, th.cron_count = 0, 0
	th.queue_held = daemon_queue_held(d, th) // followup_queue.odin
	ji := daemon_find_job(d, th.id)
	if commands := ji >= 0 ? d.jobs[ji].live.commands : ""; commands != th.commands {
		delete(th.commands)
		th.commands = strings.clone(commands)
	}
	if ji < 0 do return
	job := &d.jobs[ji]
	th.live_from = live_from(job)
	th.live_pid = job.pid > 0 ? job.pid : 0
	if job.provider == .Claude && !job.exited && !job.drain_only {
		th.wakeup_at, th.cron_count = claude_self_schedule_status(&job.live.self_sched, live_now_ms())
	}
	spec := model_spec_by_id(job.model_id)
	spec.effort = job.live.effort
	th.live_ok = live_takes_input(th, job, spec, "")
	if live_main_busy(job) {
		th.steer_ok = live_choose(d, th, spec, "", true) != .Queue
	} else {
		th.background = (!job.live.warm && job.stdin_fd > 0 && !live_only_suggesting(job)) || live_may_lose(th, job)
		th.only_commands = th.background && live_only_commands(th, job)
		th.only_scheduled = th.background && !th.only_commands && live_only_scheduled(th, job)
	}
}

// Claude's turn is over and it only stays alive for a self-scheduled wakeup or cron.
live_only_scheduled :: proc(th: ^Store_Thread, job: ^Daemon_Job) -> bool {
	if job.provider != .Claude || job.drain_only || job.exited || job.live.bg > 0 do return false
	if live_open_subagents(th, live_from(job)) do return false
	return claude_self_schedule_pending(&job.live.self_sched, live_now_ms()) != .None
}

// Codex's turn is over and its process stays only to suggest the next message (codex_server.odin): the
// chat is done, not working.
live_only_suggesting :: proc(job: ^Daemon_Job) -> bool {
	return job.codex != nil && job.codex.sample_id != 0
}

// Claude's turn is over and all it left running are commands (a dev server, a build): nothing of the
// agent's is at work, and it says nothing until one of them ends.
live_only_commands :: proc(th: ^Store_Thread, job: ^Daemon_Job) -> bool {
	if job.provider != .Claude || job.drain_only || job.exited || job.live.bg == 0 || len(job.live.commands) == 0 do return false
	n := 0
	left := job.live.commands
	for _ in live_command_next(&left) do n += 1
	return n == job.live.bg && !live_open_subagents(th, live_from(job))
}

// True when `th` participates in a group chat (either a tagged child referenced by a block in its
// parent, or a parent with tagged blocks). Untagged sub-sessions opened by an agent do not stay warm.
@(private = "file")
live_is_group_participant :: proc(d: ^Daemon, th: ^Store_Thread) -> bool {
	if d == nil || th == nil do return false
	if len(th.parent_id) > 0 {
		pi := store_find_thread(&d.state, th.parent_id)
		if pi < 0 do return false
		pth := &d.state.threads[pi]
		for i := len(pth.messages) - 1; i >= 0 && i >= len(pth.messages) - 48; i -= 1 {
			m := &pth.messages[i]
			if group_is_block(m) && !group_agent_only(m) && m.mention.child_thread_id == th.id do return true
		}
		return false
	}
	for i := len(th.messages) - 1; i >= 0 && i >= len(th.messages) - 32; i -= 1 {
		m := &th.messages[i]
		if group_is_block(m) && !group_agent_only(m) do return true
	}
	return false
}

// Closes a warm standby or idle job's stdin cleanly using its driver's close path.
live_close_standby :: proc(job: ^Daemon_Job) {
	if job == nil do return
	job.live.warm = false
	if job.codex != nil do codex_server_close(job)
	else if job.pi != nil do pi_close(job)
	else if job.acp != nil do acp_job_close(job)
	else do ask_job_close_stdin(job)
}

// Enforces the bounded LRU cap (`LIVE_WARM_MAX`) on warm standby group-chat processes.
@(private = "file")
live_warm_evict_lru :: proc(d: ^Daemon, keep: ^Daemon_Job) {
	for {
		warm_n := 0
		oldest := -1
		oldest_ms: i64 = max(i64)
		for &j, i in d.jobs {
			if &j == keep || j.exited || j.stdin_fd <= 0 || !j.live.warm || !j.live.idle do continue
			warm_n += 1
			ms := j.live.idle_ms > 0 ? j.live.idle_ms : j.started_at * 1000
			if ms < oldest_ms {
				oldest_ms = ms
				oldest = i
			}
		}
		if warm_n < LIVE_WARM_MAX || oldest < 0 do break
		live_close_standby(&d.jobs[oldest])
	}
}

// Marks `job` for warm standby if it is a local, healthy group-chat participant whose driver
// supports multi-turn live input. Keeps follow-up `@tags` at <5ms IPC instead of 2–4s cold spawns.
live_group_warm_keep :: proc(d: ^Daemon, job: ^Daemon_Job) -> bool {
	if d == nil || job == nil do return false
	l := &job.live
	if l.way == .None || !l.ready || job.stdin_fd <= 0 || job.exited || job.drain_only || job.stopped_by_user || job.limit.hit do return false
	if len(job.remote_host) > 0 do return false
	if job.acp != nil {
		// Only keep ACP warm if the agent is proven to accept follow-up session/prompt calls.
		if job.acp.provider == .Gemini && !job.acp.can_continue do return false
	}
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return false
	th := &d.state.threads[tidx]
	if th.closed_bg || len(th.queued) > 0 || !live_is_group_participant(d, th) do return false
	live_warm_evict_lru(d, job)
	l.warm = true
	return true
}

// Working = the main agent or anything it left running.
thread_working :: proc(th: ^Store_Thread) -> bool {
	return th.running || th.background
}

// Apps: what Enter would do with a message for `spec`, the same rule with what the daemon told them.
thread_enter_waits :: proc(th: ^Store_Thread, spec: Model_Spec, steer: bool) -> bool {
	if !thread_working(th) do return false
	from := model_spec_by_id(len(th.model_id) > 0 ? th.model_id : model_default_id())
	s := spec
	s.effort = from.effort
	way := steer_way(from.provider, from.id, len(th.host) > 0)
	takes := th.live_ok && live_same_agent(way, from, s, th.running)
	return send_choose(true, th.running, steer, takes, th.background || !th.steer_ok) == .Queue
}

// How the composer looks and what its buttons do.
Composer_Send :: struct {
	busy:     bool, // Enter queues or steers; otherwise it just sends
	stop:     bool, // the round button stops
	no_steer: bool, // a steer could only wait
}

thread_composer :: proc(app: ^App_State, th: ^Store_Thread, spec: Model_Spec) -> (c: Composer_Send) {
	if th == nil do return
	c.no_steer = thread_enter_waits(th, spec, true)
	c.busy = th.running || thread_enter_waits(th, spec, false)
	empty := app.composer_field.len == 0 && len(app.composer_attachments) == 0
	c.stop = c.busy || (empty && group_any_typing(app, th)) // Stop also stops tagged agents (group_chat.odin)
	return
}

// A person's message is being answered while background work from before it goes on.
thread_answering :: proc(th: ^Store_Thread) -> bool {
	n := len(th.messages)
	return th.running && n >= 2 && th.messages[n - 2].from_user && th.live_from >= 0 && th.live_from < n - 2
}

// Whether the subagents under message `mi` may still be working: its process is still the running one.
thread_subagents_live :: proc(th: ^Store_Thread, mi: int) -> bool {
	from := th.live_from >= 0 ? th.live_from : len(th.messages) - 1
	return thread_working(th) && mi >= from
}

// ── Sending ──────────────────────────────────────────────────────────────────

// Enter waits for the turn to end; ⌘Enter asks to go now.
send_wants_steer :: proc(mode: Maybe(Followup_Mode) = nil) -> bool {return (mode.? or_else .Queue) == .Steer}

// The one way a message for an existing thread leaves. `steer`: don't wait for the turn to end.
daemon_submit :: proc(
	d: ^Daemon, tidx: int, spec: Model_Spec, prompt, cwd: string, atts: []string,
	steer := false, is_new := false, by := "", cli_prompt := "",
	prompt_at := -1, // answers a reply already in the chat (daemon_relay_turn, group_chat.odin)
	before := "", // if it has to wait: in front of this queued message (followup_queue.odin)
	no_queue := false, // .Queue then means it was not sent and not kept (agent_send.odin)
	is_tag_prompt := false,
	defer_sync := false,
	event_reply: ^Event_Turn_Reply = nil,
	from_note := false,
) -> Send_Choice {
	if len(by) == 0 && prompt_at < 0 do d.state.threads[tidx].relay_held = false // the person (or a schedule) speaks again
	th := &d.state.threads[tidx]
	// A message from its parent or a child, and any agent's steer, says who it is from (group_chat.odin).
	cli_prompt := cli_prompt
	if prompt_at < 0 && len(cli_prompt) == 0 && (group_relative(d, th, by) || (no_queue && len(by) > 0)) {
		asked := prompt
		if by == th.parent_id && len(th.result_schema) > 0 do asked = fmt.tprintf("%s\n\nWhen you are done, hand in the new result with diri_submit_result, in the same shape as before.", prompt) // session_result.odin
		cli_prompt = fam_frame_message(.Message, fam_session_title(d, by), by, asked)
	}

	// Main agent sees settled user-triggered group-chat replies append-only (100% prompt-cache safe!).
	main_sync_to := -1
	main_pend: [dynamic]int
	defer delete(main_pend)
	if prompt_at < 0 && len(cli_prompt) == 0 && len(th.parent_id) == 0 {
		cli_prompt = group_main_context_prompt(th, prompt, context.temp_allocator, &main_sync_to, &main_pend)
	}
	// If a prepared background compaction is ready and valid for this Claude turn, close any idle
	// warm standby process so the turn launches with the compacted fork session ID (bg_compaction.odin).
	if bg_compact_ready_valid(d, th, spec, prompt) {
		if ji := daemon_find_job(d, th.id); ji >= 0 && d.jobs[ji].live.warm && d.jobs[ji].live.idle && !live_may_lose(th, &d.jobs[ji]) {
			live_close_standby(&d.jobs[ji])
			_ = daemon_supersede_active_job(d, th.id)
		}
	}
	choice := live_choose(d, th, spec, cwd, steer)
	if steer || choice == .Live {
		reflex_sidecar_abort_for_thread(th.id)
	}
	if choice == .Live {
		bg_compact_cancel(d, th.id)
	}
	turn_by := fam_turn_by(d, th, by, steer)
	// Replies posted here for this agent go in front of what it is sent (group_chat.odin).
	relayed := prompt_at >= 0 ? prompt : group_relay_prompt(&d.state, tidx, len(cli_prompt) > 0 ? cli_prompt : prompt)
	if choice == .Live {
		if live_send(d, tidx, spec, prompt, cwd, atts, turn_by, relayed, prompt_at, by, no_resend = no_queue, defer_sync = defer_sync) {
			th = &d.state.threads[tidx]
			events_apply_turn_reply(th, event_reply)
			if prompt_at < 0 do group_task_from(th, by)
			if main_sync_to >= 0 do group_apply_main_sync(th, main_sync_to, main_pend[:])
			group_relay_taken(&d.state, th.id)
			return .Live
		}
		th = &d.state.threads[tidx]
		choice = live_choose(d, th, spec, cwd, steer) // its stdin just closed
		if choice == .Live do choice = .Queue // it is between two turns
	}
	if choice == .Queue {
		if no_queue do return choice
		if prompt_at >= 0 do return choice // never queued: daemon_relay_pump tries again when the turn ends
		_ = daemon_enqueue_message(d, tidx, spec, prompt, cwd, atts, by, steer && len(by) == 0, before, is_tag_prompt = is_tag_prompt, defer_sync = defer_sync, event_reply = event_reply)
	} else {
		events_apply_turn_reply(th, event_reply)
		if prompt_at < 0 do group_task_from(th, by)
		if main_sync_to >= 0 do group_apply_main_sync(th, main_sync_to, main_pend[:])
		group_relay_taken(&d.state, th.id)
		daemon_launch_thread_turn(d, tidx, spec, prompt, cwd, atts, is_new, user_mention = prompt_at < 0 ? fam_from_mention(th, by, no_queue) : {}, cli_prompt_override = relayed, turn_by = turn_by, prompt_at = prompt_at, defer_sync = defer_sync, from_note = from_note)
	}
	return choice
}

// Writes the message to the running process and shows it in the chat. False = nothing was sent.
@(private = "file")
live_send :: proc(d: ^Daemon, tidx: int, spec: Model_Spec, prompt, cwd: string, atts: []string, turn_by, cli_prompt: string, prompt_at := -1, by := "", no_resend := false, defer_sync := false) -> bool {
	th := &d.state.threads[tidx]
	ji := daemon_find_job(d, th.id)
	if ji < 0 do return false
	job := &d.jobs[ji]
	l := &job.live
	cli := mention_files_for_provider(len(cli_prompt) > 0 ? cli_prompt : prompt, spec.provider)
	if len(th.host) == 0 && plugin_skills_in_text(spec) do cli = plugin_skills_expand(cli) // plugin_agents.odin
	cli = prompt_with_attachments(cli, atts)
	if !journal_jid_ok(d.journal.pending_jid) {
		delete(d.journal.pending_jid)
		d.journal.pending_jid = journal_new_jid()
	}

	was_busy := live_unread(job) > 0 || !l.idle
	launch_spec := claude_modes_spec(model_resolve_for_launch(spec), th) // claude_modes.odin
	m := Live_Msg{model = strings.clone(launch_spec.id), effort = launch_spec.effort, no_resend = no_resend && was_busy}
	sent := false
	switch l.way {
	case .None:
	case .Claude_Stdin:
		m.key = strings.clone(d.journal.pending_jid)
		sent = live_claude_write(job, launch_spec, cli, m.key, atts, len(th.host) == 0 ? daemon_thread_cwd(d, th, cwd) : "")
	case .Codex_Turn:
		m.text = strings.clone(cli)
		m.images = codex_server_images(atts)
		m.audio = codex_server_audio(atts)
		sent = codex_server_live_send(d, job, &m, was_busy)
	case .Acp_Prompt:
		m.key, sent = acp_live_send(job, cli, atts)
	case .Pi_Rpc:
		m.text = strings.clone(cli)
		m.images = pi_pack_images(atts)
		sent = pi_live_send(job, &m, was_busy)
	}
	if !sent {
		live_msg_destroy(&m)
		return false
	}
	delete(l.suggestion)
	l.suggestion = ""
	if m.no_resend do m.by = strings.clone(by)
	fam_turn_started(th, turn_by, keep_report = was_busy)
	m.idx = daemon_append_turn(d, th, spec, prompt, cwd, atts, prompt_at < 0 ? fam_from_mention(th, by, no_resend) : {}, false, prompt_at)
	th.running = true
	l.idle = false
	l.warm = false
	l.idle_ms = 0
	append(&l.msgs, m)
	turn_resume_on_start(d, th, m.idx, spec, daemon_thread_cwd(d, th, cwd))
	if !defer_sync {
		daemon_save_soon(d) // daemon_fleet.odin
		daemon_state_soon(d)
	}
	return true
}

// ── Message bookkeeping ──────────────────────────────────────────────────────

// A new message: nothing of the last one's stream state applies.
@(private = "file")
live_point_at :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, idx: int) {
	now := diri_now_unix()
	fam_turn_report_clear(th)
	delete(job.live.suggestion)
	job.live.suggestion = ""
	job.msg_idx = idx
	job.got_text_delta, job.need_para_break, job.had_tool_steps = false, false, false
	job.turn_text_start, job.tool_step_count, job.duration_ms = 0, 0, 0
	job.started_at = now
	th.messages[idx].started_at = now
	job.live.fresh = false
	job.live.turn_ended = false
	job.live.closed_ms = 0
	live_empty_message(&th.messages[idx])
	codex_server_new_turn(job)
	acp_new_turn(job)
	pi_new_turn(job)
	journal_daemon_turn_open(d, th, idx)
	cua_turn_begin(job, job.live.effort)
	if len(job.remote_host) == 0 && idx > 0 && th.messages[idx - 1].from_user {
		checkpoint_turn_begin(th.id, daemon_thread_cwd(d, th, ""), checkpoint_turn_number(th.messages[:idx]))
	}
}

// A reply about to be written again from the start (only after a restart is there anything in it).
live_empty_message :: proc(m: ^Store_Message) {
	delete(m.text)
	m.text = strings.clone("")
	for s in m.steps do delete(s)
	clear(&m.steps)
	clear(&m.step_meta)
	m.worked_secs = 0
}

// The reply the agent moved on from keeps what it has.
@(private = "file")
live_leave_message :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job) {
	if job.live.fresh || job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	msg := &th.messages[job.msg_idx]
	daemon_set_worked(job, msg)
	if len(strings.trim_space(msg.text)) == 0 {
		delete(msg.text)
		msg.text = strings.clone(STEERED_TEXT)
		daemon_broadcast_replace_text(d, th.id, job.msg_idx, msg.text)
	}
	cua_turn_end(job, job.model_id, "steered")
}

// The agent has read a message: what it says from here on answers it. `key` "" = the oldest unread.
live_taken :: proc(d: ^Daemon, job: ^Daemon_Job, key: string) -> bool {
	l := &job.live
	at := -1
	for &m, i in l.msgs {
		if (m.taken && !m.replay) || m.own || (len(key) > 0 && m.key != key) do continue
		at = i
		break
	}
	if at < 0 do return false
	l.ready = true
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return false
	th := &d.state.threads[tidx]
	m := &l.msgs[at]
	m.taken, m.replay = true, false
	if m.idx == job.msg_idx do return true
	if m.idx < 0 || m.idx >= len(th.messages) do return false
	live_leave_message(d, th, job)
	if job.model_id != m.model {
		delete(job.model_id)
		job.model_id = strings.clone(m.model)
	}
	l.effort = m.effort
	live_point_at(d, th, job, m.idx)
	l.idle = false
	l.idle_ms = 0
	th.running = true
	daemon_save_soon(d)
	daemon_state_soon(d)
	return true
}

live_take_all :: proc(d: ^Daemon, job: ^Daemon_Job) {
	if !job.live.ready do return
	for live_unread(job) > 0 do if !live_taken(d, job, "") do break
}

// Drops unread tool steers (`no_resend`) once the running turn ended without reading them:
// removes their unanswered message pair from the chat and tells the sessions that sent them (agent_send.odin).
live_drop_no_resend :: proc(d: ^Daemon, job: ^Daemon_Job) -> int {
	l := &job.live
	tidx := store_find_thread(&d.state, job.thread_id)
	dropped := 0
	senders := make([dynamic]string, context.temp_allocator)
	i := 0
	for i < len(l.msgs) {
		m := &l.msgs[i]
		if m.taken || m.own || !m.no_resend {
			i += 1
			continue
		}
		asst_idx := m.idx
		sender := m.by
		if len(sender) == 0 && tidx >= 0 do sender = d.state.threads[tidx].parent_id // handed over by a daemon that let only the parent steer
		if len(sender) > 0 && !slice.contains(senders[:], sender) do append(&senders, strings.clone(sender, context.temp_allocator))
		live_msg_destroy(m)
		ordered_remove(&l.msgs, i)
		dropped += 1
		if tidx >= 0 {
			th := &d.state.threads[tidx]
			if asst_idx >= 0 && asst_idx < len(th.messages) && asst_idx != job.msg_idx &&
			   !th.messages[asst_idx].from_user && len(th.messages[asst_idx].text) == 0 && len(th.messages[asst_idx].steps) == 0 {
				lo := asst_idx
				if asst_idx > 0 && asst_idx - 1 > job.msg_idx && th.messages[asst_idx - 1].from_user {
					lo = asst_idx - 1
				}
				hi := asst_idx + 1
				removed := hi - lo
				journal_daemon_cut_range(d, th, lo, hi)
				for k := hi - 1; k >= lo; k -= 1 {
					store_message_destroy(&th.messages[k])
					ordered_remove(&th.messages, k)
				}
				if job.msg_idx >= hi do job.msg_idx -= removed
				for &other in l.msgs do if other.idx >= hi do other.idx -= removed
				if th.pending_ask.msg_idx >= hi do th.pending_ask.msg_idx -= removed
				for &a in th.tool_approvals do if a.msg_idx >= hi do a.msg_idx -= removed
				for &sc in th.setup_cards do if sc.after_msg >= hi do sc.after_msg -= removed
			}
		}
	}
	if dropped > 0 && tidx >= 0 {
		th := &d.state.threads[tidx]
		cid := strings.clone(th.id, context.temp_allocator)
		mid := strings.clone(len(th.model_id) > 0 ? th.model_id : model_default_id(), context.temp_allocator)
		for to in senders do group_relay_post(d, to, cid, mid, AGENT_STEER_UNREAD, .Message, agent_only = true)
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
	return dropped
}

// Before output of the main agent is added to a reply. After its turn ended and with nothing asked,
// the agent is speaking by itself (a subagent finished): that is a new message, above anything the
// person sent meanwhile that it has not read yet.
live_on_output :: proc(d: ^Daemon, job: ^Daemon_Job) {
	l := &job.live
	if !l.idle && !l.fresh && !l.turn_ended do return
	if l.turn_ended do live_settle(d, job, true)
	if l.idle && !l.self_sched_woke && job.provider == .Claude {
		claude_self_schedule_woke(&l.self_sched, live_now_ms())
		l.self_sched_woke = true
	}
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	l.idle = false
	l.warm = false
	l.idle_ms = 0
	l.turn_ended = false
	l.closed_ms = 0
	th.running = true
	if l.fresh {
		at, mi := len(th.messages), len(l.msgs)
		for &m, i in l.msgs {
			if m.taken && !m.replay do continue
			if m.own { // coming again after a restart: it is already in the chat
				m.replay = false
				live_point_at(d, th, job, m.idx)
				daemon_broadcast_state(d)
				return
			}
			at, mi = m.idx - 1, i
			break
		}
		at = clamp(at, 0, len(th.messages))
		inject_at(&th.messages, at, Store_Message{
			model_id = strings.clone(job.model_id),
			text     = strings.clone(""),
			jid      = fmt.aprintf("%s.a", journal_new_jid(context.temp_allocator)),
		})
		for &m in l.msgs do if m.idx >= at do m.idx += 1
		if th.pending_ask.msg_idx >= at do th.pending_ask.msg_idx += 1
		for &a in th.tool_approvals do if a.msg_idx >= at do a.msg_idx += 1
		for &sc in th.setup_cards do if sc.after_msg >= at do sc.after_msg += 1
		inject_at(&l.msgs, mi, Live_Msg{idx = at, taken = true, own = true, model = strings.clone(job.model_id), effort = l.effort})
		live_point_at(d, th, job, at)
	}
	daemon_broadcast_state(d)
}

// ── End of the main agent's turn ─────────────────────────────────────────────

// The main turn is over and background work goes on: the reply is finished, the process is not.
live_settle :: proc(d: ^Daemon, job: ^Daemon_Job, next_is_new: bool) {
	l := &job.live
	if l.idle do return
	l.idle = true
	l.self_sched_woke = false
	l.turn_ended = false
	l.closed_ms = 0
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	cua_turn_end(job, job.model_id, "ok")
	if job.msg_idx >= 0 && job.msg_idx < len(th.messages) && !l.fresh do daemon_set_worked(job, &th.messages[job.msg_idx])
	l.fresh = l.fresh || next_is_new
	th.running = false
	th.updated_at = diri_now_unix()
	th.last_provider = job.provider
	if job.codex == nil && job.acp == nil do daemon_usage_on_job_finish(d, th, job.provider)
	journal_daemon_turn_end(d, th, job)
	turn_resume_on_finish(d, th.id, true)
	// The reply is finished even though the process goes on: its parent gets it now, not when the
	// background work ends (live_finish no longer does it).
	_ = daemon_notify_completion_on_finish(d, th.id, job.stopped_by_user, job.exit_code)
	th = daemon_deliver_to_parent(d, job)
	events_on_turn_finish(d, th, job.msg_idx, job.stopped_by_user) // events_chat_guard.odin
	fam_turn_finished(d, th, job)
	fam_turn_report_clear(th)
	th.relay_check = true // group_chat.odin
	if job.failed do auto_resume_on_finish(th, job, th.updated_at) // the connection went; auto_resume.odin
	l.drain = len(th.queued) > 0 && !job.stopped_by_user && th.limit.resume_at == 0 && !auto_resume_holds_queue(th, job)
	daemon_save_soon(d)
	daemon_broadcast_done(d, th, job.msg_idx)
	daemon_state_soon(d)
	suggest_claude_start(d, job) // suggest_claude.odin
	if job.provider == .Claude && job.live.warm && !job.stopped_by_user && !job.failed && !job.limit.hit && !l.drain && l.bg == 0 && live_unread(job) == 0 {
		bg_compact_maybe_start(d, tidx) // bg_compaction.odin
	}
}

// The process of a turn that already ended is gone: only what waited for it is left to do.
live_finish :: proc(d: ^Daemon, job: ^Daemon_Job) -> (drain_tid: string) {
	acp_job_withdraw(d, job)
	codex_server_job_withdraw(d, job)
	pi_job_withdraw(d, job)
	checkpoint_turn_end(job.thread_id) // subagents may have edited files since
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return ""
	th := &d.state.threads[tidx]
	th.running = false
	th.updated_at = diri_now_unix()
	job.exit_code = 0 // the reply went to the parent when the turn ended (live_settle)
	th.relay_check = true // the process held the next turn back (group_chat.odin)
	ask_on_job_gone(d, job)
	turn_resume_on_finish(d, th.id, !job.stopped_by_user)
	daemon_save_soon(d)
	daemon_broadcast_done(d, th, job.msg_idx)
	daemon_state_soon(d)
	if !job.stopped_by_user && len(th.queued) > 0 && th.limit.resume_at == 0 && !auto_resume_holds_queue(th, job) do drain_tid = strings.clone(th.id, context.temp_allocator)
	if job.provider == .Claude && !job.stopped_by_user && !job.failed && !job.limit.hit && len(drain_tid) == 0 {
		bg_compact_maybe_start(d, tidx, job) // bg_compaction.odin
	}
	return drain_tid
}

// daemon_finish_job: messages written to the process that it ended without reading.
live_note_unread :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job) {
	if live_unread(job) == 0 do return
	for &m in job.live.msgs {
		if m.taken || m.own || m.idx == job.msg_idx || m.idx < 0 || m.idx >= len(th.messages) do continue
		msg := &th.messages[m.idx]
		if len(msg.text) == 0 && job.stopped_by_user {
			delete(msg.text)
			msg.text = strings.clone("(Stopped)")
		} else if !job.stopped_by_user && len(th.last_error) == 0 {
			th.last_error = fmt.aprintf("%s stopped before it read this message. Send it again.", model_spec_by_id(job.model_id).label)
		}
		journal_daemon_turn_open(d, th, m.idx) // closes the one before
	}
}

// Daemon loop, per job.
live_tick :: proc(d: ^Daemon, job: ^Daemon_Job) {
	l := &job.live
	if job.exited || l.way == .None do return
	now := live_now_ms()
	if l.replay_ms > 0 && now > l.replay_ms && !job.remote_replay {
		l.replay_ms = 0
		for &m in l.msgs do m.replay = false
		if l.fresh && !l.idle && live_unread(job) == 0 do live_settle(d, job, true)
	}
	if l.way == .Claude_Stdin && job.stdin_fd <= 0 && !l.idle && l.turn_ended {
		// Told to end after a turn and still there: settle after the grace.
		if l.closed_ms == 0 do l.closed_ms = now
		if now - l.closed_ms > LIVE_CLOSE_GRACE_MS do live_settle(d, job, true)
	}
	if l.way == .Claude_Stdin && claude_self_schedule_prune(&l.self_sched, now) {
		daemon_state_soon(d)
	}
	if l.idle && l.idle_ms == 0 && live_unread(job) == 0 {
		done := false
		switch l.way {
		case .Claude_Stdin: done = l.bg == 0 && claude_self_schedule_pending(&l.self_sched, now) == .None
		case .Codex_Turn:   done = len(l.children) == 0 && (job.codex == nil || (job.codex.sample_id == 0 && !codex_server_holds_open(job)))
		case .Acp_Prompt:   done = l.warm
		case .Pi_Rpc, .None: // its open request says when
		}
		if done do l.idle_ms = now
	}
	if l.idle_ms > 0 && job.stdin_fd > 0 && !side_daemon_waits(d, job.thread_id) {
		if l.way == .Claude_Stdin && claude_self_schedule_pending(&l.self_sched, now) != .None {
			l.idle_ms = 0
		} else {
			limit_ms := l.warm ? i64(LIVE_GROUP_WARM_MS) : i64(LIVE_IDLE_CLOSE_MS)
			if now - l.idle_ms >= limit_ms {
				live_close_standby(job)
				daemon_state_soon(d)
			}
		}
	}
	if tidx := store_find_thread_near(&d.state, job.thread_id, &job.thread_at); tidx >= 0 && live_main_busy(job) {
		th := &d.state.threads[tidx]
		spec := model_spec_by_id(job.model_id)
		spec.effort = l.effort
		if ok := live_takes_input(th, job, spec, "") || !live_may_lose(th, job); ok != l.steer_was {
			l.steer_was = ok
			daemon_state_soon(d)
		}
	}
}

// ── Claude ───────────────────────────────────────────────────────────────────

@(private = "file")
live_control :: proc(job: ^Daemon_Job, kind, request: string) -> bool {
	job.live.seq += 1
	return ask_job_write(job, fmt.tprintf(`{{"type":"control_request","request_id":"diri-%s-%d","request":%s}}`, kind, job.live.seq, request))
}

// Asks the CLI for its commands and skills (agent_commands.odin); its answer is a control_response.
live_claude_ask_commands :: proc(job: ^Daemon_Job) -> bool {
	return live_control(job, "init", `{"subtype":"initialize"}`)
}

// Asks what fills the context (context_usage.odin); its answer is a control_response.
live_claude_ask_context :: proc(job: ^Daemon_Job) -> bool {
	if job.live.way != .Claude_Stdin || job.stdin_fd <= 0 || job.exited || job.drain_only do return false
	return live_control(job, "context", `{"subtype":"get_context_usage","detail":"summary"}`)
}

// Tells the running process when the chat's Ultracode or Fast changed.
live_claude_modes :: proc(job: ^Daemon_Job, modes: Claude_Modes) -> bool {
	if modes == job.live.modes do return true
	live_control(job, "modes", claude_modes_request(modes)) or_return
	job.live.modes = modes
	return true
}

@(private = "file")
live_claude_write :: proc(job: ^Daemon_Job, spec: Model_Spec, prompt, key: string, attachments: []string = nil, cwd := "") -> bool {
	l := &job.live
	if spec.id != job.model_id {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"subtype":"set_model","model":`)
		json_write_str(&sb, spec.id)
		strings.write_byte(&sb, '}')
		live_control(job, "model", strings.to_string(sb)) or_return
	}
	if spec.effort != l.effort && spec.effort != .Default {
		live_control(job, "effort", fmt.tprintf(`{{"subtype":"apply_flag_settings","settings":{{"effortLevel":"%s"}}}}`, effort_wire(spec.effort))) or_return
	}
	live_claude_modes(job, spec.modes) or_return
	in_tool := !l.idle && len(l.tools) > 0
	skills: []Claude_Skill_Target
	if len(job.remote_host) == 0 && len(cwd) > 0 do skills = cmd_claude_skills_for(cwd)
	ask_job_write(job, ask_claude_user_message(prompt, key, l.idle || in_tool ? "" : "now", attachments, skills)) or_return
	if in_tool {
		l.want_bg = true
		for id in l.tools do live_claude_background(job, id)
	}
	return true
}

// Only the main agent's own tool: without an id this would reach into its subagents' tools too.
@(private = "file")
live_claude_background :: proc(job: ^Daemon_Job, tool_id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"subtype":"background_tasks","tool_use_id":`)
	json_write_str(&sb, tool_id)
	strings.write_byte(&sb, '}')
	_ = live_control(job, "background", strings.to_string(sb))
}

// Every stdout line of a Claude job, before it is read as chat output. True = not chat output.
live_claude_line :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) -> bool {
	l := &job.live
	if l.way != .Claude_Stdin do return false
	// It is still talking (it can start a turn by itself after its stdin closed): the grace that
	// ends a turn counts from its last line, not from the close (live_tick).
	l.closed_ms = 0
	has :: strings.contains
	is_delta := has(line, `"content_block_delta"`)
	if is_delta || has(line, `"parent_tool_use_id":"`) do return false
	val, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
	obj, ok := val.(json.Object)
	if err != .None || !ok do return false
	sub :: proc(o: json.Object, key: string) -> json.Object {
		v, _ := o[key].(json.Object)
		return v
	}
	content, _ := sub(obj, "message")["content"].(json.Array)
	switch json_obj_str(obj, "type", "") {
	case "control_response":
		r := sub(obj, "response")
		if side_daemon_response(d, r) do return true // side_chat_daemon.odin
		if strings.has_prefix(json_obj_str(r, "request_id", ""), "diri-init-") {
			if cmds, is_arr := sub(r, "response")["commands"].(json.Array); is_arr && json_obj_str(r, "subtype", "") == "success" {
				cmd_claude_commands(d, job, cmds) // agent_commands.odin
			}
			return true
		}
		if strings.has_prefix(json_obj_str(r, "request_id", ""), "diri-context-") {
			ctx_daemon_reply(d, job, r)
			return true
		}
		if json_obj_str(r, "subtype", "") == "error" && strings.has_prefix(json_obj_str(r, "request_id", ""), "diri-model-") {
			if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
				th := &d.state.threads[tidx]
				delete(th.last_error)
				th.last_error = strings.clone("Claude couldn't switch models and answered with the one before.")
			}
		}
		return true
	case "stream_event":
		ev := sub(obj, "event")
		if json_obj_str(ev, "type", "") == "content_block_start" {
			cb := sub(ev, "content_block")
			if json_obj_str(cb, "type", "") == "tool_use" do live_set_add(&l.tools, json_obj_str(cb, "id", ""))
		}
	case "assistant":
		now := live_now_ms()
		if l.idle && !l.self_sched_woke && len(content) > 0 {
			claude_self_schedule_woke(&l.self_sched, now)
			l.self_sched_woke = true
		}
		for v in content {
			c := v.(json.Object) or_continue
			if json_obj_str(c, "type", "") == "tool_use" do live_set_add(&l.tools, json_obj_str(c, "id", ""))
		}
		if claude_self_schedule_observe_content(&l.self_sched, "assistant", content, now) {
			l.idle_ms = 0
		}
	case "user":
		if json_obj_bool(obj, "isReplay", false) {
			// It is in Claude's session now, after the last kept block: a plain resume continues from
			// it, and one that still named the undone turn would be refused (thread_branch.odin).
			if live_taken(d, job, json_obj_str(obj, "uuid", "")) {
				if ti := store_find_thread(&d.state, job.thread_id); ti >= 0 do claude_resume_clear(&d.state.threads[ti])
			}
			l.want_bg = false
			return true
		}
		for v in content {
			c := v.(json.Object) or_continue
			if json_obj_str(c, "type", "") == "tool_result" do live_set_remove(&l.tools, json_obj_str(c, "tool_use_id", ""))
		}
		if claude_self_schedule_observe_content(&l.self_sched, "user", content, live_now_ms()) {
			l.idle_ms = 0
		}
	case "result":
		// Resumed after a Stop, it first closes the books on the subagents that were stopped.
		if !l.ready && json_obj_str(sub(obj, "origin"), "kind", "") == "task-notification" && (l.replay_ms == 0 || json_obj_int(obj, "num_turns", 1) == 0) do return true
		uuids, _ := obj["user_message_uuids"].(json.Array)
		for v in uuids do if s, is_s := v.(json.String); is_s do _ = live_taken(d, job, s)
		claude_modes_result(d, job, obj) // claude_modes.odin
	case "system":
		switch json_obj_str(obj, "subtype", "") {
		case "init":
			cmd_claude_init_line(d, job, obj) // agent_commands.odin
		case "background_tasks_changed":
			tasks, _ := obj["tasks"].(json.Array)
			l.bg = len(tasks)
			l.idle_ms = 0
			if commands := live_commands_write(tasks); commands != l.commands {
				delete(l.commands)
				l.commands = strings.clone(commands)
				daemon_broadcast_state(d)
			}
		case "task_started":
			// A command can only move to the background once it is registered.
			if l.want_bg && live_unread(job) > 0 && !json_obj_bool(obj, "is_backgrounded", true) {
				tool_id := json_obj_str(obj, "tool_use_id", "")
				for id in l.tools do if id == tool_id do live_claude_background(job, id)
			}
		}
	}
	return false
}

// The commands an agent left running, for the apps: "<started, unix s>\x1f<name>" each, "\x1e" between.
// Subagents are background tasks too; the apps know those from the chat (subagents.odin).
@(private = "file")
live_commands_write :: proc(tasks: json.Array) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for v in tasks {
		o := v.(json.Object) or_continue
		if json_obj_str(o, "task_type", "") != "local_bash" do continue
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, 0x1e)
		fmt.sbprintf(&sb, "%d\x1f", json_obj_i64(o, "start_time", 0) / 1000)
		for r in clip_utf8(strings.trim_space(json_obj_str(o, "description", "")), 160) do strings.write_rune(&sb, r < ' ' ? ' ' : r)
	}
	return strings.to_string(sb)
}

Live_Command :: struct {
	name:  string, // a view; "" = it has none
	since: i64,    // unix s, 0 = not known
}

// The next of a thread's running commands.
live_command_next :: proc(it: ^string) -> (c: Live_Command, ok: bool) {
	rec := strings.split_iterator(it, "\x1e") or_return
	i := strings.index_byte(rec, 0x1f)
	if i < 0 do return
	c.since, _ = strconv.parse_i64(rec[:i], 10)
	c.name = rec[i + 1:]
	return c, true
}

// On a `result`: keep the process for its background work, an unread message, or warm group-chat standby?
// Otherwise its stdin closes and it exits, as a plain `claude -p` run does.
live_claude_keeps :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) -> bool {
	l := &job.live
	if l.way != .Claude_Stdin || !l.ready || job.limit.hit || job.stopped_by_user do return false
	if live_unread(job) > 0 do return true
	if strings.contains(line, `"is_error":true`) do return false
	if l.bg > 0 do return true
	if claude_self_schedule_pending(&l.self_sched, live_now_ms()) != .None do return true
	return live_group_warm_keep(d, job)
}

// After a `result` line was applied to the reply.
live_claude_turn_over :: proc(d: ^Daemon, job: ^Daemon_Job) {
	l := &job.live
	for s in l.tools do delete(s)
	clear(&l.tools)
	l.want_bg = false
	switch {
	case l.way != .Claude_Stdin || !l.ready:
	case live_unread(job) > 0: // goes straight on to it
		if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 do live_leave_message(d, &d.state.threads[tidx], job)
		l.fresh = true
	case job.stdin_fd > 0 || l.bg > 0:
		live_settle(d, job, true)
	case l.fresh: // ended without another word
		live_settle(d, job, true)
	case: // stdin closed after this turn: wait briefly for the process to exit, then settle
		l.turn_ended = true
		l.closed_ms = 0
	}
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

live_handoff_write :: proc(sb: ^strings.Builder, job: ^Daemon_Job) {
	l := &job.live
	if l.way == .None && len(l.msgs) == 0 do return
	fmt.sbprintf(sb, `,"live":{{"way":%d,"ready":%v,"idle":%v,"fresh":%v,"turn_ended":%v,"drain":%v,"want_bg":%v,"bg":%d,"saw_sub":%v,"effort":%d,"modes":%d,"seq":%d,"msgs":`,
		int(l.way), l.ready, l.idle, l.fresh, l.turn_ended, l.drain, l.want_bg, l.bg, l.saw_sub, int(l.effort), transmute(u8)l.modes, l.seq)
	live_write_msgs(sb, job)
	strings.write_string(sb, `,"commands":`)
	json_write_str(sb, l.commands)
	if l.auto_compact > 0 do fmt.sbprintf(sb, `,"auto_compact":%d`, l.auto_compact)
	list :: proc(sb: ^strings.Builder, name: string, set: []string) {
		fmt.sbprintf(sb, `,"%s":[`, name)
		for s, i in set {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, s)
		}
		strings.write_byte(sb, ']')
	}
	list(sb, "tools", l.tools[:])
	list(sb, "children", l.children[:])
	claude_self_schedule_handoff_write(sb, &l.self_sched, l.self_sched_woke)
	strings.write_byte(sb, '}')
}

live_write_msgs :: proc(sb: ^strings.Builder, job: ^Daemon_Job) {
	strings.write_byte(sb, '[')
	for &m, i in job.live.msgs {
		if i > 0 do strings.write_byte(sb, ',')
		fmt.sbprintf(sb, `{{"idx":%d,"taken":%v,"own":%v,"no_resend":%v,"effort":%d,"key":`, m.idx, m.taken, m.own, m.no_resend, int(m.effort))
		json_write_str(sb, m.key)
		if len(m.by) > 0 {
			strings.write_string(sb, `,"by":`)
			json_write_str(sb, m.by)
		}
		strings.write_string(sb, `,"model":`)
		json_write_str(sb, m.model)
		strings.write_string(sb, `,"text":`)
		json_write_str(sb, m.taken ? "" : m.text)
		strings.write_string(sb, `,"images":`)
		json_write_str(sb, m.taken ? "" : m.images)
		if !m.taken && len(m.audio) > 0 {
			strings.write_string(sb, `,"audio":`)
			json_write_str(sb, m.audio)
		}
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

live_read_msgs :: proc(o: json.Object, job: ^Daemon_Job) {
	arr, _ := o["msgs"].(json.Array)
	for v in arr {
		mo := v.(json.Object) or_continue
		append(&job.live.msgs, Live_Msg{
			idx = json_obj_int(mo, "idx", -1), taken = json_obj_bool(mo, "taken", true), own = json_obj_bool(mo, "own", false),
			no_resend = json_obj_bool(mo, "no_resend", false), by = strings.clone(json_obj_str(mo, "by", "")),
			effort = Effort_Level(clamp(json_obj_int(mo, "effort", 0), 0, int(max(Effort_Level)))),
			key = strings.clone(json_obj_str(mo, "key", "")), model = strings.clone(json_obj_str(mo, "model", "")),
			text = strings.clone(json_obj_str(mo, "text", "")), images = strings.clone(json_obj_str(mo, "images", "")),
			audio = strings.clone(json_obj_str(mo, "audio", "")),
		})
	}
}

// A host's turn picked up after a restart: the whole stream comes again, so each reply is written
// again when its message turns up in it. Nothing is kept when the messages no longer fit the chat.
live_remote_adopt :: proc(job: ^Daemon_Job, th: ^Store_Thread, o: json.Object) {
	live_read_msgs(o, job)
	l := &job.live
	for &m in l.msgs {
		fits := m.idx > 0 && m.idx < len(th.messages) && !th.messages[m.idx].from_user
		if fits && !m.own && th.messages[m.idx].jid != fmt.tprintf("%s.a", m.key) do fits = false
		if !fits {
			live_destroy(l)
			return
		}
		m.replay = m.taken
	}
	if len(l.msgs) == 0 do return
	l.way = steer_way(job.provider, job.model_id, true)
	l.effort = l.msgs[0].effort
	l.modes = th.claude_modes
	l.replay_ms = live_now_ms() + LIVE_REPLAY_MS
}

// Absent for a job an older build started: it ends with its turn, as that build meant it to.
live_handoff_read :: proc(o: json.Object, job: ^Daemon_Job) {
	a, ok := o["live"].(json.Object)
	if !ok do return
	l := &job.live
	l.way = Steer_Way(clamp(json_obj_int(a, "way", 0), 0, int(max(Steer_Way))))
	l.effort = Effort_Level(clamp(json_obj_int(a, "effort", 0), 0, int(max(Effort_Level))))
	l.modes = transmute(Claude_Modes)u8(json_obj_int(a, "modes", 0) & 3)
	l.ready = json_obj_bool(a, "ready", false)
	l.idle = json_obj_bool(a, "idle", false)
	l.fresh = json_obj_bool(a, "fresh", false)
	l.turn_ended = json_obj_bool(a, "turn_ended", false)
	l.drain = json_obj_bool(a, "drain", false)
	l.want_bg = json_obj_bool(a, "want_bg", false)
	l.saw_sub = json_obj_bool(a, "saw_sub", false)
	l.bg = json_obj_int(a, "bg", 0)
	l.commands = strings.clone(json_obj_str(a, "commands", ""))
	l.seq = json_obj_int(a, "seq", 0)
	l.auto_compact = json_obj_i64(a, "auto_compact", 0)
	live_read_msgs(a, job)
	tools, _ := a["tools"].(json.Array)
	for v in tools do if s, is_s := v.(json.String); is_s do append(&l.tools, strings.clone(s))
	children, _ := a["children"].(json.Array)
	for v in children do if s, is_s := v.(json.String); is_s do append(&l.children, strings.clone(s))
	l.self_sched_woke = claude_self_schedule_handoff_read(a, &l.self_sched)
}

// ── The rule, over every provider ────────────────────────────────────────────

// Fails when any agent waits although its main agent is idle, or ends a subagent to steer.
@(test)
test_every_agent_sends_when_idle_and_keeps_subagents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Agent :: struct {p: Agent_Provider, model: string, remote: bool}
	agents := make([dynamic]Agent, 0, 32, context.temp_allocator)
	for p in Agent_Provider {
		if p == .Acp do continue
		append(&agents, Agent{p, "", false}, Agent{p, "", true})
	}
	for m in acp_agents() do append(&agents, Agent{.Acp, fmt.tprintf("%s%s", ACP_MODEL_PREFIX, m.id), false})
	for a in agents {
		way := steer_way(a.p, a.model, a.remote)
		takes := way != .None
		// Nothing running, whatever the setting.
		testing.expect_value(t, send_choose(false, false, false, false, false), Send_Choice.Start)
		for steer in ([2]bool{false, true}) {
			// Main agent idle, subagents running: into the process when there is a way in, never over it.
			got := send_choose(true, false, steer, takes, true)
			testing.expectf(t, got == (takes ? Send_Choice.Live : .Queue), "%v %s idle with subagents: %v", a.p, a.model, got)
			// Main agent idle, nothing running behind it: never waits.
			got = send_choose(true, false, steer, takes, false)
			testing.expectf(t, got != .Queue, "%v %s idle: %v", a.p, a.model, got)
		}
		// Mid-turn: a plain message waits, a steer gets through or waits, never ends a subagent.
		testing.expect_value(t, send_choose(true, true, false, takes, true), Send_Choice.Queue)
		testing.expectf(t, send_choose(true, true, true, takes, true) != .Restart, "%v %s steer ends a subagent", a.p, a.model)
	}
	// Only agents that were tried may take a message while running.
	testing.expect_value(t, steer_way(.Acp, "acp:goose", false), Steer_Way.None)
	testing.expect_value(t, steer_way(.Acp, "acp:unknown-agent", false), Steer_Way.None)
	testing.expect_value(t, steer_way(.Acp, "acp:opencode", false), Steer_Way.Acp_Prompt)
	testing.expect_value(t, steer_way(.Codex, "codex", true), Steer_Way.None)
}
