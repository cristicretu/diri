package diri

// Native Grok Build integration (unified `grok` CLI + legacy `cursor-agent`).
//
// Cursor is now part of Grok Build. Diri treats Grok Build as a first-class provider
// (`Agent_Provider.Grok`), matching Claude Code, Codex and Gemini:
//   - Unified CLI detection: prefers `grok` (GROK_EXECUTABLE / custom path / ~/.local/bin /
//     ~/.grok/bin / PATH) and falls back to legacy `cursor-agent` (~/.local/bin / ~/.cursor/bin /
//     PATH) or `~/.cursor/bin/agent` so existing Cursor installs keep working.
//   - Local chats run over ACP (`grok --no-auto-update agent --no-leader [--always-approve] stdio`
//     or `cursor-agent acp`) via `acp_driver.odin`, enabling interactive "Ask first" approvals,
//     live model/reasoning negotiation, MCP injection, and real-time context usage.
//   - Remote chats and side chats run headless (`grok --no-auto-update -p --output-format streaming-json` or
//     `cursor-agent -p --output-format stream-json`) over the SSH host link (`remote_chat.odin`).
//   - Existing Cursor / Grok Build ACP threads (`acp:cursor`, `acp:cursor/<m>`, `acp:grok-build`,
//     `acp:grok-build/<m>`) and their saved `acp_sid` carry forward seamlessly.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

GROK_DEFAULT_MODEL_ID :: "grok:default"

Grok_Cli_Flavor :: enum u8 {
	None,
	Unified,       // `grok` unified Grok Build CLI
	Cursor_Legacy, // legacy `cursor-agent` / `agent` CLI
}

Grok_Cli_Info :: struct {
	path:   string,
	flavor: Grok_Cli_Flavor,
}

// Tests: look only in these dirs (never touch the host's real CLIs or HOME).
@(private = "file") g_grok_test_dirs_mu: sync.Mutex
@(private = "file") g_grok_test_dir:     [1]string
g_grok_search_dirs_override: []string

grok_test_lock_dirs :: proc(dir: string) {
	sync.mutex_lock(&g_grok_test_dirs_mu)
	g_grok_test_dir[0] = dir
	g_grok_search_dirs_override = g_grok_test_dir[:]
}

grok_test_unlock_dirs :: proc() {
	g_grok_search_dirs_override = nil
	sync.mutex_unlock(&g_grok_test_dirs_mu)
}

@(private = "file")
grok_is_exec_file :: proc(p: string) -> bool {
	if len(p) == 0 do return false
	fi, err := os.stat(p, context.temp_allocator)
	if err != nil || fi.type == .Directory do return false
	when ODIN_OS == .Windows do return true
	return .Execute_User in fi.mode || .Execute_Group in fi.mode || .Execute_Other in fi.mode
}

@(private = "file")
grok_exec_in_dir :: proc(dir, bin: string) -> string {
	if len(dir) == 0 || len(bin) == 0 do return ""
	when ODIN_OS == .Windows do return bin_in_dir(dir, bin)
	p := fmt.tprintf("%s/%s", strings.trim_right(dir, "/"), bin)
	return grok_is_exec_file(p) ? p : ""
}

// Classifies an executable path by its basename.
grok_flavor_for_bin :: proc(path: string) -> Grok_Cli_Flavor {
	if len(path) == 0 do return .None
	base := strings.to_lower(filepath.base(path), context.temp_allocator)
	for ext in ([?]string{".exe", ".cmd", ".bat", ".sh"}) {
		base = strings.trim_suffix(base, ext)
	}
	switch base {
	case "cursor-agent", "agent":
		return .Cursor_Legacy
	case:
		return .Unified
	}
}

