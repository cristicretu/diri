package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"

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
	disabled:      bool,
	default_model: string,
	extra_args:    string,
	binary_path:   string, // custom executable path override (takes precedence over PATH)
	env_vars:      string, // KEY=VALUE pairs injected into spawned agent processes
	output_style:  string, // Claude only (claude_cli.odin); "" = Claude Code's own setting
	sandbox:       Claude_Sandbox, // Claude only: for sessions started from now on
	auto_compact:  i64, // Claude: tokens to compact at, 0 = Auto (context_usage.odin)
}

Agent_Env_Pair :: struct {
	key:   string,
	value: string,
}

Agent_Diag_State :: enum u8 {
	Unknown,
	Checking,
	Ready,
	Not_Found,
	Custom_Missing,
}

Agent_Diag :: struct {
	state:   Agent_Diag_State,
	path:    string, // resolved executable path
	version: string, // clipped first line of `<exe> --version`
	custom:  bool,   // true when resolved from custom binary_path
}

when ODIN_TEST {
	@(private = "file", thread_local) g_agent_def:          [Agent_Provider]Agent_Default_Entry
	@(private = "file", thread_local) g_agent_def_acp_off:  [dynamic]string
	@(private = "file", thread_local) g_agent_def_loaded:   bool
	@(private = "file", thread_local) g_agent_diag:         [Agent_Provider]Agent_Diag
} else {
	@(private = "file") g_agent_def:          [Agent_Provider]Agent_Default_Entry
	@(private = "file") g_agent_def_acp_off:  [dynamic]string
	@(private = "file") g_agent_def_loaded:   bool
	@(private = "file") g_agent_def_mu:       sync.Mutex
	@(private = "file") g_agent_diag:         [Agent_Provider]Agent_Diag
	@(private = "file") g_agent_diag_mu:      sync.Mutex
}

agent_provider_bin_name :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "claude"
	case .Codex:  return "codex"
	case .Gemini: return "agy"
	case .Grok:   return "grok"
	case .Acp:    return ""
	}
	return ""
}

// Expands a leading `~/` against HOME.
agent_defaults_expand_path :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	if len(s) == 0 do return ""
	if s == "~" || strings.has_prefix(s, "~/") {
		home := os.get_env("HOME", context.temp_allocator)
		if len(home) > 0 {
			rest := len(s) > 1 ? s[1:] : ""
			return strings.concatenate({strings.trim_right(home, "/"), rest}, allocator)
		}
	}
	return strings.clone(s, allocator)
}

agent_provider_parse :: proc(raw: string) -> (Agent_Provider, bool) {
	switch strings.to_lower(strings.trim_space(raw), context.temp_allocator) {
	case "claude", "claude-code", "claude code", "claude_code":
		return .Claude, true
	case "codex", "openai":
		return .Codex, true
	case "gemini", "agy", "antigravity":
		return .Gemini, true
	case "grok", "grok-build", "grok build", "grok_build", "cursor", "cursor-agent":
		return .Grok, true
	}
	return .Claude, false
}

agent_provider_label :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return "Claude Code"
	case .Codex:  return "Codex"
	case .Gemini: return "Gemini"
	case .Grok:   return "Grok Build"
	case .Acp:    return "ACP"
	}
	return "Agent"
}

model_cli_default_id :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return CLAUDE_DEFAULT_MODEL_ID
	case .Codex:  return CODEX_DEFAULT_MODEL_ID
	case .Gemini: return GEMINI_DEFAULT_MODEL_ID
	case .Grok:   return GROK_DEFAULT_MODEL_ID
	case .Acp:    return ""
	}
	return ""
}

