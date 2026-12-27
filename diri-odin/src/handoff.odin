package diri

import "core:fmt"
import "core:slice"
import "core:strings"

// Cross-provider mid-thread context handoff:
//   1. Target-model-aware budget scaling up to 64 KiB (~16k tokens), subtracting prior native
//      session occupancy (for round-trip resumes), current prompt bytes, work reserve, and
//      attachment token allowance (~8k tokens per image, ~4k per non-image file).
//   2. Exact omitted-turn index ranges with a crisp on-demand `diri_read_session` recovery hint
//      for local threads so the new model never guesses or re-reads already-included turns.
//   3. Native multimodal carryover across provider switches: collects recent un-handed-off
//      still-existing image (and for Claude, valid PDF) attachments within both wire and token
//      budgets and passes them directly into the target provider's multimodal turn input.

HANDOFF_TOKEN_CAP          :: i64(16_384) // ~16k tokens max handoff history
HANDOFF_MAX_BYTES          :: 65_536      // 64 KiB cap (16k tokens * 4 bytes/token)
HANDOFF_DEFAULT_WINDOW     :: i64(128_000)
HANDOFF_WORK_RESERVE_MIN   :: i64(16_000)
HANDOFF_IMAGE_TOKENS       :: i64(8_192)  // ~8k tokens per image attachment
HANDOFF_FILE_TOKENS        :: i64(4_096)  // ~4k tokens per non-image file attachment
HANDOFF_NEW_COUNT          :: 4           // recent turns get a larger per-message cap
HANDOFF_NEW_BYTES_MAX      :: 16_384      // max per-message cap for the newest turns
HANDOFF_NEW_BYTES_MIN      :: 2_048
HANDOFF_OLD_BYTES_MAX      :: 4_096       // max per-message cap for older turns
HANDOFF_OLD_BYTES_MIN      :: 1_024
HANDOFF_MIN_MSG_ROOM       :: 96          // never emit tiny stub turns; mark them omitted instead
HANDOFF_CARRY_MAX_IMAGES   :: 4           // max carried-over images per switch
HANDOFF_CARRY_MAX_PDFS     :: 2           // max carried-over PDFs (Claude) per switch
HANDOFF_CARRY_MAX_TOKENS   :: i64(32_768) // cap token budget spent on carried media (~4 images)
HANDOFF_CARRY_LOOKBACK_MSG :: 12          // scan up to 12 most recent un-handed-off messages

Handoff_Budget_Input :: struct {
	window_tokens:      i64,  // target model's effective context window
	native_used_tokens: i64,  // prior native context occupancy on target session (0 if fresh)
	has_measured_usage: bool, // true when native_used_tokens came from provider telemetry
	user_prompt_bytes:  int,  // current user prompt UTF-8 bytes
	attachment_tokens:  i64,  // allowance for current + carried native attachments
}

Handoff_Write_Stats :: struct {
	included_count: int,
	omitted_count:  int,
	omitted_first:  int, // 0-based index, -1 if none
	omitted_last:   int, // 0-based index, -1 if none
}

Handoff_Plan :: struct {
	prompt:          string,   // effective prompt sent to target provider
	carried_media:   []string, // recent still-existing image/PDF paths carried natively across switch
	native_atts:     []string, // current attachments + carried_media for multimodal wire encoding
	is_handoff:      bool,     // true when cross-provider handoff or mid-thread sync ran
	budget_bytes:    int,      // dynamic handoff text budget applied
	window_tokens:   i64,      // resolved target context window
	native_used:     i64,      // subtracted prior native usage
	attachment_toks: i64,      // subtracted attachment token allowance (current + carried)
	omitted_count:   int,
	omitted_first:   int,
	omitted_last:    int,
}

handoff_plan_destroy :: proc(p: ^Handoff_Plan, allocator := context.allocator) {
	if p == nil do return
	delete(p.prompt, allocator)
	for s in p.carried_media do delete(s, allocator)
	delete(p.carried_media, allocator)
	for s in p.native_atts do delete(s, allocator)
	delete(p.native_atts, allocator)
	p^ = {}
}

// Records per-provider native context telemetry on `th` so round-trip provider switches
// (e.g. Claude -> Gemini -> Claude) remember each provider's native occupancy and window.
thread_record_provider_ctx :: proc(th: ^Store_Thread, provider: Agent_Provider, used, window: i64) {
	if th == nil do return
	if used > 0 do th.provider_ctx_used[provider] = used
	if window > 0 do th.provider_ctx_window[provider] = window
}

