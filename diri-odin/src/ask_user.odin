package diri

// Questions an agent asks the person mid-turn (Claude canUseTool, Codex async
// request_user_input).
//
// Claude: GUI chats run `claude -p --input-format stream-json --permission-prompt-tool stdio`. The
//   prompt goes in as a stream-json user message on stdin; the CLI asks every permission question as
//     {"type":"control_request","request_id":R,"request":{"subtype":"can_use_tool","tool_name":T,
//      "input":{...},"tool_use_id":U}}
//   and waits for {"type":"control_response","response":{"subtype":"success","request_id":R,
//   "response":{"behavior":"allow","updatedInput":{...}} | {"behavior":"deny","message":...}}}.
//   Without --permission-prompt-tool the CLI drops AskUserQuestion / ExitPlanMode from the tool list
//   (that was the "this session doesn't have the AskUserQuestion tool" reply).
//   - AskUserQuestion: the card waits (no timeout) and answers allow with
//     updatedInput {questions, answers:{question: "label" | "a, b"}}.
//   - ExitPlanMode: deny with a "client captured your plan" message; the plan card shows it.
//   - Any other tool: deny, exactly as print mode did before (Diri has no approval prompts yet).
//   stdin closes on `result`, so the CLI exits as it did in plain print mode.
// Codex: `exec --json` cannot take a synchronous answer ("request_user_input is not supported in
//   exec mode"). The model uses request_user_input_async instead: the tool returns
//   {"accepted":true}, the turn ends, and the answer is the person's next message. exec's JSONL
//   flattens the question into plain agent_message text, so the structured questions are read from
//   the session rollout (~/.codex/sessions/.../rollout-*-<thread>.jsonl, an item_completed
//   AgentMessage with delivery "async" and questions [{title, options:[string]}]). The answer goes
//   back as a normal turn, formatted as "question\nanswer" blocks joined by a blank line.
//
// The pending question lives on Store_Thread.pending_ask (state.json + the state broadcast), and
// each answered question becomes a compact Store_Message.asked row in history.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

Message_Ask_Answer :: struct {
	header:      string,
	question:    string,
	answer:      string,
	attachments: [dynamic]string, // files/images attached to this answer (heap when stored)
	denied:      bool, // a declined tool approval (approvals.odin)
	approval:    bool, // about running a tool, not a question
	step:        int,  // 1 + the step that asked the question; 0 = not known
}

Pending_Ask :: struct {
	id:            string, // Claude control request_id; Codex rollout item id
	provider:      string, // "claude" | "codex"
	tool_use_id:   string,
	msg_idx:       int,    // assistant message that asked
	questions:     [dynamic]Agent_Question,
	questions_raw: string, // Claude only: input.questions JSON, echoed back in updatedInput (not persisted)
}

ASK_MAX_QUESTIONS :: 8
ASK_MAX_OPTIONS   :: 12

ASK_PLAN_DENY_MESSAGE :: "The client captured your proposed plan. Stop here and wait for the user's feedback or implementation request in a later turn."
ASK_DISMISS_MESSAGE   :: "The user dismissed the question without answering."

// ── Data model ───────────────────────────────────────────────────────────────

pending_ask_active :: proc(p: ^Pending_Ask) -> bool {
	return len(p.id) > 0 && len(p.questions) > 0
}

ask_question_destroy :: proc(q: ^Agent_Question) {
	delete(q.header)
	delete(q.question)
	for &o in q.options {
		delete(o.label)
		delete(o.description)
	}
	delete(q.options)
	q^ = {}
}

pending_ask_destroy :: proc(p: ^Pending_Ask) {
	delete(p.id)
	delete(p.provider)
	delete(p.tool_use_id)
	delete(p.questions_raw)
	for &q in p.questions do ask_question_destroy(&q)
	delete(p.questions)
	p^ = {}
}

ask_answer_destroy :: proc(a: ^Message_Ask_Answer) {
	delete(a.header)
	delete(a.question)
	delete(a.answer)
	for p in a.attachments do delete(p)
	delete(a.attachments)
	a^ = {}
}

ask_message_destroy :: proc(m: ^Store_Message) {
	for &a in m.asked do ask_answer_destroy(&a)
	delete(m.asked)
	m.asked = nil
}

// Claude {question, header, options:[{label, description}], multiSelect} or Codex async
// {title, options:[string]}. Empty questions and options are skipped; nothing is invented.
ask_questions_from_json :: proc(arr: json.Array, allocator := context.allocator) -> [dynamic]Agent_Question {
	out := make([dynamic]Agent_Question, 0, min(len(arr), ASK_MAX_QUESTIONS), allocator)
	for qv in arr {
		if len(out) >= ASK_MAX_QUESTIONS do break
		qo, is_o := qv.(json.Object)
		if !is_o do continue
		text := strings.trim_space(json_obj_str(qo, "question", ""))
		if len(text) == 0 do text = strings.trim_space(json_obj_str(qo, "title", ""))
		if len(text) == 0 do continue
		q := Agent_Question{
			header       = strings.clone(strings.trim_space(json_obj_str(qo, "header", "")), allocator),
			question     = strings.clone(text, allocator),
			multi_select = json_obj_bool(qo, "multiSelect", false),
		}
		q.options = make([dynamic]Agent_Question_Option, 0, 4, allocator)
		if ov, has := qo["options"]; has {
			if oarr, is_a := ov.(json.Array); is_a {
				for item in oarr {
					if len(q.options) >= ASK_MAX_OPTIONS do break
					label, desc: string
					#partial switch v in item {
					case json.String:
						label = strings.trim_space(v)
					case json.Object:
						label = strings.trim_space(json_obj_str(v, "label", ""))
						desc = strings.trim_space(json_obj_str(v, "description", ""))
					}
					if len(label) == 0 do continue
					if desc == label do desc = ""
					append(&q.options, Agent_Question_Option{label = strings.clone(label, allocator), description = strings.clone(desc, allocator)})
				}
			}
		}
		append(&out, q)
	}
	return out
}

@(private = "file")
ask_write_questions :: proc(sb: ^strings.Builder, qs: []Agent_Question) {
	strings.write_byte(sb, '[')
	for &q, qi in qs {
		if qi > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"question\":")
		json_write_str(sb, q.question)
		strings.write_string(sb, ",\"header\":")
		json_write_str(sb, q.header)
		if q.multi_select do strings.write_string(sb, ",\"multiSelect\":true")
		strings.write_string(sb, ",\"options\":[")
		for &o, oi in q.options {
			if oi > 0 do strings.write_byte(sb, ',')
			strings.write_string(sb, "{\"label\":")
			json_write_str(sb, o.label)
			if len(o.description) > 0 {
				strings.write_string(sb, ",\"description\":")
				json_write_str(sb, o.description)
			}
			strings.write_byte(sb, '}')
		}
		strings.write_string(sb, "]}")
	}
	strings.write_byte(sb, ']')
}