// Resolves the installed Grok Build CLI (unified `grok` first, then legacy `cursor-agent`, then
// Cursor/Grok's private `agent` binary). Stats only; never spawns a process.
grok_find_cli :: proc(wait_shell := false, allocator := context.temp_allocator) -> Grok_Cli_Info {
	if !ODIN_TEST && g_grok_search_dirs_override == nil {
		// 1. User-configured binary path override in Settings > Agents.
		if custom := agent_defaults_binary_path(.Grok, context.temp_allocator); len(custom) > 0 {
			exp := agent_defaults_expand_path(custom, context.temp_allocator)
			if path_abs(exp) && grok_is_exec_file(exp) {
				return {path = strings.clone(exp, allocator), flavor = grok_flavor_for_bin(exp)}
			}
		}
		// 2. Explicit GROK_EXECUTABLE env override.
		if ov := strings.trim_space(os.get_env("GROK_EXECUTABLE", context.temp_allocator)); len(ov) > 0 {
			p := path_expand_home(ov)
			if path_abs(p) && grok_is_exec_file(p) {
				return {path = strings.clone(p, allocator), flavor = grok_flavor_for_bin(p)}
			}
		}
	}

	dirs: []string
	when ODIN_TEST {
		dirs = g_grok_search_dirs_override
	} else {
		dirs = g_grok_search_dirs_override != nil ? g_grok_search_dirs_override : cli_search_dirs(wait_shell, context.temp_allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)

	// 3. Unified `grok` CLI in dedicated dirs then PATH.
	if !ODIN_TEST && g_grok_search_dirs_override == nil && len(home) > 0 {
		for rel in ([2]string{".local/bin", ".grok/bin"}) {
			if p := grok_exec_in_dir(fmt.tprintf("%s/%s", home, rel), "grok"); len(p) > 0 {
				return {path = strings.clone(p, allocator), flavor = .Unified}
			}
		}
	}
	for d in dirs {
		if p := grok_exec_in_dir(d, "grok"); len(p) > 0 {
			return {path = strings.clone(p, allocator), flavor = .Unified}
		}
	}

	// 4. Legacy `cursor-agent` in dedicated dirs then PATH.
	if !ODIN_TEST && g_grok_search_dirs_override == nil && len(home) > 0 {
		for rel in ([2]string{".local/bin", ".cursor/bin"}) {
			if p := grok_exec_in_dir(fmt.tprintf("%s/%s", home, rel), "cursor-agent"); len(p) > 0 {
				return {path = strings.clone(p, allocator), flavor = .Cursor_Legacy}
			}
		}
	}
	for d in dirs {
		if p := grok_exec_in_dir(d, "cursor-agent"); len(p) > 0 {
			return {path = strings.clone(p, allocator), flavor = .Cursor_Legacy}
		}
	}

	// 5. Private `~/.cursor/bin/agent` or `~/.grok/bin/agent` (avoid generic PATH `agent` collisions).
	if !ODIN_TEST && g_grok_search_dirs_override == nil && len(home) > 0 {
		for rel in ([2]string{".grok/bin", ".cursor/bin"}) {
			if p := grok_exec_in_dir(fmt.tprintf("%s/%s", home, rel), "agent"); len(p) > 0 {
				return {path = strings.clone(p, allocator), flavor = .Cursor_Legacy}
			}
		}
	}
	return {}
}

// ── Legacy Cursor / Grok Build ACP model ID compatibility ───────────────────

// True for legacy ACP model IDs ("acp:cursor", "acp:cursor/<m>", "acp:grok-build", "acp:grok-build/<m>")
// so existing threads and schedules keep working under the native Grok Build provider.
grok_is_legacy_model_id :: proc(id: string) -> bool {
	if !strings.has_prefix(id, ACP_MODEL_PREFIX) do return false
	base, _ := acp_model_split(id)
	return base == "acp:cursor" || base == "acp:grok-build"
}

// Extracts the native model ID from a legacy ACP model ID:
//   "acp:cursor" / "acp:grok-build"     -> GROK_DEFAULT_MODEL_ID
//   "acp:cursor/composer-2.5"           -> "composer-2.5"
//   "acp:grok-build/grok-4.5"           -> "grok-4.5"
grok_normalize_legacy_model_id :: proc(id: string) -> string {
	if !grok_is_legacy_model_id(id) do return id
	_, sub := acp_model_split(id)
	if len(sub) == 0 do return GROK_DEFAULT_MODEL_ID
	return sub
}

// ── ACP launch (local chats) ────────────────────────────────────────────────

// Grok Build ACP session mode for a Diri permission mode ("" = leave agent default).
grok_acp_mode :: proc(m: Perm_Mode) -> string {
	switch perm_mode_effective(.Grok, m) {
	case .Plan: return "plan"
	case .Ask, .Auto_Edit, .Full, .Auto, .Unset:
		return ""
	}
	return ""
}

// Local ACP argv (nil-terminated, temp-allocated).
// Unified `grok`: `grok --no-auto-update agent --no-leader [--always-approve] stdio`
// Legacy `cursor-agent`: `cursor-agent acp`
grok_acp_argv :: proc(
	perm: Perm_Mode,
	extra_args: []string = nil,
	cli_override := Grok_Cli_Info{},
	allocator := context.temp_allocator,
) -> [dynamic]cstring {
	cli := len(cli_override.path) > 0 ? cli_override : grok_find_cli(false, allocator)
	argv := make([dynamic]cstring, 0, 12 + len(extra_args), allocator)
	if len(cli.path) == 0 {
		// Missing CLI: bare "grok" so exec fails with 127 and reports the install hint.
		append(&argv, cstring("grok"), cstring("--no-auto-update"), cstring("agent"), cstring("--no-leader"))
		if perm_mode_effective(.Grok, perm) == .Full do append(&argv, cstring("--always-approve"))
		append(&argv, cstring("stdio"))
	} else {
		dir := cli.path[:max(0, strings.last_index_byte(cli.path, '/'))]
		wait_file := ""
		if len(dir) > 0 {
			kv: string
			kv, wait_file = cli_login_path_env(dir) // shell_env.odin
			append(&argv, cstring("/usr/bin/env"))
			append(&argv, strings.clone_to_cstring(kv, allocator))
		}
		at := len(argv)
		append(&argv, strings.clone_to_cstring(cli.path, allocator))
		cli_argv_wait_login_path(&argv, at, dir, wait_file, allocator)
		if cli.flavor == .Cursor_Legacy {
			append(&argv, cstring("acp"))
		} else {
			append(&argv, cstring("--no-auto-update"), cstring("agent"), cstring("--no-leader"))
			if perm_mode_effective(.Grok, perm) == .Full do append(&argv, cstring("--always-approve"))
			append(&argv, cstring("stdio"))
		}
	}
	for ea in extra_args {
		if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
	}
	append(&argv, nil)
	return argv
}

// Right after acp_job_begin on a Grok Build job: configures model, effort, and mode.
grok_acp_job_setup :: proc(job: ^Daemon_Job, spec: Model_Spec, perm: Perm_Mode) {
	r := job.acp
	if r == nil do return
	r.provider = .Grok
	delete(r.set_model)
	delete(r.set_mode)
	eff_id := model_is_cli_default(spec.id) ? "" : grok_effort_variant_id(spec, spec.effort)
	r.set_model = strings.clone(eff_id)
	// When effort was encoded into a bracketed/suffixed variant model ID, don't also send thought_level.
	r.set_effort = (len(eff_id) > 0 && eff_id != spec.id) ? .Default : spec.effort
	r.set_mode = strings.clone(grok_acp_mode(perm))
	r.yolo_mode = perm_mode_effective(.Grok, perm) == .Full
}

// Resolves a Grok Build model ID + effort into a variant ID when the catalog encodes effort
// inside the model ID (e.g. `claude-opus-5[effort=high]` or `grok-4.5-high`). Otherwise keeps `spec.id`.
grok_effort_variant_id :: proc(spec: Model_Spec, e: Effort_Level) -> string {
	if spec.provider != .Grok || e == .Default || e == spec.default_effort || e not_in spec.efforts do return spec.id
	base := grok_model_effort_base(spec.id)
	ew := effort_wire(e)
	cands := [2]string{
		fmt.tprintf("%s[effort=%s]", base, ew),
		fmt.tprintf("%s-%s", base, ew),
	}
	b := models_bank_published()
	if b == nil do return spec.id
	for want in cands {
		for i in 0 ..< b.count {
			if b.specs[i].provider == .Grok && b.specs[i].id == want do return b.specs[i].id
		}
	}
	return spec.id
}

// Strips trailing effort markers used by Cursor/Grok CLIs:
//   "claude-opus-5[effort=high]" -> "claude-opus-5"
//   "grok-4.5-high"              -> "grok-4.5"
grok_model_effort_base :: proc(id: string) -> string {
	if i := strings.index(id, "[effort="); i > 0 && strings.has_suffix(id, "]") {
		return id[:i]
	}
	for suf in ([6]string{"-xhigh", "-high", "-medium", "-low", "-minimal", "-max"}) {
		if strings.has_suffix(id, suf) do return id[:len(id) - len(suf)]
	}
	return id
}

@(private = "file")
grok_model_effort_suffix :: proc(id: string) -> (Effort_Level, bool) {
	if i := strings.index(id, "[effort="); i > 0 && strings.has_suffix(id, "]") {
		return effort_parse(id[i + len("[effort="):len(id) - 1])
	}
	base := grok_model_effort_base(id)
	if len(base) < len(id) && id[len(base)] == '-' {
		return effort_parse(id[len(base) + 1:])
	}
	return .Default, false
}

// ── Remote CLI argv & stream parser ─────────────────────────────────────────

// Headless argv for remote SSH turns (and non-ACP fallback).
// Uses `grok` by default (or `cursor-agent` if the local install/override is legacy Cursor).
grok_remote_argv :: proc(
	spec: Model_Spec,
	sid: string,
	prompt: string,
	extra_args: []string = nil,
	perm: Perm_Mode = .Unset,
	flavor := Grok_Cli_Flavor.Unified,
	allocator := context.temp_allocator,
) -> [dynamic]cstring {
	argv := make([dynamic]cstring, 0, 20 + len(extra_args), allocator)
	eff := perm_mode_effective(.Grok, perm)
	if flavor == .Cursor_Legacy {
		append(&argv, cstring("cursor-agent"))
		append(&argv, cstring("-p"))
		append(&argv, cstring("--output-format"), cstring("stream-json"))
		append(&argv, cstring("--stream-partial-output"))
		if len(spec.id) > 0 && !model_is_cli_default(spec.id) {
			append(&argv, cstring("--model"), strings.clone_to_cstring(grok_effort_variant_id(spec, spec.effort), allocator))
		}
		if len(sid) > 0 {
			append(&argv, cstring("--resume"), strings.clone_to_cstring(sid, allocator))
		}
		if eff == .Full {
			append(&argv, cstring("-f"))
		} else if eff == .Plan {
			append(&argv, cstring("--mode"), cstring("plan"))
		}
		for ea in extra_args {
			if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
		}
		append(&argv, strings.clone_to_cstring(prompt, allocator))
	} else {
		append(&argv, cstring("grok"))
		append(&argv, cstring("--no-auto-update"))
		append(&argv, cstring("-p"))
		append(&argv, cstring("--output-format"), cstring("streaming-json"))
		if len(spec.id) > 0 && !model_is_cli_default(spec.id) {
			append(&argv, cstring("--model"), strings.clone_to_cstring(spec.id, allocator))
		}
		if spec.effort != .Default {
			append(&argv, cstring("--effort"), strings.clone_to_cstring(effort_wire(spec.effort), allocator))
		}
		if len(sid) > 0 {
			append(&argv, cstring("--resume"), strings.clone_to_cstring(sid, allocator))
		}
		if eff == .Full {
			append(&argv, cstring("--always-approve"))
		} else if eff == .Plan {
			append(&argv, cstring("--mode"), cstring("plan"))
		}
		for ea in extra_args {
			if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
		}
		append(&argv, cstring("--")) // a message may start with "-"
		append(&argv, strings.clone_to_cstring(prompt, allocator))
	}
	return argv
}

@(private = "file")
grok_short_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	last := strings.last_index_byte(p, '/')
	if last < 0 do return p
	if prev := strings.last_index_byte(p[:last], '/'); prev >= 0 && prev + 1 < len(p) do return p[prev + 1:]
	return p[last + 1:]
}