// Conservative attachment token allowance matching T3 Code's vision/document estimates:
// ~8k tokens per image, ~4k tokens per non-image file (PDF, Office, text).
handoff_attachment_token_allowance :: proc(attachments: []string) -> i64 {
	total: i64 = 0
	for p in attachments {
		if len(strings.trim_space(p)) == 0 do continue
		total += attachment_is_image(p) ? HANDOFF_IMAGE_TOKENS : HANDOFF_FILE_TOKENS
	}
	return total
}

// Resolves the target model's context window in tokens from explicit size tags, known model
// families, same-provider telemetry, and Claude `--autocompact`.
handoff_model_context_window :: proc(
	t: ^Store_Thread,
	target_provider: Agent_Provider,
	target_model_id := "",
	auto_compact: i64 = 0,
	has_existing_sid := false,
) -> i64 {
	low := strings.to_lower(strings.trim_space(target_model_id), context.temp_allocator)
	known: i64 = 0
	explicit_tag := false

	switch {
	case strings.contains(low, "[1m]") || strings.contains(low, "-1m") || strings.contains(low, "1000k"):
		known, explicit_tag = 1_000_000, true
	case strings.contains(low, "400k"):
		known, explicit_tag = 400_000, true
	case strings.contains(low, "256k"):
		known, explicit_tag = 256_000, true
	case strings.contains(low, "200k"):
		known, explicit_tag = 200_000, true
	case strings.contains(low, "128k"):
		known, explicit_tag = 128_000, true
	case strings.contains(low, "64k"):
		known, explicit_tag = 64_000, true
	case strings.contains(low, "32k"):
		known, explicit_tag = 32_000, true
	case strings.contains(low, "16k"):
		known, explicit_tag = 16_000, true
	}

	if known == 0 {
		switch {
		case target_provider == .Gemini || strings.contains(low, "gemini"):
			known = 1_000_000
		case target_provider == .Claude || strings.contains(low, "claude"):
			known = 200_000
		case target_provider == .Codex || strings.contains(low, "gpt-5") || strings.contains(low, "codex"):
			if strings.contains(low, "gpt-5.4") || strings.contains(low, "gpt-5-4") {
				known = 400_000
			} else if strings.contains(low, "o3") || strings.contains(low, "o4") {
				known = 200_000
			} else if strings.contains(low, "gpt-4") {
				known = 128_000
			} else {
				known = 258_400
			}
		case target_provider == .Grok || strings.contains(low, "grok"):
			known = strings.contains(low, "grok-4") ? 256_000 : 131_072
		case strings.contains(low, "deepseek"):
			known = 128_000
		case:
			known = HANDOFF_DEFAULT_WINDOW
		}
	}

	win := known
	if t != nil && has_existing_sid && !explicit_tag {
		reported := t.provider_ctx_window[target_provider]
		if reported <= 0 && t.ctx_window_tokens > 0 {
			same_ctx_prov := (t.last_provider == target_provider) ||
				(len(t.ctx_model) > 0 && model_spec_by_id(t.ctx_model).provider == target_provider)
			if same_ctx_prov do reported = t.ctx_window_tokens
		}
		if reported > 0 {
			if len(low) == 0 {
				win = reported
			} else {
				// Same provider may report an expanded tier (e.g. Claude 1M) or tightened window.
				win = reported
			}
		}
	}

	if target_provider == .Claude {
		ac := auto_compact_clean(auto_compact)
		if ac > 0 && ac < win do win = ac
	}
	return win
}

// Prior native context occupancy for `target_provider` when resuming an existing native session.
// A brand-new target session (`!has_existing_sid`) always starts at 0 native tokens.
handoff_prior_native_usage :: proc(
	t: ^Store_Thread,
	target_provider: Agent_Provider,
	from: int,
	has_existing_sid: bool,
) -> (used: i64, measured: bool) {
	if t == nil || !has_existing_sid do return 0, false
	if t.provider_ctx_used[target_provider] > 0 {
		return t.provider_ctx_used[target_provider], true
	}
	if t.ctx_used_tokens > 0 {
		same_ctx_prov := (t.last_provider == target_provider) ||
			(len(t.ctx_model) > 0 && model_spec_by_id(t.ctx_model).provider == target_provider)
		if same_ctx_prov do return t.ctx_used_tokens, true
	}
	// Fallback estimate for resumed native sessions after a restart where telemetry was overwritten:
	// ~4 UTF-8 bytes per token plus attachment allowances for messages up to `from`.
	est: i64 = 0
	limit := min(max(0, from), len(t.messages))
	for i in 0 ..< limit {
		m := &t.messages[i]
		est += i64((len(m.text) + 3) / 4)
		for st in m.steps do est += i64((len(st) + 3) / 4)
		est += handoff_attachment_token_allowance(m.attachments[:])
	}
	return est, false
}