// state_store.odin hooks: ,"pending_ask":{...} on threads and ,"asked":[...] on messages.
ask_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	p := &t.pending_ask
	if !pending_ask_active(p) do return
	strings.write_string(sb, ",\"pending_ask\":{\"id\":")
	json_write_str(sb, p.id)
	strings.write_string(sb, ",\"provider\":")
	json_write_str(sb, p.provider)
	strings.write_string(sb, ",\"tool_use_id\":")
	json_write_str(sb, p.tool_use_id)
	fmt.sbprintf(sb, ",\"msg_idx\":%d,\"questions\":", p.msg_idx)
	ask_write_questions(sb, p.questions[:])
	strings.write_byte(sb, '}')
}

ask_write_message_json :: proc(sb: ^strings.Builder, m: ^Store_Message) {
	if len(m.asked) == 0 do return
	strings.write_string(sb, ",\"asked\":[")
	for &a, i in m.asked {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"h\":")
		json_write_str(sb, a.header)
		strings.write_string(sb, ",\"q\":")
		json_write_str(sb, a.question)
		strings.write_string(sb, ",\"a\":")
		json_write_str(sb, a.answer)
		if a.denied do strings.write_string(sb, ",\"d\":true")
		if a.approval do strings.write_string(sb, ",\"p\":true")
		if a.step > 0 do fmt.sbprintf(sb, ",\"s\":%d", a.step)
		if len(a.attachments) > 0 {
			strings.write_string(sb, ",\"atts\":[")
			for p, ai in a.attachments {
				if ai > 0 do strings.write_byte(sb, ',')
				json_write_str(sb, p)
			}
			strings.write_byte(sb, ']')
		}
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

// The step that put a question to the person.
ask_step_is :: proc(label: string) -> bool {
	return label == "Using AskUserQuestion" || label == "Using request_user_input" || label == "AskUserQuestion"
}

// Records from before `approval` was kept say it in their answer.
ask_is_approval :: proc(a: ^Message_Ask_Answer) -> bool {
	return a.approval || a.denied || a.step == 0 && (a.answer == "Allowed" || a.answer == "Always allowed here")
}

// Whether `a` is what the person answered to step `key`. An old record belongs to the last question asked.
ask_answers_step :: proc(m: ^Store_Message, a: ^Message_Ask_Answer, key: int) -> bool {
	if ask_is_approval(a) do return false
	if a.step > 0 do return a.step == key + 1
	#reverse for s, i in m.steps do if ask_step_is(s) do return i == key
	return false
}

ask_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	pv, has := tobj["pending_ask"]
	if !has do return
	po, is_o := pv.(json.Object)
	if !is_o do return
	id := json_obj_str(po, "id", "")
	if len(id) == 0 do return
	qv, has_q := po["questions"]
	if !has_q do return
	qarr, is_a := qv.(json.Array)
	if !is_a do return
	qs := ask_questions_from_json(qarr)
	if len(qs) == 0 {
		delete(qs)
		return
	}
	th.pending_ask = Pending_Ask{
		id          = strings.clone(id),
		provider    = strings.clone(json_obj_str(po, "provider", "")),
		tool_use_id = strings.clone(json_obj_str(po, "tool_use_id", "")),
		msg_idx     = json_obj_int(po, "msg_idx", -1),
		questions   = qs,
	}
}

ask_parse_message_json :: proc(mobj: json.Object, msg: ^Store_Message) {
	av, has := mobj["asked"]
	if !has do return
	arr, is_a := av.(json.Array)
	if !is_a do return
	for item in arr {
		o, is_o := item.(json.Object)
		if !is_o do continue
		q := json_obj_str(o, "q", "")
		a := json_obj_str(o, "a", "")
		atts: [dynamic]string
		if atv, has_att := o["atts"]; has_att {
			if aarr, is_aa := atv.(json.Array); is_aa {
				for av_item in aarr {
					if ps, is_s := av_item.(json.String); is_s && len(ps) > 0 {
						append(&atts, strings.clone(ps))
					}
				}
			}
		}
		if len(q) == 0 && len(a) == 0 && len(atts) == 0 {
			delete(atts)
			continue
		}
		append(&msg.asked, Message_Ask_Answer{
			header      = strings.clone(json_obj_str(o, "h", "")),
			question    = strings.clone(q),
			answer      = strings.clone(a),
			attachments = atts,
			denied      = json_obj_bool(o, "d", false),
			approval    = json_obj_bool(o, "p", false),
			step        = max(0, json_obj_int(o, "s", 0)),
		})
	}
}

// ── Claude control protocol (wire encoding) ──────────────────────────────────

Claude_Skill_Target :: struct {
	name:                 string,
	path:                 string,
	user_invocation_only: bool,
}

Claude_Skill_Dispatch :: struct {
	leading_text: string, // full prompt with earlier user-only skills annotated; "" when the skill opens the prompt
	command_text: string, // "/name ..." ready to be the message's final text block
}

@(private = "file")
claude_skill_trailing_punct :: proc(b: u8) -> bool {
	switch b {
	case '*', '~', '.', ',', ';', ':', '!', '?', ')', ']', '}', '"', '\'':
		return true
	}
	return false
}

