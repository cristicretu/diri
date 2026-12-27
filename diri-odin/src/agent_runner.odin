package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

Stream_Tool_Use :: struct {
	id:         string,
	label:      string,
	meta:       Step_Meta,   // its kind/status (work_log.odin); Unknown = read from the label
	detail:     Tool_Detail, // structured args/path/diff/output (tool_details.odin)
	has_detail: bool,
}

Stream_Tool_Result :: struct {
	tool_id:   string,
	output:    string,
	truncated: bool,
	is_error:  bool,
	exit_code: i32,
	has_exit:  bool,
	images:    [dynamic]string, // tool-returned screenshots / images
}

Stream_Event :: struct {
	session_id:         string,
	text_delta:         string,
	fallback_full_text: string,
	final_result_text:  string,
	step_label:         string,
	step_meta:          Step_Meta, // step_label's kind; Unknown = read from the label
	thinking_text:      string,    // full reasoning / extended thinking text when emitted
	thinking_delta:     string,    // a piece of it as it streams (turn_stream.odin)
	input_delta:        string,    // a piece of a tool call's JSON as it is typed (turn_stream.odin)
	block_start:        int,       // content block opened by this line, from 1; 0 = none
	input_tool:         string,    // and its tool name
	retry_ms:           i64,       // the CLI lost the connection and tries again after this long
	tool_uses:          [8]Stream_Tool_Use,
	tool_use_count:     int,
	tool_results:       [8]Stream_Tool_Result,
	tool_result_count:  int,
	has_tool_use:       bool,
	duration_ms:        i64,
	error_text:         string,
	new_block:          bool,
	is_done:            bool,
	subagent_only:      bool,   // frames of a subagent (subagents.odin): never main-thread text
	subagent_result:    string, // a subagent result record for the daemon to apply
}

attachment_is_image :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".png") ||
		strings.has_suffix(low, ".jpg") ||
		strings.has_suffix(low, ".jpeg") ||
		strings.has_suffix(low, ".webp") ||
		strings.has_suffix(low, ".gif") ||
		strings.has_suffix(low, ".bmp") ||
		strings.has_suffix(low, ".heic")
}

attachment_is_video :: proc(path: string) -> bool {
	low := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(low, ".mp4") ||
		strings.has_suffix(low, ".mov") ||
		strings.has_suffix(low, ".m4v") ||
		strings.has_suffix(low, ".webm") ||
		strings.has_suffix(low, ".mkv")
}

short_rel_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	if len(p) == 0 do return ""
	// Keep last 2 path components (e.g. "components/Sidebar.tsx")
	last := strings.last_index_byte(p, '/')
	if last < 0 do return p
	prev := strings.last_index_byte(p[:last], '/')
	if prev >= 0 && prev + 1 < len(p) {
		return p[prev + 1:]
	}
	return p[last + 1:]
}

clip_step_text :: proc(s: string, max_len: int) -> string {
	tr := strings.trim_space(s)
	if nl := strings.index_byte(tr, '\n'); nl >= 0 {
		tr = strings.trim_space(tr[:nl])
	}
	if len(tr) <= max_len do return tr
	k := max_len
	for k > 0 && (tr[k] & 0xC0) == 0x80 do k -= 1
	return tr[:k]
}

// Formats a Claude tool_use into a concise, human-readable Fluid step label.
// Returns "" for internal housekeeping tools (ToolSearch, TaskList, TaskGet).
format_claude_tool_step :: proc(
	name: string,
	input: json.Object,
	has_input: bool,
	allocator := context.temp_allocator,
) -> string {
	if len(name) == 0 do return ""
	switch name {
	case "ToolSearch", "TaskList", "TaskGet", "TaskOutput":
		return ""
	case "Bash":
		if has_input {
			if desc := clip_step_text(json_obj_str(input, "description", ""), 74); len(desc) > 0 {
				return strings.clone(desc, allocator)
			}
			if cmd := clip_step_text(json_obj_str(input, "command", ""), 66); len(cmd) > 0 {
				return fmt.aprintf("Run %s", cmd, allocator = allocator)
			}
		}
		return strings.clone("Run command", allocator)
	case "Read":
		if has_input {
			if fp := short_rel_path(json_obj_str(input, "file_path", "")); len(fp) > 0 {
				return fmt.aprintf("Read %s", fp, allocator = allocator)
			}
		}
		return strings.clone("Read file", allocator)
	case "Edit", "MultiEdit", "NotebookEdit":
		if has_input {
			if fp := short_rel_path(json_obj_str(input, "file_path", "")); len(fp) > 0 {
				return fmt.aprintf("Edited %s", fp, allocator = allocator)
			}
		}
		return strings.clone("Edited file", allocator)
	case "Write":
		if has_input {
			if fp := short_rel_path(json_obj_str(input, "file_path", "")); len(fp) > 0 {
				return fmt.aprintf("Wrote %s", fp, allocator = allocator)
			}
		}
		return strings.clone("Wrote file", allocator)
	case "Grep":
		if has_input {
			pat := clip_step_text(json_obj_str(input, "pattern", ""), 40)
			fp := short_rel_path(json_obj_str(input, "path", ""))
			if len(pat) > 0 && len(fp) > 0 {
				return fmt.aprintf("Search %s in %s", pat, fp, allocator = allocator)
			}
			if len(pat) > 0 {
				return fmt.aprintf("Search %s", pat, allocator = allocator)
			}
		}
		return strings.clone("Search codebase", allocator)
	case "Glob":
		if has_input {
			if pat := clip_step_text(json_obj_str(input, "pattern", ""), 56); len(pat) > 0 {
				return fmt.aprintf("Find %s", pat, allocator = allocator)
			}
		}
		return strings.clone("Find files", allocator)
	case "WebFetch":
		if has_input {
			u := json_obj_str(input, "url", "")
			u = strings.trim_prefix(u, "https://")
			u = strings.trim_prefix(u, "http://")
			if sl := strings.index_byte(u, '/'); sl > 0 do u = u[:sl]
			if len(u) > 0 {
				return fmt.aprintf("Fetch %s", u, allocator = allocator)
			}
		}
		return strings.clone("Fetch web page", allocator)
	case "WebSearch":
		if has_input {
			if q := clip_step_text(json_obj_str(input, "query", ""), 58); len(q) > 0 {
				return fmt.aprintf("Web search: %s", q, allocator = allocator)
			}
		}
		return strings.clone("Web search", allocator)
	case "Agent", "Task":
		if has_input {
			if desc := clip_step_text(json_obj_str(input, "description", ""), 68); len(desc) > 0 {
				return strings.clone(desc, allocator)
			}
		}
		return strings.clone("Subagent task", allocator)
	case "TodoWrite":
		return strings.clone("Updated plan", allocator)
	}

	// MCP tools: "Computer use · open app" (mcp_tool_names.odin)
	if srv, tool, ok := mcp_split_claude_name(name); ok do return mcp_tool_display(srv, tool, allocator)

	return fmt.aprintf("Using %s", name, allocator = allocator)
}