// Computes the handoff history byte budget (0 .. HANDOFF_MAX_BYTES).
// Uses pessimistic 1 UTF-8 byte per remaining token so code/JSON/CJK cannot overflow the target
// model's context window, scaling cleanly up to 64 KiB (~16k tokens) on large windows.
handoff_compute_budget :: proc(in_b: Handoff_Budget_Input) -> int {
	win := in_b.window_tokens > 0 ? in_b.window_tokens : HANDOFF_DEFAULT_WINDOW
	native := max(i64(0), in_b.native_used_tokens)
	current := i64(max(0, in_b.user_prompt_bytes)) + max(i64(0), in_b.attachment_tokens)
	quarter := (win + 3) / 4
	half := (win + 1) / 2
	work_reserve := min(max(HANDOFF_WORK_RESERVE_MIN, in_b.has_measured_usage ? i64(0) : quarter), half)
	avail := win - native - current - work_reserve
	if avail <= 0 do return 0
	return int(min(i64(HANDOFF_MAX_BYTES), avail))
}

// Collects recent un-handed-off still-existing image (and for Claude, valid PDF) attachments
// from `t.messages[from:prior_count]` so mid-thread provider switches pass them natively without
// forcing the user to re-paste or forcing the new model to invoke Read.
// Bounded cleanly by provider capability, count caps, 24 MiB wire budget, and target token room.
handoff_collect_native_media :: proc(
	t: ^Store_Thread,
	target_provider: Agent_Provider,
	from: int,
	prior_count: int,
	current_attachments: []string,
	user_prompt_bytes: int,
	window_tokens: i64,
	native_used: i64,
	has_measured_usage: bool,
	allocator := context.temp_allocator,
) -> []string {
	if t == nil do return nil
	end := min(prior_count, len(t.messages))
	start := max(0, max(from, end - HANDOFF_CARRY_LOOKBACK_MSG))
	if start >= end do return nil

	// Compute remaining base64 wire budget after reserving current turn's attachments first.
	b64_budget := max(0, PROMPT_IMAGE_MAX_B64_BYTES - max(0, user_prompt_bytes))
	pages_left := PROMPT_PDF_MAX_PAGES
	for p in current_attachments {
		if len(p) == 0 do continue
		if attachment_is_image(p) {
			if _, sz, ok := prompt_image_sniff_file(p); ok {
				b64_budget -= int(4 * ((sz + 2) / 3) + 128)
			}
		} else if target_provider == .Claude && attachment_is_pdf(p) {
			if sz, pg, ok := prompt_pdf_validate_file(p, pages_left); ok {
				b64_budget -= int(4 * ((sz + 2) / 3) + 128)
				pages_left -= pg
			}
		}
	}
	if b64_budget <= 256 do return nil

	// Reserve at least a healthy text floor so carried media never starves conversation context.
	win := window_tokens > 0 ? window_tokens : HANDOFF_DEFAULT_WINDOW
	quarter := (win + 3) / 4
	half := (win + 1) / 2
	work_reserve := min(max(HANDOFF_WORK_RESERVE_MIN, has_measured_usage ? i64(0) : quarter), half)
	current_cost := i64(max(0, user_prompt_bytes)) + handoff_attachment_token_allowance(current_attachments)
	avail_tokens := win - max(i64(0), native_used) - current_cost - work_reserve
	text_floor := min(max(i64(0), avail_tokens / 2), i64(16_384))
	carry_token_budget := min(HANDOFF_CARRY_MAX_TOKENS, max(i64(0), avail_tokens - text_floor))
	if carry_token_budget < HANDOFF_FILE_TOKENS do return nil

	Pick :: struct {
		msg_idx: int,
		att_idx: int,
		path:    string,
	}
	picks := make([dynamic]Pick, 0, HANDOFF_CARRY_MAX_IMAGES + HANDOFF_CARRY_MAX_PDFS, context.temp_allocator)
	seen_contains :: proc(current: []string, picks: []Pick, path: string) -> bool {
		for c in current do if c == path do return true
		for pk in picks do if pk.path == path do return true
		return false
	}

	carried_imgs := 0
	carried_pdfs := 0
	for mi := end - 1; mi >= start; mi -= 1 {
		m := &t.messages[mi]
		if len(m.attachments) == 0 do continue
		for p, ai in m.attachments {
			if len(p) == 0 || seen_contains(current_attachments, picks[:], p) do continue
			if attachment_is_image(p) {
				if carried_imgs >= HANDOFF_CARRY_MAX_IMAGES || carry_token_budget < HANDOFF_IMAGE_TOKENS do continue
				_, sz, ok := prompt_image_sniff_file(p)
				if !ok do continue
				est_b64 := int(4 * ((sz + 2) / 3) + 128)
				if est_b64 > b64_budget do continue
				b64_budget -= est_b64
				carry_token_budget -= HANDOFF_IMAGE_TOKENS
				carried_imgs += 1
				append(&picks, Pick{msg_idx = mi, att_idx = ai, path = p})
			} else if target_provider == .Claude && attachment_is_pdf(p) {
				if carried_pdfs >= HANDOFF_CARRY_MAX_PDFS || carry_token_budget < HANDOFF_FILE_TOKENS do continue
				sz, pg, ok := prompt_pdf_validate_file(p, pages_left)
				if !ok do continue
				est_b64 := int(4 * ((sz + 2) / 3) + 128)
				if est_b64 > b64_budget do continue
				b64_budget -= est_b64
				pages_left -= pg
				carry_token_budget -= HANDOFF_FILE_TOKENS
				carried_pdfs += 1
				append(&picks, Pick{msg_idx = mi, att_idx = ai, path = p})
			}
		}
	}
	if len(picks) == 0 do return nil

	// Emit carried attachments in chronological order matching the handoff transcript.
	slice.sort_by(picks[:], proc(a, b: Pick) -> bool {
		if a.msg_idx != b.msg_idx do return a.msg_idx < b.msg_idx
		return a.att_idx < b.att_idx
	})
	out := make([]string, len(picks), allocator)
	for pk, i in picks do out[i] = strings.clone(pk.path, allocator)
	return out
}