// Parses one JSONL event from `grok --output-format streaming-json` or `cursor-agent --output-format stream-json`.
grok_parse_stream_obj :: proc(obj: json.Object, ev: ^Stream_Event, allocator := context.temp_allocator) -> bool {
	if sid := json_obj_str(obj, "session_id", json_obj_str(obj, "sessionId", "")); len(sid) > 0 {
		ev.session_id = strings.clone(sid, allocator)
	}
	typ := json_obj_str(obj, "type", "")
	sub := json_obj_str(obj, "subtype", "")

	switch typ {
	case "system":
		return len(ev.session_id) > 0

	case "thought": // `grok`: a word or two at a time; the daemon joins them (grok_stream_thought)
		if txt := json_obj_str(obj, "data", ""); len(txt) > 0 {
			ev.thinking_delta = strings.clone(txt, allocator)
			return true
		}
		return false

	case "thinking", "reasoning":
		if sub == "delta" { // `cursor-agent` streams it the same way
			ev.thinking_delta = strings.clone(json_obj_str(obj, "text", ""), allocator)
			return len(ev.thinking_delta) > 0
		}
		if txt := json_obj_str(obj, "text", json_obj_str(obj, "delta", "")); len(txt) > 0 {
			ev.thinking_text = strings.clone(txt, allocator)
			return true
		}
		return false

	case "assistant":
		if mv, has_m := obj["message"]; has_m {
			if mo, is_o := mv.(json.Object); is_o {
				if cv, has_c := mo["content"]; has_c {
					if arr, is_a := cv.(json.Array); is_a {
						sb := strings.builder_make(context.temp_allocator)
						for item in arr {
							io, is_io := item.(json.Object)
							if !is_io do continue
							ct := json_obj_str(io, "type", "")
							if ct == "text" {
								strings.write_string(&sb, json_obj_str(io, "text", ""))
							} else if ct == "thinking" {
								if t := json_obj_str(io, "thinking", json_obj_str(io, "text", "")); len(t) > 0 {
									ev.thinking_text = strings.clone(t, allocator)
								}
							}
						}
						if len(sb.buf) > 0 {
							ev.text_delta = strings.clone(strings.to_string(sb), allocator)
							return true
						}
					}
				}
			}
		}
		if txt := json_obj_str(obj, "text", json_obj_str(obj, "delta", json_obj_str(obj, "content", ""))); len(txt) > 0 {
			ev.text_delta = strings.clone(txt, allocator)
			return true
		}
		return len(ev.thinking_text) > 0

	case "text", "content_delta", "message_delta":
		if txt := json_obj_str(obj, "data", json_obj_str(obj, "text", json_obj_str(obj, "delta", json_obj_str(obj, "content", "")))); len(txt) > 0 {
			ev.text_delta = strings.clone(txt, allocator)
			return true
		}
		return false

	case "tool_call_update":
		return acp_stream_tool(obj, ev, allocator)

	case "tool_call":
		if len(json_obj_str(obj, "toolCallId", "")) > 0 do return acp_stream_tool(obj, ev, allocator)
		call_id := json_obj_str(obj, "call_id", json_obj_str(obj, "id", ""))
		if len(call_id) == 0 do call_id = "grok-tool"
		label := ""
		kind := Step_Kind.Other
		cmd := ""
		fpath := ""
		out_text := ""
		failed := false

		if tcv, has_tc := obj["tool_call"]; has_tc {
			if tco, is_o := tcv.(json.Object); is_o {
				for k, v in tco {
					inner, is_io := v.(json.Object)
					if !is_io do continue
					args, _ := inner["args"].(json.Object)
					src := args != nil ? args : inner
					fp := json_obj_str(src, "path", json_obj_str(src, "file_path", json_obj_str(src, "target_file", "")))
					if len(fp) > 0 do fpath = fp
					switch k {
					case "readToolCall":
						kind = .Read
						label = len(fp) > 0 ? fmt.tprintf("Read %s", grok_short_path(fp)) : "Read file"
					case "editToolCall", "writeToolCall":
						kind = .Edit
						verb := k == "writeToolCall" ? "Wrote" : "Edited"
						label = len(fp) > 0 ? fmt.tprintf("%s %s", verb, grok_short_path(fp)) : fmt.tprintf("%s file", verb)
					case "shellToolCall", "bashToolCall", "execToolCall":
						kind = .Command
						cmd = json_obj_str(src, "command", json_obj_str(src, "cmd", ""))
						label = len(cmd) > 0 ? fmt.tprintf("Run %s", clip_step_text(cmd, 66)) : "Run command"
					case "grepToolCall", "searchToolCall", "globToolCall":
						kind = .Search
						pat := json_obj_str(src, "pattern", json_obj_str(src, "query", ""))
						label = len(pat) > 0 ? fmt.tprintf("Search %s", clip_step_text(pat, 50)) : "Search codebase"
					case "deleteToolCall":
						kind = .Edit
						label = len(fp) > 0 ? fmt.tprintf("Deleted %s", grok_short_path(fp)) : "Deleted file"
					case:
						label = fmt.tprintf("Using %s", strings.trim_suffix(k, "ToolCall"))
					}
					if rv, has_r := inner["result"]; has_r {
						if ro, is_ro := rv.(json.Object); is_ro {
							if _, has_err := ro["error"]; has_err do failed = true
							if sv, has_s := ro["success"]; has_s {
								if so, is_so := sv.(json.Object); is_so {
									out_text = json_obj_str(so, "stdout", json_obj_str(so, "content", ""))
								}
							}
						}
					}
					break
				}
			}
		}
		if len(label) == 0 {
			name := json_obj_str(obj, "name", json_obj_str(obj, "tool", ""))
			label = len(name) > 0 ? fmt.tprintf("Using %s", name) : "Used a tool"
		}
		status := Step_Status.Running
		if sub == "completed" || sub == "done" {
			status = failed ? .Failed : .Done
		}
		ev.has_tool_use = true
		ev.tool_use_count = 1
		tdet := Tool_Detail{
			tool_id   = strings.clone(call_id, allocator),
			kind      = kind,
			status    = status,
			command   = strings.clone(cmd, allocator),
			file_path = strings.clone(fpath, allocator),
			output    = strings.clone(out_text, allocator),
		}
		ev.tool_uses[0] = Stream_Tool_Use{
			id         = strings.clone(call_id, allocator),
			label      = strings.clone(failed ? fmt.tprintf("Failed: %s", label) : label, allocator),
			meta       = {kind = kind, status = status},
			detail     = tdet,
			has_detail = tool_detail_has_body(tdet),
		}
		if sub == "completed" && (len(out_text) > 0 || failed) {
			ev.tool_result_count = 1
			ev.tool_results[0] = Stream_Tool_Result{
				tool_id  = strings.clone(call_id, allocator),
				output   = strings.clone(out_text, allocator),
				is_error = failed,
			}
		}
		return true

	case "end": // `grok`: the reply was all in the "text" lines
		ev.is_done = true
		return true

	case "result":
		ev.is_done = true
		ev.duration_ms = json_obj_i64(obj, "duration_ms", 0)
		if json_obj_bool(obj, "is_error", false) || sub == "error" {
			err_s := json_obj_str(obj, "error", json_obj_str(obj, "result", "Grok Build returned an error"))
			ev.error_text = strings.clone(err_s, allocator)
		} else if res_s := json_obj_str(obj, "result", ""); len(res_s) > 0 {
			ev.final_result_text = strings.clone(res_s, allocator)
		}
		return true

	case "error":
		msg := json_obj_str(obj, "message", "")
		if len(msg) == 0 {
			if eo, ok := obj["error"].(json.Object); ok do msg = json_obj_str(eo, "message", "")
		}
		if len(msg) == 0 do msg = "Grok Build returned an error"
		ev.error_text = strings.clone(msg, allocator)
		return true
	}
	return len(ev.session_id) > 0
}