// Claude Code only natively expands `/skill` when it starts the final text block, and media
// blocks (`image`, `document`) must precede that command block.
// Splits mid-message `/skill` mentions into `leading_text` (before media) + `command_text`
// (last block). Ignores mentions before `mentions_from` (auto-detected after a handoff header
// when `< 0`), mentions inside `[Attached files]`, file paths (`/Users/foo`), and `/goal`
// commands that open the prompt.
plan_claude_skill_dispatch :: proc(
	prompt: string,
	skills: []Claude_Skill_Target,
	mentions_from := -1,
	allocator := context.temp_allocator,
) -> (dispatch: Claude_Skill_Dispatch, ok: bool) {
	if len(prompt) == 0 || len(skills) == 0 do return {}, false

	from := mentions_from
	if from < 0 {
		from = 0
		HANDOFF_MARKER :: "\nCurrent user message:\n"
		if idx := strings.index(prompt, HANDOFF_MARKER); idx >= 0 {
			from = idx + len(HANDOFF_MARKER)
		}
	}
	if from >= len(prompt) do return {}, false

	// Claude runs `/goal` only when it opens the prompt; keep it as a single block.
	user_slice := strings.trim_left_space(prompt[from:])
	if strings.has_prefix(user_slice, "/goal") &&
	   (len(user_slice) == 5 || user_slice[5] <= ' ') {
		return {}, false
	}

	// Never treat paths inside the appended `[Attached files]` list as skill mentions.
	scan_end := len(prompt)
	if att_idx := strings.index(prompt[from:], "\n\n[Attached files]\n"); att_idx >= 0 {
		scan_end = from + att_idx
	} else if strings.has_prefix(prompt[from:], "[Attached files]\n") {
		scan_end = from
	}

	Match :: struct {
		skill: Claude_Skill_Target,
		start: int,
		end:   int,
	}
	matches := make([dynamic]Match, 0, 4, context.temp_allocator)
	for i := from; i < scan_end; i += 1 {
		if prompt[i] != '/' do continue
		if i > from && prompt[i - 1] > ' ' do continue
		end := i + 1
		for end < scan_end && cmd_name_byte(prompt[end]) do end += 1
		// Trim trailing punctuation (e.g. `/review.` or `/review,`) that cmd_name_byte allows (`.` / `:`).
		for end > i + 1 && (prompt[end - 1] == '.' || prompt[end - 1] == ':') do end -= 1
		if end == i + 1 do continue
		// Reject file paths (`/Users/foo`) or mid-word tokens; require EOF, whitespace, or trailing punctuation followed by whitespace/EOF.
		if end < scan_end && prompt[end] > ' ' {
			p := end
			for p < scan_end && claude_skill_trailing_punct(prompt[p]) do p += 1
			if p == end || (p < scan_end && prompt[p] > ' ') {
				i = end - 1
				continue
			}
		}
		name := prompt[i + 1:end]
		for sk in skills {
			if sk.name == name {
				append(&matches, Match{skill = sk, start = i, end = end})
				break
			}
		}
		i = end - 1
	}
	if len(matches) == 0 do return {}, false

	last := matches[len(matches) - 1]
	trailing := prompt[last.end:]
	sep := (len(trailing) > 0 && trailing[0] > ' ') ? " " : ""
	cmd_sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&cmd_sb, '/')
	strings.write_string(&cmd_sb, last.skill.name)
	strings.write_string(&cmd_sb, sep)
	strings.write_string(&cmd_sb, trailing)
	cmd_text := strings.trim_right_space(strings.to_string(cmd_sb))

	leading_text := ""
	if len(strings.trim_space(prompt[from:last.start])) > 0 || from > 0 {
		lead_sb := strings.builder_make(context.temp_allocator)
		cursor := 0
		annotated := make([dynamic]string, 0, len(matches), context.temp_allocator)
		append(&annotated, last.skill.name)
		for m in matches {
			strings.write_string(&lead_sb, prompt[cursor:m.end])
			if m.skill.user_invocation_only && len(m.skill.path) > 0 {
				already := false
				for a in annotated do if a == m.skill.name { already = true; break }
				if !already {
					append(&annotated, m.skill.name)
					fmt.sbprintf(&lead_sb, " [The user invoked this skill. Follow the instructions at: %s]", m.skill.path)
				}
			}
			cursor = m.end
		}
		strings.write_string(&lead_sb, prompt[cursor:])
		leading_text = strings.trim_right_space(strings.to_string(lead_sb))
	}
	return Claude_Skill_Dispatch{
		leading_text = len(leading_text) > 0 ? strings.clone(leading_text, allocator) : "",
		command_text = strings.clone(cmd_text, allocator),
	}, true
}

// `key` is echoed back when Claude reads the message (live_turns.odin); `priority` "" = its default.
// Ordering: [optional leadingText, mediaBlocks (images & PDFs), finalTextBlock].
// Media precedes the final text block so Claude Code natively expands `/skill` commands even with
// attached images or PDFs, and mid-message `/skill` mentions are split into `[leadingText, media, "/skill ..."]`.
ask_claude_user_message :: proc(
	prompt: string,
	key := "",
	priority := "",
	attachments: []string = nil,
	skills: []Claude_Skill_Target = nil,
	allocator := context.temp_allocator,
) -> string {
	dispatch, has_dispatch := plan_claude_skill_dispatch(prompt, skills, -1, context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"type":"user","message":{"role":"user","content":[`)
	need_comma := false
	if has_dispatch && len(dispatch.leading_text) > 0 {
		strings.write_string(&sb, `{"type":"text","text":`)
		json_write_str(&sb, dispatch.leading_text)
		strings.write_byte(&sb, '}')
		need_comma = true
	}
	if len(attachments) > 0 {
		budget := max(0, PROMPT_IMAGE_MAX_B64_BYTES - len(prompt))
		pages_left := PROMPT_PDF_MAX_PAGES
		_ = prompt_media_write_claude(&sb, attachments, &budget, &pages_left, &need_comma)
	}
	final_text := has_dispatch ? dispatch.command_text : prompt
	if len(final_text) > 0 || !need_comma {
		if need_comma do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"type":"text","text":`)
		json_write_str(&sb, final_text)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `]},"parent_tool_use_id":null`)
	if len(key) > 0 {
		strings.write_string(&sb, `,"uuid":`)
		json_write_str(&sb, claude_msg_uuid(key))
	}
	if len(priority) > 0 do fmt.sbprintf(&sb, `,"priority":"%s"`, priority)
	strings.write_string(&sb, `,"session_id":""}`)
	return strings.to_string(sb)
}

@(private = "file")
ask_response_head :: proc(sb: ^strings.Builder, request_id: string) {
	strings.write_string(sb, `{"type":"control_response","response":{"subtype":"success","request_id":`)
	json_write_str(sb, request_id)
	strings.write_string(sb, `,"response":`)
}

// Formats a single question's answer with attached file paths (and Office extracted text sidecar
// paths via office_text_ensure_sidecar / prompt_with_attachments). When there are no attachments,
// returns `answer` unchanged.
ask_answer_wire_text :: proc(answer: string, attachments: []string, allocator := context.temp_allocator) -> string {
	if len(attachments) == 0 do return answer
	wired := prompt_with_attachments(strings.trim_space(answer), attachments)
	return allocator == context.temp_allocator ? wired : strings.clone(wired, allocator)
}

// Unique parent directories for `attachments`, plus the Office extracted-text cache directory when
// any Office document is attached. Used to grant Claude `updatedPermissions` addDirectories,
// `--add-dir`, and ACP `add_dirs`.
ask_collect_readable_dirs :: proc(attachments: []string, allocator := context.temp_allocator) -> []string {
	if len(attachments) == 0 do return nil
	dirs := make([dynamic]string, 0, min(len(attachments) + 1, 16), allocator)
	add_unique :: proc(dirs: ^[dynamic]string, dir: string, allocator: runtime.Allocator) {
		if len(dir) == 0 do return
		for ex in dirs do if ex == dir do return
		append(dirs, strings.clone(dir, allocator))
	}
	has_office := false
	for p in attachments {
		if len(p) == 0 do continue
		if attachment_is_office(p) do has_office = true
		norm := strings.trim_right(p, "/\\")
		sl := max(strings.last_index_byte(norm, '/'), strings.last_index_byte(norm, '\\'))
		if sl <= 0 do continue
		add_unique(&dirs, norm[:sl], allocator)
	}
	if has_office {
		add_unique(&dirs, office_text_cache_dir(context.temp_allocator), allocator)
	}
	return dirs[:]
}

ask_claude_allow_answers :: proc(request_id, tool_use_id, questions_raw: string, answers: []Message_Ask_Answer, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	ask_response_head(&sb, request_id)
	strings.write_string(&sb, `{"behavior":"allow","updatedInput":{"questions":`)
	strings.write_string(&sb, len(questions_raw) > 0 ? questions_raw : "[]")
	strings.write_string(&sb, `,"answers":{`)
	all_atts := make([dynamic]string, 0, 4, context.temp_allocator)
	for &a, i in answers {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, a.question)
		strings.write_byte(&sb, ':')
		wire := ask_answer_wire_text(a.answer, a.attachments[:])
		json_write_str(&sb, wire)
		for p in a.attachments do if len(p) > 0 do append(&all_atts, p)
	}
	strings.write_string(&sb, `}}`)
	if len(all_atts) > 0 {
		if dirs := ask_collect_readable_dirs(all_atts[:], context.temp_allocator); len(dirs) > 0 {
			strings.write_string(&sb, `,"updatedPermissions":[{"type":"addDirectories","directories":[`)
			for dir, di in dirs {
				if di > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, dir)
			}
			strings.write_string(&sb, `],"destination":"session"}]`)
		}
	}
	if len(tool_use_id) > 0 {
		strings.write_string(&sb, `,"toolUseID":`)
		json_write_str(&sb, tool_use_id)
	}
	strings.write_string(&sb, `}}}`)
	return strings.to_string(sb)
}