// Writes the conversation from message `from` to `upto` within `budget` bytes (defaulting to
// `HANDOFF_MAX_BYTES`). Newest turns win; long messages keep their head and tail while preserving
// `[Attached files]`. When earlier turns do not fit, emits the exact omitted 0-based index range
// and a crisp `diri_read_session` recovery hint for local threads.
handoff_write_turns :: proc(
	sb: ^strings.Builder,
	t: ^Store_Thread,
	from: int,
	upto := -1,
	budget := -1,
	stats: ^Handoff_Write_Stats = nil,
) {
	clip :: proc(s: string, cap: int) -> string {
		if len(s) <= cap do return s
		if cap <= 16 do return s[:utf8_prefix_len(s, max(0, cap))]
		head := utf8_prefix_len(s, cap * 2 / 3)
		tail := len(s) - cap / 3
		for tail < len(s) && s[tail] & 0xC0 == 0x80 do tail += 1
		if tail <= head do return s[:utf8_prefix_len(s, cap)]
		return fmt.tprintf("%s\n[…]\n%s", s[:head], s[tail:])
	}

	eff_budget := budget >= 0 ? budget : HANDOFF_MAX_BYTES
	new_cap := clamp(eff_budget / 3, HANDOFF_NEW_BYTES_MIN, HANDOFF_NEW_BYTES_MAX)
	old_cap := clamp(eff_budget / 12, HANDOFF_OLD_BYTES_MIN, HANDOFF_OLD_BYTES_MAX)

	parts := make([dynamic]string, 0, 32, context.temp_allocator)
	left := eff_budget
	newer, skipped := 0, 0
	omitted_first, omitted_last := -1, -1
	end := upto >= 0 ? min(upto, len(t.messages)) : len(t.messages)

	for i := end - 1; i >= from; i -= 1 {
		m := &t.messages[i]
		text := strings.trim_space(m.text)
		if len(text) == 0 && len(m.steps) == 0 && len(m.attachments) == 0 do continue
		if left < HANDOFF_MIN_MSG_ROOM {
			if skipped == 0 do omitted_last = i
			omitted_first = i
			skipped += 1
			continue
		}
		one := strings.builder_make(context.temp_allocator)
		role := m.from_user ? "User" : (len(m.model_id) > 0 ? model_spec_by_id(m.model_id).label : "Assistant")
		msg_cap := min(left, newer < HANDOFF_NEW_COUNT ? new_cap : old_cap)
		// Attachments go after the clip so a long message never drops its file list.
		clipped := clip(text, msg_cap)
		fmt.sbprintf(&one, "%s: %s\n", role, prompt_with_attachments(clipped, m.attachments[:], text))
		if !m.from_user && len(m.steps) > 0 {
			strings.write_string(&one, "(It did: ")
			first := max(0, len(m.steps) - 12)
			for st, k in m.steps[first:] {
				if k > 0 do strings.write_string(&one, "; ")
				strings.write_string(&one, st[:utf8_prefix_len(st, 100)])
			}
			strings.write_string(&one, ")\n")
		}
		entry := strings.to_string(one)
		append(&parts, entry)
		left -= len(entry)
		newer += 1
	}

	if skipped > 0 {
		range_str := omitted_first == omitted_last ? fmt.tprintf("index %d", omitted_first) : fmt.tprintf("indices %d–%d", omitted_first, omitted_last)
		plural := skipped == 1 ? "" : "s"
		if len(t.host) == 0 && len(t.id) > 0 {
			if len(parts) > 0 {
				fmt.sbprintf(
					sb,
					"[%d earlier message%s omitted (%s). Included messages below need no read; fetch omitted turns only if needed via diri_read_session(session_id=\"%s\", from_index=%d, to_index=%d).]\n",
					skipped, plural, range_str, t.id, omitted_first, omitted_last,
				)
			} else {
				fmt.sbprintf(
					sb,
					"[%d earlier message%s omitted (%s; target context nearly full). Fetch only if needed via diri_read_session(session_id=\"%s\", from_index=%d, to_index=%d).]\n",
					skipped, plural, range_str, t.id, omitted_first, omitted_last,
				)
			}
		} else if len(t.host) == 0 {
			fmt.sbprintf(sb, "[%d earlier message%s omitted (%s). diri_read_session can show %s.]\n", skipped, plural, range_str, skipped == 1 ? "it" : "them")
		} else {
			fmt.sbprintf(sb, "[%d earlier message%s omitted (%s).]\n", skipped, plural, range_str)
		}
	}
	#reverse for p in parts do strings.write_string(sb, p)

	if stats != nil {
		stats^ = Handoff_Write_Stats{
			included_count = len(parts),
			omitted_count  = skipped,
			omitted_first  = omitted_first,
			omitted_last   = omitted_last,
		}
	}
}