// Formats a JSON object cleanly (compact or indented) for MCP / generic tool detail display.
@(private = "file")
tool_marshal_obj :: proc(obj: json.Object, allocator := context.temp_allocator) -> string {
	if len(obj) == 0 do return ""
	opt := json.Marshal_Options{pretty = true, use_spaces = true, spaces = 2}
	if b, err := json.marshal(obj, opt, allocator); err == nil {
		s := string(b)
		if len(s) > TOOL_DETAIL_MAX_CMD {
			k := TOOL_DETAIL_MAX_CMD
			for k > 0 && (s[k] & 0xC0) == 0x80 do k -= 1
			return s[:k]
		}
		return s
	}
	return ""
}

// Extracts rich structured detail from a Claude tool_use block.
claude_tool_detail :: proc(
	name, id: string,
	input: json.Object,
	has_input: bool,
	meta: Step_Meta,
	allocator := context.temp_allocator,
) -> (d: Tool_Detail, ok: bool) {
	if len(name) == 0 do return {}, false
	d.tool_id = strings.clone(id, allocator)
	d.tool_name = strings.clone(name, allocator)
	d.kind = meta.kind
	d.status = .Running
	d.add = meta.add
	d.del = meta.del
	if !has_input do return d, true
	switch name {
	case "Bash":
		if cmd := json_obj_str(input, "command", ""); len(cmd) > 0 {
			d.command = strings.clone(cmd, allocator)
		}
	case "Read", "NotebookRead":
		if fp := json_obj_str(input, "file_path", ""); len(fp) > 0 {
			d.file_path = strings.clone(fp, allocator)
			if attachment_is_image(fp) {
				d.images = make([dynamic]string, 0, 1, allocator)
				append(&d.images, strings.clone(fp, allocator))
			}
		}
		off := json_obj_int(input, "offset", 0)
		lim := json_obj_int(input, "limit", 0)
		if off > 0 {
			d.line_start = i32(off)
			if lim > 0 do d.line_end = i32(off + lim - 1)
		} else if lim > 0 {
			d.line_start = 1
			d.line_end = i32(lim)
		}
	case "Edit":
		if fp := json_obj_str(input, "file_path", ""); len(fp) > 0 {
			d.file_path = strings.clone(fp, allocator)
		}
		if s := json_obj_str(input, "old_string", ""); len(s) > 0 do d.old_text = strings.clone(s, allocator)
		if s := json_obj_str(input, "new_string", ""); len(s) > 0 do d.new_text = strings.clone(s, allocator)
	case "MultiEdit":
		if fp := json_obj_str(input, "file_path", ""); len(fp) > 0 {
			d.file_path = strings.clone(fp, allocator)
		}
		if ev, has_e := input["edits"].(json.Array); has_e {
			sb := strings.builder_make(allocator)
			for e, ei in ev {
				eo := e.(json.Object) or_continue
				if ei > 0 do strings.write_string(&sb, "@@ edit @@\n")
				for ln in tool_build_diff_lines(json_obj_str(eo, "old_string", ""), json_obj_str(eo, "new_string", ""), "", context.temp_allocator) {
					switch ln.kind {
					case .Context: strings.write_byte(&sb, ' ')
					case .Add:     strings.write_byte(&sb, '+')
					case .Del:     strings.write_byte(&sb, '-')
					case .Hunk:
					}
					strings.write_string(&sb, ln.text)
					strings.write_byte(&sb, '\n')
				}
			}
			d.diff_text = strings.to_string(sb)
		}
	case "Write":
		if fp := json_obj_str(input, "file_path", ""); len(fp) > 0 {
			d.file_path = strings.clone(fp, allocator)
		}
		if s := json_obj_str(input, "content", ""); len(s) > 0 do d.new_text = strings.clone(s, allocator)
	case "Grep":
		if s := json_obj_str(input, "pattern", ""); len(s) > 0 do d.pattern = strings.clone(s, allocator)
		if s := json_obj_str(input, "path", ""); len(s) > 0 do d.file_path = strings.clone(s, allocator)
	case "Glob", "LS":
		if s := json_obj_str(input, "pattern", ""); len(s) > 0 do d.pattern = strings.clone(s, allocator)
		if s := json_obj_str(input, "path", ""); len(s) > 0 do d.file_path = strings.clone(s, allocator)
	case "WebFetch":
		if s := json_obj_str(input, "url", ""); len(s) > 0 do d.url = strings.clone(s, allocator)
		if s := json_obj_str(input, "prompt", ""); len(s) > 0 do d.command = strings.clone(s, allocator)
	case "WebSearch":
		if s := json_obj_str(input, "query", ""); len(s) > 0 do d.pattern = strings.clone(s, allocator)
	case:
		d.command = tool_marshal_obj(input, allocator)
	}
	return d, true
}

@(private = "file")
claude_tool_result_extract :: proc(v: json.Value, allocator := context.temp_allocator) -> (text: string, images: [dynamic]string) {
	#partial switch x in v {
	case json.String:
		return strings.clone(x, allocator), nil
	case json.Array:
		sb := strings.builder_make(allocator)
		for it in x {
			o, is_o := it.(json.Object)
			if !is_o do continue
			ct := json_obj_str(o, "type", "")
			if ct == "text" {
				if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
				strings.write_string(&sb, json_obj_str(o, "text", ""))
			} else if ct == "image" && len(images) < TOOL_DETAIL_MAX_IMAGES {
				if sv, has_s := o["source"]; has_s {
					if so, is_so := sv.(json.Object); is_so && json_obj_str(so, "type", "") == "base64" {
						if p := tool_save_base64_image(json_obj_str(so, "media_type", "image/png"), json_obj_str(so, "data", ""), allocator); len(p) > 0 {
							if images == nil do images = make([dynamic]string, 0, 2, allocator)
							append(&images, p)
						}
					}
				}
			}
		}
		return strings.to_string(sb), images
	}
	return "", nil
}

// Returns the saved native session ID for `provider` on `t`, if any.
thread_provider_sid :: proc(t: ^Store_Thread, provider: Agent_Provider) -> string {
	switch provider {
	case .Claude: return t.claude_sid
	case .Codex:  return t.codex_sid
	case .Gemini: return t.gemini_sid
	case .Grok:
		if len(t.grok_sid) > 0 do return t.grok_sid
		// Seamless continuation for threads created under legacy acp:cursor / acp:grok-build.
		if grok_is_legacy_model_id(t.acp_agent) && len(t.acp_sid) > 0 do return t.acp_sid
		return ""
	case .Acp:    return t.acp_sid
	}
	return ""
}

// The conversation the next turn continues from, and whether it branches off it (thread_branch.odin).
thread_resume_sid :: proc(t: ^Store_Thread, provider: Agent_Provider) -> (sid: string, fork: bool) {
	sid = thread_provider_sid(t, provider)
	if len(sid) > 0 do return sid, false
	if provider == .Codex && len(t.codex_fork_from_sid) > 0 do return t.codex_fork_from_sid, true
	if len(t.fork_from_sid) > 0 {
		if provider == .Claude && (t.last_provider == nil || t.last_provider == .Claude) do return t.fork_from_sid, true
		if provider == .Gemini && t.last_provider == .Gemini do return t.fork_from_sid, true
	}
	return "", false
}

