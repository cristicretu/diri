package cua

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// TIERED SYSTEM-0 / SYSTEM-1 ROUTER (LOCAL, ZERO-API-COST, CONFIDENCE-GATED)
//
// Outer MCP agent (Claude / Codex / Gemini) = System 2 (planning & writing).
// Local daemon =
//   - System 0 (<1ms, $0): Deterministic form-field batching & exact action
//     matching. Fills 12 bank fields in 1 round-trip instead of 24 LLM turns!
//   - System 1 (~40-150ms, local): Shared embedded `llama.cpp` with GBNF
//     grammar-constrained 3-token action decoding + calibrated logprob
//     confidence gate (< 0.80 => immediate `ESC_S2` handoff to System 2!).
// ═════════════════════════════════════════════════════════════════════════════

CONFIDENCE_THRESHOLD :: f32(0.80)

// GBNF grammar constraining local `llama.cpp` System-1 output to 1–6 tokens:
//   C <ref>           -> Click @ref
//   F <ref> <idx>     -> Fill @ref with data[idx] (never hallucinates values!)
//   S U|D|L|R         -> Scroll up/down/left/right
//   K RET|ESC|TAB     -> Press key
//   DONE              -> Goal satisfied
//   ESC_S2            -> Escalate to outer System-2 agent
SYSTEM1_GBNF :: `root ::= click | fill | scroll | key | "DONE" | "ESC_S2"
click  ::= "C " ref
fill   ::= "F " ref " " idx
scroll ::= "S " ("U" | "D" | "L" | "R")
key    ::= "K " ("RET" | "ESC" | "TAB")
ref    ::= [1-9] [0-9]? [0-9]?
idx    ::= [0-9] [0-9]?
`

Data_Entry :: struct {
	key:   string,
	value: string,
}

Brain_Decision_Kind :: enum u8 {
	Act,
	Done,
	Escalate,
}

Brain_Decision :: struct {
	kind:       Brain_Decision_Kind,
	action:     Action,
	confidence: f32,
	tier:       u8, // 0 = System 0 deterministic, 1 = System 1 llama.cpp
	reason:     string,
}

Task_Run_Report :: struct {
	completed:        bool,
	needs_escalation: bool,
	steps:            int,
	batch_fills:      int,
	tier_used:        u8,
	min_confidence:   f32,
	elapsed_ms:       f64,
	reason:           string,
	final_state:      string,
}

// Parses a GBNF-constrained System-1 action token sequence (`C 14`, `F 2 0`, `S D`, `K RET`, `DONE`, `ESC_S2`).
brain_parse_s1_output :: proc(raw: string, data: []Data_Entry, confidence: f32) -> Brain_Decision {
	t := strings.trim_space(raw)
	if len(t) == 0 {
		return Brain_Decision{kind = .Escalate, confidence = 0, tier = 1, reason = "empty System-1 output"}
	}
	if t == "DONE" {
		return Brain_Decision{kind = .Done, confidence = confidence, tier = 1, reason = "goal complete"}
	}
	if t == "ESC_S2" || confidence < CONFIDENCE_THRESHOLD {
		return Brain_Decision{
			kind       = .Escalate,
			confidence = confidence,
			tier       = 1,
			reason     = confidence < CONFIDENCE_THRESHOLD ? "low confidence; escalating to System 2" : "System-1 requested escalation",
		}
	}

	parts := strings.split(t, " ", context.temp_allocator)
	if len(parts) < 2 {
		return Brain_Decision{kind = .Escalate, confidence = confidence, tier = 1, reason = "malformed System-1 token"}
	}

	switch parts[0] {
	case "C":
		ref, ok := strconv.parse_int(parts[1])
		if !ok || ref <= 0 || ref > MAX_NODES {
			return Brain_Decision{kind = .Escalate, confidence = 0, tier = 1, reason = "invalid ref"}
		}
		return Brain_Decision{kind = .Act, action = Act_Click{ref = u16(ref)}, confidence = confidence, tier = 1}

	case "F":
		if len(parts) < 3 {
			return Brain_Decision{kind = .Escalate, confidence = 0, tier = 1, reason = "missing data index"}
		}
		ref, rok := strconv.parse_int(parts[1])
		idx, iok := strconv.parse_int(parts[2])
		if !rok || !iok || ref <= 0 || idx < 0 || idx >= len(data) {
			return Brain_Decision{kind = .Escalate, confidence = 0, tier = 1, reason = "invalid fill ref or data index"}
		}
		return Brain_Decision{
			kind       = .Act,
			action     = Act_Fill{ref = u16(ref), text = data[idx].value},
			confidence = confidence,
			tier       = 1,
		}

	case "S":
		dx: f32 = 0
		dy: f32 = 0
		switch parts[1] {
		case "D": dy = 420
		case "U": dy = -420
		case "R": dx = 320
		case "L": dx = -320
		case:
			return Brain_Decision{kind = .Escalate, confidence = 0, tier = 1, reason = "invalid scroll dir"}
		}
		return Brain_Decision{kind = .Act, action = Act_Scroll{dx = dx, dy = dy}, confidence = confidence, tier = 1}

	case "K":
		key := "Enter"
		switch parts[1] {
		case "RET": key = "Enter"
		case "ESC": key = "Escape"
		case "TAB": key = "Tab"
		}
		return Brain_Decision{kind = .Act, action = Act_Key{key = key}, confidence = confidence, tier = 1}
	}

	return Brain_Decision{kind = .Escalate, confidence = confidence, tier = 1, reason = "unrecognized System-1 opcode"}
}