// Plans a full mid-thread handoff (or same-provider native resume):
// - Same provider with active native session -> raw prompt_with_attachments, no carryover.
// - Cross-provider switch or mid-thread sync -> computes target-model-aware budget, carries
//   recent still-existing images/PDFs natively, accounts for their token allowance, and emits
//   exact omitted-turn recovery hints.
// Caller owns all slices/strings in the returned `Handoff_Plan` (`handoff_plan_destroy`).
handoff_build :: proc(
	t: ^Store_Thread,
	target_provider: Agent_Provider,
	user_prompt: string,
	allocator := context.allocator,
	attachments: []string = nil,
	prior_limit := -1,
	target_model_id := "",
	auto_compact: i64 = 0,
) -> Handoff_Plan {
	plan := Handoff_Plan{omitted_first = -1, omitted_last = -1}
	existing_sid, _ := thread_resume_sid(t, target_provider)
	has_existing_sid := len(existing_sid) > 0
	prompt_with_att := prompt_with_attachments(user_prompt, attachments)

	prior_count := prior_limit >= 0 ? min(prior_limit, len(t.messages)) : len(t.messages)
	same_provider_resume := has_existing_sid && (t.last_provider == nil || t.last_provider == target_provider)
	if prior_count == 0 || same_provider_resume {
		plan.prompt = strings.clone(prompt_with_att, allocator)
		if len(attachments) > 0 {
			tmp := make([dynamic]string, 0, len(attachments), context.temp_allocator)
			for p in attachments do if len(p) > 0 do append(&tmp, p)
			if len(tmp) > 0 {
				plan.native_atts = make([]string, len(tmp), allocator)
				for p, i in tmp do plan.native_atts[i] = strings.clone(p, allocator)
			}
		}
		return plan
	}

	// A provider returning to this thread only missed turns after its own last reply.
	from := 0
	if has_existing_sid {
		for i := prior_count - 1; i >= 0; i -= 1 {
			m := &t.messages[i]
			if m.from_user || len(m.model_id) == 0 || model_spec_by_id(m.model_id).provider != target_provider do continue
			from = i + 1
			break
		}
	}

	win := handoff_model_context_window(t, target_provider, target_model_id, auto_compact, has_existing_sid)
	native_used, measured := handoff_prior_native_usage(t, target_provider, from, has_existing_sid)

	carried_tmp := handoff_collect_native_media(
		t,
		target_provider,
		from,
		prior_count,
		attachments,
		len(prompt_with_att),
		win,
		native_used,
		measured,
		context.temp_allocator,
	)

	// Combine current turn's attachments (first, highest wire priority) + carried recent media.
	combined_tmp := make([dynamic]string, 0, len(attachments) + len(carried_tmp), context.temp_allocator)
	for p in attachments do if len(p) > 0 do append(&combined_tmp, p)
	for p in carried_tmp do append(&combined_tmp, p)

	att_toks := handoff_attachment_token_allowance(combined_tmp[:])
	budget := handoff_compute_budget(Handoff_Budget_Input{
		window_tokens      = win,
		native_used_tokens = native_used,
		has_measured_usage = measured,
		user_prompt_bytes  = len(prompt_with_att),
		attachment_tokens  = att_toks,
	})

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if has_existing_sid {
		strings.write_string(&sb, "[Diri mid-thread sync: another model handled turns since your last reply. Recent conversation context:]\n")
	} else {
		strings.write_string(&sb, "[Diri mid-thread handoff: continuing an existing conversation from another model. Recent context:]\n")
	}
	stats: Handoff_Write_Stats
	handoff_write_turns(&sb, t, from, prior_count, budget, &stats)
	if len(carried_tmp) > 0 {
		fmt.sbprintf(
			&sb,
			"[Carried %d recent attachment%s natively into this turn (already attached, no Read needed): ",
			len(carried_tmp),
			len(carried_tmp) == 1 ? "" : "s",
		)
		for p, i in carried_tmp {
			if i > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, p)
		}
		strings.write_string(&sb, "]\n")
	}
	strings.write_string(&sb, "\nCurrent user message:\n")
	strings.write_string(&sb, prompt_with_att)

	plan.prompt = strings.to_string(sb)
	plan.is_handoff = true
	plan.budget_bytes = budget
	plan.window_tokens = win
	plan.native_used = native_used
	plan.attachment_toks = att_toks
	plan.omitted_count = stats.omitted_count
	plan.omitted_first = stats.omitted_first
	plan.omitted_last = stats.omitted_last

	if len(carried_tmp) > 0 {
		plan.carried_media = make([]string, len(carried_tmp), allocator)
		for p, i in carried_tmp do plan.carried_media[i] = strings.clone(p, allocator)
	}
	if len(combined_tmp) > 0 {
		plan.native_atts = make([]string, len(combined_tmp), allocator)
		for p, i in combined_tmp do plan.native_atts[i] = strings.clone(p, allocator)
	}
	return plan
}

