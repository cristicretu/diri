package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"

// ── Per-agent defaults & CLI launch arguments ───────────────────────────────
// Persisted in ~/.diri-odin/agent-defaults.json (next to effort.json). Each built-in agent
// (Claude Code, Codex, Gemini) can have:
//   - an optional default model (empty = inherit the underlying CLI's default, omitting --model / -m)
//   - an optional reasoning effort (stored in effort.json via effort.odin; Default = CLI default)
//   - optional additional CLI launch arguments (split into argv tokens, never run through a shell)
//
// Picking `"claude:default"`, `"codex:default"`, or `"gemini:default"` for a session or schedule
// resolves through that agent's default_model when set, or omits the model flag entirely when unset.

CLAUDE_DEFAULT_MODEL_ID :: "claude:default"
CODEX_DEFAULT_MODEL_ID  :: "codex:default"
GEMINI_DEFAULT_MODEL_ID :: "gemini:default"

Agent_Default_Entry :: struct {
	default_model: string,
	extra_args:    string,
}

when ODIN_TEST {
	@(private = "file", thread_local) g_agent_def:        [Agent_Provider]Agent_Default_Entry
	@(private = "file", thread_local) g_agent_def_loaded: bool
} else {
	@(private = "file") g_agent_def:        [Agent_Provider]Agent_Default_Entry
	@(private = "file") g_agent_def_loaded: bool
	@(private = "file") g_agent_def_mu:     sync.Mutex
}

agent_provider_parse :: proc(raw: string) -> (Agent_Provider, bool) {
	switch strings.to_lower(strings.trim_space(raw), context.temp_allocator) {
	case "claude", "claude-code", "claude code", "claude_code":
		return .Claude, true
	case "codex", "openai":
		return .Codex, true
	case "gemini", "agy", "antigravity":
		return .Gemini, true
	}
	return .Claude, false
}

agent_provider_label :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "Claude Code"
	case .Codex:  return "Codex"
	case .Gemini: return "Gemini"
	case .Acp:    return "ACP"
	}
	return "Agent"
}

model_cli_default_id :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return CLAUDE_DEFAULT_MODEL_ID
	case .Codex:  return CODEX_DEFAULT_MODEL_ID
	case .Gemini: return GEMINI_DEFAULT_MODEL_ID
	case .Acp:    return ""
	}
	return ""
}

// True when `id` asks the CLI to use its own configured model (no --model / -m flag).
model_is_cli_default :: proc(id: string) -> bool {
	switch id {
	case CLAUDE_DEFAULT_MODEL_ID, CODEX_DEFAULT_MODEL_ID, GEMINI_DEFAULT_MODEL_ID, "claude", "codex", "gemini", "default":
		return true
	}
	return false
}

// True when `id` is one of the explicit per-provider default sentinels ("claude:default", ...).
model_cli_default_provider :: proc(id: string) -> (Agent_Provider, bool) {
	switch id {
	case CLAUDE_DEFAULT_MODEL_ID: return .Claude, true
	case CODEX_DEFAULT_MODEL_ID:  return .Codex, true
	case GEMINI_DEFAULT_MODEL_ID: return .Gemini, true
	}
	return .Claude, false
}

// Union of effort levels supported by any catalog model of `p`.
provider_supported_efforts :: proc(p: Agent_Provider) -> Effort_Set {
	out: Effort_Set
	for m in model_catalog_slice() {
		if m.provider == p do out |= m.efforts
	}
	return out
}

// Spec for a provider's "(default)" entry: inherits the agent's Settings default model, or the CLI default.
model_cli_default_spec :: proc(p: Agent_Provider) -> Model_Spec {
	eff := provider_supported_efforts(p)
	switch p {
	case .Claude:
		return Model_Spec{id = CLAUDE_DEFAULT_MODEL_ID, label = "Claude Code (default)", short = "Claude", provider = .Claude, logo_id = 0, efforts = eff}
	case .Codex:
		return Model_Spec{id = CODEX_DEFAULT_MODEL_ID, label = "Codex (default)", short = "Codex", provider = .Codex, logo_id = 1, efforts = eff}
	case .Gemini:
		return Model_Spec{id = GEMINI_DEFAULT_MODEL_ID, label = "Gemini (default)", short = "Gemini", provider = .Gemini, logo_id = 3, efforts = eff}
	case .Acp:
		return {}
	}
	return {}
}

// Resolves a spec right before launching a CLI turn:
// - Explicit model IDs stay as-is.
// - `"<provider>:default"` resolves to that agent's Settings default_model if configured; otherwise
//   stays `"<provider>:default"` so the runner omits --model / -m and inherits the CLI's default.
model_resolve_for_launch :: proc(spec_in: Model_Spec) -> Model_Spec {
	spec := spec_in
	if p, is_def := model_cli_default_provider(spec.id); is_def {
		if dm := agent_defaults_model(p); len(dm) > 0 && !model_is_cli_default(dm) {
			resolved := model_spec_by_id(dm)
			if resolved.provider == p {
				resolved.effort = effort_clamp(resolved, spec.effort)
				return resolved
			}
		}
	}
	return spec
}