// True when `id` asks the CLI to use its own configured model (no --model / -m flag).
model_is_cli_default :: proc(id: string) -> bool {
	switch id {
	case CLAUDE_DEFAULT_MODEL_ID, CODEX_DEFAULT_MODEL_ID, GEMINI_DEFAULT_MODEL_ID, GROK_DEFAULT_MODEL_ID,
	     "claude", "codex", "gemini", "grok", "grok-build", "cursor", "default":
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
	case GROK_DEFAULT_MODEL_ID:   return .Grok, true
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

// The same for what its models support: a CLI ignores what its default model can't do.
@(private = "file")
provider_supports :: proc(p: Agent_Provider) -> (out: Model_Supports) {
	for m in model_catalog_slice() do if m.provider == p do out |= m.supports
	return
}

// Spec for a provider's "(default)" entry: inherits the agent's Settings default model, or the CLI default.
model_cli_default_spec :: proc(p: Agent_Provider) -> Model_Spec {
	eff := provider_supported_efforts(p)
	switch p {
	case .Claude:
		return Model_Spec{id = CLAUDE_DEFAULT_MODEL_ID, label = "Claude Code (default)", short = "Claude", provider = .Claude, logo_id = .Claude, efforts = eff, supports = provider_supports(p)}
	case .Codex:
		return Model_Spec{id = CODEX_DEFAULT_MODEL_ID, label = "Codex (default)", short = "Codex", provider = .Codex, logo_id = .Codex, efforts = eff}
	case .Gemini:
		return Model_Spec{id = GEMINI_DEFAULT_MODEL_ID, label = "Gemini (default)", short = "Gemini", provider = .Gemini, logo_id = .Gemini, efforts = eff}
	case .Grok:
		return Model_Spec{id = GROK_DEFAULT_MODEL_ID, label = "Grok Build (default)", short = "Grok Build", provider = .Grok, logo_id = .Grok, efforts = eff}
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
agent_def_clear_acp_off_unlocked :: proc() {
	h := runtime.heap_allocator()
	for s in g_agent_def_acp_off do delete(s, h)
	clear(&g_agent_def_acp_off)
}

@(private = "file")
agent_defaults_decode_unlocked :: proc(text: string) {
	val, jerr := json.parse_string(text, allocator = context.temp_allocator)
	if jerr != .None do return
	root, ok := val.(json.Object)
	if !ok do return
	_, has_explicit_grok := root["grok"]
	for p in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		pv, has := root[provider_name(p)]
		if !has do continue
		po, is_o := pv.(json.Object)
		if !is_o do continue
		dm := strings.trim_space(json_obj_str(po, "default_model", ""))
		if p == .Grok && grok_is_legacy_model_id(dm) do dm = grok_normalize_legacy_model_id(dm)
		if model_is_cli_default(dm) do dm = ""
		ea := strings.trim_space(json_obj_str(po, "extra_args", ""))
		bp := strings.trim_space(json_obj_str(po, "binary_path", ""))
		ev := strings.trim_space(json_obj_str(po, "env_vars", ""))
		g_agent_def[p].disabled = !json_obj_bool(po, "enabled", true)
		agent_def_set_field(&g_agent_def[p].default_model, dm)
		agent_def_set_field(&g_agent_def[p].extra_args, ea)
		agent_def_set_field(&g_agent_def[p].binary_path, bp)
		agent_def_set_field(&g_agent_def[p].env_vars, ev)
		g_agent_def[p].auto_compact = auto_compact_clean(json_obj_i64(po, "auto_compact", 0))
		if p == .Claude {
			agent_def_set_field(&g_agent_def[p].output_style, strings.trim_space(json_obj_str(po, "output_style", "")))
			g_agent_def[p].sandbox = claude_sandbox_parse(json_obj_str(po, "sandbox", ""))
		}
	}
	agent_def_clear_acp_off_unlocked()
	if arr, has_a := root["disabled_acp"].(json.Array); has_a {
		h := runtime.heap_allocator()
		for item in arr {
			s, is_s := item.(json.String)
			if is_s && len(s) > 0 {
				ss := string(s)
				if !has_explicit_grok && (ss == "acp:cursor" || ss == "acp:grok-build") {
					g_agent_def[.Grok].disabled = true
				}
				append(&g_agent_def_acp_off, strings.clone(ss, h))
			}
		}
	}
}

@(private = "file")
agent_defaults_encode_unlocked :: proc(allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	first := true
	for p in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		e := g_agent_def[p]
		if !e.disabled && len(e.default_model) == 0 && len(e.extra_args) == 0 && len(e.binary_path) == 0 && len(e.env_vars) == 0 && len(e.output_style) == 0 && e.sandbox == .Off && e.auto_compact == 0 do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, provider_name(p))
		strings.write_string(&sb, ":{")
		pf := true
		if e.disabled {
			strings.write_string(&sb, `"enabled":false`)
			pf = false
		}
		if len(e.default_model) > 0 {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"default_model":`)
			json_write_str(&sb, e.default_model)
			pf = false
		}
		if len(e.extra_args) > 0 {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"extra_args":`)
			json_write_str(&sb, e.extra_args)
			pf = false
		}
		if len(e.binary_path) > 0 {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"binary_path":`)
			json_write_str(&sb, e.binary_path)
			pf = false
		}
		if len(e.env_vars) > 0 {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"env_vars":`)
			json_write_str(&sb, e.env_vars)
			pf = false
		}
		if len(e.output_style) > 0 {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"output_style":`)
			json_write_str(&sb, e.output_style)
			pf = false
		}
		if e.sandbox != .Off {
			if !pf do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `"sandbox":`)
			json_write_str(&sb, claude_sandbox_wire(e.sandbox))
			pf = false
		}
		if e.auto_compact > 0 {
			if !pf do strings.write_byte(&sb, ',')
			fmt.sbprintf(&sb, `"auto_compact":%d`, e.auto_compact)
		}
		strings.write_byte(&sb, '}')
	}
	if len(g_agent_def_acp_off) > 0 {
		if !first do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"disabled_acp":[`)
		for id, i in g_agent_def_acp_off {
			if i > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, id)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

@(private = "file")
agent_defaults_save_unlocked :: proc() {
	when ODIN_TEST do return
	text := agent_defaults_encode_unlocked(context.temp_allocator)
	path := agent_defaults_path()
	_ = diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(text), i32(len(text)))
}

