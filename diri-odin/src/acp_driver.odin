package diri

// Agent Client Protocol chat driver: any ACP agent (acp_catalog.odin) in a chat thread.
//
// Wire (ACP v1, agentclientprotocol.com): JSON-RPC 2.0, one message per line, over the agent's
// stdin/stdout. stderr is the agent's log and only feeds the error line.
//
// One agent process per turn, the same lifecycle as the native drivers, so Stop, steering,
// queueing, the daemon upgrade handoff and app quit all work unchanged:
//   initialize -> session/load (saved session, agent supports it) | session/new
//   -> session/prompt -> its response ends the turn -> close stdin (kill after a grace period).
// session/load replays the old conversation as session/update notifications; the thread already
// has it, so updates are read only once the prompt is sent. When load fails or the agent cannot
// load, a new session gets the recent turns as context (build_effective_prompt).
//
// session/update -> the thread's existing model:
//   agent_message_chunk          text delta
//   agent_thought_chunk          one Thinking step per thought block: its first line names it, and
//                                the whole thought streams into its detail (the page shows it as it comes)
//   tool_call / tool_call_update one step per call, relabelled in place as it updates;
//                                "Failed: ..." when it fails; diffs name the edited file
//   plan                         todos (agent_events.odin) + an "Updated plan" step
//   usage_update                 context window gauge
//   available_commands_update    the composer's "/" menu (agent_commands.odin)
//   others (modes, config, session info, user chunks) are not shown.
// session/request_permission goes to the approval seam (approval_hook.odin). Without an approval
// UI the driver allows once, as the native chats run today.
// fs/* and terminal/* are declined in initialize; agents then use their own tools. Any request
// Diri does not serve gets a JSON-RPC "method not found" error, never silence.
// Stop sends session/cancel and waits up to ACP_CANCEL_GRACE_MS for the agent to end the turn.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

ACP_PROTOCOL_VERSION :: 1
ACP_CANCEL_GRACE_MS  :: 3000
ACP_CLOSE_GRACE_MS   :: 2000
GEMINI_SAFETY_POLL_MS :: 2000 // how often acp_job_tick checks agy's log for a content-safety doom loop
ACP_MAX_TOOLS        :: 128
ACP_THOUGHT_LABEL    :: 72
ACP_THOUGHT_MAX      :: 64 * 1024 // what one thought keeps; the detail keeps its last 32 KB

// Where the conversation with the agent is. One request is out at a time, and each step holds the
// id of the one it waits for, so an answer to anything else is never taken for it.
Acp_Phase :: union #no_nil {
	Acp_Init,
	Acp_Load,
	Acp_Resume,
	Acp_Fork,
	Acp_New,
	Acp_Set,
	Acp_Prompt,
	Acp_Closing,
}

Acp_Init :: struct {id: int}   // initialize
Acp_Load :: struct {id: int}   // session/load
Acp_Resume :: struct {id: int} // session/resume
Acp_Fork :: struct {id: int}   // session/fork
Acp_New :: struct {id: int}    // session/new

Acp_Setting :: enum u8 {Model, Effort, Mode} // in the order they are sent

Acp_Set :: struct { // session/set_model, session/set_config_option or session/set_mode
	id:   int,
	what: Acp_Setting,
}

Acp_Prompt :: struct { // session/prompt: updates are the turn
	id:           int,
	cancel_at_ms: i64, // asked to stop; 0 = no
	quiet_ms:     i64, // since when it has said nothing after text; 0 = it is at something
	said:         bool, // agy: the model response that text belongs to is complete
}

Acp_Closing :: struct { // turn over, stdin closed
	at_ms:        i64,
	answered:     bool, // session/prompt was answered
	prompt_id:    int, // the prompt it closed on, whose answer may still come; 0 = none was sent
	cancel_at_ms: i64,
}

Acp_Tool :: struct {
	id, kind, title, detail, path: string,
	old_text, new_text, output:    string,
	line_start:                    i32,
	new_file:                      bool,
	failed:                        bool,
	open:                          bool,   // running
	background:                    bool,   // agy: open, and the agent has gone on without it
	denied:                        bool,   // the permission was refused (by the person, the mode, or the agent's check)
	mcp_server, mcp_tool:          string, // agy's call_mcp_tool or eager mcp_<server>_<tool>
	is_update_steps:               bool,   // agy update_steps -> live plan checklist (not a raw step)
	sub_launched:                  bool,   // emitted \x1eS subagent launch record
	sub_settled:                   bool,   // emitted \x1eR subagent result record
	sub_started_ms:                i64,    // launch timestamp for \x1eR elapsed duration
	sub_child_sid:                 string, // child conversation_id when reported
	sub_ids:                       [dynamic]string, // emitted subagent record ids (1 or batch)
	sub_last_detail:               string, // last child activity emitted via \x1eC
}

Acp_Perm_Option :: struct {
	id, name, kind: string,
}

Acp_Pending_Perm :: struct {
	rpc_id:     string, // the agent's request id, as raw JSON
	request_id: string, // Diri's id for the approval seam or pending_ask
	options:    [dynamic]Acp_Perm_Option,
	tool_call:  string, // toolCallId the request is about, to mark it denied
	is_ask:     bool,   // agy interaction_* question routed to pending_ask (never a tool approval)
}

Acp_Run :: struct {
	phase:          Acp_Phase,
	next_id:        int,
	agent:          string, // model ID, "acp:<id>"
	cwd:            string,
	session_id:     string,
	load_sid:       string, // saved session to load/resume; "" = new
	fork_sid:       string, // parent session to branch via session/fork; "" = none
	prompt:         string, // prompt for a loaded/resumed/forked session
	fresh_prompt:   string, // prompt for a new session (carries the recent turns when resuming/forking failed)
	images:         string, // image attachments for the initial prompt, one path per line
	audio:          string, // audio attachments (.wav/.m4a) for the initial prompt, one path per line
	add_dirs:       [dynamic]string, // additionalDirectories (attachment folders)
	can_load:       bool,
	can_resume:     bool,   // initialize advertised sessionCapabilities.resume
	can_fork:       bool,   // initialize advertised sessionCapabilities.fork
	can_add_dirs:   bool,   // initialize advertised sessionCapabilities.additionalDirectories
	can_image:      bool,   // initialize advertised agentCapabilities.promptCapabilities.image
	can_audio:      bool,   // initialize advertised agentCapabilities.promptCapabilities.audio
	can_mcp_http:   bool,   // initialize advertised agentCapabilities.mcpCapabilities.http
	can_mcp_sse:    bool,   // initialize advertised agentCapabilities.mcpCapabilities.sse
	can_continue:   bool,   // agy 1.5+ accepts a follow-up session/prompt
	can_eager_mcp:  bool,   // agy 1.5.26+ accepts _meta.antigravity.eagerMcpServers
	continued:      bool,   // one automatic continuation per user turn
	model_replied:  bool,   // current prompt only, excluding session/load replay
	db_start_idx:   i64,    // agy SQLite step index snapshot before session/prompt (-1 = none)
	gemini_poll_ms: i64,    // acp_now_ms of the last content-safety doom-loop poll (0 = not yet)
	poisoned:       bool,   // saved session is poisoned; cleared so next turn starts fresh
	stop_reason:    string,
	error:          string,
	killed:         bool,
	thought_step:   int, // step index of the open thought block, -1 = none
	thought_msg:    int, // the message that step is in
	thought:        [dynamic]u8,
	tools:          [dynamic]Acp_Tool,
	perms:          [dynamic]Acp_Pending_Perm,
	perm_seq:       int,
	mcp_exe:        string, // Diri MCP server offered in session/new|load ("" = none)
	mcp_sock:       string,
	mcp_cua:         string, // cua binary offered as diri-computer-use ("" = not installed)
	mcp_shared:      string, // `,{…}` stdio-bridged entries for Diri's shared MCP servers; not handed off, it holds a token
	mcp_shared_http: string, // `,{…}` native HTTP entries used only when agent advertises mcpCapabilities.http: true
	provider:       Agent_Provider, // .Acp, .Gemini (`agy acp`), or .Grok (`grok agent stdio` / `cursor-agent acp`)
	yolo_mode:      bool,           // Grok Build: pass _meta.yoloMode=true in session/new|load for Full access
	set_model:      string, // sent as session/set_model before the prompt ("" = none)
	no_models:      bool,   // agy opened the session without a model list: it could not reach Google
	model_way:      Acp_Model_Way,
	model_option:   string, // .Config: the option set_model goes to
	set_effort:     Effort_Level, // sent as session/set_config_option(thought_level) before the prompt (.Default = none)
	effort_option:  string,       // configId reported by the agent for thought_level (e.g. "effort")
	effort_avail:   Effort_Set,   // effort levels the agent reported for the active model
	set_mode:       string, // sent as session/set_mode before the prompt ("" = none)
	use_fresh:      bool,   // the prompt goes to a new session (fresh_prompt)
	denied:         bool,   // a tool was refused this turn
	says:           string, // messageId of the text being written: another one is the agent's next step
	spawned:        bool,   // agy: the turn's request stays open while a subagent it started runs
}

@(private = "file")
acp_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// ── Lifetime ─────────────────────────────────────────────────────────────────

@(private = "file")
acp_tool_destroy :: proc(t: ^Acp_Tool) {
	delete(t.id); delete(t.kind); delete(t.title); delete(t.detail); delete(t.path)
	delete(t.old_text); delete(t.new_text); delete(t.output)
	delete(t.mcp_server); delete(t.mcp_tool); delete(t.sub_child_sid); delete(t.sub_last_detail)
	for s in t.sub_ids do delete(s)
	delete(t.sub_ids)
	t^ = {}
}

@(private = "file")
acp_perm_destroy :: proc(p: ^Acp_Pending_Perm) {
	delete(p.rpc_id)
	delete(p.request_id)
	delete(p.tool_call)
	for &o in p.options {
		delete(o.id); delete(o.name); delete(o.kind)
	}
	delete(p.options)
	p^ = {}
}

acp_run_free :: proc(j: ^Daemon_Job) {
	r := j.acp
	if r == nil do return
	delete(r.agent); delete(r.cwd); delete(r.session_id); delete(r.load_sid); delete(r.fork_sid)
	delete(r.prompt); delete(r.fresh_prompt); delete(r.images); delete(r.audio); delete(r.stop_reason); delete(r.error)
	delete(r.mcp_exe); delete(r.mcp_sock); delete(r.mcp_cua); delete(r.mcp_shared); delete(r.mcp_shared_http)
	delete(r.set_model); delete(r.model_option); delete(r.effort_option); delete(r.set_mode); delete(r.says)
	for ad in r.add_dirs do delete(ad)
	delete(r.add_dirs)
	delete(r.thought)
	for &t in r.tools do acp_tool_destroy(&t)
	delete(r.tools)
	for &p in r.perms do acp_perm_destroy(&p)
	delete(r.perms)
	free(r)
	j.acp = nil
}

// ── Thread fields (state.json) ───────────────────────────────────────────────

acp_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	if len(t.acp_sid) == 0 do return
	strings.write_string(sb, ",\"acp_agent\":")
	json_write_str(sb, t.acp_agent)
	strings.write_string(sb, ",\"acp_sid\":")
	json_write_str(sb, t.acp_sid)
}

acp_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	th.acp_agent = strings.clone(json_obj_str(tobj, "acp_agent", ""))
	th.acp_sid = strings.clone(json_obj_str(tobj, "acp_sid", ""))
}

// Before a turn's prompt is built: a session belongs to one agent, so switching agents drops it
// (the new agent gets the recent turns instead). Returns the prompt to use if the saved session
// cannot be loaded ("" = same as the normal prompt).
acp_launch_prepare :: proc(th: ^Store_Thread, spec: Model_Spec, prompt: string, attachments: []string) -> string {
	if spec.provider == .Codex do return codex_server_launch_prepare(th, spec, prompt, attachments) // codex_server.odin
	if spec.provider == .Gemini && len(th.host) == 0 { // gemini_acp.odin
		if sid, _ := thread_resume_sid(th, .Gemini); len(sid) > 0 {
			saved_g, saved_f := th.gemini_sid, th.fork_from_sid
			th.gemini_sid, th.fork_from_sid = "", ""
			fresh := build_effective_prompt(th, .Gemini, prompt, context.temp_allocator, attachments, target_model_id = spec.id)
			th.gemini_sid, th.fork_from_sid = saved_g, saved_f
			return fresh
		}
	}
	if spec.provider == .Grok && len(th.host) == 0 && len(thread_provider_sid(th, .Grok)) > 0 { // grok_build.odin
		saved_g, saved_a := th.grok_sid, th.acp_sid
		th.grok_sid, th.acp_sid = "", ""
		fresh := build_effective_prompt(th, .Grok, prompt, context.temp_allocator, attachments, target_model_id = spec.id)
		th.grok_sid, th.acp_sid = saved_g, saved_a
		return fresh
	}
	if spec.provider != .Acp do return ""
	if base, _ := acp_model_split(spec.id); th.acp_agent != base { // another model of the same agent keeps the session
		delete(th.acp_sid)
		th.acp_sid = ""
	}
	if len(th.acp_sid) == 0 do return ""
	saved := th.acp_sid
	th.acp_sid = ""
	fresh := build_effective_prompt(th, .Acp, prompt, context.temp_allocator, attachments, target_model_id = spec.id)
	th.acp_sid = saved
	return fresh
}

// ── Wire helpers ─────────────────────────────────────────────────────────────

@(private = "file")
acp_send :: proc(job: ^Daemon_Job, line: string) -> bool {
	if job.stdin_fd <= 0 do return false
	if !daemon_job_send_line(job.stdin_fd, line) { // daemon_out.odin: queued, never waits for the agent
		diri_fd_close(job.stdin_fd)
		job.stdin_fd = -1
		return false
	}
	return true
}