// `grok` and `cursor-agent` stream thinking a few letters at a time. turn_stream.odin shows it as one
// row while it comes; at the first line that is something else, the whole thought is that row's text.
grok_stream_thought :: proc(job: ^Daemon_Job, ev: ^Stream_Event) {
	t := &job.typing
	if t.kind != .Thinking || len(t.buf) == 0 || len(ev.thinking_delta) > 0 || len(ev.thinking_text) > 0 do return
	if len(ev.text_delta) == 0 && !ev.has_tool_use && !ev.is_done && len(ev.error_text) == 0 do return
	ev.thinking_text = strings.clone(strings.trim_space(string(t.buf[:])), context.temp_allocator)
	clear(&t.buf)
	t.sent_n = 0
}

// ── Model & reasoning discovery (background probe, zero hardcoded models) ───

@(private = "file")
grok_collapse_effort_variants :: proc(out: ^[dynamic]Model_Entry, start: int, allocator := context.allocator) {
	// Collapse bracketed (`model[effort=high]`) or suffixed (`model-high`) variants onto one listed
	// base entry per model while keeping every variant unlisted for ID lookup and variant launch.
	for i in start ..< len(out) {
		base := grok_model_effort_base(out[i].id)
		already := false
		for j in start ..< len(out) {
			if out[j].listed && grok_model_effort_base(out[j].id) == base {
				already = true
				break
			}
		}
		if already do continue
		// Prefer the exact bare base ID if present, else `-high` / `[effort=high]`, else first.
		pick := i
		for j in i ..< len(out) {
			if grok_model_effort_base(out[j].id) != base do continue
			if out[j].id == base {
				pick = j
				break
			}
			if eff, ok := grok_model_effort_suffix(out[j].id); ok && eff == .High do pick = j
		}
		out[pick].listed = true
		pe := &out[pick]
		for j in start ..< len(out) {
			if grok_model_effort_base(out[j].id) != base do continue
			pe.efforts |= out[j].efforts
			if eff, ok := grok_model_effort_suffix(out[j].id); ok {
				pe.efforts += {eff}
			}
		}
		if pe.id != base {
			if eff, ok := grok_model_effort_suffix(pe.id); ok {
				pe.default_effort = eff
			}
			if card(pe.efforts) < 2 {
				pe.efforts = {}
				pe.default_effort = .Default
			}
		}
	}
	// Listed models first, preserving discovery order.
	reordered := make([dynamic]Model_Entry, 0, len(out) - start, context.temp_allocator)
	for e in out[start:] do if e.listed do append(&reordered, e)
	for e in out[start:] do if !e.listed do append(&reordered, e)
	copy(out[start:], reordered[:])
}