agent_defaults_reload :: proc() {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
		g_agent_def_loaded = false
		for p in Agent_Provider {
			g_agent_def[p].disabled = false
			agent_def_set_field(&g_agent_def[p].default_model, "")
			agent_def_set_field(&g_agent_def[p].extra_args, "")
			agent_def_set_field(&g_agent_def[p].binary_path, "")
			agent_def_set_field(&g_agent_def[p].env_vars, "")
			g_agent_def[p].auto_compact = 0
			agent_def_set_field(&g_agent_def[p].output_style, "")
			g_agent_def[p].sandbox = .Off
		}
		agent_def_clear_acp_off_unlocked()
		agent_defaults_load_unlocked()
	}
}

// Resets in-memory state (tests).
agent_defaults_decode_test :: proc(text: string) {
	when ODIN_TEST {
		agent_defaults_decode_unlocked(text)
	}
}

agent_defaults_encode_test :: proc() -> string {
	when ODIN_TEST do return agent_defaults_encode_unlocked()
	else do return ""
}

agent_defaults_reset_test :: proc() {
	when ODIN_TEST {
		for p in Agent_Provider {
			g_agent_def[p].disabled = false
			agent_def_set_field(&g_agent_def[p].default_model, "")
			agent_def_set_field(&g_agent_def[p].extra_args, "")
			agent_def_set_field(&g_agent_def[p].binary_path, "")
			agent_def_set_field(&g_agent_def[p].env_vars, "")
			g_agent_def[p].auto_compact = 0
			agent_def_set_field(&g_agent_def[p].output_style, "")
			g_agent_def[p].sandbox = .Off
			delete(g_agent_diag[p].path, runtime.heap_allocator())
			delete(g_agent_diag[p].version, runtime.heap_allocator())
			g_agent_diag[p] = {}
		}
		agent_def_clear_acp_off_unlocked()
		delete(g_agent_def_acp_off)
		g_agent_def_acp_off = nil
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

agent_defaults_auto_compact :: proc(p: Agent_Provider) -> i64 {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	return p == .Claude ? g_agent_def[p].auto_compact : 0
}

agent_defaults_set_auto_compact :: proc(p: Agent_Provider, tokens: i64) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	n := auto_compact_clean(tokens)
	if p != .Claude || g_agent_def[p].auto_compact == n do return
	g_agent_def[p].auto_compact = n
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

agent_defaults_enabled :: proc(p: Agent_Provider) -> bool {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	return !g_agent_def[p].disabled
}

agent_defaults_set_enabled :: proc(p: Agent_Provider, on: bool) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	if g_agent_def[p].disabled == !on do return
	g_agent_def[p].disabled = !on
	agent_defaults_save_unlocked()
}

agent_defaults_binary_path :: proc(p: Agent_Provider, allocator := context.temp_allocator) -> string {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	return len(g_agent_def[p].binary_path) > 0 ? strings.clone(g_agent_def[p].binary_path, allocator) : ""
}

agent_defaults_set_binary_path :: proc(p: Agent_Provider, path: string) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	bp := strings.trim_space(path)
	if g_agent_def[p].binary_path == bp do return
	agent_def_set_field(&g_agent_def[p].binary_path, bp)
	agent_defaults_save_unlocked()
}

