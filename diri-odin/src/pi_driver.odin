package diri

// Native Pi RPC chat driver (`pi --mode rpc --no-themes`).
//
// Wire (Pi RPC, JSONL over stdin/stdout — never JSON-RPC):
//   stdin:  {"id":"pi-1","type":"get_state"}\n
//           {"id":"pi-2","type":"get_available_models"}\n
//           {"id":"pi-3","type":"get_commands"}\n
//           {"id":"pi-4","type":"set_model","provider":...,"modelId":...}\n
//           {"id":"pi-5","type":"set_thinking_level","level":...}\n
//           {"id":"pi-6","type":"prompt","message":...,"images":[...]}\n
//   stdout: {"id":"...","type":"response","command":...,"success":true,"data":{...}}\n
//           {"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"..."}}\n
//           {"type":"tool_execution_start"|"tool_execution_update"|"tool_execution_end",...}\n
//           {"type":"agent_end"} / {"type":"agent_settled"}\n
//
// Turn completion follows Pi's settlement contract (verified against Zeron & T3 Code):
//   - `prompt` response only acknowledges preflight (`data.disposition == "handled"` closes without a run).
//   - `agent_end` ends one model iteration; retries/compaction/follow-ups can continue.
//   - On `agent_settled` (or `agent_end` on older Pi), an ordered `get_state` barrier refreshes
//     `sessionFile` (which Pi materializes lazily on the first assistant reply) and confirms
//     `!isStreaming && !isCompacting && pendingMessageCount == 0` before closing stdin.
//   - Steering sends `prompt` with `"streamingBehavior":"steer"` while a turn is running.
//   - Stop sends `clear_queue` + `abort` and kills the process group after PI_CANCEL_GRACE_MS.

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

PI_MODEL_BASE       :: "acp:pi"
PI_CANCEL_GRACE_MS  :: 3000
PI_CLOSE_GRACE_MS   :: 2000
PI_MAX_TOOLS        :: 128
PI_THOUGHT_LABEL    :: 72
PI_MAX_IMAGE_BYTES  :: 16 * 1024 * 1024

Pi_Phase :: enum u8 {
	Init,      // get_state + get_available_models sent
	Configure, // set_model / set_thinking_level sent
	Turn,      // prompt / compact sent: events are the turn
	Settling,  // ordered get_state barrier sent to refresh sessionFile and confirm idle
	Closing,   // turn over, stdin closed
}

Pi_Model_Ref :: struct {
	provider: string,
	id:       string,
	name:     string,
	window:   i64,
}

Pi_Tool :: struct {
	id, name, path, detail: string,
	old_text, new_text:     string,
	output:                 string,
	line_start:             i32,
	new_file:               bool,
	failed:                 bool,
	open:                   bool,
}

Pi_Run :: struct {
	phase:           Pi_Phase,
	next_id:         int,
	state_req_id:    string,
	models_req_id:   string,
	cmds_req_id:     string,
	model_req_id:    string,
	effort_req_id:   string,
	prompt_req_id:   string,
	settle_req_id:   string,
	got_state:       bool,
	got_models:      bool,
	session_file:    string,
	session_id:      string,
	cur_provider:    string,
	cur_model_id:    string,
	context_window:  i64,
	want_model:      string, // "<provider>/<modelId>" from "acp:pi/<provider>/<modelId>", "" = Pi default
	want_effort:     Effort_Level,
	cwd:             string,
	prompt:          string,
	fresh_prompt:    string,
	images:          string, // attachment paths separated by '\n'
	use_fresh:       bool,
	is_compact_turn: bool,
	agent_running:   bool,
	completed:       bool,
	aborted:         bool,
	killed:          bool,
	error:           string,
	cancel_at_ms:    i64,
	close_at_ms:     i64,
	streamed_text:   [dynamic]u8, // current assistant message streamed text (for message_end suffix fallback)
	thought_step:    int,         // step index of open thought block, -1 = none
	thought:         [dynamic]u8,
	models:          [dynamic]Pi_Model_Ref,
	tools:           [dynamic]Pi_Tool,
}

pi_is_model :: proc(model_id: string) -> bool {
	base, _ := acp_model_split(model_id)
	return base == PI_MODEL_BASE
}

@(private = "file")
pi_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
pi_set :: proc(dst: ^string, v: string) {
	if dst^ == v do return
	delete(dst^)
	dst^ = len(v) > 0 ? strings.clone(v) : ""
}

@(private = "file")
pi_tool_destroy :: proc(t: ^Pi_Tool) {
	delete(t.id); delete(t.name); delete(t.path); delete(t.detail)
	delete(t.old_text); delete(t.new_text); delete(t.output)
	t^ = {}
}

@(private = "file")
pi_model_ref_destroy :: proc(m: ^Pi_Model_Ref) {
	delete(m.provider); delete(m.id); delete(m.name)
	m^ = {}
}

pi_run_free :: proc(j: ^Daemon_Job) {
	r := j.pi
	if r == nil do return
	delete(r.state_req_id); delete(r.models_req_id); delete(r.cmds_req_id)
	delete(r.model_req_id); delete(r.effort_req_id); delete(r.prompt_req_id); delete(r.settle_req_id)
	delete(r.session_file); delete(r.session_id); delete(r.cur_provider); delete(r.cur_model_id)
	delete(r.want_model); delete(r.cwd); delete(r.prompt); delete(r.fresh_prompt); delete(r.images)
	delete(r.error)
	delete(r.streamed_text)
	delete(r.thought)
	for &m in r.models do pi_model_ref_destroy(&m)
	delete(r.models)
	for &t in r.tools do pi_tool_destroy(&t)
	delete(r.tools)
	free(r)
	j.pi = nil
}

// ── Wire helpers ─────────────────────────────────────────────────────────────

@(private = "file")
pi_send :: proc(job: ^Daemon_Job, line: string) -> bool {
	if job.stdin_fd <= 0 do return false
	if !daemon_job_send_line(job.stdin_fd, line) { // daemon_out.odin: queued, never waits for the agent
		diri_fd_close(job.stdin_fd)
		job.stdin_fd = -1
		return false
	}
	return true
}

@(private = "file")
pi_next_id :: proc(r: ^Pi_Run, allocator := context.allocator) -> string {
	r.next_id += 1
	return fmt.aprintf("pi-%d", r.next_id, allocator = allocator)
}