// Parses ACP `session/new` output from `grok agent stdio` or `cursor-agent acp` into Model_Entries.
models_parse_grok_acp_output :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	start := len(out)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if !strings.has_prefix(t, "{") || (!strings.contains(t, `"configOptions"`) && !strings.contains(t, `"availableModels"`)) do continue
		val, jerr := json.parse_string(t, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, is_o := val.(json.Object)
		if !is_o do continue
		res, has_r := root["result"].(json.Object)
		if !has_r do continue
		mc := acp_model_choice(res, context.temp_allocator)
		if len(mc.models) == 0 do continue
		ec := acp_effort_choice(res)
		def_eff, _ := effort_parse(ec.current)
		for m in mc.models {
			if len(m.id) == 0 do continue
			disp := len(m.name) > 0 ? m.name : m.id
			eff := m.efforts | ec.efforts
			append(out, Model_Entry{
				id             = strings.clone(m.id, allocator),
				label          = strings.clone(disp, allocator),
				short          = strings.clone(disp, allocator),
				provider       = .Grok,
				listed         = false,
				efforts        = eff,
				default_effort = def_eff,
			})
		}
		break
	}
	if len(out) == start do return false
	grok_collapse_effort_variants(out, start, allocator)
	return true
}

// `grok models` still lists "default" then, and ends with 0.
models_grok_signed_out :: proc(text: string) -> bool {
	return strings.contains(text, "You are not authenticated")
}