agent_defaults_env_vars :: proc(p: Agent_Provider, allocator := context.temp_allocator) -> string {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	return len(g_agent_def[p].env_vars) > 0 ? strings.clone(g_agent_def[p].env_vars, allocator) : ""
}

agent_defaults_set_env_vars :: proc(p: Agent_Provider, raw: string) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	ev := strings.trim_space(raw)
	if g_agent_def[p].env_vars == ev do return
	agent_def_set_field(&g_agent_def[p].env_vars, ev)
	agent_defaults_save_unlocked()
}

// The output style and sandbox Claude's next new session starts with (claude_cli.odin).
agent_defaults_claude :: proc(allocator := context.temp_allocator) -> (style: string, sandbox: Claude_Sandbox) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	e := g_agent_def[.Claude]
	return len(e.output_style) > 0 ? strings.clone(e.output_style, allocator) : "", e.sandbox
}

agent_defaults_set_output_style :: proc(style: string) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	s := strings.trim_space(style)
	if g_agent_def[.Claude].output_style == s do return
	agent_def_set_field(&g_agent_def[.Claude].output_style, s)
	agent_defaults_save_unlocked()
}

agent_defaults_set_sandbox :: proc(sandbox: Claude_Sandbox) {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	if g_agent_def[.Claude].sandbox == sandbox do return
	g_agent_def[.Claude].sandbox = sandbox
	agent_defaults_save_unlocked()
}

agent_defaults_acp_enabled :: proc(model_id: string) -> bool {
	if len(model_id) == 0 do return true
	base, _ := acp_model_split(model_id)
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	for s in g_agent_def_acp_off do if s == base || s == model_id do return false
	return true
}

agent_defaults_set_acp_enabled :: proc(model_id: string, on: bool) {
	base, _ := acp_model_split(strings.trim_space(model_id))
	if len(base) == 0 do return
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_def_mu)
		defer sync.mutex_unlock(&g_agent_def_mu)
	}
	agent_defaults_load_unlocked()
	h := runtime.heap_allocator()
	found := -1
	for s, i in g_agent_def_acp_off {
		if s == base { found = i; break }
	}
	if on {
		if found < 0 do return
		delete(g_agent_def_acp_off[found], h)
		ordered_remove(&g_agent_def_acp_off, found)
	} else {
		if found >= 0 do return
		append(&g_agent_def_acp_off, strings.clone(base, h))
	}
	agent_defaults_save_unlocked()
}

// Parses KEY=VALUE environment overrides separated by whitespace, commas, or newlines.
// Validates POSIX env names ([A-Za-z_][A-Za-z0-9_]*); ignores malformed tokens safely.
agent_defaults_parse_env_vars :: proc(raw: string, allocator := context.temp_allocator) -> []Agent_Env_Pair {
	out := make([dynamic]Agent_Env_Pair, 0, 4, allocator)
	if len(raw) == 0 do return out[:]
	toks := command_split(raw, context.temp_allocator)
	for tok in toks {
		t := strings.trim(tok, ",;")
		eq := strings.index_byte(t, '=')
		if eq <= 0 do continue
		key := t[:eq]
		val := t[eq + 1:]
		valid := true
		for i in 0 ..< len(key) {
			c := key[i]
			ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || (i > 0 && c >= '0' && c <= '9')
			if !ok { valid = false; break }
		}
		if !valid do continue
		// Replace duplicate key if already seen (last wins).
		replaced := false
		for &p in out {
			if p.key == key {
				p.value = strings.clone(val, allocator)
				replaced = true
				break
			}
		}
		if !replaced {
			append(&out, Agent_Env_Pair{key = strings.clone(key, allocator), value = strings.clone(val, allocator)})
		}
	}
	return out[:]
}