ask_claude_deny :: proc(request_id, tool_use_id, message: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	ask_response_head(&sb, request_id)
	strings.write_string(&sb, `{"behavior":"deny","message":`)
	json_write_str(&sb, message)
	if len(tool_use_id) > 0 {
		strings.write_string(&sb, `,"toolUseID":`)
		json_write_str(&sb, tool_use_id)
	}
	strings.write_string(&sb, `}}}`)
	return strings.to_string(sb)
}

ask_claude_control_error :: proc(request_id, message: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"type":"control_response","response":{"subtype":"error","request_id":`)
	json_write_str(&sb, request_id)
	strings.write_string(&sb, `,"error":`)
	json_write_str(&sb, message)
	strings.write_string(&sb, `}}`)
	return strings.to_string(sb)
}

// Pairs each answer string (and optional per-question attachments) with its question;
// multi-select answers arrive already joined ", ".
ask_pair_answers :: proc(p: ^Pending_Ask, answers: []string, attachments: [][]string = nil, allocator := context.temp_allocator) -> []Message_Ask_Answer {
	out := make([dynamic]Message_Ask_Answer, 0, len(p.questions), allocator)
	for &q, i in p.questions {
		a := i < len(answers) ? strings.trim_space(answers[i]) : ""
		atts: [dynamic]string
		if i < len(attachments) && len(attachments[i]) > 0 {
			atts = make([dynamic]string, 0, len(attachments[i]), allocator)
			for path in attachments[i] {
				if len(path) > 0 do append(&atts, path)
			}
		}
		append(&out, Message_Ask_Answer{header = q.header, question = q.question, answer = a, attachments = atts})
	}
	return out[:]
}

// Message-mode answers are "question\nanswer" blocks joined by a blank line.
// When `include_attachments` is true (default), per-question attached paths (and Office extracted
// text sidecars) are formatted under each question; when false, the caller passes the flat
// attachment list on the outgoing send turn so `[Attached files]` is emitted once with inline refs.
ask_codex_answer_prompt :: proc(pairs: []Message_Ask_Answer, include_attachments := true, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	offset := 0
	for &a, i in pairs {
		if i > 0 do strings.write_string(&sb, "\n\n")
		strings.write_string(&sb, a.question)
		ans := include_attachments ? ask_answer_wire_text(a.answer, a.attachments[:]) : a.answer
		if !include_attachments && len(a.attachments) > 0 {
			// Shift per-question "[Image N]" / "[File N]" refs into the flat send-turn numbering.
			shifted := offset > 0 ? inline_refs_shift(ans, a.attachments[:], offset) : ans
			// If a multi-question turn attaches files to a question without inline refs, tag them so
			// the model knows which attachment belongs to which question.
			if len(pairs) > 1 && inline_ref_mask(ans, a.attachments[:]) == 0 {
				rb := strings.builder_make(context.temp_allocator)
				strings.write_string(&rb, shifted)
				for p, pi in a.attachments {
					if strings.builder_len(rb) > 0 do strings.write_byte(&rb, ' ')
					strings.write_string(&rb, inline_ref_text(inline_kind_of(p), offset + pi + 1))
				}
				shifted = strings.to_string(rb)
			}
			ans = shifted
			offset += len(a.attachments)
		}
		if len(ans) > 0 {
			strings.write_byte(&sb, '\n')
			strings.write_string(&sb, ans)
		}
	}
	return strings.to_string(sb)
}

// ── Daemon side ──────────────────────────────────────────────────────────────

ask_job_write :: proc(job: ^Daemon_Job, line: string) -> bool {
	if job.stdin_fd <= 0 do return false
	if !daemon_job_send_line(job.stdin_fd, line) { // daemon_out.odin: queued, never waits for the agent
		diri_fd_close(job.stdin_fd)
		job.stdin_fd = -1
		return false
	}
	return true
}

ask_job_close_stdin :: proc(job: ^Daemon_Job) {
	if len(job.remote_host) > 0 do remote_chat_stdin_closed(job) // no end-of-input on a host (remote_chat.odin)
	if job.stdin_fd > 0 do daemon_job_close_stdin(job.stdin_fd) // daemon_out.odin: after what is queued
	job.stdin_fd = -1
}

// Claude stdin is the prompt (stream-json) and later the permission answers.
ask_job_send_prompt :: proc(job: ^Daemon_Job, prompt: string, key := "", attachments: []string = nil, cwd := "") -> bool {
	skills: []Claude_Skill_Target
	if len(job.remote_host) == 0 && len(cwd) > 0 do skills = cmd_claude_skills_for(cwd)
	return ask_job_write(job, ask_claude_user_message(prompt, key, "", attachments, skills))
}

@(private = "file")
ask_set_messages_asked :: proc(msg: ^Store_Message, pairs: []Message_Ask_Answer) {
	// Appends: tool approvals settled earlier in the turn keep their rows (approvals.odin).
	step := 0
	#reverse for s, i in msg.steps do if ask_step_is(s) {
		step = i + 1
		break
	}
	for &a in pairs {
		atts: [dynamic]string
		if len(a.attachments) > 0 {
			atts = make([dynamic]string, 0, len(a.attachments))
			for p in a.attachments do if len(p) > 0 do append(&atts, strings.clone(p))
		}
		append(&msg.asked, Message_Ask_Answer{
			header      = strings.clone(a.header),
			question    = strings.clone(a.question),
			answer      = strings.clone(a.answer),
			attachments = atts,
			step        = step,
		})
	}
}

@(private = "file")
ask_clear_thread :: proc(d: ^Daemon, th: ^Store_Thread, broadcast: bool) {
	if !pending_ask_active(&th.pending_ask) && len(th.pending_ask.id) == 0 do return
	pending_ask_destroy(&th.pending_ask)
	if broadcast {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
}

// Returns true when the line was a control message (never a transcript line).
ask_daemon_claude_line :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) -> bool {
	if strings.has_prefix(line, `{"type":"stream_event"`) do return false // nearly every line, and none of the kinds below
	is_ctrl := strings.contains(line, `"type":"control_request"`)
	is_cancel := strings.contains(line, `"type":"control_cancel_request"`)
	is_result := strings.contains(line, `"type":"result"`)
	is_answer := strings.contains(line, `"tool_use_result"`) && strings.contains(line, `"answers"`)
	if strings.contains(line, `"type":"control_response"`) do return true // reply to set_permission_mode (approvals.odin)
	if !is_ctrl && !is_cancel && !is_result && !is_answer do return false

	if is_result {
		// The turn is over: closing stdin lets the CLI exit like plain print mode, unless it has
		// background work or an unread message (live_turns.odin).
		_ = live_claude_ask_context(job) // context_usage.odin: answered even when stdin closes right after
		if !live_claude_keeps(d, job, line) do ask_job_close_stdin(job)
		if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 && d.state.threads[tidx].pending_ask.provider == "claude" {
			ask_clear_thread(d, &d.state.threads[tidx], true)
		}
		return false
	}

	val, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
	if err != .None do return is_ctrl || is_cancel
	obj, ok := val.(json.Object)
	if !ok do return is_ctrl || is_cancel
	typ := json_obj_str(obj, "type", "")

	tidx := store_find_thread(&d.state, job.thread_id)
	switch typ {
	case "control_cancel_request":
		rid := json_obj_str(obj, "request_id", "")
		if tidx >= 0 && d.state.threads[tidx].pending_ask.id == rid {
			ask_clear_thread(d, &d.state.threads[tidx], true)
		}
		_ = approvals_daemon_cancel(d, job, rid)
		return true

	case "control_request":
		rid := json_obj_str(obj, "request_id", "")
		rv, has_r := obj["request"]
		req, is_ro := rv.(json.Object)
		if !has_r || !is_ro {
			_ = ask_job_write(job, ask_claude_control_error(rid, "Malformed request"))
			return true
		}
		subtype := json_obj_str(req, "subtype", "")
		if subtype == "elicitation" {
			mode := json_obj_str(req, "mode", "")
			srv := json_obj_str(req, "mcp_server_name", json_obj_str(req, "server_name", "MCP server"))
			msg := json_obj_str(req, "message", "")
			schema_raw := mcpx_raw(req, "requested_schema")
			if len(schema_raw) == 0 do schema_raw = mcpx_raw(req, "requestedSchema")
			if mode != "url" && mcpx_elicit_from_claude(d, job, rid, srv, msg, schema_raw) {
				return true
			}
			sb := strings.builder_make(context.temp_allocator)
			ask_response_head(&sb, rid)
			strings.write_string(&sb, `{"action":"decline"}}}`)
			_ = ask_job_write(job, strings.to_string(sb))
			return true
		}
		if subtype != "can_use_tool" {
			_ = ask_job_write(job, ask_claude_control_error(rid, "Unsupported control request"))
			return true
		}
		tool := json_obj_str(req, "tool_name", "")
		tuid := json_obj_str(req, "tool_use_id", "")
		switch tool {
		case "AskUserQuestion":
			input: json.Object
			if iv, has_i := req["input"]; has_i {
				if io, is_io := iv.(json.Object); is_io do input = io
			}
			qs: [dynamic]Agent_Question
			raw := ""
			if qv, has_q := input["questions"]; has_q {
				if qarr, is_a := qv.(json.Array); is_a do qs = ask_questions_from_json(qarr)
				if b, merr := json.marshal(qv, allocator = context.temp_allocator); merr == nil do raw = string(b)
			}
			if tidx < 0 || len(qs) == 0 {
				for &q in qs do ask_question_destroy(&q)
				delete(qs)
				_ = ask_job_write(job, ask_claude_deny(rid, tuid, "The question had no readable choices."))
				return true
			}
			th := &d.state.threads[tidx]
			pending_ask_destroy(&th.pending_ask)
			th.pending_ask = Pending_Ask{
				id            = strings.clone(rid),
				provider      = strings.clone("claude"),
				tool_use_id   = strings.clone(tuid),
				msg_idx       = job.msg_idx,
				questions     = qs,
				questions_raw = strings.clone(raw),
			}
			turn_resume_on_waiting_changed(d, th)
			daemon_save_state(d)
			daemon_broadcast_state(d)
		case "ExitPlanMode":
			_ = ask_job_write(job, ask_claude_deny(rid, tuid, ASK_PLAN_DENY_MESSAGE))
		case:
			approvals_daemon_request(d, job, rid, tool, tuid, req) // approval card or a saved rule (approvals.odin)
		}
		return true
	}

	// `user` tool_result for AskUserQuestion: {tool_use_result:{questions, answers:{q: a}}}.
	if is_answer && tidx >= 0 {
		th := &d.state.threads[tidx]
		if job.msg_idx >= 0 && job.msg_idx < len(th.messages) && len(th.messages[job.msg_idx].asked) == 0 {
			if pairs := ask_pairs_from_tool_result(obj); len(pairs) > 0 {
				ask_set_messages_asked(&th.messages[job.msg_idx], pairs)
				daemon_save_state(d)
				daemon_broadcast_state(d)
			}
		}
	}
	return false
}

// Reads {questions:[...], answers:{question: answer}} from a stream `user` line (tool_use_result)
// or a transcript JSONL line (toolUseResult). Temp-allocated.
ask_pairs_from_tool_result :: proc(obj: json.Object) -> []Message_Ask_Answer {
	rv, has := obj["tool_use_result"]
	if !has do rv, has = obj["toolUseResult"]
	if !has do return nil
	ro, is_o := rv.(json.Object)
	if !is_o do return nil
	av, has_a := ro["answers"]
	ao, is_ao := av.(json.Object)
	if !has_a || !is_ao || len(ao) == 0 do return nil
	out := make([dynamic]Message_Ask_Answer, 0, len(ao), context.temp_allocator)
	if qv, has_q := ro["questions"]; has_q {
		if qarr, is_qa := qv.(json.Array); is_qa {
			qs := ask_questions_from_json(qarr, context.temp_allocator)
			for &q in qs {
				if a, ok := ao[q.question].(json.String); ok {
					append(&out, Message_Ask_Answer{header = q.header, question = q.question, answer = a})
				}
			}
		}
	}
	if len(out) == 0 {
		for k, v in ao {
			if s, ok := v.(json.String); ok do append(&out, Message_Ask_Answer{question = k, answer = s})
		}
	}
	return out[:]
}

// Client ops {"op":"ask_answer","thread_id","id","answers":["...",...]} and
// {"op":"ask_dismiss","thread_id","id"}. Stale ids (already answered, cancelled) are ignored.
ask_daemon_handle_op :: proc(d: ^Daemon, op: string, obj: json.Object) -> bool {
	if op != "ask_answer" && op != "ask_dismiss" do return false
	tid := json_obj_str(obj, "thread_id", "")
	rid := json_obj_str(obj, "id", "")
	tidx := store_find_thread(&d.state, tid)
	if tidx < 0 do return true
	th := &d.state.threads[tidx]
	p := &th.pending_ask
	if !pending_ask_active(p) || p.id != rid do return true

	answers := make([dynamic]string, 0, len(p.questions), context.temp_allocator)
	if av, has := obj["answers"]; has {
		if arr, is_a := av.(json.Array); is_a {
			for item in arr {
				s, _ := item.(json.String)
				append(&answers, s)
			}
		}
	}
	answer_atts := make([dynamic][]string, 0, len(p.questions), context.temp_allocator)
	if atv, has_att := obj["attachments"]; has_att {
		if arr, is_a := atv.(json.Array); is_a {
			if len(arr) > 0 {
				if _, is_flat_str := arr[0].(json.String); is_flat_str {
					one := make([dynamic]string, 0, len(arr), context.temp_allocator)
					for item in arr {
						if ps, ok := item.(json.String); ok && len(strings.trim_space(ps)) > 0 {
							append(&one, strings.trim_space(ps))
						}
					}
					append(&answer_atts, one[:])
				} else {
					for item in arr {
						one := make([dynamic]string, 0, 2, context.temp_allocator)
						if sub, ok := item.(json.Array); ok {
							for sv in sub {
								if ps, ok_s := sv.(json.String); ok_s && len(strings.trim_space(ps)) > 0 {
									append(&one, strings.trim_space(ps))
								}
							}
						}
						append(&answer_atts, one[:])
					}
				}
			}
		}
	}

	if p.provider == "acp" {
		if op == "ask_dismiss" {
			_, _ = acp_ask_resolve(d, tid, p.id, "", true)
			ask_clear_thread(d, th, true)
			return true
		}
		ans := len(answers) > 0 ? answers[0] : ""
		atts0 := len(answer_atts) > 0 ? answer_atts[0] : nil
		chosen, resolved := acp_ask_resolve(d, tid, p.id, ans, false, atts0)
		if !resolved {
			if daemon_find_job(d, tid) < 0 do ask_clear_thread(d, th, true)
			return true
		}
		resolved_answers := [1]string{chosen}
		resolved_atts := [1][]string{atts0}
		pairs := ask_pair_answers(p, resolved_answers[:], resolved_atts[:])
		if p.msg_idx >= 0 && p.msg_idx < len(th.messages) do ask_set_messages_asked(&th.messages[p.msg_idx], pairs)
		ask_clear_thread(d, th, true)
		return true
	}

	if p.provider == "claude" {
		ji := daemon_find_job(d, tid)
		if ji < 0 {
			ask_clear_thread(d, th, true)
			return true
		}
		job := &d.jobs[ji]
		if op == "ask_dismiss" {
			_ = ask_job_write(job, ask_claude_deny(p.id, p.tool_use_id, ASK_DISMISS_MESSAGE))
		} else {
			pairs := ask_pair_answers(p, answers[:], answer_atts[:])
			_ = ask_job_write(job, ask_claude_allow_answers(p.id, p.tool_use_id, p.questions_raw, pairs))
			if p.msg_idx >= 0 && p.msg_idx < len(th.messages) do ask_set_messages_asked(&th.messages[p.msg_idx], pairs)
		}
		ask_clear_thread(d, th, true)
		return true
	}

	// Codex async: the answer is the next turn.
	if op == "ask_dismiss" {
		ask_clear_thread(d, th, true)
		return true
	}
	pairs := ask_pair_answers(p, answers[:], answer_atts[:])
	all_atts := make([dynamic]string, 0, 4, context.temp_allocator)
	for &a in pairs do for ap in a.attachments do if len(ap) > 0 do append(&all_atts, ap)
	prompt := strings.clone(ask_codex_answer_prompt(pairs, include_attachments = false), context.temp_allocator)
	if p.msg_idx >= 0 && p.msg_idx < len(th.messages) do ask_set_messages_asked(&th.messages[p.msg_idx], pairs)
	ask_clear_thread(d, th, false)
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"send","thread_id":`)
	json_write_str(&sb, th.id)
	fmt.sbprintf(&sb, `,"group_idx":%d,"model_id":`, th.group_idx)
	json_write_str(&sb, th.model_id)
	strings.write_string(&sb, `,"prompt":`)
	json_write_str(&sb, prompt)
	strings.write_string(&sb, `,"cwd":`)
	json_write_str(&sb, th.cwd)
	if len(all_atts) > 0 {
		strings.write_string(&sb, `,"attachments":[`)
		for ap, ai in all_atts {
			if ai > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, ap)
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_string(&sb, `,"sender_session_id":`) // an answer carries on the turn that asked
	json_write_str(&sb, th.turn_by)
	strings.write_string(&sb, `,"ask_answer":true}`) // the person's answer, not a message from turn_by
	daemon_handle_client_line(d, -1, strings.to_string(sb))
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return true
}