// ── System-0 Deterministic Matcher (<1ms, 0 LLM calls) ──────────────────────

@(private = "file")
normalize_token :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b >= 'A' && b <= 'Z' {
			strings.write_byte(&sb, b + 32)
		} else if (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') {
			strings.write_byte(&sb, b)
		} else if b == ' ' || b == '_' || b == '-' {
			strings.write_byte(&sb, ' ')
		}
	}
	return strings.trim_space(strings.to_string(sb))
}

@(private = "file")
field_match_score :: proc(label: string, key: string) -> f32 {
	nl := normalize_token(label)
	nk := normalize_token(key)
	if len(nl) == 0 || len(nk) == 0 do return 0
	if nl == nk do return 1.0
	if strings.contains(nl, nk) || strings.contains(nk, nl) do return 0.90

	// Word overlap score (handles e.g. key="routing" <-> label="Routing number")
	rem := nk
	matched := 0
	total := 0
	for tok in strings.split_iterator(&rem, " ") {
		if len(tok) < 2 do continue
		total += 1
		if strings.contains(nl, tok) do matched += 1
	}
	if total > 0 && matched == total do return 0.86
	if total > 0 && matched > 0 do return 0.55 * f32(matched) / f32(total)
	return 0
}

// System-0 Form Batcher: matches all unfilled inputs in `snap` against `data`
// and emits ONE atomic batch of `Act_Fill` actions (filling 12 fields in <1ms!).
brain_plan_system0_form_batch :: proc(
	snap: ^Ui_Snapshot,
	data: []Data_Entry,
	allocator := context.temp_allocator,
) -> [dynamic]Action {
	batch := make([dynamic]Action, 0, len(data), allocator)
	if snap == nil || len(data) == 0 do return batch

	used_ref := make([]bool, len(snap.nodes), context.temp_allocator)
	for entry in data {
		best_idx := -1
		best_score: f32 = 0.84 // High precision bar so we never fill the wrong bank field!
		for n, idx in snap.nodes {
			if used_ref[idx] do continue
			if n.role != .Text_Field && n.role != .Select && !(.Editable in n.flags) do continue
			if n.value == entry.value do continue // Already filled
			sc := field_match_score(n.label, entry.key)
			if sc > best_score {
				best_score = sc
				best_idx = idx
			}
		}
		if best_idx >= 0 {
			used_ref[best_idx] = true
			append(&batch, Act_Fill{
				ref  = snap.nodes[best_idx].ref,
				text = entry.value,
			})
		}
	}
	return batch
}

// System-0 Direct Navigation: if the goal clearly names a visible button/link/tab
// (e.g. "click Continue" or "open Invoices"), pick it deterministically in <1ms.
brain_try_system0_step :: proc(snap: ^Ui_Snapshot, goal: string) -> (Brain_Decision, bool) {
	if snap == nil || len(goal) == 0 do return {}, false
	ng := normalize_token(goal)

	// Scroll intent when requested explicitly
	if strings.has_prefix(ng, "scroll down") || strings.has_prefix(ng, "swipe up") {
		return Brain_Decision{kind = .Act, action = Act_Scroll{dy = 420}, confidence = 0.92, tier = 0, reason = "direct scroll down"}, true
	}
	if strings.has_prefix(ng, "scroll up") || strings.has_prefix(ng, "swipe down") {
		return Brain_Decision{kind = .Act, action = Act_Scroll{dy = -420}, confidence = 0.92, tier = 0, reason = "direct scroll up"}, true
	}

	// Exact/high-confidence clickable label match mentioned inside goal
	best_ref: u16 = 0
	best_len := 0
	for n in snap.nodes {
		if n.role != .Button && n.role != .Link && n.role != .Tab && n.role != .Menu_Item && n.role != .Checkbox {
			continue
		}
		if !(.Enabled in n.flags) do continue
		nl := normalize_token(n.label)
		if len(nl) < 3 do continue
		if strings.contains(ng, nl) && len(nl) > best_len {
			best_len = len(nl)
			best_ref = n.ref
		}
	}
	if best_ref > 0 {
		return Brain_Decision{
			kind       = .Act,
			action     = Act_Click{ref = best_ref},
			confidence = 0.90,
			tier       = 0,
			reason     = "matched target label",
		}, true
	}
	return {}, false
}