// Applies custom binary_path and per-provider env_vars to a direct-exec argv array.
// Returns true when a custom binary_path was applied (so PATH auto-resolution should be skipped).
agent_defaults_apply_argv :: proc(p: Agent_Provider, argv: ^[dynamic]cstring, allocator := context.temp_allocator) -> (custom_bin: bool) {
	if len(argv) == 0 do return false
	has_env := string(argv[0]) == "/usr/bin/env"
	prog_idx := 0
	if has_env {
		prog_idx = 1
		for prog_idx < len(argv) && argv[prog_idx] != nil {
			s := string(argv[prog_idx])
			if s == "-u" && prog_idx + 1 < len(argv) { prog_idx += 2; continue }
			if s == "-i" { prog_idx += 1; continue }
			if s == "--" { prog_idx += 1; break }
			if strings.index_byte(s, '=') >= 0 { prog_idx += 1; continue }
			break
		}
	}

	// Grok's argv may already wait for the login-shell PATH (shell_env.odin): the program is after it.
	wrapped := cli_argv_wrapped_at(argv[:], prog_idx)
	if wrapped do prog_idx += CLI_WAIT_PATH_ARGS

	// 1. Custom binary path override
	custom_dir := ""
	wait_file := ""
	user_path := false // a PATH set in the agent's defaults is used as is, never waited for
	if bp_raw := agent_defaults_binary_path(p, context.temp_allocator); len(bp_raw) > 0 && prog_idx < len(argv) && argv[prog_idx] != nil {
		bp := agent_defaults_expand_path(bp_raw, allocator)
		if len(bp) > 0 {
			argv[prog_idx] = strings.clone_to_cstring(bp, allocator)
			custom_bin = true
			dir := filepath.dir(bp)
			if dir == "." do dir = ""
			custom_dir = dir
			kv: string
			kv, wait_file = cli_login_path_env(dir) // shell_env.odin: then the agent waits for the login-shell PATH itself (#1604)
			if wrapped do argv[prog_idx - 1] = strings.clone_to_cstring(dir, allocator) // the wrapper's dir, first on PATH
			path_kv := strings.clone_to_cstring(kv, allocator)
			if has_env {
				replaced := false
				for i in 1 ..< prog_idx {
					if argv[i] != nil && strings.has_prefix(string(argv[i]), "PATH=") {
						argv[i] = path_kv
						replaced = true
						break
					}
				}
				if !replaced {
					inject_at(argv, 1, path_kv)
					prog_idx += 1
				}
			} else {
				inject_at(argv, 0, cstring("/usr/bin/env"), path_kv)
				has_env = true
				prog_idx += 2
			}
		}
	}

	// 2. Per-provider custom env vars (direct exec via /usr/bin/env, never a shell)
	if ev_raw := agent_defaults_env_vars(p, context.temp_allocator); len(ev_raw) > 0 {
		pairs := agent_defaults_parse_env_vars(ev_raw, context.temp_allocator)
		for pair in pairs {
			if pair.key == "PATH" do user_path = true
			prefix := fmt.tprintf("%s=", pair.key)
			kv := strings.clone_to_cstring(fmt.tprintf("%s=%s", pair.key, pair.value), allocator)
			if has_env {
				replaced := false
				for i in 1 ..< prog_idx {
					if argv[i] != nil && strings.has_prefix(string(argv[i]), prefix) {
						argv[i] = kv
						replaced = true
						break
					}
				}
				if !replaced {
					inject_at(argv, 1, kv)
					prog_idx += 1
				}
			} else {
				inject_at(argv, 0, cstring("/usr/bin/env"), kv)
				has_env = true
				prog_idx += 2
			}
		}
	}
	if user_path {
		if wrapped do remove_range(argv, prog_idx - CLI_WAIT_PATH_ARGS, prog_idx)
	} else if custom_bin && !wrapped {
		cli_argv_wait_login_path(argv, prog_idx, custom_dir, wait_file, allocator) // shell_env.odin
	}
	return custom_bin
}

// ── Live Provider Diagnostics ────────────────────────────────────────────────

agent_diag_get :: proc(p: Agent_Provider, allocator := context.temp_allocator) -> Agent_Diag {
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_diag_mu)
		defer sync.mutex_unlock(&g_agent_diag_mu)
	}
	d := g_agent_diag[p]
	return Agent_Diag{
		state   = d.state,
		path    = len(d.path) > 0 ? strings.clone(d.path, allocator) : "",
		version = len(d.version) > 0 ? strings.clone(d.version, allocator) : "",
		custom  = d.custom,
	}
}

agent_diag_set_test :: proc(p: Agent_Provider, d: Agent_Diag) {
	when ODIN_TEST {
		h := runtime.heap_allocator()
		delete(g_agent_diag[p].path, h)
		delete(g_agent_diag[p].version, h)
		g_agent_diag[p] = Agent_Diag{
			state   = d.state,
			path    = len(d.path) > 0 ? strings.clone(d.path, h) : "",
			version = len(d.version) > 0 ? strings.clone(d.version, h) : "",
			custom  = d.custom,
		}
	}
}