// A job is gone (finished, stopped, steered): its live question can no longer be answered.
ask_on_job_gone :: proc(d: ^Daemon, job: ^Daemon_Job) {
	ask_job_close_stdin(job)
	approvals_on_job_gone(d, job)
	if job.provider == .Claude {
		if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 && d.state.threads[tidx].pending_ask.provider == "claude" {
			pending_ask_destroy(&d.state.threads[tidx].pending_ask)
		}
	} else if job.acp != nil {
		if tidx := store_find_thread(&d.state, job.thread_id); tidx >= 0 && d.state.threads[tidx].pending_ask.provider == "acp" {
			pending_ask_destroy(&d.state.threads[tidx].pending_ask)
		}
	}
}

// Daemon boot: Claude processes did not survive, Codex async questions did.
ask_daemon_boot :: proc(d: ^Daemon) {
	for &th in d.state.threads {
		// A Claude agent handed over by a daemon upgrade is still waiting for its answer.
		if th.pending_ask.provider != "codex" && daemon_find_job(d, th.id) < 0 do pending_ask_destroy(&th.pending_ask)
	}
}

// ── Codex async questions from the session rollout ───────────────────────────

g_ask_codex_home_override: string // tests

@(private = "file")
ask_codex_sessions_root :: proc() -> string {
	if len(g_ask_codex_home_override) > 0 do return fmt.tprintf("%s/sessions", g_ask_codex_home_override)
	return fmt.tprintf("%s/sessions", codex_home_dir())
}