// Model IDs are lower case, without spaces: "grok-4.7", "auto", "claude-opus-5[effort=high]".
// Words the CLI prints around its list ("You are logged in …") are not.
grok_model_id_ok :: proc(id: string) -> bool {
	if len(id) == 0 do return false
	for c in transmute([]u8)id {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '/', '@', '[', ']', '=', ',':
		case ':': if id[len(id) - 1] == ':' do return false
		case: return false
		}
	}
	return true
}

// Parses `cursor-agent --list-models` or `grok models` text (or OpenAI `/v1/models` JSON).
models_parse_grok_models_text :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 do return false
	// JSON format: OpenAI `{"data":[{"id":"grok-4.7"}]}` or Cursor API `{"items":[{"id":...,"displayName":...}]}`.
	if strings.has_prefix(trimmed, "{") {
		return models_parse_cursor_api_models(trimmed, out, allocator)
	}
	start := len(out)
	rest := text
	// `grok models` says who is signed in and what the default is before the list.
	if at := strings.index(strings.to_lower(text, context.temp_allocator), "available models"); at >= 0 do rest = text[at:]
	for raw in strings.split_lines_iterator(&rest) {
		// Strip ANSI escapes if present.
		line := strings.trim_space(raw)
		if len(line) == 0 do continue
		low := strings.to_lower(line, context.temp_allocator)
		if strings.has_prefix(low, "available models") || strings.has_prefix(low, "models:") ||
		   strings.has_prefix(low, "tip:") || strings.has_prefix(low, "loading") ||
		   strings.has_prefix(low, "error") || strings.has_prefix(low, "press any key") {
			continue
		}
		if strings.has_prefix(line, "- ") do line = strings.trim_space(line[2:])
		if strings.has_prefix(line, "* ") do line = strings.trim_space(line[2:])
		if len(line) == 0 do continue

		// Extract optional `[supports effort=high]` or `(default)` hints.
		efforts: Effort_Set
		if bi := strings.index(line, "[supports "); bi >= 0 {
			if bj := strings.index_byte(line[bi:], ']'); bj > 0 {
				hint := line[bi + len("[supports "):bi + bj]
				for tok in strings.split(hint, ",", context.temp_allocator) {
					t := strings.trim_space(tok)
					if strings.has_prefix(t, "effort=") || strings.has_prefix(t, "reasoning=") {
						eq := strings.index_byte(t, '=')
						if e, ok := effort_parse(t[eq + 1:]); ok do efforts += {e}
					}
				}
				line = strings.trim_space(line[:bi])
			}
		}

		// Split `id - Display Name` or `id\tDisplay Name` or bare `id (default)`. Anything else is a sentence.
		id := ""
		name := ""
		if sep := strings.index(line, " - "); sep > 0 {
			id = strings.trim_space(line[:sep])
			name = strings.trim_space(line[sep + 3:])
		} else if tab := strings.index_byte(line, '\t'); tab > 0 {
			id = strings.trim_space(line[:tab])
			name = strings.trim_space(line[tab + 1:])
		} else if sp := strings.index_byte(line, ' '); sp > 0 {
			id = strings.trim_space(line[:sp])
			rest_s := strings.trim_space(line[sp + 1:])
			if !strings.has_prefix(rest_s, "(") do continue
		} else {
			id = line
		}
		if !grok_model_id_ok(id) || id == "default" do continue // Diri has its own row for the default
		if strings.has_suffix(name, "(default)") {
			name = strings.trim_space(strings.trim_suffix(name, "(default)"))
		}
		if strings.has_suffix(name, "(current)") {
			name = strings.trim_space(strings.trim_suffix(name, "(current)"))
		}
		if len(name) == 0 do name = id
		append(out, Model_Entry{
			id       = strings.clone(id, allocator),
			label    = strings.clone(name, allocator),
			short    = strings.clone(name, allocator),
			provider = .Grok,
			listed   = false,
			efforts  = efforts,
		})
	}
	if len(out) == start do return false
	grok_collapse_effort_variants(out, start, allocator)
	return true
}