@(private = "file")
agent_diag_store :: proc(p: Agent_Provider, d: Agent_Diag) {
	h := runtime.heap_allocator()
	when !ODIN_TEST {
		sync.mutex_lock(&g_agent_diag_mu)
		defer sync.mutex_unlock(&g_agent_diag_mu)
	}
	delete(g_agent_diag[p].path, h)
	delete(g_agent_diag[p].version, h)
	g_agent_diag[p] = Agent_Diag{
		state   = d.state,
		path    = len(d.path) > 0 ? strings.clone(d.path, h) : "",
		version = len(d.version) > 0 ? strings.clone(d.version, h) : "",
		custom  = d.custom,
	}
}

@(private = "file")
agent_diag_clip_ver :: proc(raw: string) -> string {
	it := raw
	for ln in strings.split_lines_iterator(&it) {
		t := strings.trim_space(ln)
		if len(t) == 0 do continue
		if len(t) > 44 do t = t[:44]
		return t
	}
	return ""
}

// Synchronous diagnostic probe for one provider (resolves custom path or PATH, reads --version).
agent_diag_probe_sync :: proc(p: Agent_Provider) -> Agent_Diag {
	bin_name := agent_provider_bin_name(p)
	if len(bin_name) == 0 do return {}
	custom_raw := agent_defaults_binary_path(p, context.temp_allocator)
	if len(custom_raw) > 0 {
		exp := agent_defaults_expand_path(custom_raw, context.temp_allocator)
		if len(exp) == 0 || !os.exists(exp) {
			d := Agent_Diag{state = .Custom_Missing, path = exp, custom = true}
			agent_diag_store(p, d)
			return d
		}
		out, ok := ws_run("", {exp, "--version"})
		ver := ok ? agent_diag_clip_ver(out) : ""
		d := Agent_Diag{state = .Ready, path = exp, version = ver, custom = true}
		agent_diag_store(p, d)
		return d
	}
	found := p == .Grok ? grok_find_cli(wait_shell = false, allocator = context.temp_allocator).path : cli_find_bin(bin_name, wait_shell = false, allocator = context.temp_allocator)
	if len(found) == 0 {
		d := Agent_Diag{state = .Not_Found}
		agent_diag_store(p, d)
		return d
	}
	out, ok := ws_run("", {found, "--version"})
	ver := ok ? agent_diag_clip_ver(out) : ""
	d := Agent_Diag{state = .Ready, path = found, version = ver, custom = false}
	agent_diag_store(p, d)
	return d
}

agent_diag_refresh_one_async :: proc(p: Agent_Provider) {
	when !ODIN_TEST {
		{
			sync.mutex_lock(&g_agent_diag_mu)
			if g_agent_diag[p].state == .Checking {
				sync.mutex_unlock(&g_agent_diag_mu)
				return
			}
			g_agent_diag[p].state = .Checking
			sync.mutex_unlock(&g_agent_diag_mu)
		}
		if t := thread.create_and_start_with_poly_data(p, proc(prov: Agent_Provider) {
			defer free_all(context.temp_allocator)
			_ = agent_diag_probe_sync(prov)
			diri_os_request_render()
		}, self_cleanup = true); t == nil {
			_ = agent_diag_probe_sync(p)
		}
	}
}