@(private = "file")
pi_send_simple :: proc(job: ^Daemon_Job, cmd_type: string) -> string {
	r := job.pi
	if r == nil do return ""
	id := pi_next_id(r)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"type":`)
	json_write_str(&sb, cmd_type)
	strings.write_byte(&sb, '}')
	if !pi_send(job, strings.to_string(sb)) {
		delete(id)
		return ""
	}
	return id
}

// Pi thinking levels: off | minimal | low | medium | high | xhigh.
pi_effort_wire :: proc(e: Effort_Level) -> string {
	#partial switch e {
	case .Off:     return "off"
	case .Minimal: return "minimal"
	case .Low:     return "low"
	case .Medium:  return "medium"
	case .High:    return "high"
	case .XHigh, .Max, .Ultra, .Persistent: return "xhigh"
	}
	return ""
}

pi_effort_set_for_reasoning :: proc(reasoning: bool) -> Effort_Set {
	if !reasoning do return {}
	return {.Off, .Minimal, .Low, .Medium, .High, .XHigh}
}

// Resolve "<provider>/<modelId>" against the `{provider, id}` pairs Pi reported so providers or
// model IDs that contain "/" split accurately (matching T3 Code's resolvePiModelSlug).
pi_resolve_model_slug :: proc(slug: string, reported: []Pi_Model_Ref) -> (provider, model_id: string, ok: bool) {
	if len(slug) == 0 do return "", "", false
	for m in reported {
		if len(m.provider) > 0 && len(m.id) > 0 {
			if len(slug) == len(m.provider) + 1 + len(m.id) &&
				strings.has_prefix(slug, m.provider) &&
				slug[len(m.provider)] == '/' &&
				strings.has_suffix(slug, m.id) {
				return m.provider, m.id, true
			}
		} else if len(m.id) > 0 && slug == m.id {
			return m.provider, m.id, true
		}
	}
	slash := strings.index_byte(slug, '/')
	if slash <= 0 || slash == len(slug) - 1 do return "", "", false
	return slug[:slash], slug[slash + 1:], true
}

// Parse `/compact` or `/compact <instructions>` into a Pi native RPC compact command.
pi_parse_compact_cmd :: proc(text: string) -> (custom: string, is_compact: bool) {
	tr := strings.trim_space(text)
	if tr == "/compact" do return "", true
	if !strings.has_prefix(tr, "/compact") do return "", false
	rest := tr[len("/compact"):]
	if len(rest) == 0 do return "", true
	if rest[0] != ' ' && rest[0] != '\t' && rest[0] != '\n' && rest[0] != '\r' do return "", false
	return strings.trim_space(rest), true
}

@(private = "file")
pi_image_mime :: proc(path: string) -> string {
	low := strings.to_lower(path, context.temp_allocator)
	switch {
	case strings.has_suffix(low, ".png"):  return "image/png"
	case strings.has_suffix(low, ".jpg"), strings.has_suffix(low, ".jpeg"): return "image/jpeg"
	case strings.has_suffix(low, ".webp"): return "image/webp"
	case strings.has_suffix(low, ".gif"):  return "image/gif"
	}
	return ""
}

pi_pack_images :: proc(atts: []string) -> string {
	sb := strings.builder_make()
	for p in atts {
		if !attachment_is_image(p) || len(pi_image_mime(p)) == 0 do continue
		if sb.buf != nil && len(sb.buf) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, p)
	}
	return strings.to_string(sb)
}

@(private = "file")
pi_write_images_field :: proc(sb: ^strings.Builder, packed_paths: string) {
	if len(packed_paths) == 0 do return
	rest := packed_paths
	wrote := false
	for p in strings.split_lines_iterator(&rest) {
		mime := pi_image_mime(p)
		if len(mime) == 0 do continue
		fi, serr := os.stat(p, context.temp_allocator)
		if serr != nil || fi.size <= 0 || fi.size > PI_MAX_IMAGE_BYTES do continue
		data, rerr := os.read_entire_file_from_path(p, context.temp_allocator)
		if rerr != nil || len(data) == 0 do continue
		enc, berr := base64.encode(data, allocator = context.temp_allocator)
		if berr != nil || len(enc) == 0 do continue
		if !wrote {
			strings.write_string(sb, `,"images":[`)
			wrote = true
		} else {
			strings.write_byte(sb, ',')
		}
		strings.write_string(sb, `{"type":"image","data":`)
		json_write_str(sb, enc)
		strings.write_string(sb, `,"mimeType":`)
		json_write_str(sb, mime)
		strings.write_byte(sb, '}')
	}
	if wrote do strings.write_byte(sb, ']')
}

// ── Launch argv ──────────────────────────────────────────────────────────────

// Builds argv for `pi --mode rpc --no-themes [--session <file>] [extra...]`.
// Returns `resumed = true` when a saved session file was found and passed via `--session`.
pi_build_argv :: proc(
	spec: Model_Spec,
	saved_sid: string,
	saved_agent: string,
	extra_args: []string,
	allocator := context.temp_allocator,
) -> (argv: [dynamic]cstring, resumed: bool) {
	argv = make([dynamic]cstring, 0, 16, allocator)
	acp_append_argv(&argv, spec.id, allocator)
	if saved_agent == PI_MODEL_BASE && len(saved_sid) > 0 && os.exists(saved_sid) {
		append(&argv, cstring("--session"))
		append(&argv, strings.clone_to_cstring(saved_sid, allocator))
		resumed = true
	}
	for ea in extra_args {
		if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
	}
	append(&argv, nil)
	return
}

// ── Model discovery (background probe, model_catalog.odin) ───────────────────

// Parses JSONL stdout of a short-lived `pi --mode rpc --no-themes --no-session` probe.
pi_models_parse_probe :: proc(
	text: string,
	out: ^[dynamic]Acp_Model,
	allocator := context.temp_allocator,
) -> (default_model: string, default_efforts: Effort_Set) {
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 || line[0] != '{' do continue
		val, jerr := json.parse_string(line, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, is_o := val.(json.Object)
		if !is_o || json_obj_str(root, "type", "") != "response" || !json_obj_bool(root, "success", false) do continue
		cmd := json_obj_str(root, "command", "")
		data, has_d := root["data"].(json.Object)
		if !has_d do continue
		switch cmd {
		case "get_state":
			if m, has_m := data["model"].(json.Object); has_m {
				prov := json_obj_str(m, "provider", "")
				mid := json_obj_str(m, "id", "")
				if len(prov) > 0 && len(mid) > 0 {
					default_model = fmt.aprintf("%s/%s", prov, mid, allocator = allocator)
				} else if len(mid) > 0 {
					default_model = strings.clone(mid, allocator)
				}
				if json_obj_bool(m, "reasoning", false) && default_efforts == {} {
					default_efforts = pi_effort_set_for_reasoning(true)
				}
			}
		case "get_available_thinking_levels":
			if arr, is_a := data["levels"].(json.Array); is_a {
				effs: Effort_Set
				for item in arr {
					if s, is_s := item.(json.String); is_s {
						lv := strings.to_lower(strings.trim_space(string(s)), context.temp_allocator)
						if lv == "off" {
							effs += {.Off}
						} else if e, ok_e := effort_parse(lv); ok_e {
							effs += {e}
						}
					}
				}
				if effs != {} do default_efforts = effs
			}
		case "get_available_models":
			if arr, is_a := data["models"].(json.Array); is_a {
				for item in arr {
					mo, is_mo := item.(json.Object)
					if !is_mo do continue
					prov := json_obj_str(mo, "provider", "")
					mid := json_obj_str(mo, "id", "")
					if len(mid) == 0 do continue
					slug := len(prov) > 0 ? fmt.aprintf("%s/%s", prov, mid, allocator = allocator) : strings.clone(mid, allocator)
					name := json_obj_str(mo, "name", "")
					if len(name) == 0 do name = mid
					effs := pi_effort_set_for_reasoning(json_obj_bool(mo, "reasoning", false))
					append(out, Acp_Model{
						id      = slug,
						name    = strings.clone(name, allocator),
						efforts = effs,
					})
				}
			}
		}
	}
	return
}

// Runs a short-lived `--no-session` Pi RPC probe on the model refresh background thread and
// persists Pi's model list into `~/.diri-odin/agent-models/pi.json`.
pi_models_probe :: proc(bin: string) {
	if len(bin) == 0 do return
	probe_in := "{\"id\":\"1\",\"type\":\"get_state\"}\n{\"id\":\"2\",\"type\":\"get_available_models\"}\n{\"id\":\"3\",\"type\":\"get_available_thinking_levels\"}\n"
	text, ok := models_run_capture(
		{bin, "--mode", "rpc", "--no-themes", "--no-session"},
		probe_in,
		diri_ensure_data_dir(),
		filepath.dir(bin),
		MODEL_PROBE_TIMEOUT,
	)
	if !ok || len(text) == 0 do return
	list := make([dynamic]Acp_Model, 0, 32, context.temp_allocator)
	def_model, def_efforts := pi_models_parse_probe(text, &list, context.temp_allocator)
	if len(list) > 0 {
		acp_models_keep("pi", list[:], preserve_efforts = true)
	}
	if def_efforts != {} {
		acp_models_update_efforts("pi", def_model, def_efforts, is_default = true)
	}
}

// ── Turn start ───────────────────────────────────────────────────────────────

pi_job_begin :: proc(
	d: ^Daemon,
	job: ^Daemon_Job,
	spec: Model_Spec,
	prompt, fresh_prompt, cwd: string,
	attachments: []string,
	resumed: bool,
) {
	r := new(Pi_Run)
	job.pi = r
	r.phase = .Init
	r.thought_step = -1
	_, want := acp_model_split(spec.id)
	r.want_model = strings.clone(want)
	r.want_effort = spec.effort
	r.cwd = strings.clone(cwd)
	r.prompt = strings.clone(prompt)
	r.fresh_prompt = strings.clone(len(fresh_prompt) > 0 ? fresh_prompt : prompt)
	r.images = pi_pack_images(attachments)
	r.use_fresh = !resumed

	r.state_req_id = pi_send_simple(job, "get_state")
	r.models_req_id = pi_send_simple(job, "get_available_models")
	r.cmds_req_id = pi_send_simple(job, "get_commands")
}

// ── State transitions & outbound commands ────────────────────────────────────

@(private = "file")
pi_save_session :: proc(d: ^Daemon, job: ^Daemon_Job, r: ^Pi_Run) {
	sid := len(r.session_file) > 0 ? r.session_file : r.session_id
	if len(sid) == 0 do return
	if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
		th := &d.state.threads[tidx]
		changed := false
		if th.acp_agent != PI_MODEL_BASE {
			delete(th.acp_agent)
			th.acp_agent = strings.clone(PI_MODEL_BASE)
			changed = true
		}
		if th.acp_sid != sid {
			delete(th.acp_sid)
			th.acp_sid = strings.clone(sid)
			changed = true
		}
		turn_resume_on_sid(d, th, .Acp, sid)
		if changed do daemon_save_state(d)
	}
}

@(private = "file")
pi_send_initial_prompt :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.pi
	if r == nil do return
	r.phase = .Turn
	text := r.use_fresh ? r.fresh_prompt : r.prompt
	id := pi_next_id(r)
	delete(r.prompt_req_id)
	r.prompt_req_id = id

	sb := strings.builder_make(context.temp_allocator)
	if custom, is_cmp := pi_parse_compact_cmd(text); is_cmp {
		r.is_compact_turn = true
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, id)
		strings.write_string(&sb, `,"type":"compact"`)
		if len(custom) > 0 {
			strings.write_string(&sb, `,"customInstructions":`)
			json_write_str(&sb, custom)
		}
		strings.write_byte(&sb, '}')
	} else {
		r.is_compact_turn = false
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, id)
		strings.write_string(&sb, `,"type":"prompt","message":`)
		json_write_str(&sb, text)
		pi_write_images_field(&sb, r.images)
		strings.write_byte(&sb, '}')
	}
	if !pi_send(job, strings.to_string(sb)) {
		pi_set(&r.error, "Pi closed stdin before receiving the prompt.")
		pi_close(job)
		return
	}
	job.live.ready = true
	daemon_broadcast_state(d)
}

@(private = "file")
pi_maybe_configure_and_prompt :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.pi
	if r == nil || !r.got_state || !r.got_models do return

	// 1. Optional set_model when the user chose a specific model under Pi.
	if len(r.want_model) > 0 && len(r.model_req_id) == 0 {
		if prov, mid, ok := pi_resolve_model_slug(r.want_model, r.models[:]); ok {
			if prov != r.cur_provider || mid != r.cur_model_id {
				r.phase = .Configure
				id := pi_next_id(r)
				r.model_req_id = id
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, `{"id":`)
				json_write_str(&sb, id)
				strings.write_string(&sb, `,"type":"set_model","provider":`)
				json_write_str(&sb, prov)
				strings.write_string(&sb, `,"modelId":`)
				json_write_str(&sb, mid)
				strings.write_byte(&sb, '}')
				_ = pi_send(job, strings.to_string(sb))
				return
			}
		}
	}

	// 2. Optional set_thinking_level when the user chose an effort level.
	if r.want_effort != .Default && len(r.effort_req_id) == 0 {
		if lv := pi_effort_wire(r.want_effort); len(lv) > 0 {
			r.phase = .Configure
			id := pi_next_id(r)
			r.effort_req_id = id
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"id":`)
			json_write_str(&sb, id)
			strings.write_string(&sb, `,"type":"set_thinking_level","level":`)
			json_write_str(&sb, lv)
			strings.write_byte(&sb, '}')
			_ = pi_send(job, strings.to_string(sb))
			return
		}
	}

	pi_send_initial_prompt(d, job)
}