@(private = "file")
acp_request :: proc(job: ^Daemon_Job, method: string, params: string) -> int {
	r := job.acp
	r.next_id += 1
	id := r.next_id
	_ = acp_send(job, fmt.tprintf(`{{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}}`, id, method, params))
	return id
}

acp_reply :: proc(job: ^Daemon_Job, raw_id: string, result: string) {
	_ = acp_send(job, fmt.tprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, raw_id, result))
}

@(private = "file")
acp_reply_error :: proc(job: ^Daemon_Job, raw_id: string, code: int, msg: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	fmt.sbprintf(&sb, `{{"jsonrpc":"2.0","id":%s,"error":{{"code":%d,"message":`, raw_id, code)
	json_write_str(&sb, msg)
	strings.write_string(&sb, "}}")
	_ = acp_send(job, strings.to_string(sb))
}

// The id of an incoming request as raw JSON (number or string), so the reply echoes it exactly.
@(private = "file")
acp_raw_id :: proc(v: json.Value) -> (string, bool) {
	#partial switch x in v {
	case json.Integer: return fmt.tprintf("%d", x), true
	case json.Float:   return fmt.tprintf("%d", i64(x)), true
	case json.String:
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		json_write_str(&sb, x)
		return strings.to_string(sb), true
	}
	return "", false
}

@(private = "file")
acp_obj :: proc(o: json.Object, key: string) -> (json.Object, bool) {
	v, has := o[key]
	if !has do return nil, false
	r, ok := v.(json.Object)
	return r, ok
}

@(private = "file")
acp_arr :: proc(o: json.Object, key: string) -> (json.Array, bool) {
	v, has := o[key]
	if !has do return nil, false
	r, ok := v.(json.Array)
	return r, ok
}

acp_mcp_servers :: proc(r: ^Acp_Run, thread_id: string) -> string {
	if len(r.mcp_exe) == 0 || len(r.mcp_sock) == 0 do return "[]"
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `[{"name":"diri","command":`)
	json_write_str(&sb, r.mcp_exe)
	strings.write_string(&sb, `,"args":["--mcp","--sock",`)
	json_write_str(&sb, r.mcp_sock)
	strings.write_string(&sb, `],"env":[`)
	pairs := [?][2]string{{"DIRI_SOCKET", r.mcp_sock}, {"DIRIJOR_SOCKET", r.mcp_sock}, {"DIRI_SESSION_ID", thread_id}, {"DIRIJOR_SESSION_ID", thread_id}}
	for p, i in pairs {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		json_write_str(&sb, p[0])
		strings.write_string(&sb, `,"value":`)
		json_write_str(&sb, p[1])
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	if len(r.mcp_cua) > 0 {
		strings.write_string(&sb, `,{"name":`)
		json_write_str(&sb, CUA_MCP_SERVER_NAME)
		strings.write_string(&sb, `,"command":`)
		json_write_str(&sb, r.mcp_cua)
		strings.write_string(&sb, `,"args":["mcp"],"env":[{"name":"CUA_DRIVER_EMBEDDED","value":"1"},{"name":"CUA_DRIVER_RS_TELEMETRY_ENABLED","value":"0"},{"name":"CUA_DRIVER_HOST_BUNDLE_ID","value":`)
		json_write_str(&sb, CUA_HOST_BUNDLE_ID)
		strings.write_string(&sb, "}")
		agent_lbl := r.provider == .Gemini ? "Gemini" : (r.provider == .Grok ? "Grok Build" : "Agent")
		fast_exec := model_is_fast_executor(len(r.set_model) > 0 ? r.set_model : r.agent)
		cua_pairs := [5][2]string{
			{"DIRI_SESSION_ID", thread_id},
			{"DIRI_SOCKET", r.mcp_sock},
			{"DIRI_CUA_AGENT", agent_lbl},
			{"DIRI_CUA_LABEL", agent_lbl},
			{"DIRI_CUA_FAST_WORKER", fast_exec ? "1" : ""},
		}
		for cp in cua_pairs {
			if len(cp[1]) == 0 do continue
			strings.write_string(&sb, `,{"name":`)
			json_write_str(&sb, cp[0])
			strings.write_string(&sb, `,"value":`)
			json_write_str(&sb, cp[1])
			strings.write_string(&sb, "}")
		}
		if r.provider == .Gemini {
			strings.write_string(&sb, `,{"name":"` + CUA_TINT_ENV + `","value":`)
			json_write_str(&sb, cua_tint_for_agent(.Agy))
			strings.write_string(&sb, "}")
		}
		strings.write_string(&sb, "]}")
	}
	if r.can_mcp_http && len(r.mcp_shared_http) > 0 {
		strings.write_string(&sb, r.mcp_shared_http) // native Streamable HTTP when agent advertised mcpCapabilities.http: true
	} else {
		strings.write_string(&sb, r.mcp_shared) // bridged through --mcp-proxy stdio for stdio-only ACP agents
	}
	strings.write_byte(&sb, ']')
	return strings.to_string(sb)
}

// ── Turn ─────────────────────────────────────────────────────────────────────

// Adds parent directories of `attachments` (plus the Office extracted-text cache dir when any
// Office document is attached) to `r.add_dirs` so `fs/read_text_file` can read them.
acp_add_readable_dirs :: proc(r: ^Acp_Run, attachments: []string) {
	if r == nil || len(attachments) == 0 do return
	for dir in ask_collect_readable_dirs(attachments, context.temp_allocator) {
		if len(dir) == 0 || dir == r.cwd do continue
		dup := false
		for existing in r.add_dirs do if existing == dir { dup = true; break }
		if !dup do append(&r.add_dirs, strings.clone(dir))
	}
}

// JSON-RPC `initialize` request (id=1) shared by cold start and speculative prewarm.
acp_initialize_line :: proc(suggest: bool, allocator := context.temp_allocator) -> string {
	suggestions := suggest ? `,"session":{"promptSuggestions":{}}` : ""
	return fmt.aprintf(
		`{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"protocolVersion":%d,"clientCapabilities":{{"fs":{{"readTextFile":false,"writeTextFile":false}},"terminal":false%s}},"clientInfo":{{"name":"diri","title":"Diri","version":"%s"}}}}}}`,
		ACP_PROTOCOL_VERSION, suggestions, len(DIRI_BUILD_TAG) > 0 ? DIRI_BUILD_TAG : "dev",
		allocator = allocator,
	)
}

// Starts the handshake on a freshly spawned agent (or adopts a prewarmed process that already
// sent `initialize` with id=1 when `init_sent` is true). `prompt` is the turn's prompt;
// `fresh_prompt` (may be "") the one to use if the saved session cannot be loaded.
acp_job_begin :: proc(d: ^Daemon, job: ^Daemon_Job, prompt, fresh_prompt, cwd: string, effort: Effort_Level = .Default, attachments: []string = nil, readable_attachments: []string = nil, init_sent: bool = false) {
	r := new(Acp_Run)
	job.acp = r
	r.thought_step = -1
	r.db_start_idx = -1
	r.provider = job.provider == .Gemini ? .Gemini : (job.provider == .Grok ? .Grok : .Acp)
	agent, want := acp_model_split(job.model_id)
	r.agent = strings.clone(agent)
	if r.provider == .Acp {
		r.set_model = strings.clone(want)
		r.set_effort = effort
	}
	r.cwd = strings.clone(cwd)
	r.prompt = strings.clone(prompt)
	r.fresh_prompt = strings.clone(len(fresh_prompt) > 0 ? fresh_prompt : prompt)
	r.images = prompt_image_paths_nl(attachments)
	r.audio = prompt_audio_paths_nl(attachments)
	dir_src := len(readable_attachments) > 0 ? readable_attachments : attachments
	acp_add_readable_dirs(r, dir_src)
	if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
		th := &d.state.threads[tidx]
		job.live.suggest = prompt_suggestion_enabled(d, th)
		if r.provider == .Gemini {
			if sid, is_fork := thread_resume_sid(th, .Gemini); len(sid) > 0 {
				if is_fork {
					r.fork_sid = strings.clone(sid)
				} else {
					r.load_sid = strings.clone(sid) // also the ids `agy -p` wrote
				}
			}
		} else if r.provider == .Grok {
			r.load_sid = strings.clone(thread_provider_sid(th, .Grok)) // also legacy acp:cursor/grok-build ids
		} else if th.acp_agent == agent {
			r.load_sid = strings.clone(th.acp_sid)
		}
		if note := undone_note(th, r.load_sid, r.prompt); len(note) > 0 {
			noted := strings.concatenate({note, r.prompt})
			delete(r.prompt)
			r.prompt = noted
		}
	}
	if len(d.sock_path) > 0 {
		r.mcp_exe = strings.clone(mcp_resolve_exe_path(""))
		r.mcp_sock = strings.clone(d.sock_path)
		if cua, found := computer_use_discover_binary("", context.temp_allocator); found do r.mcp_cua = strings.clone(cua)
		// Diri's shared servers: prepare both native HTTP (for agents advertising mcpCapabilities.http)
		// and stdio-bridged `--mcp-proxy` entries (fallback for stdio-only ACP agents).
		if plan, has := mcpx_inject_plan(job.thread_id); has {
			if len(r.mcp_exe) > 0 do r.mcp_shared = strings.clone(mcpx_acp_entries(&plan, r.mcp_exe))
			r.mcp_shared_http = strings.clone(mcpx_acp_http_entries(&plan))
		}
	}
	r.next_id = 1
	if !init_sent {
		_ = acp_send(job, acp_initialize_line(job.live.suggest))
	}
	r.phase = Acp_Init{1}
}

@(private = "file")
acp_session_params :: proc(r: ^Acp_Run, thread_id: string, sid: string) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_byte(&sb, '{')
	if len(sid) > 0 {
		strings.write_string(&sb, `"sessionId":`)
		json_write_str(&sb, sid)
		strings.write_byte(&sb, ',')
	}
	strings.write_string(&sb, `"cwd":`)
	json_write_str(&sb, len(r.cwd) > 0 ? r.cwd : "/")
	if r.can_add_dirs && len(r.add_dirs) > 0 {
		strings.write_string(&sb, `,"additionalDirectories":[`)
		for ad, i in r.add_dirs {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, ad)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_string(&sb, `,"mcpServers":`)
	strings.write_string(&sb, acp_mcp_servers(r, thread_id))
	eager := gemini_eager_mcp_servers(r)
	if r.yolo_mode || len(eager) > 0 {
		strings.write_string(&sb, `,"_meta":{`)
		wrote_meta := false
		if r.yolo_mode {
			strings.write_string(&sb, `"yoloMode":true`)
			wrote_meta = true
		}
		if len(eager) > 0 {
			if wrote_meta do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"antigravity":{"eagerMcpServers":[`)
			for srv, i in eager {
				if i > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, srv)
			}
			strings.write_string(&sb, `]}`)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
acp_send_prompt :: proc(job: ^Daemon_Job, text: string, images_nl := "", audio_nl := "") -> bool {
	r := job.acp
	if r.provider == .Gemini && len(r.session_id) > 0 {
		r.db_start_idx = gemini_session_db_last_idx(r.session_id)
	}
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"sessionId":`)
	json_write_str(&sb, r.session_id)
	strings.write_string(&sb, `,"prompt":[{"type":"text","text":`)
	json_write_str(&sb, text)
	strings.write_byte(&sb, '}')
	if r.can_image && len(images_nl) > 0 {
		budget := PROMPT_IMAGE_MAX_B64_BYTES
		_ = prompt_images_write_acp_nl(&sb, images_nl, &budget)
	}
	if r.can_audio && len(audio_nl) > 0 {
		audio_budget := PROMPT_ACP_AUDIO_MAX_BYTES
		_ = prompt_audio_write_acp_nl(&sb, audio_nl, &audio_budget)
	}
	strings.write_string(&sb, "]}")
	delete(job.live.suggestion)
	job.live.suggestion = ""
	r.model_replied = false
	r.phase = Acp_Prompt{id = acp_request(job, "session/prompt", strings.to_string(sb))}
	return job.stdin_fd > 0
}

// ── Messages into the running process (live_turns.odin) ──────────────────────

acp_takes_input :: proc(job: ^Daemon_Job) -> bool {
	if job.acp == nil do return false
	p := job.acp.phase.(Acp_Prompt) or_return
	return p.cancel_at_ms == 0
}

// A second session/prompt. Agents that take one answer the first and go on with both in mind.
acp_live_send :: proc(job: ^Daemon_Job, text: string, attachments: []string = nil) -> (key: string, ok: bool) {
	imgs := prompt_image_paths_nl(attachments, context.temp_allocator)
	auds := prompt_audio_paths_nl(attachments, context.temp_allocator)
	if !acp_send_prompt(job, text, imgs, auds) do return "", false
	return fmt.aprintf("%d", job.acp.phase.(Acp_Prompt).id), true
}

// Ending the process could end a subagent: agy said it started one, or a tool is open that is not
// plainly a command, a file or the web (OpenCode's `task` is "think"; others name theirs freely).
acp_may_have_subagents :: proc(job: ^Daemon_Job) -> bool {
	r := job.acp
	if r == nil do return false
	_ = r.phase.(Acp_Prompt) or_return
	if r.spawned do return true
	for &t in r.tools {
		if !t.open do continue
		switch t.kind {
		case "execute", "read", "edit", "delete", "move", "search", "fetch":
		case: return true
		}
	}
	return false
}

// What belongs to one reply (live_point_at).
acp_new_turn :: proc(job: ^Daemon_Job) {
	r := job.acp
	if r == nil do return
	delete(r.error)
	r.error = ""
	r.continued = false
	r.denied = false
	acp_end_thought(r)
}

// The agent began a step after a message was sent: it has read the message.
@(private = "file")
acp_step_begins :: proc(d: ^Daemon, job: ^Daemon_Job, says: string, new_tool: bool) {
	r := job.acp
	step := new_tool || (len(says) > 0 && says != r.says)
	if step do live_take_all(d, job)
	if len(says) > 0 && says != r.says {
		// agy calls the model again only once every tool has returned or gone to the background.
		if r.provider == .Gemini do for &t in r.tools do if t.open && !t.sub_launched do t.background = true
		delete(r.says)
		r.says = strings.clone(says)
	}
	if job.live.idle {
		job.live.fresh |= step // speaking by itself; the same step going on is still the last reply
		live_on_output(d, job)
	}
}

// The message went out to the agent, so taking it back leaves it in the session.
acp_was_asked :: proc(job: ^Daemon_Job) -> bool {
	if job.acp == nil do return false
	#partial switch p in job.acp.phase {
	case Acp_Prompt:  return true
	case Acp_Closing: return p.prompt_id != 0
	}
	return false
}