agent_diag_refresh_all_async :: proc() {
	for p in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		agent_diag_refresh_one_async(p)
	}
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
// Never includes raw env_vars values — only key names — to avoid leaking secrets in tool output/logs.
agent_defaults_snapshot_json :: proc(allocator: mem.Allocator = context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ok":true,"agents":{`)
	for p, i in ([4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}) {
		if i > 0 do strings.write_byte(&sb, ',')
		en := agent_defaults_enabled(p)
		dm := agent_defaults_model(p, context.temp_allocator)
		ea := agent_defaults_extra_args(p, context.temp_allocator)
		bp := agent_defaults_binary_path(p, context.temp_allocator)
		ev := agent_defaults_env_vars(p, context.temp_allocator)
		ef := effort_selected(p)
		json_write_str(&sb, provider_name(p))
		strings.write_string(&sb, `:{"enabled":`)
		strings.write_string(&sb, en ? "true" : "false")
		strings.write_string(&sb, `,"default_model":`)
		json_write_str(&sb, dm)
		strings.write_string(&sb, `,"inherits_cli_default":`)
		strings.write_string(&sb, len(dm) == 0 ? "true" : "false")
		strings.write_string(&sb, `,"effort":`)
		json_write_str(&sb, ef == .Default ? "default" : effort_wire(ef))
		strings.write_string(&sb, `,"extra_args":`)
		json_write_str(&sb, ea)
		strings.write_string(&sb, `,"binary_path":`)
		json_write_str(&sb, bp)
		strings.write_string(&sb, `,"env_var_keys":[`)
		for pair, ki in agent_defaults_parse_env_vars(ev, context.temp_allocator) {
			if ki > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, pair.key)
		}
		strings.write_byte(&sb, ']')
		if ac := agent_defaults_auto_compact(p); ac > 0 do fmt.sbprintf(&sb, `,"auto_compact":%d`, ac)
		if p == .Claude {
			style, sandbox := agent_defaults_claude()
			strings.write_string(&sb, `,"output_style":`)
			json_write_str(&sb, style)
			strings.write_string(&sb, `,"sandbox":`)
			json_write_str(&sb, sandbox == .Off ? "off" : claude_sandbox_wire(sandbox))
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

// Combined key of agent-default + per-thread extra_args, binary_path, and env_vars hash,
// used to tell if a warm CLI process must restart because its launch config changed.
agent_defaults_effective_extra_key :: proc(p: Agent_Provider, override_args: string, allocator := context.temp_allocator) -> string {
	def := agent_defaults_extra_args(p, context.temp_allocator)
	bp := agent_defaults_binary_path(p, context.temp_allocator)
	ev := agent_defaults_env_vars(p, context.temp_allocator)
	if len(def) == 0 && len(override_args) == 0 && len(bp) == 0 && len(ev) == 0 do return ""
	if len(bp) == 0 && len(ev) == 0 {
		if len(def) == 0 do return strings.clone(override_args, allocator)
		if len(override_args) == 0 do return strings.clone(def, allocator)
		return fmt.aprintf("%s\n%s", def, override_args, allocator = allocator)
	}
	eh := len(ev) > 0 ? hash.fnv64a(transmute([]u8)ev) : u64(0)
	return fmt.aprintf("%s\n%s\n%s\n%x", def, override_args, bp, eh, allocator = allocator)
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
	// ACP agent enable/disable toggle
	if acp_id := strings.trim_space(json_obj_str(obj, "acp_agent", "")); len(acp_id) > 0 {
		agent_defaults_set_acp_enabled(acp_id, json_obj_bool(obj, "enabled", true))
		snap := agent_defaults_snapshot_json(context.temp_allocator)
		return strings.concatenate({`{"ev":"mcp_result",`, snap[1:]}, allocator)
	}
	// agent_defaults_set
	raw_agent := strings.trim_space(json_obj_str(obj, "agent", ""))
	prov, ok_p := agent_provider_parse(raw_agent)
	if !ok_p {
		return strings.clone(`{"ev":"mcp_result","ok":false,"error":"Unknown agent (use claude, codex, or gemini)"}`, allocator)
	}
	if _, has_en := obj["enabled"]; has_en {
		agent_defaults_set_enabled(prov, json_obj_bool(obj, "enabled", true))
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
			return strings.clone(`{"ev":"mcp_result","ok":false,"error":"Unknown effort level (use default, none, minimal, low, medium, high, xhigh, max, ultra, or persistent)"}`, allocator)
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
	if _, has_bp := obj["binary_path"]; has_bp {
		agent_defaults_set_binary_path(prov, json_obj_str(obj, "binary_path", ""))
	}
	if _, has_ac := obj["auto_compact"]; has_ac {
		agent_defaults_set_auto_compact(prov, json_obj_i64(obj, "auto_compact", 0))
	}
	if _, has_ev := obj["env_vars"]; has_ev {
		agent_defaults_set_env_vars(prov, json_obj_str(obj, "env_vars", ""))
	}
	if prov == .Claude {
		if _, has := obj["output_style"]; has do agent_defaults_set_output_style(json_obj_str(obj, "output_style", ""))
		if _, has := obj["sandbox"]; has do agent_defaults_set_sandbox(claude_sandbox_parse(json_obj_str(obj, "sandbox", "")))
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