// Parses Cursor / Grok Build `/v1/models` JSON (`items[]` or OpenAI `data[]`).
models_parse_cursor_api_models :: proc(text: string, out: ^[dynamic]Model_Entry, allocator := context.allocator) -> bool {
	val, jerr := json.parse_string(text, allocator = context.temp_allocator)
	if jerr != .None do return false
	root, is_o := val.(json.Object)
	if !is_o do return false
	arr: json.Array
	if iv, has_i := root["items"]; has_i {
		arr, _ = iv.(json.Array)
	} else if dv, has_d := root["data"]; has_d {
		arr, _ = dv.(json.Array)
	} else if mv, has_m := root["models"]; has_m {
		arr, _ = mv.(json.Array)
	}
	if len(arr) == 0 do return false
	start := len(out)
	for item in arr {
		m, is_m := item.(json.Object)
		if !is_m do continue
		id := strings.trim_space(json_obj_str(m, "id", json_obj_str(m, "name", "")))
		if len(id) == 0 do continue
		disp := strings.trim_space(json_obj_str(m, "displayName", json_obj_str(m, "name", id)))
		if len(disp) == 0 do disp = id
		efforts: Effort_Set
		if json_obj_bool(m, "supportsThinking", false) {
			efforts += {.Low, .Medium, .High}
		}
		if pv, has_p := m["parameters"]; has_p {
			if parr, is_pa := pv.(json.Array); is_pa {
				for pitem in parr {
					po, is_po := pitem.(json.Object)
					if !is_po do continue
					pid := strings.to_lower(json_obj_str(po, "id", ""), context.temp_allocator)
					if pid != "effort" && pid != "reasoning" && pid != "thought_level" do continue
					if vv, has_v := po["values"]; has_v {
						if varr, is_va := vv.(json.Array); is_va {
							for vi in varr {
								vo, is_vo := vi.(json.Object)
								if !is_vo do continue
								if e, ok := effort_parse(json_obj_str(vo, "value", "")); ok do efforts += {e}
							}
						}
					}
				}
			}
		}
		if vv, has_v := m["variants"]; has_v {
			if varr, is_va := vv.(json.Array); is_va {
				for vi in varr {
					vo, is_vo := vi.(json.Object)
					if !is_vo do continue
					if pv, has_p := vo["params"]; has_p {
						if parr, is_pa := pv.(json.Array); is_pa {
							for pi in parr {
								po, is_po := pi.(json.Object)
								if !is_po do continue
								pid := strings.to_lower(json_obj_str(po, "id", ""), context.temp_allocator)
								if pid == "effort" || pid == "reasoning" {
									if e, ok := effort_parse(json_obj_str(po, "value", "")); ok do efforts += {e}
								}
							}
						}
					}
				}
			}
		}
		append(out, Model_Entry{
			id       = strings.clone(id, allocator),
			label    = strings.clone(disp, allocator),
			short    = strings.clone(disp, allocator),
			provider = .Grok,
			listed   = false,
			efforts  = efforts,
		})
	}
	if len(out) == start do return false
	grok_collapse_effort_variants(out, start, allocator)
	return true
}