// A session is open: set the model and mode it needs, then send the prompt.
@(private = "file")
acp_after_session :: proc(job: ^Daemon_Job) {
	r := job.acp
	params :: proc(r: ^Acp_Run, key, val: string) -> string {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"sessionId":`)
		json_write_str(&sb, r.session_id)
		fmt.sbprintf(&sb, `,"%s":`, key)
		json_write_str(&sb, val)
		strings.write_byte(&sb, '}')
		return strings.to_string(sb)
	}
	set_next :: proc(job: ^Daemon_Job, what: Acp_Setting, method, params: string) {
		job.acp.phase = Acp_Set{id = acp_request(job, method, params), what = what}
	}
	left := bit_set[Acp_Setting]{.Model, .Effort, .Mode} // still to send
	if set, ok := r.phase.(Acp_Set); ok {
		switch set.what {
		case .Model:  left = {.Effort, .Mode}
		case .Effort: left = {.Mode}
		case .Mode:   left = {}
		}
	}
	switch {
	case .Model in left && len(r.set_model) > 0:
		if r.model_way == .Config {
			opt := fmt.tprintf(`%s,"configId":`, strings.trim_suffix(params(r, "value", r.set_model), "}"))
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, opt)
			json_write_str(&sb, r.model_option)
			strings.write_byte(&sb, '}')
			set_next(job, .Model, "session/set_config_option", strings.to_string(sb))
		} else {
			set_next(job, .Model, "session/set_model", params(r, "modelId", r.set_model))
		}
	case .Effort in left && r.set_effort != .Default && len(r.effort_option) > 0 && r.set_effort in r.effort_avail:
		opt := fmt.tprintf(`%s,"configId":`, strings.trim_suffix(params(r, "value", effort_wire(r.set_effort)), "}"))
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, opt)
		json_write_str(&sb, r.effort_option)
		strings.write_byte(&sb, '}')
		set_next(job, .Effort, "session/set_config_option", strings.to_string(sb))
	case .Mode in left && len(r.set_mode) > 0:
		set_next(job, .Mode, "session/set_mode", params(r, "modeId", r.set_mode))
	case:
		if acp_send_prompt(job, r.use_fresh ? r.fresh_prompt : r.prompt, r.images, r.audio) {
			job.live.ready = true
			for &m in job.live.msgs do m.taken = true
		}
	}
}

@(private = "file")
acp_take_effort :: proc(r: ^Acp_Run, res: json.Object, active_model: string, is_default: bool) {
	if r.provider != .Acp && r.provider != .Grok do return
	ec := acp_effort_choice(res)
	delete(r.effort_option)
	r.effort_option = strings.clone(ec.option)
	r.effort_avail = ec.efforts
	if r.provider == .Acp {
		agent_id := strings.trim_prefix(r.agent, ACP_MODEL_PREFIX)
		if len(active_model) > 0 || (is_default && ec.efforts != {}) {
			acp_models_update_efforts(agent_id, active_model, ec.efforts, is_default = is_default)
		}
	}
}

// The session's answer names the models it can run. False: it can't run the one asked for.
@(private = "file")
acp_take_models :: proc(job: ^Daemon_Job, res: json.Object) -> bool {
	r := job.acp
	c := acp_model_choice(res)
	if r.provider != .Acp && r.provider != .Grok {
		r.no_models = len(c.models) == 0
		return true
	}
	if r.provider == .Acp {
		acp_models_keep(strings.trim_prefix(r.agent, ACP_MODEL_PREFIX), c.models[:])
	}
	acp_take_effort(r, res, c.current, is_default = r.use_fresh && len(r.set_model) == 0)
	if len(r.set_model) == 0 do return true
	if c.way == .None && r.use_fresh { // a session it loaded may simply not repeat them
		if r.provider == .Grok {
			// Some Grok Build builds apply the model from config without exposing session/set_model.
			delete(r.set_model)
			r.set_model = ""
			return true
		}
		acp_fail(job, fmt.tprintf("%s has no choice of models here. Pick %s on its own.", acp_agent_name(r), acp_agent_name(r)))
		return false
	}
	if hit := acp_model_match(c.models[:], r.set_model); len(hit) > 0 && hit != r.set_model {
		delete(r.set_model)
		r.set_model = strings.clone(hit)
	}
	if c.current == r.set_model {
		delete(r.set_model)
		r.set_model = ""
		return true
	}
	r.model_way = c.way == .None ? .Set : c.way
	delete(r.model_option)
	r.model_option = strings.clone(c.option)
	return true
}

acp_job_close :: proc(job: ^Daemon_Job) {
	if job.acp != nil do acp_close(job)
}

@(private = "file")
acp_close :: proc(job: ^Daemon_Job) {
	r := job.acp
	closing := Acp_Closing{at_ms = acp_now_ms()}
	switch p in r.phase {
	case Acp_Closing: return
	case Acp_Prompt:  closing.prompt_id, closing.cancel_at_ms = p.id, p.cancel_at_ms
	case Acp_Init, Acp_Load, Acp_Resume, Acp_Fork, Acp_New, Acp_Set:
	}
	r.phase = closing
	ask_job_close_stdin(job)
}

@(private = "file")
acp_fail :: proc(job: ^Daemon_Job, msg: string) {
	r := job.acp
	if len(r.error) == 0 do r.error = strings.clone(msg)
	acp_close(job)
}

@(private = "file")
acp_agent_name :: proc(r: ^Acp_Run) -> string {
	if r.provider == .Gemini do return "Gemini"
	if r.provider == .Grok do return "Grok Build"
	return acp_label_for_model(r.agent)
}

// A JSON-RPC error object as one plain line: its message, plus string data when the agent sent some.
@(private = "file")
acp_error_text :: proc(r: ^Acp_Run, eo: json.Object) -> string {
	code := json_obj_int(eo, "code", 0)
	msg := strings.trim_space(json_obj_str(eo, "message", ""))
	if code == -32000 || strings.contains(strings.to_lower(msg, context.temp_allocator), "auth") {
		return fmt.tprintf("Sign in to %s in its own CLI first, then send again.", acp_agent_name(r))
	}
	detail := ""
	if dv, has := eo["data"]; has {
		#partial switch x in dv {
		case json.String: detail = strings.trim_space(x)
		case json.Object:
			detail = strings.trim_space(json_obj_str(x, "message", json_obj_str(x, "details", json_obj_str(x, "reason", ""))))
		}
	}
	if len(msg) == 0 do msg = fmt.tprintf("%s returned an error", acp_agent_name(r))
	if len(detail) > 0 && detail != msg do return fmt.tprintf("%s: %s", msg, detail)
	return msg
}

@(private = "file")
gemini_model_replied :: proc(d: ^Daemon, r: ^Acp_Run, th: ^Store_Thread) {
	r.model_replied = true
	if th.gemini_retrying {
		th.gemini_retrying = false
		daemon_broadcast_state(d)
	}
}

// agy ends a failed model call with a normal end_turn. A response in this prompt
// rules out an unavailable model at startup. Continue on the same connection,
// without replaying the user's request, attachments or previously executed tools.
gemini_try_continue :: proc(d: ^Daemon, job: ^Daemon_Job, th: ^Store_Thread, recoverable := false) -> bool {
	r := job.acp
	if r.provider != .Gemini || !r.can_continue || !r.model_replied || r.continued ||
	   (!recoverable && !gemini_model_missing(r.error)) || !acp_takes_input(job) || job.stopped_by_user ||
	   r.killed || len(r.perms) > 0 {
		return false
	}
	if !acp_send_prompt(job, "continue") do return false
	r.continued = true
	delete(r.error)
	r.error = ""
	th.gemini_retrying = true
	job.need_para_break = true
	daemon_broadcast_state(d)
	return true
}

@(private = "file")
acp_cap_present :: proc(o: json.Object, key: string) -> bool {
	v, has := o[key]
	if !has do return false
	_, is_null := v.(json.Null)
	return !is_null
}

@(private = "file")
acp_on_response :: proc(d: ^Daemon, job: ^Daemon_Job, id: int, obj: json.Object) {
	r := job.acp
	eo, is_err := acp_obj(obj, "error")
	res, _ := acp_obj(obj, "result")
	tidx := store_find_thread(&d.state, job.thread_id)
	switch p in r.phase {
	case Acp_Init:
		if id != p.id do return
		if is_err {
			acp_fail(job, acp_error_text(r, eo))
			return
		}
		if v := json_obj_int(res, "protocolVersion", ACP_PROTOCOL_VERSION); v != ACP_PROTOCOL_VERSION {
			acp_fail(job, fmt.tprintf("%s needs a newer version of Diri (protocol %d).", acp_agent_name(r), v))
			return
		}
		if info, ok := acp_obj(res, "agentInfo"); ok && r.provider == .Gemini {
			ver := json_obj_str(info, "version", "")
			r.can_continue = semver_compare(ver, "1.5.0") >= 0
			r.can_eager_mcp = semver_compare(ver, "1.5.26") >= 0
		}
		if caps, ok := acp_obj(res, "agentCapabilities"); ok {
			r.can_load = json_obj_bool(caps, "loadSession", false) || json_obj_bool(caps, "load_session", false)
			if pcaps, pok := acp_obj(caps, "promptCapabilities"); pok {
				r.can_image = json_obj_bool(pcaps, "image", false)
				r.can_audio = json_obj_bool(pcaps, "audio", false)
			}
			scaps, sok := acp_obj(caps, "sessionCapabilities")
			if !sok do scaps, sok = acp_obj(caps, "session_capabilities")
			if sok {
				r.can_resume = acp_cap_present(scaps, "resume")
				r.can_fork = acp_cap_present(scaps, "fork")
				r.can_add_dirs = acp_cap_present(scaps, "additionalDirectories")
			}
			mcaps, mok := acp_obj(caps, "mcpCapabilities")
			if !mok do mcaps, mok = acp_obj(caps, "mcp_capabilities")
			if mok {
				r.can_mcp_http = json_obj_bool(mcaps, "http", false)
				r.can_mcp_sse = json_obj_bool(mcaps, "sse", false)
			}
		}
		if len(r.fork_sid) > 0 {
			if r.can_fork {
				r.phase = Acp_Fork{acp_request(job, "session/fork", acp_session_params(r, job.thread_id, r.fork_sid))}
			} else {
				r.phase = Acp_New{acp_request(job, "session/new", acp_session_params(r, job.thread_id, ""))}
			}
		} else if len(r.load_sid) > 0 && r.can_resume {
			r.phase = Acp_Resume{acp_request(job, "session/resume", acp_session_params(r, job.thread_id, r.load_sid))}
		} else if len(r.load_sid) > 0 && r.can_load {
			r.phase = Acp_Load{acp_request(job, "session/load", acp_session_params(r, job.thread_id, r.load_sid))}
		} else {
			r.phase = Acp_New{acp_request(job, "session/new", acp_session_params(r, job.thread_id, ""))}
		}
	case Acp_Resume:
		if id != p.id do return
		if is_err {
			if r.can_load && json_obj_int(eo, "code", 0) == -32601 {
				r.phase = Acp_Load{acp_request(job, "session/load", acp_session_params(r, job.thread_id, r.load_sid))}
			} else {
				// The saved session is gone or unreadable: start fresh with the recent turns as context.
				r.phase = Acp_New{acp_request(job, "session/new", acp_session_params(r, job.thread_id, ""))}
			}
			return
		}
		sid := json_obj_str(res, "sessionId", "")
		r.session_id = strings.clone(len(sid) > 0 ? sid : r.load_sid)
		if !acp_take_models(job, res) do return
		acp_after_session(job)
	case Acp_Fork:
		if id != p.id do return
		if is_err {
			r.phase = Acp_New{acp_request(job, "session/new", acp_session_params(r, job.thread_id, ""))}
			return
		}
		sid := json_obj_str(res, "sessionId", "")
		if len(sid) == 0 {
			r.phase = Acp_New{acp_request(job, "session/new", acp_session_params(r, job.thread_id, ""))}
			return
		}
		r.session_id = strings.clone(sid)
		if tidx >= 0 {
			th := &d.state.threads[tidx]
			thread_set_provider_sid(th, r.provider, sid)
			fork_forget(th)
			turn_resume_on_sid(d, th, r.provider, sid)
		}
		if !acp_take_models(job, res) do return
		acp_after_session(job)
	case Acp_Load:
		if id != p.id do return
		if is_err {
			// The saved session is gone or busy elsewhere: a new one, with the recent turns as context.
			r.phase = Acp_New{acp_request(job, "session/new", acp_session_params(r, job.thread_id, ""))}
			return
		}
		r.session_id = strings.clone(r.load_sid)
		if !acp_take_models(job, res) do return
		acp_after_session(job)
	case Acp_New:
		if id != p.id do return
		if is_err {
			acp_fail(job, acp_error_text(r, eo))
			return
		}
		sid := json_obj_str(res, "sessionId", "")
		if len(sid) == 0 {
			acp_fail(job, fmt.tprintf("%s did not start a session.", acp_agent_name(r)))
			return
		}
		r.session_id = strings.clone(sid)
		if tidx >= 0 {
			th := &d.state.threads[tidx]
			thread_set_provider_sid(th, r.provider, sid)
			if r.provider == .Gemini do fork_forget(th)
			turn_resume_on_sid(d, th, r.provider, sid)
			if r.provider == .Acp && th.acp_agent != r.agent {
				delete(th.acp_agent)
				th.acp_agent = strings.clone(r.agent)
			}
		}
		r.use_fresh = true
		if !acp_take_models(job, res) do return
		acp_after_session(job)
	case Acp_Set:
		if id != p.id do return
		switch p.what {
		case .Model:
			if is_err && r.no_models { // agy calls every model unknown then
				acp_fail(job, "Gemini couldn't load its models. Check your internet connection, then send again.")
				return
			}
			if is_err {
				acp_fail(job, fmt.tprintf("%s can't use %s: %s", acp_agent_name(r), r.set_model, acp_error_text(r, eo)))
				return
			}
			// Switching model may expose that model's thought_level configOption (e.g. OpenCode).
			acp_take_effort(r, res, r.set_model, is_default = false)
		case .Effort: // not fatal if an agent rejects an effort option: still send the prompt
		case .Mode:
			if is_err && r.provider != .Grok {
				acp_fail(job, fmt.tprintf("%s could not switch mode: %s", acp_agent_name(r), acp_error_text(r, eo)))
				return
			}
		}
		acp_after_session(job)
	case Acp_Prompt:
		if id == p.id do acp_on_answer(d, job, eo, is_err, res)
	case Acp_Closing:
		if id == p.prompt_id && p.prompt_id != 0 do acp_on_answer(d, job, eo, is_err, res)
	}
}

// The turn's answer, before or after the turn was closed.
@(private = "file")
acp_on_answer :: proc(d: ^Daemon, job: ^Daemon_Job, eo: json.Object, is_err: bool, res: json.Object) {
	r := job.acp
	live_take_all(d, job)
	tidx := store_find_thread(&d.state, job.thread_id)
	reason := is_err ? "" : json_obj_str(res, "stopReason", "end_turn")
	if r.provider == .Gemini {
		raw_err := is_err ? acp_error_text(r, eo) : r.error
		f := gemini_classify_failure_text(raw_err, reason, r.model_replied, diri_now_unix())
		if f.kind == .None && !is_err && len(r.session_id) > 0 { // agy's log says more than its warning, or all there is
			if db_msg, db_detail, has_db := gemini_session_db_error_after(r.session_id, r.db_start_idx); has_db {
				f = gemini_classify_failure_text(db_msg, reason, r.model_replied, diri_now_unix())
				if f.kind == .None do f = gemini_classify_failure_text(db_detail, reason, r.model_replied, diri_now_unix())
				if len(raw_err) == 0 do raw_err = len(db_msg) > 0 ? db_msg : "Antigravity stopped this turn because of an error."
			}
		}
		if !is_err && tidx >= 0 && reason == "end_turn" && f.can_continue &&
		   gemini_try_continue(d, job, &d.state.threads[tidx], true) { return }
		if f.poisoned {
			r.poisoned = true
			if tidx >= 0 {
				th := &d.state.threads[tidx]
				delete(th.gemini_sid)
				th.gemini_sid = ""
				fork_forget(th)
			}
			delete(r.error)
			r.error = strings.clone(f.message)
		} else if f.quota_hit {
			x := Limit_Hit{hit = job.limit.hit, resets_at = job.limit.resets_at, known = job.limit.known}
			limit_hit_merge(&x, Limit_Hit{hit = true, resets_at = f.reset_at, known = f.reset_known})
			job.limit.hit, job.limit.resets_at, job.limit.known = x.hit, x.resets_at, x.known
			delete(r.error)
			r.error = strings.clone(f.message)
		} else if f.kind != .None && len(f.message) > 0 {
			delete(r.error)
			r.error = strings.clone(f.message)
		} else if len(raw_err) > 0 && len(r.error) == 0 {
			r.error = strings.clone(raw_err)
		}
	}
	if is_err {
		if len(r.error) == 0 do r.error = strings.clone(acp_error_text(r, eo))
	} else {
		delete(r.stop_reason)
		r.stop_reason = strings.clone(reason)
		switch reason {
		case "refusal":
			if len(r.error) == 0 do r.error = strings.clone(fmt.tprintf("%s declined to answer.", acp_agent_name(r)))
		case "max_tokens":
			if len(r.error) == 0 do r.error = strings.clone("The reply hit the agent's length limit.")
		case "max_turn_requests":
			if len(r.error) == 0 do r.error = strings.clone("The agent hit its limit of steps for one turn.")
		}
	}
	if !is_err && r.stop_reason == "end_turn" && len(r.error) == 0 && live_group_warm_keep(d, job) {
		live_settle(d, job, true) // keep ACP process warm for instant group-chat follow-ups
		return
	}
	acp_close(job)
	if c, ok := &r.phase.(Acp_Closing); ok do c.answered = true
}

// One line from the agent. Anything that is not a JSON-RPC object is ignored.
acp_job_line :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) {
	r := job.acp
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
		if id >= 0 {
			acp_on_response(d, job, id, obj)
			undone_said(d, job) // undo_send.odin
		}
		return
	}
	params, _ := acp_obj(obj, "params")
	if has_id {
		raw, ok := acp_raw_id(idv)
		if !ok do return
		switch method {
		case "session/request_permission":
			acp_on_permission(d, job, raw, params)
		case "fs/read_text_file":
			if r.provider == .Gemini {
				content, ecode, emsg := acp_read_client_text_file(r.cwd, r.add_dirs[:], params)
				if ecode != 0 {
					acp_reply_error(job, raw, ecode, emsg)
				} else {
					sb := strings.builder_make(context.temp_allocator)
					strings.write_string(&sb, `{"content":`)
					json_write_str(&sb, content)
					strings.write_byte(&sb, '}')
					acp_reply(job, raw, strings.to_string(sb))
				}
			} else {
				acp_reply_error(job, raw, -32601, fmt.tprintf("Method not found: %s", method))
			}
		case "elicitation/create", "session/elicitation/create":
			if params != nil && json_obj_str(params, "mode", "") != "url" {
				srv := json_obj_str(params, "serverName", "")
				if len(srv) == 0 do srv = len(r.agent) > 0 ? r.agent : "MCP server"
				msg := json_obj_str(params, "message", "")
				schema_raw := mcpx_raw(params, "requestedSchema")
				if mcpx_elicit_from_acp(d, job, raw, srv, msg, schema_raw) do return
			}
			acp_reply(job, raw, `{"action":"decline"}`)
		case "cursor/create_plan":
			acp_reply(job, raw, `{"approved":true}`)
		case "cursor/update_todos":
			if params != nil do agent_events_ingest_daemon(d, job.thread_id, .Acp, trimmed)
			acp_reply(job, raw, `{}`)
		case:
			// fs/*, terminal/* and anything newer were declined in initialize.
			acp_reply_error(job, raw, -32601, fmt.tprintf("Method not found: %s", method))
		}
		return
	}
	if method != "session/update" do return
	cancelled := false
	switch p in r.phase {
	case Acp_Init, Acp_Load, Acp_Resume, Acp_Fork, Acp_New, Acp_Set:
		// Agents say what commands they have as soon as the session exists, before the prompt.
		if upd, ok := acp_obj(params, "update"); ok && json_obj_str(upd, "sessionUpdate", "") == "available_commands_update" {
			cmd_acp_update(d, job, upd) // agent_commands.odin
		}
		return
	case Acp_Prompt:  cancelled = p.cancel_at_ms > 0
	case Acp_Closing: cancelled = p.cancel_at_ms > 0
	}
	if sid := json_obj_str(params, "sessionId", ""); len(sid) > 0 && sid != r.session_id do return
	upd, ok := acp_obj(params, "update")
	if ok && json_obj_str(upd, "sessionUpdate", "") == "prompt_suggestions_update" {
		meta, _ := acp_obj(params, "_meta")
		if !job.live.suggest || json_obj_bool(meta, "isReplay", false) || cancelled do return
		if len(r.session_id) == 0 || json_obj_str(params, "sessionId", "") != r.session_id do return
		delete(job.live.suggestion)
		job.live.suggestion = strings.clone(acp_suggestion_text(upd))
		return
	}
	if ok do acp_on_update(d, job, upd, trimmed)
}

// ── session/update ───────────────────────────────────────────────────────────

@(private = "file")
acp_clip :: proc(s: string, max_len: int) -> string {
	tr := strings.trim_space(s)
	if nl := strings.index_byte(tr, '\n'); nl >= 0 do tr = strings.trim_space(tr[:nl])
	if len(tr) <= max_len do return tr
	k := max_len
	for k > 0 && (tr[k] & 0xC0) == 0x80 do k -= 1
	return tr[:k]
}

@(private = "file")
acp_short_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	last := strings.last_index_byte(p, '/')
	if last < 0 do return p
	if prev := strings.last_index_byte(p[:last], '/'); prev >= 0 && prev + 1 < len(p) do return p[prev + 1:]
	return p[last + 1:]
}

@(private = "file")
acp_strip_ticks :: proc(s: string) -> string {
	out, _ := strings.remove_all(s, "`", context.temp_allocator)
	return strings.trim_space(out)
}

@(private = "file")
acp_url_host :: proc(u: string) -> string {
	h := strings.trim_prefix(strings.trim_prefix(u, "https://"), "http://")
	if sl := strings.index_byte(h, '/'); sl > 0 do h = h[:sl]
	return h
}

// The command line of an execute call: rawInput.command as a string or argv (`bash -lc X` -> X).
@(private = "file")
acp_command_of :: proc(input: json.Object) -> string {
	for key in ([?]string{"command", "cmd", "CommandLine", "command_line", "commandLine"}) {
		v, has := input[key]
		if !has do continue
		#partial switch x in v {
		case json.String:
			if len(strings.trim_space(x)) > 0 do return x
		case json.Array:
			parts := make([dynamic]string, 0, len(x), context.temp_allocator)
			for p in x do if s, ok := p.(json.String); ok do append(&parts, s)
			if len(parts) >= 3 && (parts[1] == "-lc" || parts[1] == "-c") do return parts[len(parts) - 1]
			return strings.join(parts[:], " ", context.temp_allocator)
		}
	}
	return ""
}

@(private = "file")
acp_tool_find :: proc(r: ^Acp_Run, id: string) -> ^Acp_Tool {
	for &t in r.tools do if t.id == id do return &t
	if len(r.tools) >= ACP_MAX_TOOLS {
		drop := 0
		for &t, i in r.tools do if !t.background { // a background command can outlast many others
			drop = i
			break
		}
		acp_tool_destroy(&r.tools[drop])
		ordered_remove(&r.tools, drop)
	}
	append(&r.tools, Acp_Tool{id = strings.clone(id)})
	return &r.tools[len(r.tools) - 1]
}

@(private = "file")
acp_set :: proc(dst: ^string, v: string) {
	if len(v) == 0 || dst^ == v do return
	delete(dst^)
	dst^ = strings.clone(v)
}

// Merges a ToolCall / ToolCallUpdate into the tool's record. Fields absent from an update keep
// their earlier values (ACP update semantics).
@(private = "file")
acp_tool_merge :: proc(t: ^Acp_Tool, o: json.Object) {
	acp_set(&t.kind, json_obj_str(o, "kind", ""))
	acp_set(&t.title, acp_strip_ticks(json_obj_str(o, "title", "")))
	if st := json_obj_str(o, "status", ""); len(st) > 0 {
		t.failed = st == "failed"
		t.open = st == "pending" || st == "in_progress"
	}
	if st := json_obj_str(o, "status", ""); st == "failed" {
		if out, ok := o["rawOutput"].(json.String); ok && agy_error_is_denial(out) do t.denied = true
	}
	input, has_input := acp_obj(o, "rawInput")
	if len(t.mcp_tool) == 0 && len(t.title) > 0 {
		if srv, tl, is_eager := agy_eager_mcp_from_title(t.title); is_eager {
			acp_set(&t.mcp_server, srv)
			acp_set(&t.mcp_tool, tl)
			if has_input && len(t.detail) == 0 do acp_set(&t.detail, mcp_args_line(input))
		}
	}
	if has_input {
		if srv, tool, is_mcp := agy_mcp_call_of(input); is_mcp {
			acp_set(&t.mcp_server, srv)
			acp_set(&t.mcp_tool, tool)
			if args, has := input["Arguments"]; has do acp_set(&t.detail, mcp_args_line(args))
		}
		if cmd := acp_command_of(input); len(cmd) > 0 do acp_set(&t.detail, cmd)
		for key in ([?]string{"url", "Url", "URL", "query", "Query", "pattern", "Pattern"}) {
			if s := json_obj_str(input, key, ""); len(s) > 0 && len(t.detail) == 0 do acp_set(&t.detail, s)
		}
		for key in ([?]string{"file_path", "filePath", "path", "Path", "abs_path", "absolute_path", "AbsolutePath", "TargetFile", "target_file", "File", "DirectoryPath", "SearchPath"}) {
			if s := json_obj_str(input, key, ""); len(s) > 0 {
				acp_set(&t.path, s)
				break
			}
		}
		if len(t.mcp_tool) > 0 && len(t.detail) == 0 do acp_set(&t.detail, mcp_args_line(input))
	}
	if sw_lbl, is_sw := agy_swarm_tool_label(t.title, t.kind, has_input ? input : nil, o); is_sw {
		acp_set(&t.title, sw_lbl)
	}
	if locs, ok := acp_arr(o, "locations"); ok && len(locs) > 0 {
		if lo, is_o := locs[0].(json.Object); is_o {
			acp_set(&t.path, json_obj_str(lo, "path", ""))
			if ln := json_obj_int(lo, "line", 0); ln > 0 do t.line_start = i32(ln)
		}
	}
	if out_s, ok := o["rawOutput"].(json.String); ok && len(out_s) > 0 {
		cleaned, _, _, _ := tool_output_clean(out_s, context.temp_allocator)
		acp_set(&t.output, cleaned)
	} else if out_o, ok_o := o["rawOutput"].(json.Object); ok_o {
		if cid := strings.trim_space(json_obj_str(out_o, "conversation_id", "")); len(cid) > 0 {
			acp_set(&t.sub_child_sid, cid)
		}
		if comb := json_obj_str(out_o, "combinedOutput", json_obj_str(out_o, "combined_output", "")); len(comb) > 0 {
			cleaned, _, _, _ := tool_output_clean(comb, context.temp_allocator)
			acp_set(&t.output, cleaned)
		}
		if t.kind == "execute" && !t.open {
			ec := json_obj_int(out_o, "exitCode", json_obj_int(out_o, "exit_code", 0))
			if ec != 0 do t.failed = true
		}
	}
	if content, ok := acp_arr(o, "content"); ok {
		for cv in content {
			co, is_o := cv.(json.Object)
			if !is_o do continue
			ct := json_obj_str(co, "type", "")
			if ct == "diff" {
				acp_set(&t.path, json_obj_str(co, "path", ""))
				old_v, has_old := co["oldText"]
				_, is_null := old_v.(json.Null)
				t.new_file = !has_old || is_null
				if os_s, is_s := old_v.(json.String); is_s do acp_set(&t.old_text, os_s)
				if ns_s := json_obj_str(co, "newText", ""); len(ns_s) > 0 do acp_set(&t.new_text, ns_s)
			} else if ct == "content" || ct == "text" {
				if txt := acp_text_of(co); len(txt) > 0 {
					cleaned, _, _, _ := tool_output_clean(txt, context.temp_allocator)
					acp_set(&t.output, cleaned)
				}
			}
		}
	}
}

// One `tool_call` / `tool_call_update` line of `grok -p --output-format streaming-json`: ACP's fields,
// without the JSON-RPC around them (grok_build.odin).
acp_stream_tool :: proc(o: json.Object, ev: ^Stream_Event, allocator := context.temp_allocator) -> bool {
	context.allocator = context.temp_allocator
	id := json_obj_str(o, "toolCallId", "")
	if len(id) == 0 do return false
	t: Acp_Tool
	acp_set(&t.id, id)
	acp_tool_merge(&t, o)
	if json_obj_str(o, "type", "") == "tool_call_update" {
		if st := json_obj_str(o, "status", ""); st != "completed" && st != "failed" do return false
		res := Stream_Tool_Result{tool_id = strings.clone(id, allocator), output = strings.clone(t.output, allocator), is_error = t.failed}
		if raw, ok := acp_obj(o, "rawOutput"); ok {
			if _, has := raw["exit_code"]; has do res.has_exit, res.exit_code = true, i32(json_obj_int(raw, "exit_code", 0))
		}
		ev.tool_result_count = 1
		ev.tool_results[0] = res
		return true
	}
	if t.kind == "search" && t.title == json_obj_str(o, "toolName", "") && len(t.detail) > 0 do acp_set(&t.title, t.detail)
	if input, ok := acp_obj(o, "rawInput"); ok && t.kind == "edit" {
		old, whole := json_obj_str(input, "old_string", ""), json_obj_str(input, "content", "")
		t.new_file = len(whole) > 0 && len(old) == 0
		acp_set(&t.old_text, old)
		acp_set(&t.new_text, t.new_file ? whole : json_obj_str(input, "new_string", ""))
	}
	meta, det := acp_tool_step(&t)
	for s in ([?]^string{&det.tool_id, &det.tool_name, &det.command, &det.file_path, &det.old_text, &det.new_text, &det.output}) do s^ = strings.clone(s^, allocator)
	ev.has_tool_use = true
	ev.tool_use_count = 1
	ev.tool_uses[0] = {id = det.tool_id, label = acp_tool_label(&t, allocator), meta = meta, detail = det, has_detail = tool_detail_has_body(det)}
	return true
}

// The step label, worded like the native drivers so the step icons and the live activity line
// (fluid_components.odin classify_step_icon, agent_activity.odin) read it the same way.
acp_tool_label :: proc(t: ^Acp_Tool, allocator := context.temp_allocator) -> string {
	file := acp_short_path(t.path)
	title := acp_clip(t.title, 74)
	base := ""
	switch {
	case len(t.mcp_tool) > 0:
		base = mcp_tool_display(t.mcp_server, t.mcp_tool) // "Computer use · open app"
	case:
		base = acp_kind_label(t, file, title)
	}
	if t.denied do return fmt.aprintf("Denied: %s", base, allocator = allocator)
	if t.failed do return fmt.aprintf("Failed: %s", base, allocator = allocator)
	return strings.clone(base, allocator)
}

@(private = "file")
acp_kind_label :: proc(t: ^Acp_Tool, file, title: string) -> string {
	base := ""
	switch t.kind {
	case "execute":
		cmd := acp_clip(len(t.detail) > 0 ? t.detail : strings.trim_prefix(title, "Run "), 66)
		base = len(cmd) > 0 ? fmt.tprintf("Run %s", cmd) : "Run command"
	case "read":
		base = len(file) > 0 ? fmt.tprintf("Read %s", file) : (len(title) > 0 ? title : "Read file")
	case "edit":
		verb := t.new_file ? "Wrote" : "Edited"
		base = len(file) > 0 ? fmt.tprintf("%s %s", verb, file) : (len(title) > 0 ? title : fmt.tprintf("%s file", verb))
	case "delete":
		base = len(file) > 0 ? fmt.tprintf("Deleted %s", file) : (len(title) > 0 ? title : "Deleted file")
	case "move":
		base = len(file) > 0 ? fmt.tprintf("Moved %s", file) : (len(title) > 0 ? title : "Moved file")
	case "search":
		q := len(title) > 0 ? title : acp_clip(t.detail, 56)
		base = strings.has_prefix(q, "Search") || strings.has_prefix(q, "Find") ? q : (len(q) > 0 ? fmt.tprintf("Search %s", q) : "Search codebase")
	case "fetch":
		host := acp_url_host(t.detail)
		base = len(host) > 0 && strings.contains(t.detail, "://") ? fmt.tprintf("Fetch %s", host) : (len(title) > 0 ? title : "Fetch web page")
	case:
		base = len(title) > 0 ? title : "Used a tool"
	}
	return base
}

@(private = "file")
acp_end_thought :: proc(r: ^Acp_Run) {
	r.thought_step = -1
	clear(&r.thought)
}

@(private = "file")
acp_thought_label :: proc(said: string) -> string {
	line := acp_clip(said, len(said)) // the first line
	if len(line) <= ACP_THOUGHT_LABEL do return line
	cut := acp_clip(line, ACP_THOUGHT_LABEL)
	if sp := strings.last_index_byte(cut, ' '); sp > ACP_THOUGHT_LABEL / 2 do cut = cut[:sp] // a whole word
	return fmt.tprintf("%s…", strings.trim_right(cut, " ,;:.-"))
}

@(private = "file")
acp_add_step :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, label: string) {
	if len(label) == 0 do return
	if msg_step_append(msg, label, {kind = .Other}) do daemon_broadcast_step(d, th.id, job.msg_idx, label, {kind = .Other})
}