// ── Persistence (~/.diri-odin/agent-defaults.json) ──────────────────────────

@(private = "file")
agent_defaults_path :: proc() -> string {
	return fmt.tprintf("%s/agent-defaults.json", diri_ensure_data_dir())
}

@(private = "file")
agent_def_set_field :: proc(dst: ^string, val: string) {
	if dst^ == val do return
	delete(dst^, runtime.heap_allocator())
	dst^ = len(val) > 0 ? strings.clone(val, runtime.heap_allocator()) : ""
}

@(private = "file")
agent_defaults_load_unlocked :: proc() {
	if g_agent_def_loaded do return
	g_agent_def_loaded = true
	when ODIN_TEST do return
	data, err := os.read_entire_file_from_path(agent_defaults_path(), context.temp_allocator)
	if err != nil do return
	agent_defaults_decode_unlocked(string(data))
}

@(private = "file")
agent_defaults_decode_unlocked :: proc(text: string) {
	val, jerr := json.parse_string(text, allocator = context.temp_allocator)
	if jerr != .None do return
	root, ok := val.(json.Object)
	if !ok do return
	for p in ([3]Agent_Provider{.Claude, .Codex, .Gemini}) {
		pv, has := root[provider_name(p)]
		if !has do continue
		po, is_o := pv.(json.Object)
		if !is_o do continue
		dm := strings.trim_space(json_obj_str(po, "default_model", ""))
		if model_is_cli_default(dm) do dm = ""
		ea := strings.trim_space(json_obj_str(po, "extra_args", ""))
		agent_def_set_field(&g_agent_def[p].default_model, dm)
		agent_def_set_field(&g_agent_def[p].extra_args, ea)
	}
}

