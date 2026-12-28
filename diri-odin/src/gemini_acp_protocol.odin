package diri

// Antigravity (`agy acp`) protocol support:
//   - Eager MCP servers (_meta.antigravity.eagerMcpServers) for agy >= 1.5.26 and eager MCP tool naming
//   - `Run update_steps` -> Diri live Plan checklist (agent_events.odin)
//   - `interaction_` permission requests -> Diri AskUserQuestion card (ask_user.odin)
//   - Silent turn failure & poisoned session detection (stream chunks + read-only SQLite session log)
//   - Native subagent & swarm launch detection + forwarded child tool call attribution
//   - Workspace + attachment-scoped `fs/read_text_file` handler (symlink-safe)

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

// ── Eager MCP servers & tool recognition ─────────────────────────────────────

// Eager MCP server names to pass in `_meta.antigravity.eagerMcpServers` for agy >= 1.5.26.
// Only names servers actually offered in `mcpServers`. Temp-allocated.
gemini_eager_mcp_servers :: proc(r: ^Acp_Run, allocator := context.temp_allocator) -> []string {
	if r == nil || r.provider != .Gemini || !r.can_eager_mcp do return nil
	if len(r.mcp_exe) == 0 || len(r.mcp_sock) == 0 do return nil
	out := make([dynamic]string, 0, 2, allocator)
	append(&out, AGY_MCP_DIRI_NAME)
	if len(r.mcp_cua) > 0 do append(&out, CUA_MCP_SERVER_NAME)
	return out[:]
}

// Parses an eager MCP tool title emitted by `agy acp` (e.g. "Run mcp_diri_diri_list_sessions",
// "Running mcp_diri-computer-use_cua_open", "Run mcp_diri_diri_open_session?").
// Recognizes Diri's own servers directly so they display and match approval rules identically
// to proxied `call_mcp_tool` calls.
agy_eager_mcp_from_title :: proc(title: string) -> (server, tool: string, ok: bool) {
	s := strings.trim_space(title)
	s = strings.trim_suffix(s, "?")
	s = strings.trim_space(s)
	if strings.has_prefix(s, "Running ") do s = strings.trim_space(s[len("Running "):])
	else if strings.has_prefix(s, "Run ") do s = strings.trim_space(s[len("Run "):])

	if srv, tl, is_cl := mcp_split_claude_name(s); is_cl do return srv, tl, true

	// agy names eager MCP tools as `mcp_<server>_<tool>`. Check Diri's known servers first
	// because server names like `diri-computer-use` contain hyphens and tool names contain underscores.
	for known in ([?]string{CUA_MCP_SERVER_NAME, AGY_MCP_DIRI_NAME}) {
		prefix := fmt.tprintf("mcp_%s_", known)
		if strings.has_prefix(s, prefix) && len(s) > len(prefix) {
			return known, s[len(prefix):], true
		}
	}
	return "", "", false
}

// ── update_steps -> ACP plan checklist ───────────────────────────────────────

agy_is_update_steps_title :: proc(title, kind: string) -> bool {
	if len(kind) > 0 && kind != "other" do return false
	switch strings.trim_space(title) {
	case "Run update_steps", "Running update_steps", "Run update_steps?", "update_steps":
		return true
	}
	return false
}