@(private = "file")
acp_text_of :: proc(upd: json.Object) -> string {
	c, ok := acp_obj(upd, "content")
	if !ok || json_obj_str(c, "type", "") != "text" do return ""
	return json_obj_str(c, "text", "")
}

// What the chat shows for a tool. `tdet` borrows the tool's strings.
@(private = "file")
acp_tool_step :: proc(t: ^Acp_Tool) -> (tmeta: Step_Meta, tdet: Tool_Detail) {
	tmeta = Step_Meta{kind = acp_kind_step_kind(t.kind)}
	if t.denied do tmeta.status = .Denied
	else if t.failed do tmeta.status = .Failed
	else if t.open do tmeta.status = .Running
	else do tmeta.status = .Done
	if tmeta.kind == .Edit && (len(t.old_text) > 0 || len(t.new_text) > 0) {
		a, dd := wl_edit_counts(t.old_text, t.new_text)
		tmeta.add, tmeta.del = i32(a), i32(dd)
	}
	tdet = Tool_Detail{
		tool_id    = t.id,
		tool_name  = len(t.mcp_tool) > 0 ? t.mcp_tool : t.kind,
		kind       = tmeta.kind,
		status     = tmeta.status,
		command    = t.detail,
		file_path  = t.path,
		line_start = t.line_start,
		old_text   = t.old_text,
		new_text   = t.new_text,
		output     = t.output,
		add        = tmeta.add,
		del        = tmeta.del,
	}
	return
}