@(private = "file")
pi_request_settle_barrier :: proc(job: ^Daemon_Job) {
	r := job.pi
	if r == nil || r.phase == .Closing do return
	delete(r.settle_req_id)
	r.settle_req_id = pi_send_simple(job, "get_state")
	if len(r.settle_req_id) == 0 {
		r.completed = true
		pi_close(job)
		return
	}
	r.phase = .Settling
}

pi_close :: proc(job: ^Daemon_Job) {
	r := job.pi
	if r == nil || r.phase == .Closing do return
	r.phase = .Closing
	r.close_at_ms = pi_now_ms()
	if job.stdin_fd > 0 {
		daemon_job_close_stdin(job.stdin_fd) // daemon_out.odin: after what is queued
		job.stdin_fd = -1
	}
}

// ── Live steering (live_turns.odin) ──────────────────────────────────────────

pi_takes_input :: proc(job: ^Daemon_Job) -> bool {
	r := job.pi
	if r == nil || job.stdin_fd <= 0 || job.exited || r.killed || r.cancel_at_ms > 0 do return false
	return r.phase == .Turn || r.phase == .Settling
}

pi_live_send :: proc(job: ^Daemon_Job, m: ^Live_Msg, busy: bool) -> bool {
	r := job.pi
	if !pi_takes_input(job) do return false
	if m.no_resend && r.phase == .Settling do return false // turn already ended; don't open a new one for a tool steer (agent_send.odin)
	id := pi_next_id(r)
	delete(m.key)
	m.key = id
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"type":"prompt","message":`)
	json_write_str(&sb, m.text)
	if busy {
		strings.write_string(&sb, `,"streamingBehavior":"steer"`)
	}
	pi_write_images_field(&sb, m.images)
	strings.write_byte(&sb, '}')
	if !pi_send(job, strings.to_string(sb)) do return false
	r.phase = .Turn
	delete(r.settle_req_id)
	r.settle_req_id = ""
	return true
}

pi_new_turn :: proc(job: ^Daemon_Job) {
	r := job.pi
	if r == nil do return
	r.thought_step = -1
	clear(&r.thought)
	clear(&r.streamed_text)
	for &t in r.tools do pi_tool_destroy(&t)
	clear(&r.tools)
}

// ── Tool formatting & step helpers ───────────────────────────────────────────

@(private = "file")
pi_tool_find :: proc(r: ^Pi_Run, id: string) -> ^Pi_Tool {
	for &t in r.tools do if t.id == id do return &t
	if len(r.tools) >= PI_MAX_TOOLS {
		pi_tool_destroy(&r.tools[0])
		ordered_remove(&r.tools, 0)
	}
	append(&r.tools, Pi_Tool{id = strings.clone(id)})
	return &r.tools[len(r.tools) - 1]
}

@(private = "file")
pi_short_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	if len(p) == 0 do return ""
	last := strings.last_index_byte(p, '/')
	if last < 0 do return p
	prev := strings.last_index_byte(p[:last], '/')
	if prev >= 0 && prev + 1 < len(p) do return p[prev + 1:]
	return p[last + 1:]
}

@(private = "file")
pi_tool_step_kind :: proc(name: string) -> Step_Kind {
	low := strings.to_lower(name, context.temp_allocator)
	switch low {
	case "bash", "exec", "shell", "command":
		return .Command
	case "read", "cat", "view":
		return .Read
	case "edit", "write", "multi_edit", "patch":
		return .Edit
	case "grep", "find", "ls", "glob", "search":
		return .Search
	case "fetch", "web_fetch", "web_search":
		return .Web
	}
	return .Other
}

@(private = "file")
pi_tool_label :: proc(t: ^Pi_Tool, allocator := context.temp_allocator) -> string {
	low := strings.to_lower(t.name, context.temp_allocator)
	file := pi_short_path(t.path)
	base := ""
	switch low {
	case "bash", "exec", "shell":
		cmd := clip_step_text(t.detail, 66)
		base = len(cmd) > 0 ? fmt.tprintf("Run %s", cmd) : "Run command"
	case "read":
		base = len(file) > 0 ? fmt.tprintf("Read %s", file) : "Read file"
	case "edit":
		base = len(file) > 0 ? fmt.tprintf("Edited %s", file) : "Edited file"
	case "write":
		base = len(file) > 0 ? fmt.tprintf("Wrote %s", file) : "Wrote file"
	case "grep", "find":
		q := clip_step_text(t.detail, 56)
		base = len(q) > 0 ? fmt.tprintf("Search %s", q) : (len(file) > 0 ? fmt.tprintf("Search %s", file) : "Search codebase")
	case "ls":
		base = len(file) > 0 ? fmt.tprintf("List %s", file) : "List files"
	case:
		if srv, tool, ok := mcp_split_claude_name(t.name); ok {
			base = mcp_tool_display(srv, tool)
		} else if len(t.name) > 0 {
			base = t.name
		} else {
			base = "Used a tool"
		}
	}
	if t.failed do return fmt.aprintf("Failed: %s", base, allocator = allocator)
	return strings.clone(base, allocator)
}

@(private = "file")
pi_extract_content_text :: proc(v: json.Value, allocator := context.temp_allocator) -> (text: string, images: [dynamic]string) {
	images = make([dynamic]string, 0, 2, allocator)
	switch c in v {
	case json.String:
		return strings.clone(string(c), allocator), images
	case json.Array:
		sb := strings.builder_make(allocator)
		for item in c {
			o, is_o := item.(json.Object)
			if !is_o do continue
			ct := json_obj_str(o, "type", "")
			if ct == "text" {
				if txt := json_obj_str(o, "text", ""); len(txt) > 0 {
					if len(sb.buf) > 0 do strings.write_byte(&sb, '\n')
					strings.write_string(&sb, txt)
				}
			} else if ct == "image" {
				mime := json_obj_str(o, "mimeType", "image/png")
				b64 := json_obj_str(o, "data", "")
				if len(b64) > 0 {
					if path := tool_save_base64_image(mime, b64, allocator); len(path) > 0 {
						append(&images, path)
					}
				}
			}
		}
		return strings.to_string(sb), images
	case json.Null, json.Integer, json.Float, json.Boolean, json.Object:
	}
	return "", images
}

@(private = "file")
pi_end_thought :: proc(r: ^Pi_Run) {
	r.thought_step = -1
	clear(&r.thought)
}

@(private = "file")
pi_emit_text_delta :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, txt: string) {
	if len(txt) == 0 do return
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
}

@(private = "file")
pi_emit_thinking_delta :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, txt: string) {
	r := job.pi
	if r == nil || len(txt) == 0 do return
	if len(msg.text) > 0 do job.need_para_break = true
	if r.thought_step >= 0 && len(r.thought) >= PI_THOUGHT_LABEL * 2 do return
	append(&r.thought, ..transmute([]u8)txt)
	cleaned, _ := strings.remove_all(string(r.thought[:]), "**", context.temp_allocator)
	label := clip_step_text(cleaned, PI_THOUGHT_LABEL)
	if len(label) == 0 do return
	if r.thought_step >= 0 && r.thought_step < len(msg.steps) {
		if msg.steps[r.thought_step] != label {
			delete(msg.steps[r.thought_step])
			msg.steps[r.thought_step] = strings.clone(label)
			daemon_broadcast_replace_step(d, th.id, job.msg_idx, r.thought_step, label)
		}
	} else {
		r.thought_step = len(msg.steps)
		append(&msg.steps, strings.clone(label))
		msg_step_meta_set(msg, r.thought_step, {kind = .Narration})
		daemon_broadcast_step(d, th.id, job.msg_idx, label, {kind = .Narration})
	}
}

@(private = "file")
pi_update_tool_step :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, msg: ^Store_Message, t: ^Pi_Tool, imgs: [dynamic]string = nil) {
	tmeta := Step_Meta{kind = pi_tool_step_kind(t.name)}
	if t.failed do tmeta.status = .Failed
	else if t.open do tmeta.status = .Running
	else do tmeta.status = .Done
	if tmeta.kind == .Edit && (len(t.old_text) > 0 || len(t.new_text) > 0) {
		a, dd := wl_edit_counts(t.old_text, t.new_text)
		tmeta.add, tmeta.del = i32(a), i32(dd)
	}
	tdet := Tool_Detail{
		tool_id    = t.id,
		tool_name  = t.name,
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
		images     = imgs,
	}
	daemon_record_or_upgrade_tool_step(d, th, job, msg, Stream_Tool_Use{
		id         = t.id,
		label      = pi_tool_label(t),
		meta       = tmeta,
		detail     = tdet,
		has_detail = tool_detail_has_body(tdet),
	})
}

// ── Inbound JSONL line handler ───────────────────────────────────────────────

@(private = "file")
pi_apply_state_data :: proc(d: ^Daemon, job: ^Daemon_Job, data: json.Object) {
	r := job.pi
	if r == nil do return
	if sf := json_obj_str(data, "sessionFile", ""); len(sf) > 0 do pi_set(&r.session_file, sf)
	if sid := json_obj_str(data, "sessionId", ""); len(sid) > 0 do pi_set(&r.session_id, sid)
	if m, has_m := data["model"].(json.Object); has_m {
		pi_set(&r.cur_provider, json_obj_str(m, "provider", ""))
		pi_set(&r.cur_model_id, json_obj_str(m, "id", ""))
		if cw := json_obj_i64(m, "contextWindow", 0); cw > 0 do r.context_window = cw
	}
	pi_save_session(d, job, r)
}

@(private = "file")
pi_apply_models_data :: proc(r: ^Pi_Run, data: json.Object) {
	arr, is_a := data["models"].(json.Array)
	if !is_a do return
	for &m in r.models do pi_model_ref_destroy(&m)
	clear(&r.models)
	cache := make([dynamic]Acp_Model, 0, len(arr), context.temp_allocator)
	for item in arr {
		mo, is_mo := item.(json.Object)
		if !is_mo do continue
		prov := json_obj_str(mo, "provider", "")
		mid := json_obj_str(mo, "id", "")
		if len(mid) == 0 do continue
		name := json_obj_str(mo, "name", "")
		if len(name) == 0 do name = mid
		cw := json_obj_i64(mo, "contextWindow", 0)
		append(&r.models, Pi_Model_Ref{
			provider = strings.clone(prov),
			id       = strings.clone(mid),
			name     = strings.clone(name),
			window   = cw,
		})
		slug := len(prov) > 0 ? fmt.tprintf("%s/%s", prov, mid) : mid
		append(&cache, Acp_Model{
			id      = slug,
			name    = name,
			efforts = pi_effort_set_for_reasoning(json_obj_bool(mo, "reasoning", false)),
		})
	}
	if len(cache) > 0 do acp_models_keep("pi", cache[:], preserve_efforts = true)
}

@(private = "file")
pi_handle_response :: proc(d: ^Daemon, job: ^Daemon_Job, root: json.Object) {
	r := job.pi
	if r == nil do return
	id := json_obj_str(root, "id", "")
	cmd := json_obj_str(root, "command", "")
	ok := json_obj_bool(root, "success", false)
	data, has_data := root["data"].(json.Object)

	// Startup get_state
	if len(r.state_req_id) > 0 && id == r.state_req_id {
		delete(r.state_req_id); r.state_req_id = ""
		r.got_state = true
		if ok && has_data do pi_apply_state_data(d, job, data)
		pi_maybe_configure_and_prompt(d, job)
		return
	}

	// Startup get_available_models
	if len(r.models_req_id) > 0 && id == r.models_req_id {
		delete(r.models_req_id); r.models_req_id = ""
		r.got_models = true
		if ok && has_data do pi_apply_models_data(r, data)
		pi_maybe_configure_and_prompt(d, job)
		return
	}

	// Startup get_commands
	if len(r.cmds_req_id) > 0 && id == r.cmds_req_id {
		delete(r.cmds_req_id); r.cmds_req_id = ""
		if ok && has_data do cmd_pi_commands(d, job, data)
		return
	}

	// Optional set_model
	if len(r.model_req_id) > 0 && id == r.model_req_id {
		delete(r.model_req_id); r.model_req_id = ""
		if !ok {
			err := json_obj_str(root, "error", "Failed to select model in Pi")
			pi_set(&r.error, err)
			pi_close(job)
			return
		}
		if has_data {
			pi_set(&r.cur_provider, json_obj_str(data, "provider", r.cur_provider))
			pi_set(&r.cur_model_id, json_obj_str(data, "id", r.cur_model_id))
			if cw := json_obj_i64(data, "contextWindow", 0); cw > 0 do r.context_window = cw
		}
		// Mark model step done even if want_model was set, so we proceed to effort/prompt.
		pi_set(&r.want_model, "")
		pi_maybe_configure_and_prompt(d, job)
		return
	}

	// Optional set_thinking_level
	if len(r.effort_req_id) > 0 && id == r.effort_req_id {
		delete(r.effort_req_id); r.effort_req_id = ""
		// Unsupported thinking level shouldn't abort the chat: fall back to Pi's default.
		r.want_effort = .Default
		pi_maybe_configure_and_prompt(d, job)
		return
	}

	// Initial prompt / compact ACK
	if len(r.prompt_req_id) > 0 && id == r.prompt_req_id {
		delete(r.prompt_req_id); r.prompt_req_id = ""
		if !ok {
			err := json_obj_str(root, "error", "Pi rejected the prompt")
			pi_set(&r.error, err)
			pi_close(job)
			return
		}
		if r.is_compact_turn {
			// The compaction step is the reply (compaction_end above); a Pi without those events
			// still says it happened.
			if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 {
				th := &d.state.threads[tidx]
				if job.msg_idx >= 0 && job.msg_idx < len(th.messages) {
					msg := &th.messages[job.msg_idx]
					done := false
					for st in msg.steps do if strings.has_prefix(st, COMPACTED_LABEL) || st == COMPACT_FAILED_LABEL do done = true
					if !done do compaction_end(d, th, job.msg_idx, 0, 0, false)
				}
			}
			pi_request_settle_barrier(job)
			return
		}
		// Per Pi docs/rpc.md & Zeron PROTOCOL.md: a "handled" disposition means an extension
		// handled the command without starting a model run. Run the ordered state barrier.
		if has_data && json_obj_str(data, "disposition", "") == "handled" {
			pi_request_settle_barrier(job)
		}
		return
	}

	// Ordered settle barrier get_state response
	if len(r.settle_req_id) > 0 && id == r.settle_req_id {
		delete(r.settle_req_id); r.settle_req_id = ""
		if ok && has_data {
			pi_apply_state_data(d, job, data)
			streaming := json_obj_bool(data, "isStreaming", false)
			compacting := json_obj_bool(data, "isCompacting", false)
			pending := json_obj_int(data, "pendingMessageCount", 0)
			if streaming || compacting || pending > 0 {
				r.phase = .Turn
				return
			}
		}
		r.completed = true
		pi_close(job)
		return
	}

	// Steered prompt failure
	if cmd == "prompt" && !ok {
		err := json_obj_str(root, "error", "Pi rejected the follow-up")
		if len(r.error) == 0 do pi_set(&r.error, err)
	}
}

pi_job_line :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) {
	r := job.pi
	if r == nil do return
	tr := strings.trim_space(line)
	if len(tr) == 0 || tr[0] != '{' do return
	val, jerr := json.parse_string(tr, allocator = context.temp_allocator)
	if jerr != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return

	kind := json_obj_str(root, "type", "")
	if kind == "response" {
		pi_handle_response(d, job, root)
		return
	}

	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]

	switch kind {
	case "agent_start":
		r.agent_running = true

	case "message_start":
		mobj, has_m := root["message"].(json.Object)
		if !has_m do return
		role := json_obj_str(mobj, "role", "")
		if role == "user" {
			// When a steered message starts being processed, advance live_turns to its reply slot.
			if live_unread(job) > 0 do live_on_output(d, job)
			return
		}
		if role == "assistant" {
			clear(&r.streamed_text)
			pi_end_thought(r)
		}

	case "message_update":
		if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
		msg := &th.messages[job.msg_idx]
		upd, has_u := root["assistantMessageEvent"].(json.Object)
		if !has_u do return
		utype := json_obj_str(upd, "type", "")
		delta := json_obj_str(upd, "delta", "")
		switch utype {
		case "text_delta":
			if len(delta) == 0 do return
			pi_end_thought(r)
			append(&r.streamed_text, ..transmute([]u8)delta)
			pi_emit_text_delta(d, th, job, msg, delta)
		case "thinking_delta":
			pi_emit_thinking_delta(d, th, job, msg, delta)
		}

	case "message_end":
		mobj, has_m := root["message"].(json.Object)
		if !has_m || json_obj_str(mobj, "role", "") != "assistant" do return
		pi_end_thought(r)
		stop_reason := json_obj_str(mobj, "stopReason", "")
		if stop_reason == "error" {
			emsg := json_obj_str(mobj, "errorMessage", "Pi provider request failed")
			if len(emsg) > 0 do pi_set(&r.error, emsg)
		} else if stop_reason == "aborted" {
			r.aborted = true
		}
		// Fallback for non-streaming providers or text parts not delivered via text_delta.
		if job.msg_idx >= 0 && job.msg_idx < len(th.messages) {
			msg := &th.messages[job.msg_idx]
			if content, has_c := mobj["content"].(json.Array); has_c {
				sb := strings.builder_make(context.temp_allocator)
				for item in content {
					co, is_co := item.(json.Object)
					if !is_co || json_obj_str(co, "type", "") != "text" do continue
					strings.write_string(&sb, json_obj_str(co, "text", ""))
				}
				full := strings.to_string(sb)
				prev := string(r.streamed_text[:])
				if len(full) > len(prev) && strings.has_prefix(full, prev) {
					suffix := full[len(prev):]
					append(&r.streamed_text, ..transmute([]u8)suffix)
					pi_emit_text_delta(d, th, job, msg, suffix)
				}
			}
		}
		if uobj, has_u := mobj["usage"].(json.Object); has_u {
			inp := json_obj_i64(uobj, "input", 0) + json_obj_i64(uobj, "cacheRead", 0) + json_obj_i64(uobj, "cacheWrite", 0)
			out := json_obj_i64(uobj, "output", 0)
			total := inp + out
			if total > 0 {
				th.ctx_used_tokens = total
				if r.context_window > 0 do th.ctx_window_tokens = r.context_window
				thread_record_provider_ctx(th, .Acp, th.ctx_used_tokens, th.ctx_window_tokens)
			}
		}

	case "tool_execution_start":
		if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
		msg := &th.messages[job.msg_idx]
		pi_end_thought(r)
		tid := json_obj_str(root, "toolCallId", "")
		tname := json_obj_str(root, "toolName", "")
		if len(tid) == 0 do return
		t := pi_tool_find(r, tid)
		pi_set(&t.name, tname)
		t.open = true
		t.failed = false
		if args, has_a := root["args"].(json.Object); has_a {
			for k in ([?]string{"path", "file_path", "filePath"}) {
				if p := json_obj_str(args, k, ""); len(p) > 0 {
					pi_set(&t.path, p)
					break
				}
			}
			for k in ([?]string{"command", "cmd", "pattern", "query", "url"}) {
				if v := json_obj_str(args, k, ""); len(v) > 0 {
					pi_set(&t.detail, v)
					break
				}
			}
			low := strings.to_lower(tname, context.temp_allocator)
			if low == "edit" {
				old_s := json_obj_str(args, "oldText", "")
				if len(old_s) == 0 do old_s = json_obj_str(args, "old_string", "")
				new_s := json_obj_str(args, "newText", "")
				if len(new_s) == 0 do new_s = json_obj_str(args, "new_string", "")
				pi_set(&t.old_text, old_s)
				pi_set(&t.new_text, new_s)
			} else if low == "write" {
				t.new_file = true
				pi_set(&t.new_text, json_obj_str(args, "content", ""))
			}
			if ln := json_obj_int(args, "offset", 0); ln > 0 do t.line_start = i32(ln)
		}
		job.had_tool_steps = true
		if len(msg.text) > 0 do daemon_demote_text_into_steps(d, th, job, msg)
		pi_update_tool_step(d, th, job, msg, t)

	case "tool_execution_update":
		if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
		msg := &th.messages[job.msg_idx]
		tid := json_obj_str(root, "toolCallId", "")
		if len(tid) == 0 do return
		t := pi_tool_find(r, tid)
		if pr, has_pr := root["partialResult"].(json.Object); has_pr {
			if cv, has_c := pr["content"]; has_c {
				txt, _ := pi_extract_content_text(cv, context.temp_allocator)
				if len(txt) > 0 {
					cleaned, _, _, _ := tool_output_clean(txt, context.temp_allocator)
					pi_set(&t.output, cleaned)
				}
			}
		}
		pi_update_tool_step(d, th, job, msg, t)

	case "tool_execution_end":
		if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
		msg := &th.messages[job.msg_idx]
		tid := json_obj_str(root, "toolCallId", "")
		if len(tid) == 0 do return
		t := pi_tool_find(r, tid)
		if len(t.name) == 0 do pi_set(&t.name, json_obj_str(root, "toolName", ""))
		t.open = false
		t.failed = json_obj_bool(root, "isError", false)
		imgs := make([dynamic]string, 0, 2, context.temp_allocator)
		if res, has_res := root["result"].(json.Object); has_res {
			if cv, has_c := res["content"]; has_c {
				txt, extracted := pi_extract_content_text(cv, context.temp_allocator)
				if len(txt) > 0 {
					cleaned, _, _, _ := tool_output_clean(txt, context.temp_allocator)
					pi_set(&t.output, cleaned)
				}
				for im in extracted do append(&imgs, im)
			}
		}
		pi_update_tool_step(d, th, job, msg, t, imgs)

	case "compaction_start":
		compaction_begin(d, th, job.msg_idx) // compaction.odin

	case "compaction_end":
		before, after: i64
		if res, has_res := root["result"].(json.Object); has_res {
			before = json_obj_i64(res, "tokensBefore", 0)
			after = json_obj_i64(res, "estimatedTokensAfter", 0)
			if after > 0 && r.context_window > 0 do th.ctx_window_tokens = r.context_window
		}
		failed := json_obj_bool(root, "aborted", false) || len(json_obj_str(root, "errorMessage", "")) > 0
		compaction_end(d, th, job.msg_idx, before, after, failed)

	case "auto_retry_start":
		if job.msg_idx >= 0 && job.msg_idx < len(th.messages) {
			msg := &th.messages[job.msg_idx]
			attempt := json_obj_int(root, "attempt", 1)
			lbl := fmt.tprintf("Retrying request (%d)", attempt)
			if msg_step_append(msg, lbl, {kind = .Other}) {
				daemon_broadcast_step(d, th.id, job.msg_idx, lbl, {kind = .Other})
			}
		}

	case "auto_retry_end":
		if !json_obj_bool(root, "success", true) {
			if ferr := json_obj_str(root, "finalError", ""); len(ferr) > 0 && len(r.error) == 0 {
				pi_set(&r.error, ferr)
			}
		}

	case "extension_error":
		if emsg := json_obj_str(root, "error", ""); len(emsg) > 0 && len(r.error) == 0 {
			pi_set(&r.error, fmt.tprintf("Pi extension: %s", emsg))
		}

	case "extension_ui_request":
		method := json_obj_str(root, "method", "")
		req_id := json_obj_str(root, "id", "")
		switch method {
		case "notify":
			if note := strings.trim_space(json_obj_str(root, "message", "")); len(note) > 0 && job.msg_idx >= 0 && job.msg_idx < len(th.messages) {
				msg := &th.messages[job.msg_idx]
				lbl := clip_step_text(note, 74)
				if msg_step_append(msg, lbl, {kind = .Other}) {
					daemon_broadcast_step(d, th.id, job.msg_idx, lbl, {kind = .Other})
				}
			}
		case "select", "confirm", "input", "editor", "form":
			// Reply cancelled so an interactive extension dialog never deadlocks headless RPC.
			if len(req_id) > 0 {
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, `{"type":"extension_ui_response","id":`)
				json_write_str(&sb, req_id)
				strings.write_string(&sb, `,"cancelled":true}`)
				_ = pi_send(job, strings.to_string(sb))
			}
		}

	case "agent_end":
		r.agent_running = false
		pi_request_settle_barrier(job)

	case "agent_settled":
		r.agent_running = false
		pi_request_settle_barrier(job)
	}
}

// ── Stop, timers, finish ─────────────────────────────────────────────────────

pi_job_withdraw :: proc(d: ^Daemon, job: ^Daemon_Job) {
	_ = d
	_ = job
}

pi_job_cancel :: proc(d: ^Daemon, job: ^Daemon_Job) -> bool {
	_ = d
	r := job.pi
	if r == nil || job.stdin_fd <= 0 || r.phase == .Closing do return false
	_ = pi_send_simple(job, "clear_queue")
	if len(pi_send_simple(job, "abort")) == 0 do return false
	r.cancel_at_ms = pi_now_ms()
	return true
}

pi_job_tick :: proc(d: ^Daemon, job: ^Daemon_Job) {
	_ = d
	r := job.pi
	if r == nil || job.exited || job.pid <= 0 || r.killed do return
	now := pi_now_ms()
	late := (r.phase == .Closing && now - r.close_at_ms > PI_CLOSE_GRACE_MS) ||
		(r.cancel_at_ms > 0 && !r.completed && now - r.cancel_at_ms > PI_CANCEL_GRACE_MS)
	if late {
		r.killed = true
		diri_proc_kill_group(job.pid)
	}
}

pi_job_before_finish :: proc(d: ^Daemon, job: ^Daemon_Job) {
	r := job.pi
	if r == nil do return
	pi_save_session(d, job, r)
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if job.stopped_by_user {
		job.exit_code = 0
		return
	}
	msg := ""
	switch {
	case len(r.error) > 0:
		msg = r.error
	case r.completed:
		job.exit_code = 0
		return
	case job.exit_code == 127:
		if m, ok := acp_manifest_by_id("pi"); ok && len(m.install) > 0 {
			msg = fmt.tprintf("Pi is not installed. Install it with: %s", m.install)
		} else {
			msg = "Pi is not installed."
		}
	case len(strings.trim_space(string(job.err_buf[:]))) == 0:
		msg = "Pi stopped before it answered."
	}
	if len(msg) > 0 && len(th.last_error) == 0 {
		delete(th.last_error)
		th.last_error = strings.clone(msg)
	}
	if job.exit_code == 0 do job.exit_code = 1
}

// ── Daemon upgrade handoff (daemon_handoff.odin) ─────────────────────────────

pi_handoff_write :: proc(sb: ^strings.Builder, j: ^Daemon_Job) {
	r := j.pi
	if r == nil do return
	fmt.sbprintf(sb, `,"pi":{{"phase":%d,"next_id":%d,"got_state":%v,"got_models":%v,"use_fresh":%v,"is_compact":%v,"completed":%v,"aborted":%v,"killed":%v,"cancel_at":%d,"close_at":%d,"ctx_win":%d,"want_effort":%d`,
		int(r.phase), r.next_id, r.got_state, r.got_models, r.use_fresh, r.is_compact_turn, r.completed, r.aborted, r.killed, r.cancel_at_ms, r.close_at_ms, r.context_window, int(r.want_effort))
	kv := [?][2]string{
		{"state_req_id", r.state_req_id}, {"models_req_id", r.models_req_id}, {"cmds_req_id", r.cmds_req_id},
		{"model_req_id", r.model_req_id}, {"effort_req_id", r.effort_req_id}, {"prompt_req_id", r.prompt_req_id},
		{"settle_req_id", r.settle_req_id}, {"session_file", r.session_file}, {"session_id", r.session_id},
		{"cur_provider", r.cur_provider}, {"cur_model_id", r.cur_model_id}, {"want_model", r.want_model},
		{"cwd", r.cwd}, {"prompt", r.prompt}, {"fresh_prompt", r.fresh_prompt}, {"images", r.images}, {"error", r.error},
	}
	for pair in kv {
		if len(pair[1]) == 0 do continue
		strings.write_string(sb, `,"`)
		strings.write_string(sb, pair[0])
		strings.write_string(sb, `":`)
		json_write_str(sb, pair[1])
	}
	strings.write_byte(sb, '}')
}

pi_handoff_read :: proc(o: json.Object, j: ^Daemon_Job) {
	po, ok := o["pi"].(json.Object)
	if !ok do return
	r := new(Pi_Run)
	j.pi = r
	r.phase = Pi_Phase(clamp(json_obj_int(po, "phase", 0), 0, int(Pi_Phase.Closing)))
	r.next_id = json_obj_int(po, "next_id", 0)
	r.got_state = json_obj_bool(po, "got_state", false)
	r.got_models = json_obj_bool(po, "got_models", false)
	r.use_fresh = json_obj_bool(po, "use_fresh", false)
	r.is_compact_turn = json_obj_bool(po, "is_compact", false)
	r.completed = json_obj_bool(po, "completed", false)
	r.aborted = json_obj_bool(po, "aborted", false)
	r.killed = json_obj_bool(po, "killed", false)
	r.cancel_at_ms = json_obj_i64(po, "cancel_at", 0)
	r.close_at_ms = json_obj_i64(po, "close_at", 0)
	r.context_window = json_obj_i64(po, "ctx_win", 0)
	r.want_effort = Effort_Level(clamp(json_obj_int(po, "want_effort", 0), 0, int(Effort_Level.Ultra)))
	r.thought_step = -1
	r.state_req_id = strings.clone(json_obj_str(po, "state_req_id", ""))
	r.models_req_id = strings.clone(json_obj_str(po, "models_req_id", ""))
	r.cmds_req_id = strings.clone(json_obj_str(po, "cmds_req_id", ""))
	r.model_req_id = strings.clone(json_obj_str(po, "model_req_id", ""))
	r.effort_req_id = strings.clone(json_obj_str(po, "effort_req_id", ""))
	r.prompt_req_id = strings.clone(json_obj_str(po, "prompt_req_id", ""))
	r.settle_req_id = strings.clone(json_obj_str(po, "settle_req_id", ""))
	r.session_file = strings.clone(json_obj_str(po, "session_file", ""))
	r.session_id = strings.clone(json_obj_str(po, "session_id", ""))
	r.cur_provider = strings.clone(json_obj_str(po, "cur_provider", ""))
	r.cur_model_id = strings.clone(json_obj_str(po, "cur_model_id", ""))
	r.want_model = strings.clone(json_obj_str(po, "want_model", ""))
	r.cwd = strings.clone(json_obj_str(po, "cwd", ""))
	r.prompt = strings.clone(json_obj_str(po, "prompt", ""))
	r.fresh_prompt = strings.clone(json_obj_str(po, "fresh_prompt", ""))
	r.images = strings.clone(json_obj_str(po, "images", ""))
	r.error = strings.clone(json_obj_str(po, "error", ""))
}