// Background model probe for Grok Build (`model_catalog.odin`).
models_probe_grok :: proc(out: ^[dynamic]Model_Entry, id := "") -> Model_Provider_Status {
	run, known := login_run_for(id)
	if !known do return .Failed
	cli := grok_find_cli(wait_shell = true)
	if len(cli.path) == 0 {
		// Even without a CLI binary, CURSOR_API_KEY or ~/.cursor/sdk/auth.json can still list models.
		if api_key := grok_cursor_api_key(os.get_env("HOME", context.temp_allocator)); len(api_key) > 0 {
			if grok_probe_cursor_api_models(api_key, out) do return .Ok
		}
		return .Unavailable
	}

	// 1. Prefer ACP initialize + session/new: returns both the live model list and effort options.
	//    `grok` refuses a cwd that isn't absolute.
	cwd := strings.builder_make(context.temp_allocator)
	json_write_str(&cwd, diri_ensure_data_dir())
	acp_req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false},"clientInfo":{"name":"diri","title":"Diri","version":"dev"}}}` + "\n" +
		`{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":`
	acp_req = strings.concatenate({acp_req, strings.to_string(cwd), `,"mcpServers":[]}}`, "\n"}, context.temp_allocator)
	acp_argv: []string
	if cli.flavor == .Cursor_Legacy {
		acp_argv = {cli.path, "acp"}
	} else {
		acp_argv = {cli.path, "--no-auto-update", "agent", "--no-leader", "stdio"}
	}
	if text, ok := limits_run_cli(acp_argv, login_run_env(cli_probe_env(filepath.dir(cli.path), wait_shell = true), run), acp_req, `"id":2`, false, 10_000); ok {
		if models_parse_grok_acp_output(text, out, context.temp_allocator) do return .Ok
	}

	// 2. Fallback: CLI list-models subcommand (`grok models` / `cursor-agent --list-models`).
	list_argv := cli.flavor == .Cursor_Legacy ? []string{cli.path, "--list-models"} : []string{cli.path, "--no-auto-update", "models"}
	if text, ok := models_run_capture(list_argv, "", diri_ensure_data_dir(), filepath.dir(cli.path), 10 * time.Second, run); ok {
		if models_grok_signed_out(text) do return .Signed_Out
		if models_parse_grok_models_text(text, out, context.temp_allocator) do return .Ok
	}

	// 3. Fallback: Cursor catalog API when an API key is configured.
	if api_key := grok_cursor_api_key(os.get_env("HOME", context.temp_allocator)); len(api_key) > 0 {
		if grok_probe_cursor_api_models(api_key, out) do return .Ok
	}

	return .Empty
}

@(private = "file")
grok_probe_cursor_api_models :: proc(api_key: string, out: ^[dynamic]Model_Entry) -> bool {
	when ODIN_TEST do return false
	base := strings.trim_right(strings.trim_space(os.get_env("CURSOR_BACKEND_URL", context.temp_allocator)), "/")
	if len(base) == 0 do base = "https://api.cursor.com"
	url := fmt.tprintf("%s/v1/models", base)
	hdr := fmt.tprintf("Authorization: Bearer %s", api_key)
	text, code, ok := run_capture_timed(
		{"/usr/bin/curl", "-fsSL", "--max-time", "8", "-H", hdr, url},
		"", diri_ensure_data_dir(), nil, 10 * time.Second,
	)
	if !ok || code != 0 || len(text) == 0 do return false
	return models_parse_cursor_api_models(text, out, context.temp_allocator)
}