// Builds the effective prompt sent to the chosen CLI.
// - Same provider with an active native session ID -> returns raw prompt_with_attachments (native --resume).
// - Switching providers mid-thread -> packages recent turns within the target-model-aware budget.
build_effective_prompt :: proc(
	t: ^Store_Thread,
	target_provider: Agent_Provider,
	user_prompt: string,
	allocator := context.allocator,
	attachments: []string = nil,
	prior_limit := -1,
	target_model_id := "",
	auto_compact: i64 = 0,
) -> string {
	plan := handoff_build(t, target_provider, user_prompt, context.temp_allocator, attachments, prior_limit, target_model_id, auto_compact)
	if allocator == context.temp_allocator do return plan.prompt
	return strings.clone(plan.prompt, allocator)
}

// The turn's attachments plus those of earlier messages (and answered questions) that a prompt
// names (or that were attached to previous answers in the session), so the agent is given access
// to every file it is told about. Call before the turn is appended.
handoff_attachments :: proc(t: ^Store_Thread, attachments: []string, prompts: ..string) -> []string {
	out := make([dynamic]string, 0, len(attachments) + 4, context.temp_allocator)
	add_if_new :: proc(out: ^[dynamic]string, p: string) {
		if len(p) == 0 do return
		for have in out do if have == p do return
		append(out, strings.clone(p, context.temp_allocator))
	}
	for p in attachments do add_if_new(&out, p)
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