@(private = "file")
ask_sorted_dir_names :: proc(path: string, want_dirs: bool) -> [dynamic]string {
	out := make([dynamic]string, 0, 32, context.temp_allocator)
	ents, err := os.read_all_directory_by_path(path, context.temp_allocator)
	if err != nil do return out
	for e in ents {
		if want_dirs && e.type != .Directory do continue
		if !want_dirs && e.type == .Directory do continue
		append(&out, e.name)
	}
	// newest first: YYYY / MM / DD names sort lexically
	for i in 1 ..< len(out) {
		j := i
		for j > 0 && out[j - 1] < out[j] {
			out[j - 1], out[j] = out[j], out[j - 1]
			j -= 1
		}
	}
	return out
}

// Newest-first walk of sessions/YYYY/MM/DD for rollout-*-<thread>.jsonl. Temp-allocated path.
ask_codex_find_rollout :: proc(thread_sid: string) -> string {
	if len(thread_sid) < 8 do return ""
	root := ask_codex_sessions_root()
	if len(root) == 0 do return ""
	suffix := fmt.tprintf("-%s.jsonl", thread_sid)
	for y in ask_sorted_dir_names(root, true) {
		yp := fmt.tprintf("%s/%s", root, y)
		for m in ask_sorted_dir_names(yp, true) {
			mp := fmt.tprintf("%s/%s", yp, m)
			for dd in ask_sorted_dir_names(mp, true) {
				dp := fmt.tprintf("%s/%s", mp, dd)
				for f in ask_sorted_dir_names(dp, false) {
					if strings.has_prefix(f, "rollout-") && strings.has_suffix(f, suffix) do return fmt.tprintf("%s/%s", dp, f)
				}
			}
		}
	}
	return ""
}