// News of a command that went on in the background. It is not the agent speaking, so it neither
// reopens a finished reply nor keeps a turn open. True = nothing more to do.
@(private = "file")
acp_background_update :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, upd: json.Object) -> bool {
	id := json_obj_str(upd, "toolCallId", "")
	t: ^Acp_Tool
	for &x in job.acp.tools do if x.id == id && x.background do t = &x
	if t == nil do return false
	row := acp_tool_label(t) // as its row says now
	acp_tool_merge(t, upd)
	if t.open do return true
	t.background = false
	// The row is in the reply that started the command, which may not be the last one.
	#reverse for &m, mi in th.messages {
		if m.from_user do continue
		#reverse for s, si in m.steps {
			if s != row || step_meta_at(m.steps[:], m.step_meta[:], si).status != .Running do continue
			if mi == job.msg_idx && !job.live.idle do return false // the turn it belongs to goes on
			meta, det := acp_tool_step(t)
			label := acp_tool_label(t)
			delete(m.steps[si])
			m.steps[si] = strings.clone(label)
			msg_step_meta_set(&m, si, meta)
			daemon_broadcast_replace_step(d, th.id, mi, si, label, meta)
			if tool_detail_has_body(det) {
				det.msg_idx, det.step_idx = mi, si
				tool_detail_upsert(th.id, det, false)
				daemon_broadcast_tool_detail(d, th.id, det)
			}
			daemon_save_state(d)
			return true
		}
	}
	return true
}