// Converts `update_steps` rawInput `{steps:[{title, status}]}` into a canonical ACP `plan`
// notification line so `agent_events_ingest_daemon` updates both daemon state and GUI clients.
agy_update_steps_to_plan_json :: proc(raw_input: json.Object, allocator := context.temp_allocator) -> (string, bool) {
	if raw_input == nil do return "", false
	sv, has := raw_input["steps"]
	if !has do return "", false
	arr, is_arr := sv.(json.Array)
	if !is_arr do return "", false

	sb := strings.builder_make(0, 256, allocator)
	strings.write_string(&sb, `{"sessionUpdate":"plan","entries":[`)
	count := 0
	for item in arr {
		so, is_o := item.(json.Object)
		if !is_o do continue
		title := strings.trim_space(json_obj_str(so, "title", ""))
		if len(title) == 0 do continue
		raw_status := strings.trim_space(json_obj_str(so, "status", "pending"))
		status := "pending"
		switch raw_status {
		case "done", "completed": status = "completed"
		case "in_progress":       status = "in_progress"
		case:                     status = "pending"
		}
		if count > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"content":`)
		json_write_str(&sb, title)
		strings.write_string(&sb, `,"priority":"medium","status":`)
		json_write_str(&sb, status)
		strings.write_byte(&sb, '}')
		count += 1
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb), true
}

// ── ask_question (interaction_*) ─────────────────────────────────────────────

// `agy acp` sends native user questions over `session/request_permission` with
// `toolCallId` prefixed by `interaction_`. These are never tool approvals.
agy_is_user_input_request :: proc(tool_call_id: string) -> bool {
	return strings.has_prefix(tool_call_id, "interaction_")
}

// Builds a structured Agent_Question from an `interaction_*` permission request.
// Returns false if options are missing or optionIds are empty/duplicated.
agy_extract_ask_question :: proc(tc: json.Object, opts: []Acp_Perm_Option, allocator := context.allocator) -> (q: Agent_Question, ok: bool) {
	if len(opts) == 0 do return {}, false
	// Verify every option has a non-empty, distinct optionId.
	for o, i in opts {
		if len(strings.trim_space(o.id)) == 0 do return {}, false
		for j in 0 ..< i {
			if opts[j].id == o.id do return {}, false
		}
	}
	title := strings.trim_space(json_obj_str(tc, "title", ""))
	if len(title) == 0 do title = "Choose an option."
	q = Agent_Question{
		header   = strings.clone("Question", allocator),
		question = strings.clone(title, allocator),
		options  = make([dynamic]Agent_Question_Option, 0, min(len(opts), ASK_MAX_OPTIONS), allocator),
	}
	for o in opts {
		if len(q.options) >= ASK_MAX_OPTIONS do break
		lbl := strings.trim_space(o.name)
		if len(lbl) == 0 do lbl = strings.trim_space(o.id)
		append(&q.options, Agent_Question_Option{
			label = strings.clone(lbl, allocator),
		})
	}
	return q, len(q.options) > 0
}

// Resolves a user answer (either exact optionId or unique displayed label) back to the wire optionId.
agy_match_ask_option :: proc(opts: []Acp_Perm_Option, answer: string) -> string {
	ans := strings.trim_space(answer)
	if len(ans) == 0 do return ""
	for o in opts {
		if o.id == ans do return o.id
	}
	match := ""
	matches := 0
	for o in opts {
		lbl := strings.trim_space(o.name)
		if len(lbl) == 0 do lbl = strings.trim_space(o.id)
		if lbl == ans {
			match = o.id
			matches += 1
		}
	}
	if matches == 1 do return match
	match = ""
	matches = 0
	for o in opts {
		lbl := strings.trim_space(o.name)
		if len(lbl) == 0 do lbl = strings.trim_space(o.id)
		if strings.equal_fold(lbl, ans) {
			match = o.id
			matches += 1
		}
	}
	if matches == 1 do return match
	return ""
}

// ── Silent failure & poisoned session classification ─────────────────────────

Gemini_Failure_Kind :: enum u8 {
	None,
	Quota_Exhausted,
	Validation_Required,
	Poisoned_Media,
	Poisoned_Media_Budget,
	Poisoned_Thinking_Signature,
	Stream_Idle_Timeout,
	Transport_Error,
	Transient_Not_Found,
	Content_Blocked,
	Api_Error,
}

Gemini_Failure :: struct {
	kind:             Gemini_Failure_Kind,
	message:          string, // temp-allocated user-facing message
	poisoned:         bool,   // saved session cannot be reused; next turn starts fresh with handoff
	can_continue:     bool,   // transient error after model replied; safe to auto-continue once
	quota_hit:        bool,
	reset_at:         i64,    // unix seconds, 0 = unknown
	reset_known:      bool,
	verification_url: string, // temp-allocated https:// URL when kind == .Validation_Required
}

// Parses an ISO-8601 UTC timestamp such as "2026-12-27T19:05:30Z" or "2026-12-27T19:05:30.123Z".
gemini_parse_iso8601_utc :: proc(s: string) -> (i64, bool) {
	tr := strings.trim_space(s)
	if len(tr) < 20 do return 0, false
	if tr[4] != '-' || tr[7] != '-' || (tr[10] != 'T' && tr[10] != 't') || tr[13] != ':' || tr[16] != ':' do return 0, false
	yr, ok1 := strconv.parse_int(tr[0:4])
	mo, ok2 := strconv.parse_int(tr[5:7])
	dy, ok3 := strconv.parse_int(tr[8:10])
	hr, ok4 := strconv.parse_int(tr[11:13])
	mn, ok5 := strconv.parse_int(tr[14:16])
	sc, ok6 := strconv.parse_int(tr[17:19])
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6) do return 0, false
	rest := tr[19:]
	if len(rest) > 0 && rest[0] == '.' {
		i := 1
		for i < len(rest) && rest[i] >= '0' && rest[i] <= '9' do i += 1
		rest = rest[i:]
	}
	tz_off: i64 = 0
	if rest == "Z" || rest == "z" {
		tz_off = 0
	} else if len(rest) == 6 && (rest[0] == '+' || rest[0] == '-') && rest[3] == ':' {
		oh, ohok := strconv.parse_int(rest[1:3])
		om, omok := strconv.parse_int(rest[4:6])
		if !ohok || !omok do return 0, false
		tz_off = i64(oh * 3600 + om * 60)
		if rest[0] == '-' do tz_off = -tz_off
	} else {
		return 0, false
	}
	t, ok := time.components_to_time(yr, mo, dy, hr, mn, sc)
	if !ok do return 0, false
	return time.to_unix_seconds(t) - tz_off, true
}

// Parses a Go-style compound duration like "4m42s", "2h0m0s", "45.2s", "500ms", "1h30m15.5s".
// Returns whole seconds rounded up.
gemini_parse_go_duration :: proc(s: string) -> (i64, bool) {
	p := 0
	total: f64 = 0
	any := false
	for p < len(s) {
		if s[p] < '0' || s[p] > '9' do break
		q := p
		for q < len(s) && ((s[q] >= '0' && s[q] <= '9') || s[q] == '.') do q += 1
		n, ok := strconv.parse_f64(s[p:q])
		if !ok do break
		rest := s[q:]
		mult: f64 = 0
		adv := 0
		switch {
		case strings.has_prefix(rest, "ns"): mult = 1e-9; adv = 2
		case strings.has_prefix(rest, "us"): mult = 1e-6; adv = 2
		case strings.has_prefix(rest, "µs"): mult = 1e-6; adv = len("µs")
		case strings.has_prefix(rest, "μs"): mult = 1e-6; adv = len("μs")
		case strings.has_prefix(rest, "ms"): mult = 1e-3; adv = 2
		case strings.has_prefix(rest, "h"):  mult = 3600; adv = 1
		case strings.has_prefix(rest, "m"):  mult = 60;   adv = 1
		case strings.has_prefix(rest, "s"):  mult = 1;    adv = 1
		}
		if adv == 0 do break
		total += n * mult
		any = true
		p = q + adv
	}
	if !any || total <= 0 do return 0, false
	secs := i64(total)
	if f64(secs) < total do secs += 1
	return secs, true
}

// Extracts the value token after a key like `quotaResetTimeStamp` or `quotaResetDelay` in
// either Go map form (`key:val`) or JSON form (`"key": "val"`).
@(private = "file")
gemini_field_value :: proc(text, key: string) -> (string, bool) {
	idx := 0
	for {
		rel := strings.index(text[idx:], key)
		if rel < 0 do return "", false
		pos := idx + rel
		// Word boundary check before key
		if pos > 0 {
			prev := text[pos - 1]
			if (prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z') || (prev >= '0' && prev <= '9') || prev == '_' {
				idx = pos + len(key)
				continue
			}
		}
		p := pos + len(key)
		if p < len(text) && text[p] == '"' do p += 1
		for p < len(text) && (text[p] == ' ' || text[p] == '\t') do p += 1
		if p >= len(text) || text[p] != ':' {
			idx = pos + len(key)
			continue
		}
		p += 1
		for p < len(text) && (text[p] == ' ' || text[p] == '\t') do p += 1
		if p < len(text) && text[p] == '"' do p += 1
		e := p
		for e < len(text) && text[e] != ' ' && text[e] != '\t' && text[e] != '\n' && text[e] != '\r' &&
		    text[e] != ']' && text[e] != '"' && text[e] != ',' && text[e] != '}' {
			e += 1
		}
		if e > p do return text[p:e], true
		idx = pos + len(key)
	}
}

// Extracts a quota/rate-limit reset unix timestamp from agy error text.
gemini_reset_at_from :: proc(text: string, now: i64) -> (i64, bool) {
	if ts, ok := gemini_field_value(text, "quotaResetTimeStamp"); ok {
		if u, uok := gemini_parse_iso8601_utc(ts); uok do return u, true
	}
	for key in ([?]string{"quotaResetDelay", "retryDelay"}) {
		if d, ok := gemini_field_value(text, key); ok {
			if secs, sok := gemini_parse_go_duration(d); sok do return now + secs, true
		}
	}
	if i := strings.index(text, "Resets in "); i >= 0 {
		if secs, sok := gemini_parse_go_duration(text[i + len("Resets in "):]); sok do return now + secs, true
	}
	low := strings.to_lower(text, context.temp_allocator)
	return limit_parse_reset(text, low, now)
}

// Finds balanced `{ "error": ... }` JSON bodies inside raw agy error text.
@(private = "file")
gemini_next_error_json :: proc(text: string, from: int) -> (body: string, next: int, ok: bool) {
	p := from
	for p < len(text) {
		rel := strings.index_byte(text[p:], '{')
		if rel < 0 do return "", len(text), false
		start := p + rel
		// Quick check that `"error"` follows near the opening brace
		q := start + 1
		for q < len(text) && (text[q] == ' ' || text[q] == '\t' || text[q] == '\n' || text[q] == '\r') do q += 1
		if !strings.has_prefix(text[q:], `"error"`) {
			p = start + 1
			continue
		}
		depth := 0
		in_str := false
		esc := false
		for i := start; i < len(text); i += 1 {
			ch := text[i]
			if in_str {
				if esc { esc = false }
				else if ch == '\\' { esc = true }
				else if ch == '"' { in_str = false }
				continue
			}
			if ch == '"' { in_str = true }
			else if ch == '{' { depth += 1 }
			else if ch == '}' {
				depth -= 1
				if depth == 0 do return text[start:i + 1], i + 1, true
			}
		}
		return "", len(text), false
	}
	return "", len(text), false
}

// Extracts `VALIDATION_REQUIRED` + `validation_url` from a 403 PERMISSION_DENIED error body or text.
@(private = "file")
gemini_extract_validation_url :: proc(text: string) -> (is_validation: bool, url: string) {
	pos := 0
	for {
		body, next, ok := gemini_next_error_json(text, pos)
		if !ok do break
		pos = next
		val, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
		if err != .None do continue
		root, is_o := val.(json.Object)
		if !is_o do continue
		eo, has_e := root["error"].(json.Object)
		if !has_e do continue
		if json_obj_int(eo, "code", 0) != 403 || json_obj_str(eo, "status", "") != "PERMISSION_DENIED" do continue
		details, has_d := eo["details"].(json.Array)
		if !has_d do continue
		for dv in details {
			do_, is_do := dv.(json.Object)
			if !is_do do continue
			if json_obj_str(do_, "@type", "") == "type.googleapis.com/google.rpc.ErrorInfo" &&
			   json_obj_str(do_, "domain", "") == "cloudcode-pa.googleapis.com" &&
			   json_obj_str(do_, "reason", "") == "VALIDATION_REQUIRED" {
				vurl := ""
				if mo, has_m := do_["metadata"].(json.Object); has_m {
					cand := strings.trim_space(json_obj_str(mo, "validation_url", ""))
					if strings.has_prefix(cand, "https://") || strings.has_prefix(cand, "http://") do vurl = cand
				}
				return true, vurl
			}
		}
	}
	// Go map fallback: `reason:VALIDATION_REQUIRED` + `validation_url:https://...`
	if strings.contains(text, "VALIDATION_REQUIRED") &&
	   (strings.contains(text, "PERMISSION_DENIED") || strings.contains(text, "cloudcode-pa.googleapis.com")) {
		vurl := ""
		if cand, ok := gemini_field_value(text, "validation_url"); ok {
			if strings.has_prefix(cand, "https://") || strings.has_prefix(cand, "http://") do vurl = cand
		}
		return true, vurl
	}
	return false, ""
}

@(private = "file")
gemini_is_quota_exhausted :: proc(text: string) -> bool {
	if reason, ok := gemini_field_value(text, "reason"); ok && reason == "QUOTA_EXHAUSTED" do return true
	if strings.contains(text, "QUOTA_EXHAUSTED") do return true
	low := strings.to_lower(text, context.temp_allocator)
	return limit_text_is_limit(low)
}

@(private = "file")
gemini_is_invalid_thinking_sig :: proc(text: string) -> bool {
	if !strings.contains(text, "messages.") || !strings.contains(text, ".content.") do return false
	return strings.contains(text, ".thinking.signature: Field required") ||
	       strings.contains(text, ": Invalid `signature` in `thinking` block")
}

@(private = "file")
gemini_is_invalid_media :: proc(text: string) -> bool {
	if strings.contains(text, "Unable to process input: the file or media data is empty, corrupted, or malformed.") {
		return true
	}
	if strings.contains(text, "INVALID_ARGUMENT") && strings.contains(text, "reason:INVALID_MEDIA") {
		return true
	}
	pos := 0
	for {
		body, next, ok := gemini_next_error_json(text, pos)
		if !ok do break
		pos = next
		val, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
		if err != .None do continue
		root, is_o := val.(json.Object)
		if !is_o do continue
		eo, has_e := root["error"].(json.Object)
		if !has_e do continue
		if json_obj_int(eo, "code", 0) != 400 || json_obj_str(eo, "status", "") != "INVALID_ARGUMENT" do continue
		details, has_d := eo["details"].(json.Array)
		if !has_d do continue
		for dv in details {
			do_, is_do := dv.(json.Object)
			if !is_do do continue
			if json_obj_str(do_, "@type", "") == "type.googleapis.com/google.rpc.ErrorInfo" &&
			   json_obj_str(do_, "reason", "") == "INVALID_MEDIA" {
				return true
			}
		}
	}
	return false
}

@(private = "file")
gemini_is_transport_error :: proc(text: string) -> bool {
	if strings.contains(text, "There was a network issue connecting to the server, please try again.") do return true
	has_prefix := strings.contains(text, "stream reading error:") || strings.contains(text, "request failed: Post \"http") || strings.contains(text, "request failed: Get \"http")
	if !has_prefix do return false
	for tok in ([?]string{
		"unexpected EOF", "EOF", "connection reset by peer", "broken pipe",
		"network is unreachable", "no such host", "TLS handshake timeout",
		"i/o timeout", "context deadline exceeded", "connection refused",
		"use of closed network connection",
	}) {
		if strings.contains(text, tok) do return true
	}
	return false
}

// Classifies an `agy` error string (from stdout warning chunk, JSON-RPC error, stderr, or SQLite
// session log) and stopReason into a structured failure. Temp-allocated strings.
gemini_classify_failure_text :: proc(text, stop_reason: string, reached_model: bool, now: i64) -> (f: Gemini_Failure) {
	if len(text) == 0 && stop_reason != "refusal" do return {}

	// 0. Content safety filter: Gemini refused to generate the reply, and agy exhausts its own retries
	// (~4 of them, minutes of silent "Thinking") before this surfaces. Catch it before the `refusal`
	// branch so a filtered turn is not misread as a spent quota. Not poisoned (the saved session is
	// fine) and not auto-continued (a retry hits the same filter); the content itself is what it blocks.
	if strings.contains(text, "blocked by content safety filters") {
		return Gemini_Failure{
			kind    = .Content_Blocked,
			message = GEMINI_CONTENT_BLOCKED_MSG,
		}
	}

	// 1. Quota exhausted (agy maps QUOTA_EXHAUSTED stop reason to `refusal`).
	if stop_reason == "refusal" || gemini_is_quota_exhausted(text) {
		at, known := gemini_reset_at_from(text, now)
		msg := "You have reached your Gemini quota for this period."
		if known && at > now {
			tbuf: [32]u8
			when_str := limit_format_time(tbuf[:], at, now)
			if len(when_str) > 0 do msg = fmt.tprintf("You have reached your Gemini quota for this period. Resets at %s.", when_str)
		}
		return Gemini_Failure{
			kind        = .Quota_Exhausted,
			message     = msg,
			quota_hit   = true,
			reset_at    = at,
			reset_known = known,
		}
	}

	// 2. Poisoned session: invalid thinking signature.
	if gemini_is_invalid_thinking_sig(text) {
		return Gemini_Failure{
			kind     = .Poisoned_Thinking_Signature,
			message  = "Gemini's saved conversation can no longer be sent. Your next message will start a fresh session with this thread's context.",
			poisoned = true,
		}
	}

	// 3. Poisoned session: inline media budget exceeded.
	if strings.contains(text, "mediaresolve: request inline media budget exceeded") {
		return Gemini_Failure{
			kind     = .Poisoned_Media_Budget,
			message  = "Gemini's saved conversation has more media than it can send. Your next message will start a fresh session with this thread's context.",
			poisoned = true,
		}
	}

	// 4. Account verification required (403 PERMISSION_DENIED + VALIDATION_REQUIRED).
	if is_val, vurl := gemini_extract_validation_url(text); is_val {
		msg := len(vurl) > 0 ? fmt.tprintf("Verify your Google account, then retry this turn.\n%s", vurl) : "Verify your Google account, then retry this turn."
		return Gemini_Failure{
			kind             = .Validation_Required,
			message          = msg,
			verification_url = vurl,
		}
	}

	// 5. Poisoned session: invalid / corrupted media in saved history.
	if gemini_is_invalid_media(text) {
		return Gemini_Failure{
			kind     = .Poisoned_Media,
			message  = "Gemini's saved conversation contains unreadable media and can no longer be sent. Your next message will start a fresh session with this thread's context.",
			poisoned = true,
		}
	}

	// 6. Stream idle timeout.
	if strings.contains(text, "request failed: stream idle timeout") {
		return Gemini_Failure{
			kind         = .Stream_Idle_Timeout,
			message      = "Gemini timed out waiting for a response. Retry this turn.",
			can_continue = reached_model,
		}
	}

	// 7. Transport / EOF network drop.
	if gemini_is_transport_error(text) {
		return Gemini_Failure{
			kind         = .Transport_Error,
			message      = "Network issue connecting to Gemini. Retry this turn.",
			can_continue = reached_model,
		}
	}

	// 8. Transient model 404.
	if gemini_model_missing(text) {
		return Gemini_Failure{
			kind         = .Transient_Not_Found,
			message      = text,
			can_continue = reached_model,
		}
	}

	return {}
}

// "INVALID_ARGUMENT (code 400): ...": how agy words a refused request. Prose never starts like it.
@(private = "file")
gemini_is_status_line :: proc(s: string) -> bool {
	i := 0
	for i < len(s) && ((s[i] >= 'A' && s[i] <= 'Z') || s[i] == '_') do i += 1
	if i < 2 || !strings.has_prefix(s[i:], " (code ") do return false
	i += len(" (code ")
	digits := i
	for i < len(s) && s[i] >= '0' && s[i] <= '9' do i += 1
	return i > digits && strings.has_prefix(s[i:], "):")
}

// Does a warning chunk from `agy` carry a silent turn failure (not reply prose)?
gemini_warning_chunk_failure :: proc(txt: string, reached_model: bool, now: i64) -> (detail: string, f: Gemini_Failure, matched: bool) {
	if i := strings.index(txt, "agent executor error:"); i >= 0 {
		d := strings.trim_space(txt[i + len("agent executor error:"):])
		return d, gemini_classify_failure_text(d, "", reached_model, now), true
	}
	trimmed := strings.trim_space(txt)
	if strings.has_prefix(trimmed, "⚠") {
		d := strings.trim_space(strings.trim_prefix(strings.trim_prefix(trimmed, "⚠"), "\uFE0F"))
		if gemini_model_missing(d) do return d, gemini_classify_failure_text(d, "", reached_model, now), true
		cf := gemini_classify_failure_text(d, "", reached_model, now)
		if cf.kind != .None || gemini_is_status_line(d) do return d, cf, true
	}
	return "", {}, false
}

// ── Read-only SQLite session log inspection ──────────────────────────────────

// Test hook: override the root directory holding `conversations/<sid>.db` so unit tests
// never touch the real `~/.gemini` directory.
@(thread_local) g_gemini_db_dir_override: string

GEMINI_ERROR_STEP_TYPE   :: i64(17)  // CORTEX_STEP_TYPE_ERROR_MESSAGE
GEMINI_SYSTEM_STEP_TYPE  :: i64(101) // CORTEX_STEP_TYPE_SYSTEM_MESSAGE: agy's own interjection, not a reply
GEMINI_DB_PAYLOAD_LIMIT  :: i64(16_384)

// One line for a turn Gemini's content-safety filter blocked, surfaced both at end of turn and when a
// doom loop is cut short mid-turn (acp_job_tick). agy retries a blocked call ~4 times (minutes of silent
// "Thinking") before this would otherwise surface.
GEMINI_CONTENT_BLOCKED_MSG :: "Gemini's safety filter blocked its reply. This can misfire on coding or security questions. Rephrase and send again, or switch this chat to another model."

// How many content-safety blocks at the tail of one turn mean a doom loop rather than a transient block.
// agy retries a blocked model call ~4 times; a chat whose every planner step is filtered never recovers
// and blocks far past that. Observed transient blocks recover within 4; this is double, so a turn that
// would have recovered is never cut short.
GEMINI_SAFETY_STREAK_LIMIT :: 8

@(private = "file")
gemini_sid_safe :: proc(sid: string) -> bool {
	if len(sid) == 0 || len(sid) > 128 do return false
	for b in transmute([]u8)sid {
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_'
		if !ok do return false
	}
	return true
}

// Resolves the unlinked SQLite session file for `sid`, refusing symlinks on the file or its directory.
@(private = "file")
gemini_session_db_path :: proc(sid: string, allocator := context.temp_allocator) -> (string, bool) {
	if !gemini_sid_safe(sid) do return "", false
	if len(g_gemini_db_dir_override) > 0 {
		p := fmt.aprintf("%s/%s.db", strings.trim_right(g_gemini_db_dir_override, "/\\"), sid, allocator = allocator)
		if fi, err := os.lstat(p, context.temp_allocator); err == nil && fi.type == .Regular do return p, true
		return "", false
	}
	when ODIN_TEST {
		// Never touch a developer's real ~/.gemini during unit tests unless overridden.
		return "", false
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do home = os.get_env("USERPROFILE", context.temp_allocator)
	if len(home) == 0 do return "", false
	home = strings.trim_right(home, "/\\")
	for sub in ([2]string{".gemini/antigravity-cli/conversations", ".gemini/antigravity-acp/conversations"}) {
		dir := fmt.tprintf("%s/%s", home, sub)
		if dfi, derr := os.lstat(dir, context.temp_allocator); derr != nil || dfi.type != .Directory do continue
		p := fmt.aprintf("%s/%s.db", dir, sid, allocator = allocator)
		if fi, err := os.lstat(p, context.temp_allocator); err == nil && fi.type == .Regular do return p, true
	}
	return "", false
}

@(private = "file")
gemini_db_open_readonly :: proc(path: string) -> Sqlite3 {
	db: Sqlite3
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if sqlite3_open_v2(cpath, &db, c.int(SQLITE_OPEN_READONLY), nil) != SQLITE_OK {
		if db != nil do sqlite3_close_v2(db)
		return nil
	}
	sqlite3_busy_timeout(db, 100)
	return db
}

// Returns the latest step index in agy's session DB before a prompt starts (-1 if absent/unreadable).
gemini_session_db_last_idx :: proc(sid: string) -> i64 {
	path, ok := gemini_session_db_path(sid)
	if !ok do return -1
	db := gemini_db_open_readonly(path)
	if db == nil do return -1
	defer sqlite3_close_v2(db)
	st := sq_prepare(db, "SELECT COALESCE(max(idx), -1) FROM steps")
	if st == nil do return -1
	defer sqlite3_finalize(st)
	if sqlite3_step(st) == SQLITE_ROW do return sqlite3_column_int64(st, 0)
	return -1
}

// Checks whether the prompt that started after `start_idx` ended with a CORTEX_STEP_TYPE_ERROR_MESSAGE
// step in agy's SQLite session log. `message` is the line to show ("" = none readable), `detail` all of
// the error's text, for gemini_classify_failure_text. Both temp-allocated.
gemini_session_db_error_after :: proc(sid: string, start_idx: i64) -> (message, detail: string, found: bool) {
	path, ok := gemini_session_db_path(sid)
	if !ok do return "", "", false
	db := gemini_db_open_readonly(path)
	if db == nil do return "", "", false
	defer sqlite3_close_v2(db)
	st := sq_prepare(db, "SELECT step_type, substr(step_payload, 1, ?1) FROM steps WHERE idx > ?2 ORDER BY idx DESC LIMIT 1")
	if st == nil do return "", "", false
	defer sqlite3_finalize(st)
	sqlite3_bind_int64(st, 1, GEMINI_DB_PAYLOAD_LIMIT)
	sqlite3_bind_int64(st, 2, start_idx)
	if sqlite3_step(st) != SQLITE_ROW do return "", "", false
	step_type := sqlite3_column_int64(st, 0)
	if step_type != GEMINI_ERROR_STEP_TYPE do return "", "", false
	ptr := sqlite3_column_text(st, 1)
	n := int(sqlite3_column_bytes(st, 1))
	if ptr == nil || n <= 0 do return "", "", true
	message, detail = gemini_error_step_text(ptr[:n])
	return message, detail, true
}

// Counts the content-safety blocks at the tail of this turn (idx > start_idx) with no genuine model
// reply since. agy logs each blocked attempt as a PLANNER_RESPONSE plus an ERROR_MESSAGE pair and injects
// its own SYSTEM_MESSAGE steps between retries; this counts only ERROR_MESSAGE blocks (one per retry),
// skips the system interjections, and stops at the first step that is neither a block nor an interjection
// (a real reply), so a turn that recovered reads as 0. Walks only the recent window. Read-only; refuses
// symlinks. acp_job_tick uses it to end a doom loop instead of waiting out agy's minutes of retries.
gemini_session_db_safety_streak :: proc(sid: string, start_idx: i64) -> (streak: int) {
	path, ok := gemini_session_db_path(sid)
	if !ok do return 0
	db := gemini_db_open_readonly(path)
	if db == nil do return 0
	defer sqlite3_close_v2(db)
	st := sq_prepare(db, "SELECT step_type, substr(step_payload, 1, ?1) FROM steps WHERE idx > ?2 ORDER BY idx DESC LIMIT 64")
	if st == nil do return 0
	defer sqlite3_finalize(st)
	sqlite3_bind_int64(st, 1, GEMINI_DB_PAYLOAD_LIMIT)
	sqlite3_bind_int64(st, 2, start_idx)
	for sqlite3_step(st) == SQLITE_ROW {
		step_type := sqlite3_column_int64(st, 0)
		if step_type == GEMINI_SYSTEM_STEP_TYPE do continue // agy's own line between retries: neither block nor reply
		ptr := sqlite3_column_text(st, 1)
		n := int(sqlite3_column_bytes(st, 1))
		// The phrase is plain ASCII inside the protobuf string field, so a raw substring match is enough.
		if ptr == nil || n <= 0 || !strings.contains(string(ptr[:n]), "blocked by content safety filters") {
			break // a genuine model reply (or unreadable step) since the last block: not stuck
		}
		if step_type == GEMINI_ERROR_STEP_TYPE do streak += 1
	}
	return streak
}

// The text of an error step. The payload is a protobuf: field 24 (the error step) > 3 (the error) >
// 2 the message, 9 the same in full, 1 a general line, 3 the HTTP reply, 5 its JSON body (agy 1.6.4).
// Anything else in it is IDs and timestamps, never shown.
gemini_error_step_text :: proc(payload: []u8) -> (message, detail: string) {
	step, _ := pb_bytes_field(payload, 24)
	e, ok := pb_bytes_field(step, 3)
	if !ok {
		plain := string(payload)
		if !utf8.valid_string(plain) do return "", ""
		for ch in payload do if ch < 0x20 && ch != '\n' && ch != '\t' && ch != '\r' do return "", ""
		plain = strings.clone(strings.trim_space(plain), context.temp_allocator)
		return plain, plain
	}
	sb := strings.builder_make(context.temp_allocator)
	for f in ([?]int{2, 9, 1, 3, 5}) {
		raw, has := pb_bytes_field(e, f)
		if !has do continue
		txt := strings.trim_space(strings.to_valid_utf8(string(raw), "", context.temp_allocator))
		if len(txt) == 0 do continue
		if len(message) == 0 && f != 3 && f != 5 do message = strings.clone(txt, context.temp_allocator)
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, txt)
	}
	return message, strings.to_string(sb)
}

@(private = "file")
pb_varint :: proc(b: []u8, at: int) -> (v: u64, next: int, ok: bool) {
	for i in 0 ..< 10 {
		if at + i >= len(b) do return 0, at, false
		v |= u64(b[at + i] & 0x7f) << uint(7 * i)
		if b[at + i] < 0x80 do return v, at + i + 1, true
	}
	return 0, at, false
}

// The first length-delimited field `want` of a protobuf message. A field cut short by
// GEMINI_DB_PAYLOAD_LIMIT gives what is there.
@(private = "file")
pb_bytes_field :: proc(b: []u8, want: int) -> ([]u8, bool) {
	p := 0
	for p < len(b) {
		tag, after, ok := pb_varint(b, p)
		if !ok || tag >> 3 == 0 do return nil, false
		p = after
		switch tag & 7 {
		case 0:
			_, p, ok = pb_varint(b, p)
			if !ok do return nil, false
		case 1: p += 8
		case 5: p += 4
		case 2:
			n: u64
			n, p, ok = pb_varint(b, p)
			if !ok do return nil, false
			end := p + int(min(n, u64(len(b) - p)))
			if tag >> 3 == u64(want) do return b[p:end], true
			p = end
		case: return nil, false
		}
	}
	return nil, false
}

// ── Subagents & native swarm visibility ──────────────────────────────────────

Agy_Child_Launch :: struct {
	role:   string,
	prompt: string,
}

AGY_MAX_SWARM_LAUNCHES :: 64

// True when `s` is a canonical 36-byte UUID (`8-4-4-4-12` hex).
agy_is_uuid :: proc(s: string) -> bool {
	if len(s) != 36 do return false
	for ch, i in transmute([]u8)s {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if ch != '-' do return false
			continue
		}
		is_hex := (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F')
		if !is_hex do return false
	}
	return true
}

// `agy acp` forwards concurrent child subagent tool calls onto the root session with
// `toolCallId = "<childConversationId>:<toolCallId>"`. Returns childConversationId when valid
// and distinct from `session_id`.
agy_child_tool_session_id :: proc(tool_call_id, session_id: string) -> (string, bool) {
	sep := strings.index_byte(tool_call_id, ':')
	if sep <= 0 || sep + 1 >= len(tool_call_id) do return "", false
	suffix := strings.trim_space(tool_call_id[sep + 1:])
	if len(suffix) == 0 do return "", false
	prefix := tool_call_id[:sep]
	if !agy_is_uuid(prefix) do return "", false
	if strings.equal_fold(prefix, strings.trim_space(session_id)) do return "", false
	return prefix, true
}

@(private = "file")
agy_meta_is_mcp :: proc(upd: json.Object) -> bool {
	if mv, has := upd["_meta"]; has {
		if mo, ok := mv.(json.Object); ok do return json_obj_bool(mo, "is_mcp_tool_call", false)
	}
	return false
}

// Identifies native `agy` swarm coordination tools (never MCP tools of the same name).
agy_identify_swarm_tool :: proc(title, kind: string, raw_input, upd: json.Object) -> (tool, action: string, ok: bool) {
	if upd != nil && agy_meta_is_mcp(upd) do return "", "", false
	if upd != nil {
		if mv, has_m := upd["_meta"].(json.Object); has_m {
			if ag, has_a := mv["antigravity"].(json.Object); has_a {
				if sw, has_s := ag["swarm"].(json.Object); has_s {
					t := json_obj_str(sw, "tool", "")
					switch t {
					case "swarm", "post_message", "read_board", "swarm_wait":
						act := strings.trim_space(json_obj_str(sw, "action", ""))
						if len(act) == 0 && raw_input != nil do act = strings.trim_space(json_obj_str(raw_input, "action", ""))
						return t, act, true
					}
				}
			}
		}
	}
	t := ""
	switch strings.trim_space(title) {
	case "Running swarm", "Run swarm?", "Run swarm":
		t = "swarm"
	case "Running post_message", "Run post_message?", "Run post_message":
		t = "post_message"
	case "Running read_board", "Run read_board?", "Run read_board":
		t = "read_board"
	case "Running swarm_wait", "Run swarm_wait?", "Run swarm_wait":
		t = "swarm_wait"
	}
	if len(t) == 0 do return "", "", false
	if (t == "swarm" || t == "post_message") && len(kind) > 0 && kind != "other" do return "", "", false
	if t == "read_board" && len(kind) > 0 && kind != "other" && kind != "read" do return "", "", false
	if t == "swarm_wait" && len(kind) > 0 && kind != "other" && kind != "think" do return "", "", false
	act := raw_input != nil ? strings.trim_space(json_obj_str(raw_input, "action", "")) : ""
	return t, act, true
}

// Human-readable step label for native `agy` swarm tools.
agy_swarm_tool_label :: proc(title, kind: string, raw_input, upd: json.Object) -> (string, bool) {
	tool, act, ok := agy_identify_swarm_tool(title, kind, raw_input, upd)
	if !ok do return "", false
	clean_handle :: proc(s: string) -> string { return strings.trim_prefix(strings.trim_space(s), "@") }
	clean_chan :: proc(s: string) -> string { return strings.trim_prefix(strings.trim_space(s), "#") }
	switch tool {
	case "swarm":
		name := raw_input != nil ? clean_handle(json_obj_str(raw_input, "name", "")) : ""
		switch strings.to_lower(act, context.temp_allocator) {
		case "add":
			tasks_n := 0
			if raw_input != nil {
				if tv, has := raw_input["tasks"].(json.Array); has do tasks_n = len(tv)
			}
			n := raw_input != nil ? json_obj_int(raw_input, "n", 0) : 0
			count := max(tasks_n, n)
			if count > 1 && len(name) > 0 do return fmt.tprintf("Add %d swarm workers (@%s-1..%d)", count, name, count), true
			if count > 1 do return fmt.tprintf("Add %d swarm workers", count), true
			return len(name) > 0 ? fmt.tprintf("Add swarm worker @%s", name) : "Add swarm worker", true
		case "kill":
			return len(name) > 0 ? fmt.tprintf("Stop swarm worker @%s", name) : "Stop swarm worker", true
		case "status":
			return "Check swarm status", true
		case "models":
			return "List swarm models", true
		case "model":
			model := raw_input != nil ? strings.trim_space(json_obj_str(raw_input, "model", "")) : ""
			if len(name) > 0 && len(model) > 0 do return fmt.tprintf("Switch @%s model to %s", name, model), true
			if len(name) > 0 do return fmt.tprintf("Switch swarm model for @%s", name), true
			if len(model) > 0 do return fmt.tprintf("Switch swarm model to %s", model), true
			return "Switch swarm model", true
		case "title":
			st := raw_input != nil ? strings.trim_space(json_obj_str(raw_input, "title", "")) : ""
			return len(st) > 0 ? fmt.tprintf("Set swarm title \"%s\"", st) : "Set swarm title", true
		case "channel":
			op := raw_input != nil ? strings.trim_space(json_obj_str(raw_input, "op", "")) : ""
			ch := raw_input != nil ? clean_chan(json_obj_str(raw_input, "channel", "")) : ""
			if len(op) > 0 && len(ch) > 0 do return fmt.tprintf("Swarm channel %s #%s", op, ch), true
			if len(op) > 0 do return fmt.tprintf("Swarm channel %s", op), true
			return "Manage swarm channels", true
		case "join":
			sw := raw_input != nil ? strings.trim_space(json_obj_str(raw_input, "swarm", "")) : ""
			return len(sw) > 0 ? fmt.tprintf("Join swarm %s", sw) : "Join swarm", true
		case:
			return "Run swarm", true
		}
	case "post_message":
		ch := raw_input != nil ? clean_chan(json_obj_str(raw_input, "channel", "")) : ""
		return len(ch) > 0 && ch != "main" ? fmt.tprintf("Post to #%s", ch) : "Post to swarm board", true
	case "read_board":
		if raw_input != nil && json_obj_bool(raw_input, "status", false) do return "Read swarm status", true
		ch := raw_input != nil ? clean_chan(json_obj_str(raw_input, "channel", "")) : ""
		return len(ch) > 0 && ch != "main" && ch != "*" ? fmt.tprintf("Read #%s", ch) : "Read swarm board", true
	case "swarm_wait":
		return "Wait for swarm board", true
	}
	return "", false
}

// True when this tool call launches one or more native subagents or swarm workers.
agy_is_subagent_launch :: proc(t: ^Acp_Tool, raw_input, upd: json.Object) -> bool {
	if t.kind == "subagent" || t.mcp_tool == "invoke_subagent" do return true
	if upd != nil && agy_meta_is_mcp(upd) do return false
	if len(t.kind) > 0 && t.kind != "other" do return false
	if sw_tool, sw_act, is_sw := agy_identify_swarm_tool(t.title, t.kind, raw_input, upd); is_sw {
		return sw_tool == "swarm" && strings.equal_fold(sw_act, "add")
	}
	switch strings.trim_space(t.title) {
	case "Running start_subagent", "Run start_subagent?", "Running invoke_subagent", "Run invoke_subagent?", "Run invoke_subagent":
		return true
	}
	return strings.contains(t.title, "invoke_subagent") || strings.contains(t.title, "start_subagent")
}

// Extracts one or more child launches from `invoke_subagent`, `start_subagent`, or `swarm(action:"add")`.
// Temp-allocated slice.
agy_extract_subagent_launches :: proc(raw_input: json.Object, fallback_title: string, allocator := context.temp_allocator) -> []Agy_Child_Launch {
	out := make([dynamic]Agy_Child_Launch, 0, 4, allocator)
	if raw_input != nil {
		// 1. Batch Subagents: [{Role, Prompt}, ...]
		if sarr, has_s := raw_input["Subagents"].(json.Array); has_s && len(sarr) > 0 {
			for item in sarr {
				so, is_o := item.(json.Object)
				if !is_o do continue
				role := strings.trim_space(json_obj_str(so, "Role", json_obj_str(so, "role", "subagent")))
				prompt := strings.trim_space(json_obj_str(so, "Prompt", json_obj_str(so, "prompt", "")))
				if len(role) == 0 do role = "subagent"
				append(&out, Agy_Child_Launch{role = role, prompt = prompt})
			}
			if len(out) > 0 do return out[:]
		}
		// 2. Native swarm add: {action:"add", name, role, brief, n, tasks}
		if strings.equal_fold(strings.trim_space(json_obj_str(raw_input, "action", "")), "add") {
			base := strings.trim_prefix(strings.trim_space(json_obj_str(raw_input, "name", "")), "@")
			brief := strings.trim_space(json_obj_str(raw_input, "brief", ""))
			r_val := strings.trim_space(json_obj_str(raw_input, "role", ""))
			role_suf := len(r_val) > 0 && r_val != "worker" ? fmt.tprintf(" (%s)", r_val) : ""
			tasks_arr, _ := raw_input["tasks"].(json.Array)
			req_n := json_obj_int(raw_input, "n", 0)
			count := clamp(max(len(tasks_arr), req_n, 1), 1, AGY_MAX_SWARM_LAUNCHES)
			for idx in 0 ..< count {
				task := ""
				if idx < len(tasks_arr) {
					if ts, is_s := tasks_arr[idx].(json.String); is_s do task = strings.trim_space(ts)
				}
				prompt := len(brief) > 0 && len(task) > 0 ? fmt.tprintf("%s\n\n%s", brief, task) : (len(task) > 0 ? task : brief)
				role: string
				if count == 1 {
					role = len(base) > 0 ? fmt.tprintf("@%s%s", base, role_suf) : fmt.tprintf("Swarm worker%s", role_suf)
				} else {
					role = len(base) > 0 ? fmt.tprintf("@%s-%d%s", base, idx + 1, role_suf) : fmt.tprintf("Swarm worker %d%s", idx + 1, role_suf)
				}
				append(&out, Agy_Child_Launch{role = role, prompt = prompt})
			}
			return out[:]
		}
		// 3. Flat {Role, Prompt} / {TypeName, description}
		role := strings.trim_space(json_obj_str(raw_input, "Role", ""))
		if len(role) == 0 do role = strings.trim_space(json_obj_str(raw_input, "role", ""))
		if len(role) == 0 do role = strings.trim_space(json_obj_str(raw_input, "TypeName", ""))
		prompt := strings.trim_space(json_obj_str(raw_input, "Prompt", ""))
		if len(prompt) == 0 do prompt = strings.trim_space(json_obj_str(raw_input, "prompt", ""))
		if len(prompt) == 0 do prompt = strings.trim_space(json_obj_str(raw_input, "description", ""))
		if len(role) > 0 || len(prompt) > 0 {
			if len(role) == 0 do role = "subagent"
			append(&out, Agy_Child_Launch{role = role, prompt = prompt})
			return out[:]
		}
	}
	append(&out, Agy_Child_Launch{role = "subagent", prompt = strings.trim_space(fallback_title)})
	return out[:]
}

// ── Workspace + attachment-scoped fs/read_text_file ──────────────────────────

ACP_CLIENT_FILE_MAX_BYTES :: 8 * 1024 * 1024

@(private = "file")
acp_fp_clean :: proc(p: string) -> string {
	s, _ := filepath.clean(p, context.temp_allocator)
	return s
}

@(private = "file")
acp_fp_join :: proc(a, b: string) -> string {
	s, _ := filepath.join({a, b}, context.temp_allocator)
	return s
}

@(private = "file")
acp_path_inside_root :: proc(root, candidate: string) -> bool {
	if len(root) == 0 || len(candidate) == 0 do return false
	r := strings.trim_right(acp_fp_clean(root), "/\\")
	c := strings.trim_right(acp_fp_clean(candidate), "/\\")
	if len(r) == 0 do r = "/"
	if c == r do return true
	if r == "/" do return strings.has_prefix(c, "/")
	if !strings.has_prefix(c, r) do return false
	return len(c) > len(r) && (c[len(r)] == '/' || c[len(r)] == '\\')
}

// Resolves all symlinks along `path` (including intermediate directories and the final component).
// Works identically on macOS (/tmp -> /private/tmp), Linux, and Windows.
@(private = "file")
acp_canonical_path :: proc(path: string, allocator := context.temp_allocator) -> (string, bool) {
	if len(path) == 0 do return "", false
	abs, aerr := os.get_absolute_path(path, context.temp_allocator)
	if aerr != nil do abs = acp_fp_clean(path)
	cur := acp_fp_clean(abs)
	cur, _ = strings.replace_all(cur, "\\", "/", context.temp_allocator)
	hops := 0
	for {
		// Split into volume/root + relative parts and walk from top down.
		vol := filepath.volume_name(cur)
		rest := cur[len(vol):]
		has_lead := len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\')
		rest = strings.trim_left(rest, "/\\")
		prefix := has_lead ? fmt.tprintf("%s/", vol) : vol
		restarted := false
		parts := strings.split(rest, "/", context.temp_allocator)
		built := prefix
		for part, idx in parts {
			if len(part) == 0 || part == "." do continue
			next := len(built) == 0 || strings.has_suffix(built, "/") ? fmt.tprintf("%s%s", built, part) : fmt.tprintf("%s/%s", built, part)
			lfi, lerr := os.lstat(next, context.temp_allocator)
			if lerr != nil do return "", false
			if lfi.type == .Symlink {
				hops += 1
				if hops > 32 do return "", false
				tgt, terr := os.read_link(next, context.temp_allocator)
				if terr != nil do return "", false
				base := filepath.is_abs(tgt) ? tgt : acp_fp_join(built, tgt)
				if idx + 1 < len(parts) {
					tail := strings.join(parts[idx + 1:], "/", context.temp_allocator)
					cur = acp_fp_clean(acp_fp_join(base, tail))
				} else {
					cur = acp_fp_clean(base)
				}
				cur, _ = strings.replace_all(cur, "\\", "/", context.temp_allocator)
				restarted = true
				break
			}
			built = next
		}
		if !restarted do return strings.clone(acp_fp_clean(built), allocator), true
	}
}

// Resolves symlinks on `req_path` (relative to `cwd` if not absolute) and verifies it stays
// inside `cwd` or one of `add_dirs`. Returns canonical path on success.
acp_resolve_client_file_path :: proc(cwd: string, add_dirs: []string, req_path: string, allocator := context.temp_allocator) -> (string, bool) {
	if len(req_path) == 0 do return "", false
	resolved: string
	if filepath.is_abs(req_path) {
		resolved = acp_fp_clean(req_path)
	} else if len(cwd) > 0 {
		resolved = acp_fp_clean(acp_fp_join(cwd, req_path))
	} else {
		return "", false
	}
	real, rok := acp_canonical_path(resolved, context.temp_allocator)
	if !rok do return "", false
	roots := make([dynamic]string, 0, len(add_dirs) + 1, context.temp_allocator)
	if len(cwd) > 0 do append(&roots, cwd)
	for d in add_dirs do if len(d) > 0 do append(&roots, d)
	for root in roots {
		r_canon, r_ok := acp_canonical_path(root, context.temp_allocator)
		r_use := r_ok ? r_canon : acp_fp_clean(root)
		if acp_path_inside_root(r_use, real) {
			return strings.clone(real, allocator), true
		}
	}
	return "", false
}

// Serves a workspace+attachments-scoped `fs/read_text_file` JSON-RPC request.
// Returns (content, err_code, err_msg). `err_code == 0` means success.
acp_read_client_text_file :: proc(cwd: string, add_dirs: []string, params: json.Object, allocator := context.temp_allocator) -> (content: string, err_code: int, err_msg: string) {
	req_path := strings.trim_space(json_obj_str(params, "path", ""))
	if len(req_path) == 0 do return "", -32602, "Missing file path."
	full, allowed := acp_resolve_client_file_path(cwd, add_dirs, req_path, context.temp_allocator)
	if !allowed do return "", -32602, fmt.tprintf("Path '%s' is outside the session workspace.", req_path)
	fi, ferr := os.stat(full, context.temp_allocator)
	if ferr != nil do return "", -32002, fmt.tprintf("File '%s' not found.", req_path)
	if fi.type != .Regular || fi.size > ACP_CLIENT_FILE_MAX_BYTES {
		return "", -32602, fmt.tprintf("File '%s' is not a readable text file under %d bytes.", req_path, ACP_CLIENT_FILE_MAX_BYTES)
	}
	raw, rerr := os.read_entire_file(full, context.temp_allocator)
	if rerr != nil do return "", -32603, fmt.tprintf("Could not read '%s'.", req_path)
	txt := string(raw)
	if !utf8.valid_string(txt) do return "", -32602, fmt.tprintf("File '%s' is not a UTF-8 text file.", req_path)
	if strings.index_byte(txt, 0) >= 0 do return "", -32602, fmt.tprintf("File '%s' contains binary data.", req_path)

	has_line := false
	line_val := 1
	if lv, ok := params["line"]; ok {
		#partial switch x in lv {
		case json.Integer: line_val = max(1, int(x)); has_line = true
		case json.Float:   line_val = max(1, int(x)); has_line = true
		}
	}
	has_limit := false
	limit_val := 0
	if mv, ok := params["limit"]; ok {
		#partial switch x in mv {
		case json.Integer: limit_val = max(0, int(x)); has_limit = true
		case json.Float:   limit_val = max(0, int(x)); has_limit = true
		}
	}
	if !has_line && !has_limit do return strings.clone(txt, allocator), 0, ""

	lines := strings.split(txt, "\n", context.temp_allocator)
	start := min(len(lines), max(0, line_val - 1))
	end := has_limit ? min(len(lines), start + limit_val) : len(lines)
	return strings.join(lines[start:end], "\n", allocator), 0, ""
}