thread_set_provider_sid :: proc(t: ^Store_Thread, provider: Agent_Provider, sid: string) {
	if len(sid) == 0 do return
	switch provider {
	case .Claude:
		if t.claude_sid == sid do return
		delete(t.claude_sid)
		t.claude_sid = strings.clone(sid)
	case .Codex:
		if t.codex_sid == sid do return
		delete(t.codex_sid)
		t.codex_sid = strings.clone(sid)
	case .Gemini:
		if t.gemini_sid == sid do return
		delete(t.gemini_sid)
		t.gemini_sid = strings.clone(sid)
	case .Grok:
		if t.grok_sid == sid do return
		delete(t.grok_sid)
		t.grok_sid = strings.clone(sid)
	case .Acp:
		if t.acp_sid == sid do return
		delete(t.acp_sid)
		t.acp_sid = strings.clone(sid)
	}
}

// The prompt plus a numbered list of attached file paths, so every agent can open them. Store_Message.text
// keeps the clean prompt. Temp-allocated when anything is added.
// `full`: the whole prompt, when `user_prompt` is a cut of it.
prompt_with_attachments :: proc(user_prompt: string, attachments: []string, full := "") -> string {
	if len(attachments) == 0 do return user_prompt
	ab: strings.Builder
	strings.builder_init(&ab, context.temp_allocator)
	if len(user_prompt) > 0 {
		strings.write_string(&ab, user_prompt)
		strings.write_string(&ab, "\n\n")
	}
	// Numbered, so "[Image N]" and "[File N]" in the prompt name entry N. A quote has a number too, which
	// the list skips (inline_images.odin).
	quotes := inline_quote_mask(len(full) > 0 ? full : user_prompt)
	strings.write_string(&ab, "[Attached files]\n")
	for p, i in attachments {
		if len(p) == 0 do continue
		if attachment_is_office(p) {
			if sidecar, ok := office_text_ensure_sidecar(p, context.temp_allocator); ok {
				fmt.sbprintf(&ab, "%d. %s (text extracted to: %s)\n", inline_att_num(i, quotes), p, sidecar)
				continue
			}
		}
		fmt.sbprintf(&ab, "%d. %s\n", inline_att_num(i, quotes), p)
	}
	base := strings.trim_right(strings.to_string(ab), "\n")
	// Optionally append bounded, compacted Accessibility element-tree context for captured
	// window screenshots carrying `<image.png>.ax.json` sidecars (window_ax.odin).
	ax_sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&ax_sb, base)
	window_ax_append_attachments(&ax_sb, attachments)
	return strings.to_string(ax_sb)
	}

HANDOFF_BYTES      :: 24_000 // of conversation in one handoff
HANDOFF_NEW_BYTES  :: 8_000  // of one message, for the last few
HANDOFF_OLD_BYTES  :: 1_500  // of one message before those
HANDOFF_NEW_COUNT  :: 4

// The conversation from message `from` on. When it doesn't fit, the newest messages win and the
// text says how many are missing; a long message keeps its start and its end.
handoff_write_turns :: proc(sb: ^strings.Builder, t: ^Store_Thread, from: int, upto := -1) {
	clip :: proc(s: string, cap: int) -> string {
		if len(s) <= cap do return s
		head := utf8_prefix_len(s, cap * 2 / 3)
		tail := len(s) - cap / 3
		for tail < len(s) && s[tail] & 0xC0 == 0x80 do tail += 1
		return fmt.tprintf("%s\n[…]\n%s", s[:head], s[tail:])
	}
	parts := make([dynamic]string, 0, 32, context.temp_allocator)
	left, newer, skipped := HANDOFF_BYTES, 0, 0
	end := upto >= 0 ? min(upto, len(t.messages)) : len(t.messages)
	for i := end - 1; i >= from; i -= 1 {
		m := &t.messages[i]
		text := strings.trim_space(m.text)
		if len(text) == 0 && len(m.steps) == 0 && len(m.attachments) == 0 do continue
		if left <= 0 {
			skipped += 1
			continue
		}
		one := strings.builder_make(context.temp_allocator)
		role := m.from_user ? "User" : (len(m.model_id) > 0 ? model_spec_by_id(m.model_id).label : "Assistant")
		// The files go after the clip, so a long message never loses them.
		clipped := clip(text, min(left, newer < HANDOFF_NEW_COUNT ? HANDOFF_NEW_BYTES : HANDOFF_OLD_BYTES))
		fmt.sbprintf(&one, "%s: %s\n", role, prompt_with_attachments(clipped, m.attachments[:], text))
		if !m.from_user && len(m.steps) > 0 { // what it did, not only what it said
			strings.write_string(&one, "(It did: ")
			first := max(0, len(m.steps) - 12)
			for st, k in m.steps[first:] {
				if k > 0 do strings.write_string(&one, "; ")
				strings.write_string(&one, st[:utf8_prefix_len(st, 100)])
			}
			strings.write_string(&one, ")\n")
		}
		append(&parts, strings.to_string(one))
		left -= len(strings.to_string(one))
		newer += 1
	}
	if skipped > 0 {
		fmt.sbprintf(sb, "[%d earlier message%s left out.%s]\n", skipped, skipped == 1 ? " is" : "s are", len(t.host) == 0 ? " diri_read_session can show them." : "")
	}
	#reverse for p in parts do strings.write_string(sb, p)
}