// Last async question item (delivery "async" with questions) completed at or after since_ms.
// Returns its item id and questions (temp-allocated); "" when the turn asked nothing.
ask_codex_parse_rollout :: proc(data: string, since_ms: i64) -> (id: string, questions: [dynamic]Agent_Question) {
	rest := data
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, `"delivery":"async"`) || !strings.contains(line, `"questions"`) do continue
		val, err := json.parse(transmute([]u8)strings.trim_space(line), allocator = context.temp_allocator)
		if err != .None do continue
		obj, ok := val.(json.Object)
		if !ok do continue
		pv, has_p := obj["payload"]
		po, is_po := pv.(json.Object)
		if !has_p || !is_po || json_obj_str(po, "type", "") != "item_completed" do continue
		if json_obj_i64(po, "completed_at_ms", 0) < since_ms do continue
		iv, has_i := po["item"]
		io, is_io := iv.(json.Object)
		if !has_i || !is_io || json_obj_str(io, "delivery", "") != "async" do continue
		qv, has_q := io["questions"]
		qarr, is_qa := qv.(json.Array)
		if !has_q || !is_qa do continue
		qs := ask_questions_from_json(qarr, context.temp_allocator)
		if len(qs) == 0 do continue
		id = json_obj_str(io, "id", "")
		questions = qs
	}
	return id, questions
}

@(private = "file")
g_ask_rollout_paths: map[string]string // codex thread id -> rollout path (heap; threads are few)
@(private = "file")
g_ask_codex_raised: map[string]string // Diri thread id -> last async question item raised

// Codex job finished: surface a question the turn asked with request_user_input_async.
ask_codex_after_job :: proc(d: ^Daemon, job: ^Daemon_Job) {
	if job.provider != .Codex || job.stopped_by_user || job.exit_code != 0 do return
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	if len(th.codex_sid) == 0 do return
	path := g_ask_rollout_paths[th.codex_sid] or_else ""
	if len(path) == 0 || !os.exists(path) {
		// Recent days first (limits.odin); a resumed old thread keeps its first day's file.
		path = len(g_ask_codex_home_override) == 0 ? codex_find_rollout_for_thread(th.codex_sid) : ""
		if len(path) == 0 do path = ask_codex_find_rollout(th.codex_sid)
		if len(path) == 0 do return
		h := runtime.heap_allocator()
		if g_ask_rollout_paths == nil do g_ask_rollout_paths = make(map[string]string, 8, h)
		if old, ok := g_ask_rollout_paths[th.codex_sid]; ok {
			delete(old, h)
			g_ask_rollout_paths[th.codex_sid] = strings.clone(path, h)
		} else {
			g_ask_rollout_paths[strings.clone(th.codex_sid, h)] = strings.clone(path, h)
		}
	}
	tail := codex_rollout_tail(path)
	if len(tail) == 0 do return
	id, qs := ask_codex_parse_rollout(tail, job.started_at * 1000)
	if len(id) == 0 do return
	// started_at has second resolution: never raise the same item twice in one daemon lifetime.
	h := runtime.heap_allocator()
	if g_ask_codex_raised == nil do g_ask_codex_raised = make(map[string]string, 8, h)
	if prev, ok := g_ask_codex_raised[th.id]; ok {
		if prev == id do return
		delete(prev, h)
		g_ask_codex_raised[th.id] = strings.clone(id, h)
	} else {
		g_ask_codex_raised[strings.clone(th.id, h)] = strings.clone(id, h)
	}
	pending_ask_destroy(&th.pending_ask)
	th.pending_ask = Pending_Ask{
		id       = strings.clone(id),
		provider = strings.clone("codex"),
		msg_idx  = job.msg_idx,
	}
	th.pending_ask.questions = make([dynamic]Agent_Question, 0, len(qs))
	for &q in qs {
		nq := Agent_Question{header = strings.clone(q.header), question = strings.clone(q.question), multi_select = q.multi_select}
		nq.options = make([dynamic]Agent_Question_Option, 0, len(q.options))
		for &o in q.options do append(&nq.options, Agent_Question_Option{label = strings.clone(o.label), description = strings.clone(o.description)})
		append(&th.pending_ask.questions, nq)
	}
	turn_resume_on_waiting_changed(d, th)
}

// Test hook: run a fake agent executable instead of the provider CLI.
@(thread_local) g_ask_agent_bin_override: [Agent_Provider]string // per test thread: parallel tests cannot swap each other's fake