@(private = "file")
agent_defaults_encode_unlocked :: proc(allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	first := true
	for p in ([3]Agent_Provider{.Claude, .Codex, .Gemini}) {
		e := g_agent_def[p]
		if len(e.default_model) == 0 && len(e.extra_args) == 0 do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, provider_name(p))
		strings.write_string(&sb, ":{")
		pf := true
		if len(e.default_model) > 0 {
			strings.write_string(&sb, `"default_model":`)
			json_write_str(&sb, e.default_model)
			pf = false
		}
		if len(e.extra_args) > 0 {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"extra_args":`)
			json_write_str(&sb, e.extra_args)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

@(private = "file")
agent_defaults_save_unlocked :: proc() {
	when ODIN_TEST do return
	text := agent_defaults_encode_unlocked(context.temp_allocator)
	path := agent_defaults_path()
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)text) == nil do _ = os.rename(tmp, path)
}

agent_defaults_reload :: proc() {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
		g_agent_def_loaded = false
		for p in Agent_Provider {
			agent_def_set_field(&g_agent_def[p].default_model, "")
			agent_def_set_field(&g_agent_def[p].extra_args, "")
		}
		agent_defaults_load_unlocked()
	}
}

// Resets in-memory state (tests).
agent_defaults_reset_test :: proc() {
	when ODIN_TEST {
		for p in Agent_Provider {
			agent_def_set_field(&g_agent_def[p].default_model, "")
			agent_def_set_field(&g_agent_def[p].extra_args, "")
		}
		g_agent_def_loaded = true
	}
}

agent_defaults_model :: proc(p: Agent_Provider, allocator := context.temp_allocator) -> string {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	return len(g_agent_def[p].default_model) > 0 ? strings.clone(g_agent_def[p].default_model, allocator) : ""
}

agent_defaults_extra_args :: proc(p: Agent_Provider, allocator := context.temp_allocator) -> string {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	return len(g_agent_def[p].extra_args) > 0 ? strings.clone(g_agent_def[p].extra_args, allocator) : ""
}

agent_defaults_set_model :: proc(p: Agent_Provider, model_id: string) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	m := strings.trim_space(model_id)
	if model_is_cli_default(m) do m = ""
	if g_agent_def[p].default_model == m do return
	agent_def_set_field(&g_agent_def[p].default_model, m)
	agent_defaults_save_unlocked()
}

agent_defaults_set_extra_args :: proc(p: Agent_Provider, args: string) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	a := strings.trim_space(args)
	if g_agent_def[p].extra_args == a do return
	agent_def_set_field(&g_agent_def[p].extra_args, a)
	agent_defaults_save_unlocked()
}

// ── CLI extra-args helpers ──────────────────────────────────────────────────

// Joins argv tokens into a string that `command_split` recovers verbatim.
command_join_quoted :: proc(tokens: []string, allocator := context.temp_allocator) -> string {
	if len(tokens) == 0 do return ""
	sb := strings.builder_make(allocator)
	for tok, i in tokens {
		if i > 0 do strings.write_byte(&sb, ' ')
		needs_quote := len(tok) == 0
		for b in transmute([]u8)tok {
			if b == ' ' || b == '\t' || b == '"' || b == '\'' || b == '\\' {
				needs_quote = true
				break
			}
		}
		if !needs_quote {
			strings.write_string(&sb, tok)
			continue
		}
		strings.write_byte(&sb, '"')
		for b in transmute([]u8)tok {
			if b == '"' || b == '\\' do strings.write_byte(&sb, '\\')
			strings.write_byte(&sb, b)
		}
		strings.write_byte(&sb, '"')
	}
	return strings.to_string(sb)
}

// Extracts an `extra_args` field from JSON: accepts either a string or an array of strings.
agent_extra_args_from_json :: proc(o: json.Object, key := "extra_args", allocator := context.temp_allocator) -> (val: string, present: bool, err: string) {
	v, has := o[key]
	if !has do return "", false, ""
	#partial switch x in v {
	case json.String:
		return strings.clone(strings.trim_space(string(x)), allocator), true, ""
	case json.Array:
		toks := make([dynamic]string, 0, len(x), context.temp_allocator)
		for item in x {
			s, is_s := item.(json.String)
			if !is_s do return "", true, "extra_args array items must be strings"
			if len(s) > 0 do append(&toks, string(s))
		}
		return command_join_quoted(toks[:], allocator), true, ""
	case json.Null:
		return "", true, ""
	}
	return "", true, "extra_args must be a string or array of strings"
}

// Appends agent-default extra_args and optional per-session/per-schedule extra_args as argv tokens.
agent_extra_args_append :: proc(out: ^[dynamic]string, p: Agent_Provider, override_args: string, allocator := context.temp_allocator) {
	if def := agent_defaults_extra_args(p, context.temp_allocator); len(def) > 0 {
		for tok in command_split(def, allocator) {
			if len(tok) > 0 do append(out, tok)
		}
	}
	if len(override_args) > 0 {
		for tok in command_split(override_args, allocator) {
			if len(tok) > 0 do append(out, tok)
		}
	}
}

// Parses an optional effort string from MCP / daemon / CLI.
// "" or "default" -> .Default (valid). Any other unknown string -> ok = false.
effort_parse_or_default :: proc(raw: string) -> (Effort_Level, bool) {
	s := strings.to_lower(strings.trim_space(raw), context.temp_allocator)
	if len(s) == 0 || s == "default" || s == "auto" do return .Default, true
	return effort_parse(s)
}

// Serializes all per-agent defaults (including effort from effort.odin) for MCP / CLI / daemon replies.
agent_defaults_snapshot_json :: proc(allocator: mem.Allocator = context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ok":true,"agents":{`)
	for p, i in ([3]Agent_Provider{.Claude, .Codex, .Gemini}) {
		if i > 0 do strings.write_byte(&sb, ',')
		dm := agent_defaults_model(p, context.temp_allocator)
		ea := agent_defaults_extra_args(p, context.temp_allocator)
		ef := effort_selected(p)
		json_write_str(&sb, provider_name(p))
		strings.write_string(&sb, `:{"default_model":`)
		json_write_str(&sb, dm)
		strings.write_string(&sb, `,"inherits_cli_default":`)
		strings.write_string(&sb, len(dm) == 0 ? "true" : "false")
		strings.write_string(&sb, `,"effort":`)
		json_write_str(&sb, ef == .Default ? "default" : effort_wire(ef))
		strings.write_string(&sb, `,"extra_args":`)
		json_write_str(&sb, ea)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

// Combined key of agent-default + per-thread extra_args, used to tell if a warm CLI process
// must restart because its launch flags changed.
agent_defaults_effective_extra_key :: proc(p: Agent_Provider, override_args: string, allocator := context.temp_allocator) -> string {
	def := agent_defaults_extra_args(p, context.temp_allocator)
	if len(def) == 0 && len(override_args) == 0 do return ""
	if len(def) == 0 do return strings.clone(override_args, allocator)
	if len(override_args) == 0 do return strings.clone(def, allocator)
	return fmt.aprintf("%s\n%s", def, override_args, allocator = allocator)
}

// Handles `agent_defaults_get` and `agent_defaults_set` on the daemon (used by MCP, CLI, and app).
agent_defaults_daemon_handle_op :: proc(op: string, obj: json.Object, allocator := context.temp_allocator) -> string {
	agent_defaults_reload()
	effort_reload()
	if op == "agent_defaults_get" {
		snap := agent_defaults_snapshot_json(context.temp_allocator)
		// Splice `"ev":"mcp_result",` right after `{`.
		return strings.concatenate({`{"ev":"mcp_result",`, snap[1:]}, allocator)
	}
	// agent_defaults_set
	raw_agent := strings.trim_space(json_obj_str(obj, "agent", ""))
	prov, ok_p := agent_provider_parse(raw_agent)
	if !ok_p {
		return strings.clone(`{"ev":"mcp_result","ok":false,"error":"Unknown agent (use claude, codex, or gemini)"}`, allocator)
	}
	if _, has_m := obj["default_model"]; has_m {
		dm := strings.trim_space(json_obj_str(obj, "default_model", ""))
		if len(dm) == 0 || model_is_cli_default(dm) {
			agent_defaults_set_model(prov, "")
		} else {
			spec := model_spec_by_id(dm)
			if resolved, ok_m := mention_resolve_model(dm); ok_m do spec = resolved
			if spec.provider != prov {
				return fmt.aprintf(`{"ev":"mcp_result","ok":false,"error":"Model %s does not belong to %s"}`, dm, agent_provider_label(prov), allocator = allocator)
			}
			agent_defaults_set_model(prov, model_is_cli_default(spec.id) ? "" : spec.id)
		}
	}
	if _, has_e := obj["effort"]; has_e {
		e, ok_e := effort_parse_or_default(json_obj_str(obj, "effort", ""))
		if !ok_e {
			return strings.clone(`{"ev":"mcp_result","ok":false,"error":"Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, or ultra)"}`, allocator)
		}
		effort_select(prov, e)
	}
	if ea, has_ea, ea_err := agent_extra_args_from_json(obj, "extra_args", context.temp_allocator); has_ea {
		if len(ea_err) > 0 {
			sb := strings.builder_make(allocator)
			strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":`)
			json_write_str(&sb, ea_err)
			strings.write_byte(&sb, '}')
			return strings.to_string(sb)
		}
		agent_defaults_set_extra_args(prov, ea)
	}
	snap := agent_defaults_snapshot_json(context.temp_allocator)
	return strings.concatenate({`{"ev":"mcp_result",`, snap[1:]}, allocator)
}

mcp_tool_agent_defaults :: proc(srv: ^Mcp_Server, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	is_set := "agent" in args || "default_model" in args || "effort" in args || "extra_args" in args
	op := is_set ? "agent_defaults_set" : "agent_defaults_get"

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"%s"`, op)
	if is_set {
		if ag := strings.trim_space(json_obj_str(args, "agent", "")); len(ag) > 0 {
			strings.write_string(&sb, `,"agent":`)
			json_write_str(&sb, ag)
		}
		if _, has_m := args["default_model"]; has_m {
			strings.write_string(&sb, `,"default_model":`)
			json_write_str(&sb, json_obj_str(args, "default_model", ""))
		}
		if _, has_e := args["effort"]; has_e {
			strings.write_string(&sb, `,"effort":`)
			json_write_str(&sb, json_obj_str(args, "effort", ""))
		}
		if ea, has_ea, ea_err := agent_extra_args_from_json(args, "extra_args", context.temp_allocator); has_ea {
			if len(ea_err) > 0 do return strings.clone(ea_err, allocator), true
			strings.write_string(&sb, `,"extra_args":`)
			json_write_str(&sb, ea)
		}
	}
	strings.write_byte(&sb, '}')
	op_line := strings.to_string(sb)

	parse_reply :: proc(reply: string, allocator: mem.Allocator) -> (string, bool) {
		v, err := json.parse_string(reply, allocator = context.temp_allocator)
		if err == .None {
			if o, is_o := v.(json.Object); is_o && !json_obj_bool(o, "ok", true) {
				return strings.clone(json_obj_str(o, "error", "Failed"), allocator), true
			}
		}
		return strings.clone(reply, allocator), false
	}

	if srv.direct_daemon != nil {
		v, err := json.parse_string(op_line, allocator = context.temp_allocator)
		if err != .None do return strings.clone("Invalid op", allocator), true
		o, _ := v.(json.Object)
		return parse_reply(agent_defaults_daemon_handle_op(op, o, context.temp_allocator), allocator)
	}

	if len(srv.sock_path) > 0 {
		connected, mcp_res, snap, _, _ := mcp_daemon_send_op_and_capture(srv.sock_path, op_line, 600, context.temp_allocator)
		defer mcp_state_snapshot_destroy(&snap)
		if connected && len(mcp_res) > 0 {
			return parse_reply(mcp_res, allocator)
		}
	}

	v, err := json.parse_string(op_line, allocator = context.temp_allocator)
	if err != .None do return strings.clone("Invalid op", allocator), true
	o, _ := v.(json.Object)
	return parse_reply(agent_defaults_daemon_handle_op(op, o, context.temp_allocator), allocator)
}