// Lazy-loads the local System-1 GGUF model if `DIRI_CUA_S1_MODEL` is set.
brain_ensure_local_model :: proc() -> bool {
	if cua_llama_is_loaded() do return true
	if !cua_llama_is_available() do return false
	path := os.get_env("DIRI_CUA_S1_MODEL", context.temp_allocator)
	if len(path) == 0 do return false
	return cua_llama_load_model(strings.clone_to_cstring(path, context.temp_allocator), 2048, 99)
}

@(private = "file")
build_system1_prompt :: proc(goal: string, data: []Data_Entry, tree: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, "You are a fast UI reflex router. Pick ONE next action or DONE or ESC_S2.\nGoal: ")
	strings.write_string(&sb, goal)
	strings.write_byte(&sb, '\n')
	if len(data) > 0 {
		strings.write_string(&sb, "Data:\n")
		for d, i in data {
			fmt.sbprintf(&sb, "  %d: %s\n", i, d.key)
		}
	}
	strings.write_string(&sb, "UI:\n")
	strings.write_string(&sb, tree)
	strings.write_string(&sb, "Action: ")
	return strings.to_string(sb)
}

// Autonomous local System-0 / System-1 execution loop called by MCP `cua_run_task`.
// Runs form batches in 1 shot, then iterates local reflex steps up to `max_steps`,
// escalating immediately to the outer System-2 agent on low confidence or stall.
brain_run_task :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	agent_id: string,
	goal: string,
	data: []Data_Entry,
	max_steps := 12,
	allocator := context.allocator,
) -> Task_Run_Report {
	t0 := time.now()
	rep := Task_Run_Report{min_confidence = 1.0}
	limit := max_steps > 0 ? min(max_steps, 32) : 12

	// 1. Initial observe
	init_text, oerr := registry_observe(reg, sm, surface_id, agent_id, .Tree, MAX_NODES, context.temp_allocator)
	if len(oerr) > 0 {
		rep.needs_escalation = true
		rep.reason = strings.clone(oerr, allocator)
		rep.elapsed_ms = time.duration_milliseconds(time.since(t0))
		return rep
	}
	_ = init_text

	sess := session_find_by_surface(sm, surface_id)
	last_hash: u64 = 0
	stall_count := 0

	for step := 0; step < limit; step += 1 {
		snap := session_curr_snapshot(sess)
		if snap == nil do break

		// Tier 0A: Batch-fill all matching visible form fields in ONE atomic call!
		if len(data) > 0 {
			fill_batch := brain_plan_system0_form_batch(snap, data, context.temp_allocator)
			if len(fill_batch) > 0 {
				br := session_act_batch(reg, sm, surface_id, agent_id, fill_batch[:], false, context.temp_allocator)
				rep.steps += 1
				rep.batch_fills += br.executed
				if len(br.error_msg) > 0 {
					rep.needs_escalation = true
					rep.reason = strings.clone(br.error_msg, allocator)
					break
				}
				// If all data fields are now filled and goal doesn't ask for another click, check completion
				after_snap := session_curr_snapshot(sess)
				remaining := brain_plan_system0_form_batch(after_snap, data, context.temp_allocator)
				if len(remaining) == 0 && strings.contains(normalize_token(goal), "stop") {
					rep.completed = true
					rep.reason = strings.clone("filled all matching fields in 1 batch and stopped before confirmation", allocator)
					break
				}
				continue
			}
		}

		// Tier 0B: Deterministic direct action match (0ms)
		if dec, ok0 := brain_try_system0_step(snap, goal); ok0 {
			one := [1]Action{dec.action}
			br := session_act_batch(reg, sm, surface_id, agent_id, one[:], false, context.temp_allocator)
			rep.steps += 1
			rep.min_confidence = min(rep.min_confidence, dec.confidence)
			if len(br.error_msg) > 0 {
				rep.needs_escalation = true
				rep.reason = strings.clone(br.error_msg, allocator)
				break
			}
			// If we matched the single requested target (e.g., "click Continue"), done!
			if len(data) == 0 {
				rep.completed = true
				rep.reason = strings.clone(dec.reason, allocator)
				break
			}
			continue
		}

		// Tier 1: Local `llama.cpp` GBNF-constrained reflex router (if local GGUF loaded)
		if brain_ensure_local_model() {
			rep.tier_used = 1
			tree := format_snapshot_tree(snap, context.temp_allocator)
			prompt := build_system1_prompt(goal, data, tree, context.temp_allocator)
			lres := cua_llama_infer_constrained(
				strings.clone_to_cstring(prompt, context.temp_allocator),
				SYSTEM1_GBNF,
				10,
			)
			if lres.ok {
				out_str := strings.trim_space(string(lres.output[:]))
				if nul := strings.index_byte(out_str, 0); nul >= 0 {
					out_str = out_str[:nul]
				}
				dec := brain_parse_s1_output(out_str, data, lres.confidence)
				rep.min_confidence = min(rep.min_confidence, dec.confidence)
				switch dec.kind {
				case .Done:
					rep.completed = true
					rep.reason = strings.clone("completed by local System-1 model", allocator)
					step = limit
				case .Escalate:
					rep.needs_escalation = true
					rep.reason = strings.clone(dec.reason, allocator)
					step = limit
				case .Act:
					one := [1]Action{dec.action}
					_ = session_act_batch(reg, sm, surface_id, agent_id, one[:], false, context.temp_allocator)
					rep.steps += 1
				}
			} else {
				rep.needs_escalation = true
				rep.reason = strings.clone("local System-1 inference failed; escalating to System 2", allocator)
				break
			}
		} else {
			// Tier 1.5: Optional local on-device micro-brain (`reflex.decide`, $0 cloud)
			// when Reflex is already listening and visible interactive labels exist.
			used_micro := false
			if reflex_sidecar_daemon_listening() && len(snap.nodes) >= 2 {
				choices := make([dynamic]string, 0, 16, context.temp_allocator)
				choice_refs := make([dynamic]u16, 0, 16, context.temp_allocator)
				for n in snap.nodes {
					if len(choices) >= 15 do break
					if n.role != .Button && n.role != .Link && n.role != .Tab && n.role != .Menu_Item && n.role != .Checkbox {
						continue
					}
					if !(.Enabled in n.flags) || len(strings.trim_space(n.label)) < 2 do continue
					append(&choices, n.label)
					append(&choice_refs, n.ref)
				}
				if len(choices) >= 2 {
					append(&choices, "ESC_S2")
					tree_ctx := format_snapshot_tree(snap, context.temp_allocator)
					if picked, conf, dok := reflex_sidecar_decide(goal, tree_ctx, choices[:], false, 0, 0, context.temp_allocator); dok && conf >= CONFIDENCE_THRESHOLD && picked != "ESC_S2" {
						for lbl, ci in choices {
							if ci < len(choice_refs) && lbl == picked {
								rep.tier_used = 1
								rep.min_confidence = min(rep.min_confidence, conf)
								one := [1]Action{Act_Click{ref = choice_refs[ci]}}
								_ = session_act_batch(reg, sm, surface_id, agent_id, one[:], false, context.temp_allocator)
								rep.steps += 1
								used_micro = true
								break
							}
						}
					}
				}
			}
			if used_micro do continue

			// No local GGUF loaded and System-0 couldn't resolve ambiguously -> clean handoff to System 2!
			if rep.batch_fills > 0 && len(data) > 0 {
				rep.completed = true
				rep.reason = strings.clone("completed deterministic form batch", allocator)
			} else {
				rep.needs_escalation = true
				rep.reason = strings.clone("ambiguous step without local System-1 model; handing off to System 2", allocator)
			}
			break
		}

		// Stall guard: identical UI hash twice in a row -> escalate cleanly instead of burning loops
		cur := session_curr_snapshot(sess)
		if cur != nil && cur.hash == last_hash {
			stall_count += 1
			if stall_count >= 2 {
				rep.needs_escalation = true
				rep.reason = strings.clone("UI unchanged after 2 steps; escalating to System 2", allocator)
				break
			}
		} else if cur != nil {
			last_hash = cur.hash
			stall_count = 0
		}
	}

	if snap := session_curr_snapshot(sess); snap != nil {
		rep.final_state = format_snapshot_tree(snap, allocator)
	}
	rep.elapsed_ms = time.duration_milliseconds(time.since(t0))
	return rep
}