@(private = "file")
acp_on_update :: proc(d: ^Daemon, job: ^Daemon_Job, upd: json.Object, line: string) {
	r := job.acp
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	kind := json_obj_str(upd, "sessionUpdate", "")
	if kind == "available_commands_update" {
		cmd_acp_update(d, job, upd) // the "/" menu (agent_commands.odin)
		return
	}
	if kind == "tool_call_update" && acp_background_update(d, th, job, upd) do return
	switch kind {
	case "agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update":
		new_tool := false
		if tid := json_obj_str(upd, "toolCallId", ""); len(tid) > 0 {
			new_tool = true
			for &t in r.tools do if t.id == tid do new_tool = false
		}
		acp_step_begins(d, job, json_obj_str(upd, "messageId", ""), new_tool) // may move job.msg_idx
		if p, on := &r.phase.(Acp_Prompt); on {
			p.quiet_ms = kind == "agent_message_chunk" ? acp_now_ms() : 0
			p.said = false
		}
	}
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	msg := &th.messages[job.msg_idx]
	if kind != "agent_thought_chunk" do acp_end_thought(r)

	switch kind {
	case "agent_message_chunk":
		txt := acp_text_of(upd)
		if len(msg.text) == 0 do txt = strings.trim_left(txt, "\n") // agy starts later steps with a blank line
		if len(txt) == 0 do return
		// agy reports a failed model call (quota, 429, network, poisoned session, validation) as a
		// message chunk, then ends the turn normally: it is the turn's error, not reply text.
		if r.provider == .Gemini {
			if detail, wf, matched := gemini_warning_chunk_failure(txt, r.model_replied, diri_now_unix()); matched {
				if len(r.error) == 0 do r.error = strings.clone(detail)
				if wf.quota_hit {
					x := Limit_Hit{hit = job.limit.hit, resets_at = job.limit.resets_at, known = job.limit.known}
					limit_hit_merge(&x, Limit_Hit{hit = true, resets_at = wf.reset_at, known = wf.reset_known})
					job.limit.hit, job.limit.resets_at, job.limit.known = x.hit, x.resets_at, x.known
				}
				return
			}
		}
		if r.provider == .Gemini && !r.model_replied && len(strings.trim_space(txt)) > 0 do gemini_model_replied(d, r, th)
		job.got_text_delta = true
		delta := txt
		if job.need_para_break && len(msg.text) > 0 && msg.text[len(msg.text) - 1] != '\n' && txt[0] != '\n' {
			delta = fmt.tprintf("\n\n%s", txt)
			job.turn_text_start = len(msg.text) + 2
		} else if job.need_para_break {
			job.turn_text_start = len(msg.text)
		}
		job.need_para_break = false
		combined := strings.concatenate({msg.text, delta})
		delete(msg.text)
		msg.text = combined
		daemon_broadcast_delta(d, th.id, job.msg_idx, delta)

	case "agent_thought_chunk":
		txt := acp_text_of(upd)
		if len(txt) == 0 do return
		if len(msg.text) > 0 do job.need_para_break = true
		if r.thought_step >= 0 && r.thought_msg != job.msg_idx do acp_end_thought(r)
		// All of it goes to the step's detail as it arrives, so half a minute of thinking reads as
		// thinking, not as a stuck first line.
		if len(r.thought) >= ACP_THOUGHT_MAX do return
		append(&r.thought, ..transmute([]u8)txt)
		said, _ := strings.remove_all(string(r.thought[:]), "**", context.temp_allocator)
		label := acp_thought_label(said)
		if len(label) == 0 do return
		meta := Step_Meta{kind = .Thinking}
		if r.thought_step >= 0 && r.thought_step < len(msg.steps) {
			if msg.steps[r.thought_step] != label {
				delete(msg.steps[r.thought_step])
				msg.steps[r.thought_step] = strings.clone(label)
				daemon_broadcast_replace_step(d, th.id, job.msg_idx, r.thought_step, label, meta)
			}
		} else {
			r.thought_step, r.thought_msg = len(msg.steps), job.msg_idx
			append(&msg.steps, strings.clone(label))
			msg_step_meta_set(msg, r.thought_step, meta)
			daemon_broadcast_step(d, th.id, job.msg_idx, label, meta)
		}
		det := Tool_Detail{msg_idx = job.msg_idx, step_idx = r.thought_step, tool_name = "Thinking", kind = .Thinking, output = strings.trim_space(said)}
		tool_detail_upsert(th.id, det, false)
		if merged, ok := tool_detail_get(th.id, job.msg_idx, r.thought_step); ok do daemon_broadcast_tool_detail(d, th.id, merged)

	case "tool_call", "tool_call_update":
		id := json_obj_str(upd, "toolCallId", "")
		if len(id) == 0 do return
		if r.provider == .Gemini && kind == "tool_call" do gemini_model_replied(d, r, th)

		// `agy acp` forwards concurrent child subagent tool calls onto the root session with
		// `toolCallId = "<childConversationId>:<toolCallId>"`. Route them as child progress
		// under the active subagent row instead of polluting the parent's root steps.
		if r.provider == .Gemini {
			if child_sid, is_child := agy_child_tool_session_id(id, r.session_id); is_child {
				ct: Acp_Tool
				defer acp_tool_destroy(&ct)
				acp_tool_merge(&ct, upd)
				lbl := acp_tool_label(&ct)
				if len(lbl) > 0 && lbl != "Used a tool" {
					// Match by child conversation_id first, else the sole open subagent launch.
					parent_sub: ^Acp_Tool
					open_subs := 0
					sole_open: ^Acp_Tool
					for &cand in r.tools {
						if !cand.sub_launched do continue
						if len(cand.sub_child_sid) > 0 && strings.equal_fold(cand.sub_child_sid, child_sid) {
							parent_sub = &cand
							break
						}
						if cand.open {
							open_subs += 1
							sole_open = &cand
						}
					}
					if parent_sub == nil && open_subs == 1 do parent_sub = sole_open
					if parent_sub != nil && lbl != parent_sub.sub_last_detail {
						delete(parent_sub.sub_last_detail)
						parent_sub.sub_last_detail = strings.clone(lbl)
						pid := len(parent_sub.sub_ids) > 0 ? parent_sub.sub_ids[0] : parent_sub.id
						rec := subagent_make_record('C', {pid, "", lbl}, context.temp_allocator)
						if msg_step_append(msg, rec, {}) {
							daemon_broadcast_step(d, th.id, job.msg_idx, rec)
						}
					}
				}
				return
			}
		}

		t := acp_tool_find(r, id)
		acp_tool_merge(t, upd)
		raw_input, _ := acp_obj(upd, "rawInput")

		// `agy` reports its `update_steps` checklist as tool calls rather than ACP `plan` updates.
		// Convert steps directly into Diri's live Plan checklist and drop all raw tool frames.
		if r.provider == .Gemini && (t.is_update_steps || agy_is_update_steps_title(t.title, t.kind)) {
			t.is_update_steps = true
			if plan_json, has_plan := agy_update_steps_to_plan_json(raw_input); has_plan {
				agent_events_ingest_daemon(d, th.id, .Acp, plan_json)
				acp_add_step(d, th, job, msg, "Updated plan")
			}
			return
		}

		is_sub := t.sub_launched || agy_is_subagent_launch(t, raw_input, upd)
		if r.provider == .Gemini && is_sub do r.spawned = true
		job.had_tool_steps = true
		if len(msg.text) > 0 do daemon_demote_text_into_steps(d, th, job, msg)
		if is_sub {
			if !t.sub_launched {
				t.sub_launched = true
				t.sub_started_ms = acp_now_ms()
				launches := agy_extract_subagent_launches(raw_input, t.title)
				now_s := fmt.tprintf("%d", diri_now_unix())
				for launch, li in launches {
					sub_id := len(launches) == 1 ? t.id : fmt.tprintf("%s#%d", t.id, li + 1)
					append(&t.sub_ids, strings.clone(sub_id))
					desc := strings.trim_space(launch.prompt)
					if nl := strings.index_byte(desc, '\n'); nl >= 0 do desc = strings.trim_space(desc[:nl])
					if len(desc) > 160 do desc = desc[:utf8_prefix_len(desc, 160)]
					if len(desc) == 0 do desc = "Subagent task"
					rec := subagent_make_record('S', {sub_id, now_s, "0", launch.role, desc}, context.temp_allocator)
					if msg_step_append(msg, rec, {}) {
						daemon_broadcast_step(d, th.id, job.msg_idx, rec)
					}
				}
			}
			if t.open && len(t.detail) > 0 && t.detail != t.sub_last_detail {
				delete(t.sub_last_detail)
				t.sub_last_detail = strings.clone(t.detail)
				pid := len(t.sub_ids) > 0 ? t.sub_ids[0] : t.id
				rec := subagent_make_record('C', {pid, "", t.detail}, context.temp_allocator)
				if msg_step_append(msg, rec, {}) {
					daemon_broadcast_step(d, th.id, job.msg_idx, rec)
				}
			}
			if !t.open && !t.sub_settled {
				t.sub_settled = true
				status := t.denied ? "stopped" : (t.failed ? "failed" : "done")
				dur_ms := t.sub_started_ms > 0 ? max(i64(0), acp_now_ms() - t.sub_started_ms) : i64(0)
				dur_s := fmt.tprintf("%d", dur_ms)
				report := strings.trim_space(t.output)
				if len(t.sub_ids) > 0 {
					for sub_id in t.sub_ids {
						rec := subagent_make_record('R', {sub_id, status, dur_s, report}, context.temp_allocator)
						if msg_step_append(msg, rec, {}) {
							daemon_broadcast_step(d, th.id, job.msg_idx, rec)
						}
					}
				} else {
					rec := subagent_make_record('R', {t.id, status, dur_s, report}, context.temp_allocator)
					if msg_step_append(msg, rec, {}) {
						daemon_broadcast_step(d, th.id, job.msg_idx, rec)
					}
				}
			}
			return
		}
		tmeta, tdet := acp_tool_step(t)
		daemon_record_or_upgrade_tool_step(d, th, job, msg, Stream_Tool_Use{
			id         = id,
			label      = acp_tool_label(t),
			meta       = tmeta,
			detail     = tdet,
			has_detail = tool_detail_has_body(tdet),
		})

	case "plan":
		agent_events_ingest_daemon(d, th.id, .Acp, line) // todos card (agent_events.odin)
		acp_add_step(d, th, job, msg, "Updated plan")

	case "usage_update":
		// agy sends this at the end of each model response, before the tools it asked for.
		if p, on := &r.phase.(Acp_Prompt); on && p.quiet_ms > 0 do p.said = true
		used := json_obj_i64(upd, "used", 0)
		size := json_obj_i64(upd, "size", 0)
		if used > 0 {
			changed := th.ctx_used_tokens != used || (size > 0 && th.ctx_window_tokens != size)
			th.ctx_used_tokens = used
			if size > 0 do th.ctx_window_tokens = size
			thread_record_provider_ctx(th, r.provider, th.ctx_used_tokens, th.ctx_window_tokens)
			if changed do daemon_broadcast_context(d, th)
		}

	case "turn_completed":
		// Grok Build reports per-turn token totals in `turn_completed.usage`.
		if uo, ok_u := acp_obj(upd, "usage"); ok_u {
			inp := json_obj_i64(uo, "inputTokens", 0)
			outp := json_obj_i64(uo, "outputTokens", 0)
			if inp + outp > 0 && th.ctx_used_tokens == 0 {
				th.ctx_used_tokens = inp + outp
				thread_record_provider_ctx(th, r.provider, th.ctx_used_tokens, th.ctx_window_tokens)
				daemon_broadcast_context(d, th)
			}
		}
	}
}

// ── Permissions (approval_hook.odin) ─────────────────────────────────────────

@(private = "file")
acp_choice_kind :: proc(c: Approval_Hook_Choice) -> string {
	return approval_hook_choice_wire(c) // the same words as ACP's PermissionOptionKind
}