// Builds the effective prompt sent to the chosen CLI.
// - Same provider with an active native session ID -> returns raw user_prompt (native --resume!).
// - Switching providers mid-thread (e.g. Claude -> Gemini or Claude -> Codex) ->
//   automatically packages recent turns as a concise portable handoff so the new model continues seamlessly!
build_effective_prompt :: proc(
	t: ^Store_Thread,
	target_provider: Agent_Provider,
	user_prompt: string,
	allocator := context.allocator,
	attachments: []string = nil,
	prior_limit := -1,
) -> string {
	existing_sid, _ := thread_resume_sid(t, target_provider)

	prompt_with_att := prompt_with_attachments(user_prompt, attachments)

	// Count prior messages (exclude the newly appended user prompt & empty assistant placeholder if already pushed)
	prior_count := prior_limit >= 0 ? min(prior_limit, len(t.messages)) : len(t.messages)
	same_provider_resume := len(existing_sid) > 0 && (t.last_provider == nil || t.last_provider == target_provider)
	if prior_count == 0 || same_provider_resume {
		return strings.clone(prompt_with_att, allocator)
	}

	// A model that has been here before only missed what came after its last reply.
	from := 0
	if len(existing_sid) > 0 {
		for i := prior_count - 1; i >= 0; i -= 1 {
			m := &t.messages[i]
			if m.from_user || len(m.model_id) == 0 || model_spec_by_id(m.model_id).provider != target_provider do continue
			from = i + 1
			break
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if len(existing_sid) > 0 {
		strings.write_string(&sb, "[Diri mid-thread sync: another model handled turns since your last reply. Recent conversation context:]\n")
	} else {
		strings.write_string(&sb, "[Diri mid-thread handoff: continuing an existing conversation from another model. Recent context:]\n")
	}
	handoff_write_turns(&sb, t, from, prior_count)
	strings.write_string(&sb, "\nCurrent user message:\n")
	strings.write_string(&sb, prompt_with_att)
	return strings.to_string(sb)
}

// The turn's attachments plus those of earlier messages (and answered questions) that a prompt
// names (or that were attached to previous answers in the session), so the agent is given access
// to every file it is told about. Call before the turn is appended.
handoff_attachments :: proc(t: ^Store_Thread, attachments: []string, prompts: ..string) -> []string {
	out := make([dynamic]string, 0, len(attachments) + 4, context.temp_allocator)
	append(&out, ..attachments)
	add_if_new :: proc(out: ^[dynamic]string, p: string) {
		if len(p) == 0 do return
		for have in out do if have == p do return
		append(out, strings.clone(p, context.temp_allocator))
	}
	for &m in t.messages {
		for p in m.attachments {
			if len(p) == 0 do continue
			for prompt in prompts do if strings.contains(prompt, p) {
				add_if_new(&out, p)
				break
			}
		}
		for &a in m.asked {
			for p in a.attachments {
				add_if_new(&out, p)
			}
		}
	}
	return out[:]
}

@(private = "file")
append_unique_attachment_dirs :: proc(argv: ^[dynamic]cstring, attachments: []string, allocator := context.temp_allocator) {
	if len(attachments) == 0 do return
	seen: [10]string
	seen_n := 0
	add_dir :: proc(argv: ^[dynamic]cstring, dir: string, seen: ^[10]string, seen_n: ^int, allocator := context.temp_allocator) {
		if len(dir) == 0 do return
		for i in 0 ..< seen_n^ {
			if seen[i] == dir do return
		}
		if seen_n^ < len(seen) {
			seen[seen_n^] = dir
			seen_n^ += 1
		}
		append(argv, cstring("--add-dir"))
		append(argv, strings.clone_to_cstring(dir, allocator))
	}
	has_office := false
	for p in attachments {
		if attachment_is_office(p) do has_office = true
		norm := strings.trim_right(p, "/\\")
		sl := max(strings.last_index_byte(norm, '/'), strings.last_index_byte(norm, '\\'))
		if sl <= 0 do continue
		add_dir(argv, norm[:sl], &seen, &seen_n, allocator)
	}
	if has_office {
		add_dir(argv, office_text_cache_dir(context.temp_allocator), &seen, &seen_n, allocator)
	}
}

// Claude Code tools that cannot work in an Odin chat, where the process ends with the turn:
// - wakeups and cron jobs live in the process, so "Scheduled" was said and nothing ever ran
//   (diri_schedule_agent does this and survives the session);
// - ReportFindings hands review findings to a host that draws them and tells the model not to write
//   them down; Odin doesn't draw them, so the reader saw nothing.
// Terminals keep them all. They also cost about 1,900 tokens on every request.
CLAUDE_CHAT_NO_TOOLS :: "ScheduleWakeup,CronCreate,CronDelete,CronList,ReportFindings"

// Builds direct argv for execvp (ZERO shell string interpolation!).
// Returned cstrings and backing strings are allocated in `allocator` (typically temp_allocator).
build_provider_argv :: proc(
	spec: Model_Spec,
	sid: string,
	prompt: string,
	allocator := context.temp_allocator,
	attachments: []string = nil,
	extra_args: []string = nil,
	stdin_prompt: bool = false, // Claude: prompt goes in on stdin as stream-json (ask_user.odin)
	perm: Perm_Mode = .Unset, // permission mode flags (approvals.odin); Unset = PERM_MODE_DEFAULT, never the CLI's ask-first default
	code_mode := false, // Claude Code Mode (code_mode.odin)
	cl := Claude_Launch{}, // Claude's style, sandbox and newer flags (claude_cli.odin)
	fork := false, // Claude: branch off `sid` into a conversation of its own (thread_branch.odin)
) -> [dynamic]cstring {
	argv := make([dynamic]cstring, 0, 24, allocator)
	switch spec.provider {
	case .Claude:
		// Uses logged-in Claude subscription (never pass --bare, which disables subscription OAuth!)
		append(&argv, cstring("claude"))
		append(&argv, cstring("-p"))
		append(&argv, cstring("--output-format"))
		append(&argv, cstring("stream-json"))
		append(&argv, cstring("--verbose"))
		append(&argv, cstring("--include-partial-messages"))
		if len(spec.id) > 0 && !model_is_cli_default(spec.id) {
			append(&argv, cstring("--model"))
			append(&argv, strings.clone_to_cstring(spec.id, allocator))
		}
		if spec.effort != .Default {
			append(&argv, cstring("--effort"))
			append(&argv, strings.clone_to_cstring(effort_wire(spec.effort), allocator))
		}
		auto_compact_append_args(&argv, cl.auto_compact, extra_args, allocator)
		if len(sid) > 0 {
			append(&argv, cstring("--resume"))
			append(&argv, strings.clone_to_cstring(sid, allocator))
			if fork do append(&argv, cstring("--fork-session"))
			if cl.account_switch do append(&argv, cstring("--allow-account-switch"))
		}
		if cl.subagent_text do append(&argv, cstring("--forward-subagent-text"))
		append(&argv, cstring("--disallowedTools"))
		append(&argv, cstring(CLAUDE_CHAT_NO_TOOLS))
		append_unique_attachment_dirs(&argv, attachments, allocator)
		launch := cl
		launch.modes = spec.modes // claude_modes.odin
		for ea in claude_settings_args(extra_args, launch, code_mode) {
			if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
		}
		for pa in perm_mode_args(.Claude, perm) do append(&argv, strings.clone_to_cstring(pa, allocator))
		if stdin_prompt {
			// Answers AskUserQuestion / permission prompts over the stdio control protocol.
			append(&argv, cstring("--input-format"))
			append(&argv, cstring("stream-json"))
			append(&argv, cstring("--permission-prompt-tool"))
			append(&argv, cstring("stdio"))
			append(&argv, cstring("--replay-user-messages")) // says when a message was read (live_turns.odin)
		} else {
			append(&argv, cstring("--"))
			append(&argv, strings.clone_to_cstring(prompt, allocator))
		}

	case .Codex:
		append(&argv, cstring("codex"))
		append(&argv, cstring("exec"))
		if len(sid) > 0 {
			append(&argv, cstring("resume"))
			append(&argv, strings.clone_to_cstring(sid, allocator))
			if len(spec.id) > 0 && !model_is_cli_default(spec.id) {
				append(&argv, cstring("-m"))
				append(&argv, strings.clone_to_cstring(spec.id, allocator))
			}
			if spec.effort != .Default {
				append(&argv, cstring("-c"))
				append(&argv, strings.clone_to_cstring(fmt.tprintf("model_reasoning_effort=\"%s\"", effort_wire(spec.effort)), allocator))
			}
			if tier := spec.speed; len(tier) > 0 && tier != SPEED_STANDARD { // codex_modes.odin
				append(&argv, cstring("-c"))
				append(&argv, strings.clone_to_cstring(fmt.tprintf("service_tier=\"%s\"", tier), allocator))
			}
			for ea in extra_args {
				if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
			}
			for p in attachments {
				if attachment_is_image(p) {
					append(&argv, cstring("-i"))
					append(&argv, strings.clone_to_cstring(p, allocator))
				}
			}
			for pa in perm_mode_args(.Codex, perm) do append(&argv, strings.clone_to_cstring(pa, allocator))
			append(&argv, cstring("--skip-git-repo-check"))
			append(&argv, cstring("--json"))
			append(&argv, cstring("--"))
			append(&argv, strings.clone_to_cstring(prompt, allocator))
		} else {
			if len(spec.id) > 0 && !model_is_cli_default(spec.id) {
				append(&argv, cstring("-m"))
				append(&argv, strings.clone_to_cstring(spec.id, allocator))
			}
			if spec.effort != .Default {
				append(&argv, cstring("-c"))
				append(&argv, strings.clone_to_cstring(fmt.tprintf("model_reasoning_effort=\"%s\"", effort_wire(spec.effort)), allocator))
			}
			if tier := spec.speed; len(tier) > 0 && tier != SPEED_STANDARD { // codex_modes.odin
				append(&argv, cstring("-c"))
				append(&argv, strings.clone_to_cstring(fmt.tprintf("service_tier=\"%s\"", tier), allocator))
			}
			for ea in extra_args {
				if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
			}
			for p in attachments {
				if attachment_is_image(p) {
					append(&argv, cstring("-i"))
					append(&argv, strings.clone_to_cstring(p, allocator))
				}
			}
			for pa in perm_mode_args(.Codex, perm) do append(&argv, strings.clone_to_cstring(pa, allocator))
			append(&argv, cstring("--json"))
			append(&argv, cstring("--skip-git-repo-check"))
			append(&argv, cstring("--"))
			append(&argv, strings.clone_to_cstring(prompt, allocator))
		}

	case .Gemini:
		// Uses signed-in `agy` CLI for live Gemini 4 (Neon / Carbon / Hydrogen) with native --resume!
		append(&argv, cstring("agy"))
		append(&argv, cstring("--output-format"))
		append(&argv, cstring("stream-json"))
		if len(spec.id) > 0 && !model_is_cli_default(spec.id) {
			append(&argv, cstring("--model"))
			append(&argv, strings.clone_to_cstring(model_effort_variant_id(spec, spec.effort), allocator))
		}
		if len(sid) > 0 {
			append(&argv, cstring("--resume"))
			append(&argv, strings.clone_to_cstring(sid, allocator))
		}
		append_unique_attachment_dirs(&argv, attachments, allocator)
		for ea in extra_args {
			if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
		}
		for pa in perm_mode_args(.Gemini, perm) do append(&argv, strings.clone_to_cstring(pa, allocator))
		append(&argv, cstring("-p"))
		append(&argv, strings.clone_to_cstring(prompt, allocator))
	case .Grok:
		cli := grok_find_cli(false, allocator)
		flavor := cli.flavor == .Cursor_Legacy ? Grok_Cli_Flavor.Cursor_Legacy : Grok_Cli_Flavor.Unified
		gargv := grok_remote_argv(spec, sid, prompt, extra_args, perm, flavor, allocator)
		for ga in gargv do append(&argv, ga)
	case .Acp:
		acp_append_argv(&argv, spec.id, allocator) // acp_catalog.odin; the prompt goes over JSON-RPC
		for ea in extra_args {
			if len(ea) > 0 do append(&argv, strings.clone_to_cstring(ea, allocator))
		}
	}
	append(&argv, nil)
	return argv
}

// Parses one JSONL line from a provider CLI stream into a normalized Stream_Event.
// All returned strings are cloned into `allocator` (default temp_allocator) so JSON AST can be destroyed immediately.
parse_provider_stream_line :: proc(
	provider: Agent_Provider,
	line: string,
	allocator := context.temp_allocator,
) -> (ev: Stream_Event, ok: bool) {
	trimmed := strings.trim_space(line)
	if len(trimmed) < 2 || trimmed[0] != '{' do return ev, false

	val, err := json.parse(transmute([]u8)trimmed)
	if err != .None do return ev, false
	defer json.destroy_value(val)

	obj, is_obj := val.(json.Object)
	if !is_obj do return ev, false

	typ := json_obj_str(obj, "type", "")

	switch provider {
	case .Claude:
		if sid := json_obj_str(obj, "session_id", ""); len(sid) > 0 {
			ev.session_id = strings.clone(sid, allocator)
		}
		if subagent_route_claude(obj, &ev, allocator) do return ev, true // subagents.odin
		switch typ {
		case "system":
			if json_obj_str(obj, "subtype", "") == "api_retry" do ev.retry_ms = max(1, json_obj_i64(obj, "retry_delay_ms", 1000))
		case "stream_event":
			if inner_v, has_ev := obj["event"]; has_ev {
				if inner, is_io := inner_v.(json.Object); is_io {
					etyp := json_obj_str(inner, "type", "")
					if etyp == "content_block_delta" {
						if dv, has_d := inner["delta"]; has_d {
							if dobj, is_do := dv.(json.Object); is_do {
								dtyp := json_obj_str(dobj, "type", "")
								if dtyp == "text_delta" {
									if txt := json_obj_str(dobj, "text", ""); len(txt) > 0 {
										ev.text_delta = strings.clone(txt, allocator)
									}
								} else if dtyp == "input_json_delta" {
									ev.input_delta = strings.clone(json_obj_str(dobj, "partial_json", ""), allocator)
								} else if dtyp == "thinking_delta" {
									ev.thinking_delta = strings.clone(json_obj_str(dobj, "thinking", ""), allocator)
								}
							}
						}
					} else if etyp == "message_start" {
						ev.new_block = true
					} else if etyp == "content_block_start" {
						ev.new_block = true
						if cbv, has_cb := inner["content_block"]; has_cb {
							if cb, is_cbo := cbv.(json.Object); is_cbo {
								ev.block_start = json_obj_int(inner, "index", 0) + 1
								if json_obj_str(cb, "type", "") == "tool_use" {
									tname := json_obj_str(cb, "name", "")
									ev.input_tool = strings.clone(tname, allocator)
									tid := json_obj_str(cb, "id", "")
									lbl := format_claude_tool_step(tname, nil, false, allocator)
									lbl = subagent_launch_label(tname, tid, nil, false, lbl, allocator)
									if len(lbl) > 0 {
										ev.has_tool_use = true
										ev.step_label = lbl
										ev.tool_uses[0] = Stream_Tool_Use{
											id    = strings.clone(tid, allocator),
											label = lbl,
											meta  = claude_tool_step_meta(tname, nil, false),
										}
										ev.tool_use_count = 1
									}
								}
							}
						}
					}
				}
			}
		case "assistant":
			if mv, has_m := obj["message"]; has_m {
				if mobj, is_mo := mv.(json.Object); is_mo {
					if cv, has_c := mobj["content"]; has_c {
						if carr, is_ca := cv.(json.Array); is_ca {
							sb: strings.Builder
							strings.builder_init(&sb, allocator)
							for item in carr {
								if cobj, is_co := item.(json.Object); is_co {
									ct := json_obj_str(cobj, "type", "")
									if ct == "text" {
										strings.write_string(&sb, json_obj_str(cobj, "text", ""))
									} else if ct == "thinking" {
										if thk := strings.trim_space(json_obj_str(cobj, "thinking", "")); len(thk) > 0 {
											ev.thinking_text = strings.clone(thk, allocator)
										}
									} else if ct == "tool_use" {
										tname := json_obj_str(cobj, "name", "")
										tid := json_obj_str(cobj, "id", "")
										in_obj: json.Object
										has_in := false
										if iv, ok_i := cobj["input"]; ok_i {
											if io, is_io := iv.(json.Object); is_io {
												in_obj = io
												has_in = true
											}
										}
										lbl := format_claude_tool_step(tname, in_obj, has_in, allocator)
										lbl = subagent_launch_label(tname, tid, in_obj, has_in, lbl, allocator)
										if len(lbl) > 0 {
											ev.has_tool_use = true
											if len(ev.step_label) == 0 do ev.step_label = lbl
											if ev.tool_use_count < len(ev.tool_uses) {
												tmeta := claude_tool_step_meta(tname, in_obj, has_in)
												tmeta.status = .Running
												tdet, has_det := claude_tool_detail(tname, tid, in_obj, has_in, tmeta, allocator)
												ev.tool_uses[ev.tool_use_count] = Stream_Tool_Use{
													id         = strings.clone(tid, allocator),
													label      = lbl,
													meta       = tmeta,
													detail     = tdet,
													has_detail = has_det,
												}
												ev.tool_use_count += 1
											}
										}
									}
								}
							}
							if strings.builder_len(sb) > 0 {
								ev.fallback_full_text = strings.to_string(sb)
							}
						}
					}
				}
			}
		case "user":
			if mv, has_m := obj["message"]; has_m {
				if mobj, is_mo := mv.(json.Object); is_mo {
					if cv, has_c := mobj["content"]; has_c {
						if carr, is_ca := cv.(json.Array); is_ca {
							for item in carr {
								cobj, is_co := item.(json.Object)
								if !is_co || json_obj_str(cobj, "type", "") != "tool_result" do continue
								tid := json_obj_str(cobj, "tool_use_id", "")
								if len(tid) == 0 || ev.tool_result_count >= len(ev.tool_results) do continue
								raw_out := ""
								res_imgs: [dynamic]string
								if rv, has_r := cobj["content"]; has_r do raw_out, res_imgs = claude_tool_result_extract(rv, allocator)
								cleaned, trunc, ec, has_ec := tool_output_clean(raw_out, allocator)
								is_err := json_obj_bool(cobj, "is_error", false)
								ev.tool_results[ev.tool_result_count] = Stream_Tool_Result{
									tool_id   = strings.clone(tid, allocator),
									output    = cleaned,
									truncated = trunc,
									is_error  = is_err,
									exit_code = ec,
									has_exit  = has_ec,
									images    = res_imgs,
								}
								ev.tool_result_count += 1
							}
						}
					}
				}
			}
		case "result":
			ev.is_done = true
			ev.duration_ms = json_obj_i64(obj, "duration_ms", 0)
			if json_obj_bool(obj, "is_error", false) {
				res := json_obj_str(obj, "result", "Claude returned an error")
				ev.error_text = strings.clone(res, allocator)
			} else if res := json_obj_str(obj, "result", ""); len(res) > 0 {
				ev.fallback_full_text = strings.clone(res, allocator)
				ev.final_result_text = strings.clone(res, allocator)
			}
		}

	case .Codex:
		if tid := json_obj_str(obj, "thread_id", ""); len(tid) > 0 {
			ev.session_id = strings.clone(tid, allocator)
		}
		switch typ {
		case "item.completed":
			if iv, has_i := obj["item"]; has_i {
				if iobj, is_io := iv.(json.Object); is_io {
					it := json_obj_str(iobj, "type", "")
					if it == "agent_message" {
						ev.new_block = true
						if txt := json_obj_str(iobj, "text", ""); len(txt) > 0 {
							ev.text_delta = strings.clone(txt, allocator)
						}
					} else if it == "reasoning" {
						ev.new_block = true
						if txt := json_obj_str(iobj, "text", ""); len(txt) > 0 {
							short := txt
							if len(short) > 72 do short = short[:72]
							ev.step_label = strings.clone(short, allocator)
							ev.step_meta = {kind = .Narration}
						}
					} else if it == "command_execution" {
						raw_cmd := json_obj_str(iobj, "command", "command")
						cmd := clip_step_text(raw_cmd, 64)
						lbl := fmt.aprintf("Run %s", cmd, allocator = allocator)
						raw_out := json_obj_str(iobj, "aggregated_output", "")
						cleaned, trunc, _, _ := tool_output_clean(raw_out, allocator)
						has_ec := "exit_code" in iobj
						ec := i32(json_obj_int(iobj, "exit_code", 0))
						st := Step_Status.Done
						if (has_ec && ec != 0) || json_obj_str(iobj, "status", "") == "failed" do st = .Failed
						ev.has_tool_use = true
						ev.step_label = lbl
						ev.tool_uses[0] = Stream_Tool_Use{
							id    = strings.clone(json_obj_str(iobj, "id", ""), allocator),
							label = lbl,
							meta  = {kind = .Command, status = st, exit_code = ec, has_exit = has_ec},
							detail = Tool_Detail{
								tool_id          = strings.clone(json_obj_str(iobj, "id", ""), allocator),
								tool_name        = strings.clone("Bash", allocator),
								kind             = .Command,
								status           = st,
								command          = strings.clone(raw_cmd, allocator),
								output           = cleaned,
								output_truncated = trunc,
								exit_code        = ec,
								has_exit         = has_ec,
							},
							has_detail = true,
						}
						ev.tool_use_count = 1
					} else if it == "file_change" {
						lbl := strings.clone("Edited files", allocator)
						ev.has_tool_use = true
						ev.step_label = lbl
						ev.tool_uses[0] = Stream_Tool_Use{
							id    = strings.clone(json_obj_str(iobj, "id", ""), allocator),
							label = lbl,
							meta  = {kind = .Edit, status = .Done},
						}
						ev.tool_use_count = 1
					}
				}
			}
		case "turn.completed":
			ev.is_done = true
		case "turn.failed", "error":
			ev.is_done = true
			if errm := json_obj_str(obj, "message", ""); len(errm) > 0 {
				ev.error_text = strings.clone(errm, allocator)
			} else if evv, has_e := obj["error"]; has_e {
				if eobj, is_eo := evv.(json.Object); is_eo {
					ev.error_text = strings.clone(json_obj_str(eobj, "message", "Codex error"), allocator)
				}
			}
		}

	case .Gemini:
		// Supports BOTH `agy --output-format stream-json` (event/step_update/result) AND `gemini -o stream-json`
		if cid := json_obj_str(obj, "conversation_id", ""); len(cid) > 0 {
			ev.session_id = strings.clone(cid, allocator)
		} else if sid := json_obj_str(obj, "session_id", ""); len(sid) > 0 {
			ev.session_id = strings.clone(sid, allocator)
		}

		agy_ev := json_obj_str(obj, "event", "")
		if len(agy_ev) > 0 {
			switch agy_ev {
			case "step_update":
				if sv, has_s := obj["step_update"]; has_s {
					if sobj, is_so := sv.(json.Object); is_so {
						if cid := json_obj_str(sobj, "conversation_id", ""); len(cid) > 0 && len(ev.session_id) == 0 {
							ev.session_id = strings.clone(cid, allocator)
						}
						styp := json_obj_str(sobj, "step_type", "")
						if td := json_obj_str(sobj, "text_delta", ""); len(td) > 0 {
							ev.text_delta = strings.clone(td, allocator)
						} else if styp == "tool" {
							agy_stream_tool_step(&ev, sobj, allocator) // gemini_acp.odin: named, denied or failed
						} else if len(styp) > 0 && styp != "user_input" && styp != "agent_response" {
							ev.new_block = true
							ev.step_label = strings.clone(styp, allocator)
						}
					}
				}
			case "user":
			if mv, has_m := obj["message"]; has_m {
				if mobj, is_mo := mv.(json.Object); is_mo {
					if cv, has_c := mobj["content"]; has_c {
						if carr, is_ca := cv.(json.Array); is_ca {
							for item in carr {
								cobj, is_co := item.(json.Object)
								if !is_co || json_obj_str(cobj, "type", "") != "tool_result" do continue
								tid := json_obj_str(cobj, "tool_use_id", "")
								if len(tid) == 0 || ev.tool_result_count >= len(ev.tool_results) do continue
								raw_out := ""
								res_imgs: [dynamic]string
								if rv, has_r := cobj["content"]; has_r do raw_out, res_imgs = claude_tool_result_extract(rv, allocator)
								cleaned, trunc, ec, has_ec := tool_output_clean(raw_out, allocator)
								is_err := json_obj_bool(cobj, "is_error", false)
								ev.tool_results[ev.tool_result_count] = Stream_Tool_Result{
									tool_id   = strings.clone(tid, allocator),
									output    = cleaned,
									truncated = trunc,
									is_error  = is_err,
									exit_code = ec,
									has_exit  = has_ec,
									images    = res_imgs,
								}
								ev.tool_result_count += 1
							}
						}
					}
				}
			}
		case "result":
				ev.is_done = true
				if rv, has_r := obj["result"]; has_r {
					if robj, is_ro := rv.(json.Object); is_ro {
						if cid := json_obj_str(robj, "conversation_id", ""); len(cid) > 0 && len(ev.session_id) == 0 {
							ev.session_id = strings.clone(cid, allocator)
						}
						status := json_obj_str(robj, "status", "")
						if status != "" && status != "SUCCESS" {
							err_m := json_obj_str(robj, "error", status)
							ev.error_text = strings.clone(err_m, allocator)
						} else if resp := json_obj_str(robj, "response", ""); len(resp) > 0 {
							ev.fallback_full_text = strings.clone(resp, allocator)
							ev.final_result_text = strings.clone(resp, allocator)
						} else if da, has_da := robj["denied_actions"].(json.Array); has_da && len(da) > 0 {
							ev.error_text = tool_denied_line("Gemini", allocator) // no reply after a denial: say so
						}
					}
				}
			case "error":
				ev.is_done = true
				ev.error_text = strings.clone(json_obj_str(obj, "message", "Gemini error"), allocator)
			}
			return ev, true
		}

		switch typ {
		case "message":
			role := json_obj_str(obj, "role", "")
			if role == "assistant" || role == "model" {
				if txt := json_obj_str(obj, "content", ""); len(txt) > 0 {
					if json_obj_bool(obj, "delta", false) {
						ev.text_delta = strings.clone(txt, allocator)
					} else {
						ev.fallback_full_text = strings.clone(txt, allocator)
					}
				}
			}
		case "tool_use":
			tname := json_obj_str(obj, "tool_name", "tool")
			ev.step_label = fmt.aprintf("Using %s", tname, allocator = allocator)
			ev.step_meta = {kind = .Other}
		case "error":
			ev.error_text = strings.clone(json_obj_str(obj, "message", "Gemini error"), allocator)
		case "user":
			if mv, has_m := obj["message"]; has_m {
				if mobj, is_mo := mv.(json.Object); is_mo {
					if cv, has_c := mobj["content"]; has_c {
						if carr, is_ca := cv.(json.Array); is_ca {
							for item in carr {
								cobj, is_co := item.(json.Object)
								if !is_co || json_obj_str(cobj, "type", "") != "tool_result" do continue
								tid := json_obj_str(cobj, "tool_use_id", "")
								if len(tid) == 0 || ev.tool_result_count >= len(ev.tool_results) do continue
								raw_out := ""
								res_imgs: [dynamic]string
								if rv, has_r := cobj["content"]; has_r do raw_out, res_imgs = claude_tool_result_extract(rv, allocator)
								cleaned, trunc, ec, has_ec := tool_output_clean(raw_out, allocator)
								is_err := json_obj_bool(cobj, "is_error", false)
								ev.tool_results[ev.tool_result_count] = Stream_Tool_Result{
									tool_id   = strings.clone(tid, allocator),
									output    = cleaned,
									truncated = trunc,
									is_error  = is_err,
									exit_code = ec,
									has_exit  = has_ec,
									images    = res_imgs,
								}
								ev.tool_result_count += 1
							}
						}
					}
				}
			}
		case "result":
			ev.is_done = true
			if json_obj_str(obj, "status", "") == "error" {
				ev.error_text = strings.clone(json_obj_str(obj, "error", "Gemini failed"), allocator)
			}
		}
	case .Grok:
		if !grok_parse_stream_obj(obj, &ev, allocator) do return ev, false
	case .Acp:
		return ev, false // JSON-RPC, read by acp_driver.odin
	}
	return ev, true
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_provider_stream_parsers :: proc(t: ^testing.T) {
	// Claude init + text_delta + tool_use + result
	ev1, ok1 := parse_provider_stream_line(.Claude, `{"type":"system","subtype":"init","session_id":"cl-123"}`)
	testing.expect(t, ok1, "claude init parsed")
	testing.expect_value(t, ev1.session_id, "cl-123")

	ev2, ok2 := parse_provider_stream_line(.Claude, `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello"}}}`)
	testing.expect(t, ok2, "claude delta parsed")
	testing.expect_value(t, ev2.text_delta, "Hello")

	ev3, ok3 := parse_provider_stream_line(.Claude, `{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"tu-1","name":"Read"}}}`)
	testing.expect(t, ok3, "claude tool parsed")
	testing.expect_value(t, ev3.step_label, "Read file")
	testing.expect(t, ev3.has_tool_use, "has_tool_use set")

	ev3b, ok3b := parse_provider_stream_line(.Claude, `{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu-1","name":"Bash","input":{"description":"Run unit tests","command":"pnpm test"}}]}}`)
	testing.expect(t, ok3b, "claude assistant rich tool parsed")
	testing.expect_value(t, ev3b.tool_use_count, 1)
	testing.expect_value(t, ev3b.tool_uses[0].label, "Run unit tests")

	// Codex thread.started + agent_message
	cx1, cok1 := parse_provider_stream_line(.Codex, `{"type":"thread.started","thread_id":"cx-999"}`)
	testing.expect(t, cok1, "codex init parsed")
	testing.expect_value(t, cx1.session_id, "cx-999")

	cx2, cok2 := parse_provider_stream_line(.Codex, `{"type":"item.completed","item":{"type":"agent_message","text":"Done!"}}`)
	testing.expect(t, cok2, "codex message parsed")
	testing.expect_value(t, cx2.text_delta, "Done!")

	// Gemini (`agy` stream-json) init + step_update delta
	gm1, gok1 := parse_provider_stream_line(.Gemini, `{"event":"init","conversation_id":"gm-777"}`)
	testing.expect(t, gok1, "gemini agy init parsed")
	testing.expect_value(t, gm1.session_id, "gm-777")

	gm2, gok2 := parse_provider_stream_line(.Gemini, `{"event":"step_update","step_update":{"conversation_id":"gm-777","step_type":"agent_response","text_delta":"Hi from Gemini 4 Neon"}}`)
	testing.expect(t, gok2, "gemini agy delta parsed")
	testing.expect_value(t, gm2.text_delta, "Hi from Gemini 4 Neon")
}

@(test)
test_mid_thread_model_switch_handoff :: proc(t: ^testing.T) {
	th := Store_Thread{
		id            = strings.clone("t-1"),
		model_id      = strings.clone("claude-haiku-4-5"),
		last_provider = .Claude,
		claude_sid    = strings.clone("cl-abc"),
	}
	defer store_thread_destroy(&th)
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("What is 2+2?")})
	append(&th.messages, Store_Message{from_user = false, model_id = strings.clone("claude-haiku-4-5"), text = strings.clone("4")})

	// Same provider (Claude Haiku -> Claude Sonnet): uses native --resume, no handoff preamble!
	same_p := build_effective_prompt(&th, .Claude, "Multiply by 3")
	defer delete(same_p)
	testing.expect_value(t, same_p, "Multiply by 3")

	// Cross provider (Claude -> Gemini): packages recent turns for seamless continuation!
	cross_p := build_effective_prompt(&th, .Gemini, "Now explain why")
	defer delete(cross_p)
	testing.expect(t, strings.contains(cross_p, "mid-thread handoff"), "cross-provider prompt includes handoff header")
	testing.expect(t, strings.contains(cross_p, "What is 2+2?"), "cross-provider prompt includes prior user message")
	testing.expect(t, strings.contains(cross_p, "Now explain why"), "cross-provider prompt includes new user message")
}

@(test)
test_handoff_keeps_attachments :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := Store_Thread{id = strings.clone("t-1"), last_provider = .Gemini, gemini_sid = strings.clone("gm")}
	defer store_thread_destroy(&th)
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("why did this happen [Image 1]")})
	append(&th.messages[0].attachments, strings.clone("/tmp/pasted/a.png"))
	append(&th.messages, Store_Message{model_id = strings.clone("gemini-4-neon-high")}) // the turn failed
	append(&th.messages, Store_Message{from_user = true}) // an image and no text
	append(&th.messages[2].attachments, strings.clone("/tmp/other/b.png"))
	append(&th.messages, Store_Message{from_user = true, text = strings.repeat("x", HANDOFF_NEW_BYTES * 2)})
	append(&th.messages[3].attachments, strings.clone("/tmp/pasted/c.png"))

	p := build_effective_prompt(&th, .Claude, "what", context.temp_allocator)
	testing.expect(t, strings.contains(p, "User: why did this happen [Image 1]\n\n[Attached files]\n1. /tmp/pasted/a.png\n"), p)
	testing.expect(t, strings.contains(p, "1. /tmp/other/b.png\n"), "a message that is only an image")
	testing.expect(t, strings.contains(p, "1. /tmp/pasted/c.png\n"), "a clipped message keeps its files")
	testing.expect(t, strings.has_suffix(p, "\nCurrent user message:\nwhat"), "they are not this message's files")

	// Claude and Gemini may open the folders of the files they were told about, each once.
	atts := handoff_attachments(&th, {"/tmp/new/d.png"}, p, "")
	testing.expect_value(t, len(atts), 4)
	testing.expect_value(t, atts[0], "/tmp/new/d.png")
	for argv in ([?][dynamic]cstring{
		build_provider_argv(model_spec_by_id("claude-opus-5-5"), "", p, context.temp_allocator, atts, nil, true),
		gemini_acp_argv(atts, .Auto_Edit),
	}) {
		for dir in ([?]string{"/tmp/new", "/tmp/pasted", "/tmp/other"}) {
			n := 0
			for a, i in argv do if a != nil && string(a) == dir && string(argv[i - 1]) == "--add-dir" do n += 1
			testing.expect_value(t, n, 1)
		}
	}

	// Resuming the same agent's own session adds nothing.
	same := build_effective_prompt(&th, .Gemini, "go on", context.temp_allocator)
	testing.expect_value(t, same, "go on")
	testing.expect_value(t, len(handoff_attachments(&th, nil, same)), 0)
}