ask_apply_bin_override :: proc(provider: Agent_Provider, argv: [dynamic]cstring) {
	if o := g_ask_agent_bin_override[provider]; len(o) > 0 && len(argv) > 0 {
		argv[0] = strings.clone_to_cstring(o, context.temp_allocator)
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_ask_claude_wire_fixtures :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Captured from claude 2.1.339 with --permission-prompt-tool stdio.
	req := `{"type":"control_request","request_id":"5bd5b80c","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","display_name":"AskUserQuestion","input":{"questions":[{"question":"Pick a color?","header":"Color","options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool"}],"multiSelect":false}]},"tool_use_id":"toolu_fake1","requires_user_interaction":true}}`
	val, err := json.parse(transmute([]u8)req, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	r := val.(json.Object)["request"].(json.Object)
	qs := ask_questions_from_json(r["input"].(json.Object)["questions"].(json.Array), context.temp_allocator)
	testing.expect_value(t, len(qs), 1)
	testing.expect_value(t, qs[0].header, "Color")
	testing.expect_value(t, len(qs[0].options), 2)
	testing.expect_value(t, qs[0].options[1].description, "Cool")

	p := Pending_Ask{id = "5bd5b80c", tool_use_id = "toolu_fake1", questions = qs}
	pairs := ask_pair_answers(&p, {"Blue"})
	RAW :: `[{"question":"Pick a color?","header":"Color","options":[{"label":"Red","description":"Warm"},{"label":"Blue","description":"Cool"}],"multiSelect":false}]`
	resp := ask_claude_allow_answers(p.id, p.tool_use_id, RAW, pairs)
	testing.expect_value(t, resp, `{"type":"control_response","response":{"subtype":"success","request_id":"5bd5b80c","response":{"behavior":"allow","updatedInput":{"questions":` + RAW + `,"answers":{"Pick a color?":"Blue"}},"toolUseID":"toolu_fake1"}}}`)
	rv, rerr := json.parse(transmute([]u8)resp, allocator = context.temp_allocator)
	testing.expect(t, rerr == .None, "allow response is valid JSON")
	_ = rv

	deny := ask_claude_deny("r2", "", "no")
	testing.expect_value(t, deny, `{"type":"control_response","response":{"subtype":"success","request_id":"r2","response":{"behavior":"deny","message":"no"}}}`)
	testing.expect_value(t, ask_claude_user_message("hi \"x\""), `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"hi \"x\""}]},"parent_tool_use_id":null,"session_id":""}`)

	// tool_result echo -> history rows, keyed back to the question header
	echo := `{"type":"user","message":{"role":"user","content":[]},"tool_use_result":{"questions":[{"question":"Pick a color?","header":"Color","options":[{"label":"Red"},{"label":"Blue"}],"multiSelect":false}],"answers":{"Pick a color?":"Blue"}}}`
	ev, _ := json.parse(transmute([]u8)echo, allocator = context.temp_allocator)
	got := ask_pairs_from_tool_result(ev.(json.Object))
	testing.expect_value(t, len(got), 1)
	testing.expect_value(t, got[0].header, "Color")
	testing.expect_value(t, got[0].answer, "Blue")
}

@(test)
test_ask_codex_rollout_and_answer_format :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Shape from a codex 0.173 exec rollout (request_user_input_async).
	data := `{"timestamp":"x","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"old","delivery":"async","questions":[{"title":"Old?","options":["A"]}]},"completed_at_ms":1000}}
{"timestamp":"x","type":"response_item","payload":{"type":"function_call","name":"request_user_input_async","arguments":"{\"questions\":[]}"}}
{"timestamp":"x","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"call_be19","content":[{"type":"Text","text":"Which would you pick?\n- Coffee\n- Tea"}],"phase":"final_answer","delivery":"async","questions":[{"title":"Which would you pick for a short break?","options":["Coffee","Tea","A walk"]}]},"started_at_ms":5000,"completed_at_ms":5001}}`
	id, qs := ask_codex_parse_rollout(data, 2000)
	testing.expect_value(t, id, "call_be19")
	testing.expect_value(t, len(qs), 1)
	testing.expect_value(t, qs[0].question, "Which would you pick for a short break?")
	testing.expect_value(t, len(qs[0].options), 3)
	testing.expect_value(t, qs[0].options[2].label, "A walk")
	id2, _ := ask_codex_parse_rollout(data, 9000)
	testing.expect_value(t, id2, "")

	pairs := []Message_Ask_Answer{{question = "Q1?", answer = "Tea"}, {question = "Q2?", answer = "a, b"}}
	testing.expect_value(t, ask_codex_answer_prompt(pairs), "Q1?\nTea\n\nQ2?\na, b")
}

@(test)
test_ask_state_roundtrip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	s: Store_State
	store_state_init(&s)
	defer store_state_destroy(&s)
	append(&s.threads, Store_Thread{id = strings.clone("t-ask"), title = strings.clone("Ask")})
	th := &s.threads[0]
	append(&th.messages, Store_Message{text = strings.clone("Which one?")})
	append(&th.messages[0].asked, Message_Ask_Answer{header = strings.clone("Color"), question = strings.clone("Pick a color?"), answer = strings.clone("Blue")})
	qv, _ := json.parse(transmute([]u8)string(`[{"question":"Ship it?","header":"Release","multiSelect":true,"options":[{"label":"Today"},{"label":"Tomorrow","description":"After review"}]}]`), allocator = context.temp_allocator)
	th.pending_ask = Pending_Ask{id = strings.clone("req-1"), provider = strings.clone("codex"), msg_idx = 0, questions = ask_questions_from_json(qv.(json.Array))}

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	store_state_write_json(&sb, &s, true)
	s2: Store_State
	store_state_init(&s2)
	defer store_state_destroy(&s2)
	testing.expect(t, store_state_parse_json(transmute([]u8)strings.to_string(sb), &s2))
	t2 := &s2.threads[0]
	testing.expect_value(t, len(t2.messages[0].asked), 1)
	testing.expect_value(t, t2.messages[0].asked[0].answer, "Blue")
	testing.expect(t, pending_ask_active(&t2.pending_ask))
	testing.expect_value(t, t2.pending_ask.provider, "codex")
	testing.expect(t, t2.pending_ask.questions[0].multi_select)
	testing.expect_value(t, t2.pending_ask.questions[0].options[1].description, "After review")

	// Boot drops a Claude question (its process is gone) but keeps a Codex one.
	d: Daemon
	d.state = s2
	ask_daemon_boot(&d)
	testing.expect(t, pending_ask_active(&d.state.threads[0].pending_ask))
	delete(d.state.threads[0].pending_ask.provider)
	d.state.threads[0].pending_ask.provider = strings.clone("claude")
	ask_daemon_boot(&d)
	testing.expect(t, !pending_ask_active(&d.state.threads[0].pending_ask))
	s2 = d.state
}