@(private = "file")
acp_answer_line :: proc(option_id: string, attachments: []string = nil) -> string {
	if len(option_id) == 0 do return `{"outcome":{"outcome":"cancelled"}}`
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"outcome":{"outcome":"selected","optionId":`)
	json_write_str(&sb, option_id)
	strings.write_byte(&sb, '}')
	if len(attachments) > 0 {
		strings.write_string(&sb, `,"_meta":{"attachments":[`)
		for p, i in attachments {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, p)
		}
		strings.write_string(&sb, `],"context":`)
		json_write_str(&sb, ask_answer_wire_text("", attachments))
		strings.write_byte(&sb, '}')
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// The option for a choice: the exact kind, else its one-time / always sibling. "" = none fits.
@(private = "file")
acp_pick_option :: proc(opts: []Acp_Perm_Option, c: Approval_Hook_Choice) -> string {
	order: [2]Approval_Hook_Choice
	switch c {
	case .Allow_Once:    order = {.Allow_Once, .Allow_Always}
	case .Allow_Always:  order = {.Allow_Always, .Allow_Once}
	case .Reject_Once:   order = {.Reject_Once, .Reject_Always}
	case .Reject_Always: order = {.Reject_Always, .Reject_Once}
	}
	for want in order {
		for o in opts do if o.kind == acp_choice_kind(want) do return o.id
	}
	return ""
}

@(private = "file")
acp_on_permission :: proc(d: ^Daemon, job: ^Daemon_Job, raw_id: string, params: json.Object) {
	r := job.acp
	opts := make([dynamic]Acp_Perm_Option, 0, 4, context.temp_allocator)
	if arr, ok := acp_arr(params, "options"); ok {
		for ov in arr {
			oo, is_o := ov.(json.Object)
			if !is_o do continue
			id := json_obj_str(oo, "optionId", "")
			if len(id) == 0 do continue
			append(&opts, Acp_Perm_Option{id = id, name = json_obj_str(oo, "name", id), kind = json_obj_str(oo, "kind", "")})
		}
	}
	tc, _ := acp_obj(params, "toolCall")
	tool_call := json_obj_str(tc, "toolCallId", "")

	// `agy acp` sends native `ask_question` prompts over `session/request_permission` with
	// `toolCallId` prefixed by `interaction_`. Route them into Diri's structured AskUserQuestion
	// card — never auto-approving in Full access or showing a generic Allow/Deny card.
	if agy_is_user_input_request(tool_call) {
		tidx := store_find_thread(&d.state, job.thread_id)
		q, qok := agy_extract_ask_question(tc, opts[:])
		if tidx < 0 || !qok {
			ask_question_destroy(&q)
			acp_reply(job, raw_id, acp_answer_line(""))
			return
		}
		r.perm_seq += 1
		req_id := fmt.tprintf("acp-ask-%d", r.perm_seq)
		th := &d.state.threads[tidx]
		pending_ask_destroy(&th.pending_ask)
		qs := make([dynamic]Agent_Question, 0, 1)
		append(&qs, q)
		th.pending_ask = Pending_Ask{
			id          = strings.clone(req_id),
			provider    = strings.clone("acp"),
			tool_use_id = strings.clone(tool_call),
			msg_idx     = job.msg_idx,
			questions   = qs,
		}
		p := Acp_Pending_Perm{
			rpc_id     = strings.clone(raw_id),
			request_id = strings.clone(req_id),
			tool_call  = strings.clone(tool_call),
			is_ask     = true,
		}
		for o in opts do append(&p.options, Acp_Perm_Option{id = strings.clone(o.id), name = strings.clone(o.name), kind = strings.clone(o.kind)})
		append(&r.perms, p)
		turn_resume_on_waiting_changed(d, th)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return
	}

	tool: Acp_Tool
	defer acp_tool_destroy(&tool)
	acp_tool_merge(&tool, tc)
	// The call it asks about is part of the turn too: show it as a step.
	if _, on := r.phase.(Acp_Prompt); on && len(tool_call) > 0 {
		upd := tc
		upd["sessionUpdate"] = json.String("tool_call_update")
		acp_on_update(d, job, upd, "")
	}

	r.perm_seq += 1
	req_id := fmt.tprintf("acp-%d", r.perm_seq)
	if g_approval_hooks.ask != nil {
		hopts := make([dynamic]Approval_Hook_Option, 0, len(opts), context.temp_allocator)
		for o in opts {
			c, ok := approval_hook_choice_parse(o.kind)
			if ok do append(&hopts, Approval_Hook_Option{id = o.id, label = o.name, choice = c})
		}
		detail := len(tool.detail) > 0 ? tool.detail : tool.path
		rule_tool, rule_input := acp_rule_of(&tool, tc)
		req := Approval_Hook_Request{
			thread_id = job.thread_id, request_id = req_id, provider = r.provider, agent = acp_agent_name(r),
			tool_kind = tool.kind, title = acp_tool_label(&tool), detail = detail, options = hopts[:],
			rule_tool = rule_tool, rule_input = rule_input,
		}
		if g_approval_hooks.ask(d, &req) {
			p := Acp_Pending_Perm{rpc_id = strings.clone(raw_id), request_id = strings.clone(req_id), tool_call = strings.clone(tool_call)}
			for o in opts do append(&p.options, Acp_Perm_Option{id = strings.clone(o.id), name = strings.clone(o.name), kind = strings.clone(o.kind)})
			append(&r.perms, p)
			return
		}
		if req.decided {
			denied := req.choice == .Reject_Once || req.choice == .Reject_Always
			if denied do acp_mark_denied(d, job, tool_call)
			acp_reply(job, raw_id, acp_answer_line(acp_pick_option(opts[:], req.choice)))
			return
		}
	}
	// No approval UI took it: allow once, as the native chats run. A request with no allow
	// option (a question in disguise) is cancelled rather than answered at random.
	acp_reply(job, raw_id, acp_answer_line(acp_pick_option(opts[:], .Allow_Once)))
}

// The call a permission request is about, in approval-rule terms (approvals.odin), so "Always"
// rules and the safety checks for commands work the same as for Claude.
@(private = "file")
acp_rule_of :: proc(t: ^Acp_Tool, tc: json.Object) -> (tool: string, input_json: string) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	raw, has_raw := acp_obj(tc, "rawInput")
	switch {
	case len(t.mcp_tool) > 0:
		tool = mcp_claude_name(t.mcp_server, t.mcp_tool)
		if has_raw {
			if args, ok := raw["Arguments"].(json.Object); ok {
				b, err := json.marshal(args, allocator = context.temp_allocator)
				if err == nil do return tool, string(b)
			}
			// Eager MCP calls carry the tool's arguments directly in rawInput.
			b, err := json.marshal(raw, allocator = context.temp_allocator)
			if err == nil do return tool, string(b)
		}
		return tool, "{}"
	case t.kind == "execute" && len(t.detail) > 0:
		strings.write_string(&sb, `{"command":`)
		json_write_str(&sb, t.detail)
		strings.write_byte(&sb, '}')
		return "Bash", strings.to_string(sb)
	case t.kind == "edit" || t.kind == "delete" || t.kind == "move":
		strings.write_string(&sb, `{"file_path":`)
		json_write_str(&sb, t.path)
		strings.write_byte(&sb, '}')
		return "Edit", strings.to_string(sb)
	case t.kind == "fetch":
		strings.write_string(&sb, `{"url":`)
		json_write_str(&sb, t.detail)
		strings.write_byte(&sb, '}')
		return "WebFetch", strings.to_string(sb)
	}
	title := acp_clip(t.title, 60)
	return len(title) > 0 ? title : (len(t.kind) > 0 ? t.kind : "tool"), "{}"
}

// A refused call: its step reads "Denied: …" and the turn remembers it (acp_job_before_finish).
@(private = "file")
acp_mark_denied :: proc(d: ^Daemon, job: ^Daemon_Job, tool_call: string) {
	r := job.acp
	r.denied = true
	if len(tool_call) == 0 do return
	for &t in r.tools {
		if t.id != tool_call do continue
		if t.denied do return
		t.denied = true
		tidx := store_find_thread(&d.state, job.thread_id)
		if tidx < 0 do return
		th := &d.state.threads[tidx]
		if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
		daemon_record_or_upgrade_tool_step(d, th, job, &th.messages[job.msg_idx], Stream_Tool_Use{id = t.id, label = acp_tool_label(&t), meta = {kind = acp_kind_step_kind(t.kind)}})
		return
	}
}

// The person's answer from the approval UI. False when the request is no longer open.
acp_permission_answer :: proc(d: ^Daemon, thread_id, request_id: string, choice: Approval_Hook_Choice, option_id := "") -> bool {
	ji := daemon_find_job(d, thread_id)
	if ji < 0 || d.jobs[ji].acp == nil do return false
	job := &d.jobs[ji]
	r := job.acp
	for &p, i in r.perms {
		if p.request_id != request_id || p.is_ask do continue
		pick := ""
		for o in p.options do if len(option_id) > 0 && o.id == option_id do pick = o.id
		if len(pick) == 0 do pick = acp_pick_option(p.options[:], choice)
		for o in p.options {
			if o.id == pick && (o.kind == "reject_once" || o.kind == "reject_always") do acp_mark_denied(d, job, p.tool_call)
		}
		acp_reply(job, p.rpc_id, acp_answer_line(pick))
		acp_perm_destroy(&p)
		ordered_remove(&r.perms, i)
		return true
	}
	return false
}

// The person's answer from the AskUserQuestion card for an `agy` `interaction_*` question.
// Returns (matched_option_label, ok). When `dismiss` is true, replies with `cancelled`.
// Attached files are granted readable path access (`r.add_dirs`) and carried in `_meta`.
acp_ask_resolve :: proc(d: ^Daemon, thread_id, request_id, answer: string, dismiss: bool, attachments: []string = nil) -> (label: string, ok: bool) {
	ji := daemon_find_job(d, thread_id)
	if ji < 0 || d.jobs[ji].acp == nil do return "", false
	job := &d.jobs[ji]
	r := job.acp
	for &p, i in r.perms {
		if p.request_id != request_id || !p.is_ask do continue
		if dismiss {
			acp_reply(job, p.rpc_id, acp_answer_line(""))
			acp_perm_destroy(&p)
			ordered_remove(&r.perms, i)
			return "", true
		}
		pick := agy_match_ask_option(p.options[:], answer)
		if len(pick) == 0 do return "", false
		chosen_label := answer
		for o in p.options {
			if o.id == pick {
				chosen_label = len(strings.trim_space(o.name)) > 0 ? strings.clone(strings.trim_space(o.name), context.temp_allocator) : strings.clone(o.id, context.temp_allocator)
				break
			}
		}
		acp_add_readable_dirs(r, attachments)
		acp_reply(job, p.rpc_id, acp_answer_line(pick, attachments))
		acp_perm_destroy(&p)
		ordered_remove(&r.perms, i)
		return chosen_label, true
	}
	return "", false
}

// Every open request ends without an answer: the agent is told "cancelled", the UI drops it.
acp_job_withdraw :: proc(d: ^Daemon, job: ^Daemon_Job) {
	mcpx_elicit_withdraw_session(d, job.thread_id)
	r := job.acp
	if r == nil do return
	for &p in r.perms {
		acp_reply(job, p.rpc_id, acp_answer_line(""))
		if p.is_ask {
			if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 && d.state.threads[tidx].pending_ask.id == p.request_id {
				pending_ask_destroy(&d.state.threads[tidx].pending_ask)
			}
		} else if g_approval_hooks.withdraw != nil {
			g_approval_hooks.withdraw(d, job.thread_id, p.request_id)
		}
		acp_perm_destroy(&p)
	}
	clear(&r.perms)
}

// ── Stop, timers, exit ───────────────────────────────────────────────────────

// Stop: ask the agent to end the turn. False when there is no turn to cancel (kill instead).
acp_job_cancel :: proc(d: ^Daemon, job: ^Daemon_Job) -> bool {
	r := job.acp
	if r == nil || job.stdin_fd <= 0 do return false
	turn := (&r.phase.(Acp_Prompt)) or_return
	acp_job_withdraw(d, job) // spec: answer open permission requests with "cancelled"
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":`)
	json_write_str(&sb, r.session_id)
	strings.write_string(&sb, "}}")
	if !acp_send(job, strings.to_string(sb)) do return false
	turn.cancel_at_ms = acp_now_ms()
	return true
}

// Daemon loop: a cancel or a closed turn the agent does not finish in time is killed.
acp_job_tick :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.acp
	if r == nil || job.exited || job.pid <= 0 || r.killed do return
	now := acp_now_ms()
	// agy answers the prompt only when its subagents and background commands have ended, which may be
	// never (a dev server, a command waiting for input). Its reply is over before that.
	if p, on := r.phase.(Acp_Prompt); on && p.quiet_ms > 0 && now - p.quiet_ms >= LIVE_QUIET_MS && p.cancel_at_ms == 0 && !job.live.idle && live_unread(job) == 0 && len(r.perms) == 0 {
		open, background := false, false
		for &t in r.tools {
			if t.background do background = true
			else if t.open do open = true
		}
		if !open && (r.spawned || (background && p.said)) do live_settle(d, job, false) // live_turns.odin
	}
	// A Gemini turn stuck in a content-safety doom loop (every planner step filtered, far past agy's own
	// ~4 retries) would otherwise sit on "Thinking…" for minutes. Poll agy's session log; once the blocks
	// pile well past what a transient block recovers in, surface the block and end the turn rather than
	// wait agy out. The filter is Gemini's: this does not get the reply, only stops the silent wait.
	if p, on := &r.phase.(Acp_Prompt); on && p.cancel_at_ms == 0 && r.provider == .Gemini && len(r.session_id) > 0 && now - r.gemini_poll_ms >= GEMINI_SAFETY_POLL_MS {
		r.gemini_poll_ms = now
		if gemini_session_db_safety_streak(r.session_id, r.db_start_idx) >= GEMINI_SAFETY_STREAK_LIMIT {
			if len(r.error) == 0 do r.error = strings.clone(GEMINI_CONTENT_BLOCKED_MSG)
			acp_job_cancel(d, job)
		}
	}
	late := false
	switch p in r.phase {
	case Acp_Init, Acp_Load, Acp_Resume, Acp_Fork, Acp_New, Acp_Set:
	case Acp_Prompt:
		late = p.cancel_at_ms > 0 && now - p.cancel_at_ms > ACP_CANCEL_GRACE_MS
	case Acp_Closing:
		late = now - p.at_ms > ACP_CLOSE_GRACE_MS || (p.cancel_at_ms > 0 && !p.answered && now - p.cancel_at_ms > ACP_CANCEL_GRACE_MS)
	}
	if late {
		r.killed = true
		diri_proc_kill_group(job.pid)
	}
}

// Before daemon_finish_job reads the exit status: a turn the agent answered ended well even if
// the process was killed after it; a turn that never got going says why.
acp_job_before_finish :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.acp
	if r == nil do return
	acp_job_withdraw(d, job)
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	th.gemini_retrying = false
	if job.stopped_by_user {
		job.exit_code = 0
		return
	}
	msg := ""
	closing, _ := r.phase.(Acp_Closing)
	switch {
	case len(r.error) > 0:
		msg = r.error
	case closing.answered:
		job.exit_code = 0
		// A refused tool and nothing said after it: not a silent success.
		// A denial the person made on the card already shows as a "Denied" row; the line is for
		// denials they did not see (Plan mode, the agent's own permission check).
		if r.denied && job.msg_idx >= 0 && job.msg_idx < len(th.messages) && len(strings.trim_space(th.messages[job.msg_idx].text)) == 0 && len(th.last_error) == 0 {
			shown := false
			for &a in th.messages[job.msg_idx].asked do if a.denied do shown = true
			if !shown do th.last_error = strings.clone(tool_denied_line(acp_agent_name(r)))
		}
		return
	case job.exit_code == 127 && r.provider == .Gemini:
		msg = "Install the Antigravity CLI (agy) to chat with Gemini."
	case job.exit_code == 127 && r.provider == .Grok:
		msg = "Install the Grok Build CLI (grok) to chat with Grok Build."
	case job.exit_code == 127:
		m, ok := acp_manifest_for_model(r.agent)
		msg = !ok ? "This agent is not installed." : len(m.install) == 0 ? fmt.tprintf("Diri can't find %s on this computer.", m.name) : fmt.tprintf("%s is not installed. Install it with: %s", m.name, m.install)
	case len(strings.trim_space(string(job.err_buf[:]))) == 0:
		msg = fmt.tprintf("%s stopped before it answered.", acp_agent_name(r))
	}
	if len(msg) > 0 && len(th.last_error) == 0 {
		delete(th.last_error)
		th.last_error = strings.clone(msg)
	}
	if job.exit_code == 0 do job.exit_code = 1
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

// The phase as a running daemon of another version reads it: these numbers and the flat fields
// beside them are the format, so neither may change meaning.
Acp_Phase_Wire :: enum u8 {
	Init       = 0,
	Load       = 1,
	New        = 2,
	Prompt     = 3,
	Closing    = 4,
	Set_Model  = 5,
	Set_Effort = 6,
	Set_Mode   = 7,
	Resume     = 8,
	Fork       = 9,
}

@(private = "file")
Acp_Phase_Fields :: struct {
	phase:                              Acp_Phase_Wire,
	init_id, session_req_id, prompt_id: int,
	completed:                          bool,
	cancel_at, close_at, quiet:         i64,
	said:                               bool,
}

@(private = "file")
ACP_SETTING_WIRE := [Acp_Setting]Acp_Phase_Wire {
	.Model  = .Set_Model,
	.Effort = .Set_Effort,
	.Mode   = .Set_Mode,
}

@(private = "file")
acp_phase_to_wire :: proc(phase: Acp_Phase) -> (w: Acp_Phase_Fields) {
	switch p in phase {
	case Acp_Init:    w = {phase = .Init, init_id = p.id}
	case Acp_Load:    w = {phase = .Load, session_req_id = p.id}
	case Acp_Resume:  w = {phase = .Resume, session_req_id = p.id}
	case Acp_Fork:    w = {phase = .Fork, session_req_id = p.id}
	case Acp_New:     w = {phase = .New, session_req_id = p.id}
	case Acp_Set:     w = {phase = ACP_SETTING_WIRE[p.what], session_req_id = p.id}
	case Acp_Prompt:  w = {phase = .Prompt, prompt_id = p.id, cancel_at = p.cancel_at_ms, quiet = p.quiet_ms, said = p.said}
	case Acp_Closing: w = {phase = .Closing, prompt_id = p.prompt_id, completed = p.answered, cancel_at = p.cancel_at_ms, close_at = p.at_ms}
	}
	return
}

@(private = "file")
acp_phase_from_wire :: proc(w: Acp_Phase_Fields) -> Acp_Phase {
	switch w.phase {
	case .Init:       return Acp_Init{w.init_id}
	case .Load:       return Acp_Load{w.session_req_id}
	case .Resume:     return Acp_Resume{w.session_req_id}
	case .Fork:       return Acp_Fork{w.session_req_id}
	case .New:        return Acp_New{w.session_req_id}
	case .Prompt:     return Acp_Prompt{id = w.prompt_id, cancel_at_ms = w.cancel_at, quiet_ms = w.quiet, said = w.said}
	case .Closing:    return Acp_Closing{at_ms = w.close_at, answered = w.completed, prompt_id = w.prompt_id, cancel_at_ms = w.cancel_at}
	case .Set_Model:  return Acp_Set{w.session_req_id, .Model}
	case .Set_Effort: return Acp_Set{w.session_req_id, .Effort}
	case .Set_Mode:   return Acp_Set{w.session_req_id, .Mode}
	}
	return Acp_Init{w.init_id}
}

acp_handoff_write :: proc(sb: ^strings.Builder, j: ^Daemon_Job) {
	r := j.acp
	if r == nil do return
	w := acp_phase_to_wire(r.phase)
	fmt.sbprintf(sb, `,"acp":{{"phase":%d,"next_id":%d,"init_id":%d,"session_req_id":%d,"prompt_id":%d`, int(w.phase), r.next_id, w.init_id, w.session_req_id, w.prompt_id)
	fmt.sbprintf(sb, `,"can_continue":%v,"can_eager_mcp":%v,"can_resume":%v,"can_fork":%v,"can_add_dirs":%v,"can_mcp_http":%v,"can_mcp_sse":%v,"model_replied":%v,"continued":%v,"db_start_idx":%d`, r.can_continue, r.can_eager_mcp, r.can_resume, r.can_fork, r.can_add_dirs, r.can_mcp_http, r.can_mcp_sse, r.model_replied, r.continued, r.db_start_idx)
	fmt.sbprintf(sb, `,"can_load":%v,"can_image":%v,"can_audio":%v,"completed":%v,"killed":%v,"cancel_at":%d,"close_at":%d,"perm_seq":%d`, r.can_load, r.can_image, r.can_audio, w.completed, r.killed, w.cancel_at, w.close_at, r.perm_seq)
	fmt.sbprintf(sb, `,"use_fresh":%v,"denied":%v,"spawned":%v,"quiet":%d,"said":%v`, r.use_fresh, r.denied, r.spawned, w.quiet, w.said)
	kv := [?][2]string{
		{"agent", r.agent}, {"cwd", r.cwd}, {"session_id", r.session_id}, {"load_sid", r.load_sid}, {"fork_sid", r.fork_sid}, {"prompt", r.prompt},
		{"fresh_prompt", r.fresh_prompt}, {"images", r.images}, {"audio", r.audio}, {"stop_reason", r.stop_reason}, {"error", r.error}, {"mcp_exe", r.mcp_exe}, {"mcp_sock", r.mcp_sock},
		{"mcp_cua", r.mcp_cua}, {"set_model", r.set_model}, {"model_option", r.model_option}, {"set_mode", r.set_mode}, {"says", r.says},
		{"provider", r.provider == .Gemini ? "gemini" : (r.provider == .Grok ? "grok" : "acp")},
	}
	for p in kv {
		fmt.sbprintf(sb, `,"%s":`, p[0])
		json_write_str(sb, p[1])
	}
	strings.write_string(sb, `,"tools":[`)
	for &t, i in r.tools {
		if i > 0 do strings.write_byte(sb, ',')
		tk := [?][2]string{{"id", t.id}, {"kind", t.kind}, {"title", t.title}, {"detail", t.detail}, {"path", t.path}, {"mcp_server", t.mcp_server}, {"mcp_tool", t.mcp_tool}}
		strings.write_byte(sb, '{')
		for p, k in tk {
			if k > 0 do strings.write_byte(sb, ',')
			fmt.sbprintf(sb, `"%s":`, p[0])
			json_write_str(sb, p[1])
		}
		fmt.sbprintf(sb, `,"new_file":%v,"failed":%v,"denied":%v,"open":%v,"background":%v,"is_update_steps":%v}}`, t.new_file, t.failed, t.denied, t.open, t.background, t.is_update_steps)
	}
	strings.write_string(sb, `],"perms":[`)
	for &p, i in r.perms {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"rpc_id":`)
		json_write_str(sb, p.rpc_id)
		strings.write_string(sb, `,"request_id":`)
		json_write_str(sb, p.request_id)
		strings.write_string(sb, `,"tool_call":`)
		json_write_str(sb, p.tool_call)
		if p.is_ask do strings.write_string(sb, `,"is_ask":true`)
		strings.write_string(sb, `,"options":[`)
		for &o, k in p.options {
			if k > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, `{"id":`)
			json_write_str(sb, o.id)
			strings.write_string(sb, `,"name":`)
			json_write_str(sb, o.name)
			strings.write_string(sb, `,"kind":`)
			json_write_str(sb, o.kind)
			strings.write_byte(sb, '}')
		}
		strings.write_string(sb, "]}")
	}
	strings.write_string(sb, "]}")
}

acp_handoff_read :: proc(o: json.Object, j: ^Daemon_Job) {
	a, ok := acp_obj(o, "acp")
	if !ok do return
	r := new(Acp_Run)
	j.acp = r
	r.thought_step = -1
	r.db_start_idx = json_obj_i64(a, "db_start_idx", -1)
	r.phase = acp_phase_from_wire({
		phase          = Acp_Phase_Wire(clamp(json_obj_int(a, "phase", 0), 0, int(max(Acp_Phase_Wire)))),
		init_id        = json_obj_int(a, "init_id", 0),
		session_req_id = json_obj_int(a, "session_req_id", 0),
		prompt_id      = json_obj_int(a, "prompt_id", 0),
		completed      = json_obj_bool(a, "completed", false),
		cancel_at      = json_obj_i64(a, "cancel_at", 0),
		close_at       = json_obj_i64(a, "close_at", 0),
		quiet          = json_obj_i64(a, "quiet", 0),
		said           = json_obj_bool(a, "said", false),
	})
	prov_s := json_obj_str(a, "provider", "")
	r.provider = prov_s == "gemini" ? .Gemini : (prov_s == "grok" ? .Grok : .Acp)
	r.set_model = strings.clone(json_obj_str(a, "set_model", ""))
	r.set_mode = strings.clone(json_obj_str(a, "set_mode", ""))
	r.model_option = strings.clone(json_obj_str(a, "model_option", ""))
	if len(r.model_option) > 0 do r.model_way = .Config
	r.use_fresh = json_obj_bool(a, "use_fresh", false)
	r.denied = json_obj_bool(a, "denied", false)
	r.spawned = json_obj_bool(a, "spawned", false)
	r.says = strings.clone(json_obj_str(a, "says", ""))
	r.next_id = json_obj_int(a, "next_id", 0)
	r.can_continue = json_obj_bool(a, "can_continue", false)
	r.can_eager_mcp = json_obj_bool(a, "can_eager_mcp", false)
	r.can_resume = json_obj_bool(a, "can_resume", false)
	r.can_fork = json_obj_bool(a, "can_fork", false)
	r.can_add_dirs = json_obj_bool(a, "can_add_dirs", false)
	r.can_mcp_http = json_obj_bool(a, "can_mcp_http", false)
	r.can_mcp_sse = json_obj_bool(a, "can_mcp_sse", false)
	r.continued = json_obj_bool(a, "continued", false)
	r.model_replied = json_obj_bool(a, "model_replied", false)
	r.can_load = json_obj_bool(a, "can_load", false)
	r.can_image = json_obj_bool(a, "can_image", false)
	r.can_audio = json_obj_bool(a, "can_audio", false)
	r.killed = json_obj_bool(a, "killed", false)
	r.perm_seq = json_obj_int(a, "perm_seq", 0)
	r.agent = strings.clone(json_obj_str(a, "agent", ""))
	r.cwd = strings.clone(json_obj_str(a, "cwd", ""))
	r.session_id = strings.clone(json_obj_str(a, "session_id", ""))
	r.load_sid = strings.clone(json_obj_str(a, "load_sid", ""))
	r.fork_sid = strings.clone(json_obj_str(a, "fork_sid", ""))
	r.prompt = strings.clone(json_obj_str(a, "prompt", ""))
	r.fresh_prompt = strings.clone(json_obj_str(a, "fresh_prompt", ""))
	r.images = strings.clone(json_obj_str(a, "images", ""))
	r.audio = strings.clone(json_obj_str(a, "audio", ""))
	r.stop_reason = strings.clone(json_obj_str(a, "stop_reason", ""))
	r.error = strings.clone(json_obj_str(a, "error", ""))
	r.mcp_exe = strings.clone(json_obj_str(a, "mcp_exe", ""))
	r.mcp_sock = strings.clone(json_obj_str(a, "mcp_sock", ""))
	r.mcp_cua = strings.clone(json_obj_str(a, "mcp_cua", ""))
	if tv, has := acp_arr(a, "tools"); has {
		for v in tv {
			to := v.(json.Object) or_continue
			append(&r.tools, Acp_Tool{
				id = strings.clone(json_obj_str(to, "id", "")), kind = strings.clone(json_obj_str(to, "kind", "")),
				title = strings.clone(json_obj_str(to, "title", "")), detail = strings.clone(json_obj_str(to, "detail", "")),
				path = strings.clone(json_obj_str(to, "path", "")), new_file = json_obj_bool(to, "new_file", false), failed = json_obj_bool(to, "failed", false),
				denied = json_obj_bool(to, "denied", false), open = json_obj_bool(to, "open", false), background = json_obj_bool(to, "background", false), mcp_server = strings.clone(json_obj_str(to, "mcp_server", "")),
				mcp_tool = strings.clone(json_obj_str(to, "mcp_tool", "")), is_update_steps = json_obj_bool(to, "is_update_steps", false),
			})
		}
	}
	if pv, has := acp_arr(a, "perms"); has {
		for v in pv {
			po := v.(json.Object) or_continue
			p := Acp_Pending_Perm{rpc_id = strings.clone(json_obj_str(po, "rpc_id", "")), request_id = strings.clone(json_obj_str(po, "request_id", "")), tool_call = strings.clone(json_obj_str(po, "tool_call", "")), is_ask = json_obj_bool(po, "is_ask", false)}
			if ov, has_o := acp_arr(po, "options"); has_o {
				for x in ov {
					oo := x.(json.Object) or_continue
					append(&p.options, Acp_Perm_Option{id = strings.clone(json_obj_str(oo, "id", "")), name = strings.clone(json_obj_str(oo, "name", "")), kind = strings.clone(json_obj_str(oo, "kind", ""))})
				}
			}
			append(&r.perms, p)
		}
	}
}

@(test)
test_acp_mcp_servers_offer_computer_use :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	r := Acp_Run{mcp_exe = "/a/diri-odin", mcp_sock = "/s.sock"}
	v, err := json.parse(transmute([]u8)acp_mcp_servers(&r, "t-1"), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	testing.expect_value(t, len(v.(json.Array)), 1)
	r.mcp_cua = "/c/diri-cua"
	v, err = json.parse(transmute([]u8)acp_mcp_servers(&r, "t-1"), allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	arr := v.(json.Array)
	testing.expect_value(t, len(arr), 2)
	if len(arr) == 2 {
		cu := arr[1].(json.Object)
		testing.expect_value(t, string(cu["name"].(json.String)), CUA_MCP_SERVER_NAME)
		testing.expect_value(t, string(cu["command"].(json.String)), "/c/diri-cua")
		env_arr := cu["env"].(json.Array)
		testing.expect_value(t, len(env_arr), 7)
		has_sid, has_sock := false, false
		for entry in env_arr {
			eo := entry.(json.Object)
			k := string(eo["name"].(json.String))
			val := string(eo["value"].(json.String))
			if k == "DIRI_SESSION_ID" && val == "t-1" do has_sid = true
			if k == "DIRI_SOCKET" && val == "/s.sock" do has_sock = true
		}
		testing.expect(t, has_sid && has_sock, "ACP computer-use server must receive per-lane DIRI_SESSION_ID and DIRI_SOCKET")
	}
}

// A daemon upgrade can land on any step, and the other daemon may be older: every phase keeps the
// number and flat fields it has always had, and comes back as it was.
@(test)
test_acp_phase_handoff_format :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		phase: Acp_Phase,
		want:  Acp_Phase_Fields,
	} {
		{Acp_Init{1}, {phase = .Init, init_id = 1}},
		{Acp_Load{2}, {phase = .Load, session_req_id = 2}},
		{Acp_New{3}, {phase = .New, session_req_id = 3}},
		{Acp_Set{4, .Model}, {phase = .Set_Model, session_req_id = 4}},
		{Acp_Set{5, .Effort}, {phase = .Set_Effort, session_req_id = 5}},
		{Acp_Set{6, .Mode}, {phase = .Set_Mode, session_req_id = 6}},
		{Acp_Prompt{7, 70, 71, true}, {phase = .Prompt, prompt_id = 7, cancel_at = 70, quiet = 71, said = true}},
		{Acp_Closing{80, true, 8, 81}, {phase = .Closing, prompt_id = 8, completed = true, close_at = 80, cancel_at = 81}},
	}
	for c in cases {
		testing.expect_value(t, acp_phase_to_wire(c.phase), c.want)
		job: Daemon_Job
		job.acp = new(Acp_Run)
		job.acp.phase = c.phase
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"x":1`)
		acp_handoff_write(&sb, &job)
		strings.write_byte(&sb, '}')
		v, err := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
		testing.expect(t, err == .None)
		back: Daemon_Job
		acp_handoff_read(v.(json.Object), &back)
		testing.expect_value(t, back.acp.phase, c.phase)
		acp_run_free(&job)
		acp_run_free(&back)
	}

	// What 2.0 writes mid-turn: ids of finished steps are still filled in, and are ignored.
	old := `{"acp":{"phase":3,"next_id":9,"init_id":1,"session_req_id":2,"prompt_id":9,"completed":false,"killed":false,"cancel_at":0,"close_at":0,"quiet":12}}`
	v, _ := json.parse(transmute([]u8)old, allocator = context.temp_allocator)
	job: Daemon_Job
	acp_handoff_read(v.(json.Object), &job)
	defer acp_run_free(&job)
	testing.expect_value(t, job.acp.phase, Acp_Phase(Acp_Prompt{id = 9, quiet_ms = 12}))
	testing.expect(t, acp_takes_input(&job))
}