@(test)
test_handoff_keeps_the_newest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	th := Store_Thread{id = strings.clone("t-1"), last_provider = .Claude, claude_sid = strings.clone("cl")}
	defer store_thread_destroy(&th)
	long := strings.repeat("é", 4000, context.temp_allocator)
	for i in 0 ..< 60 {
		append(&th.messages, Store_Message{from_user = i % 2 == 0, model_id = strings.clone("claude-haiku-4-5"), text = strings.clone(fmt.tprintf("<%d>%s<end %d>", i, long, i))})
	}
	append(&th.messages[59].steps, strings.clone("Edited src/a.odin"))
	p := build_effective_prompt(&th, .Gemini, "go on", context.temp_allocator)
	testing.expect(t, strings.contains(p, "<59>") && strings.contains(p, "<end 59>") && strings.contains(p, "<58>"), "the last messages, start and end")
	testing.expect(t, strings.contains(p, "Edited src/a.odin"))
	testing.expect(t, !strings.contains(p, "<0>") && strings.contains(p, "earlier messages are left out"))
	testing.expect(t, strings.index(p, "<58>") < strings.index(p, "<59>") && strings.has_suffix(p, "go on"))
	testing.expect(t, len(p) < HANDOFF_BYTES + 2000 && utf8.valid_string(p))

	// Claude comes back: only what Gemini did since.
	th.last_provider = .Gemini
	append(&th.messages, Store_Message{from_user = true, text = strings.clone("to gemini")})
	append(&th.messages, Store_Message{model_id = strings.clone("gemini-4-neon-high"), text = strings.clone("from gemini")})
	b := build_effective_prompt(&th, .Claude, "back", context.temp_allocator)
	testing.expect(t, strings.contains(b, "to gemini") && strings.contains(b, "from gemini") && !strings.contains(b, "<59>"), b)
}
