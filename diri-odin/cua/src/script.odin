package cua

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

// Single-call scripted workflow runner for `cua_act`.
//
// Lets the main model drive an entire multi-step, multi-window, or cross-app UI flow
// in ONE tool call (zero subagent spawn overhead, zero extra LLM round-trips) while
// still handling unexpected popups/modals gracefully:
//   - Contiguous normal UI steps (click/fill/type/key/drag/scroll/menu/upload/wait)
//     are chunked and executed as ONE native fast batch on the active surface.
//   - Orchestration ops run inline between chunks:
//       open    — open a URL, file, or desktop app in the background and switch to it
//       switch  — switch active surface by id, app, or title (polls up to wait_ms for new sheets/dialogs)
//       close   — close the current (or named) tab/window
//       assert  — poll up to timeout_ms for text, absent text, or rich-text marks (bold,italic,heading,list,code,link)
//       read    — capture targeted snapshot or full observe_ref (including rich-text marks) into `reads`
//       chapter — log a cua_record chapter inline
//       check   — log a cua_record assertion check inline
//   - Any step with `"optional": true` runs in isolation and silently skips if absent
//     (e.g. cookie banners, onboarding modals, update prompts).
//   - If a required step fails mid-script, execution stops immediately (fail-fast) and
//     returns the live snapshot right at the failure point so the caller can patch only
//     the remaining steps in one follow-up call.

@(private = "file")
script_step_op :: proc(aobj: json.Object, allocator := context.temp_allocator) -> string {
	return strings.to_lower(jstr(aobj, "op", jstr(aobj, "action")), allocator)
}

@(private = "file")
script_is_orchestration_op :: proc(op: string, aobj: json.Object, cur_surface: string) -> bool {
	switch op {
	case "switch", "close", "assert", "read", "chapter", "check", "pipe", "context", "gather", "handoff", "continuity", "watch", "stream":
		return true
	case "mute":
		return len(cur_surface) == 0
	case "open":
		// On an existing browser tab, `{"op":"open","url":"..."}` without `app` or `new_tab`
		// is an in-tab navigation (`goto`). Otherwise open a new background tab/app via `cua_open`.
		if len(jstr(aobj, "app")) > 0 || jbool(aobj, "new_tab", false) || len(cur_surface) == 0 {
			return true
		}
		if surface_id_prefix(cur_surface) != "tab" {
			return true
		}
	}
	return false
}

// Returns true when `arr` uses scripted workflow features (`open`/`switch`/`close`/
// `assert`/`read`/`chapter`/`check`, or any step marked `optional: true`).
// Pure single-surface action batches return false and stay on the zero-overhead fast path.
mcp_actions_need_script :: proc(arr: json.Array, initial_surface: string) -> bool {
	for item in arr {
		aobj, ok := item.(json.Object)
		if !ok do continue
		if jbool(aobj, "optional", false) do return true
		op := script_step_op(aobj, context.temp_allocator)
		if script_is_orchestration_op(op, aobj, initial_surface) do return true
	}
	return false
}

@(private = "file")
script_extract_surface_from_open :: proc(txt: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(txt)
	if len(trimmed) > 0 && trimmed[0] == '{' {
		if v, err := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator); err == .None {
			if obj, ok := v.(json.Object); ok {
				if sid := jstr(obj, "surface"); len(sid) > 0 {
					return strings.clone(sid, allocator)
				}
			}
		}
	}
	// Browser snapshots begin with `[tab:...] ...` (optionally preceded by a note line).
	for line in strings.split_lines(trimmed, context.temp_allocator) {
		l := strings.trim_space(line)
		if len(l) < 6 || l[0] != '[' do continue
		rb := strings.index_byte(l, ']')
		if rb <= 2 do continue
		cand := l[1:rb]
		pref := surface_id_prefix(cand)
		if pref == "tab" || pref == "win" || pref == "mirror" || pref == "sim" || pref == "mock" {
			return strings.clone(cand, allocator)
		}
	}
	return ""
}

@(private = "file")
script_observe_surface :: proc(
	ctx: ^Mcp_Context,
	surface: string,
	agent: string,
	ref_q: string,
	find_q: string,
	mode_s: string,
	max_chars: int,
	allocator := context.temp_allocator,
) -> (text: string, is_err: bool) {
	obs_args := make(json.Object, 8, context.temp_allocator)
	obs_args["surface"] = json.String(surface)
	obs_args["agent_id"] = json.String(agent)
	if len(ref_q) > 0 do obs_args["ref"] = json.String(ref_q)
	if len(find_q) > 0 do obs_args["find"] = json.String(find_q)
	if len(mode_s) > 0 do obs_args["mode"] = json.String(mode_s)
	if max_chars > 0 do obs_args["max_chars"] = json.Integer(max_chars)
	return mcp_dispatch_tool(ctx, "cua_observe", obs_args, allocator)
}

@(private = "file")
Script_Verify_Receipt :: struct {
	state_verified: bool,
	observed_state: string,
	state_sim:      f32,
	retried_stuck:  int,
	ood_detected:   bool,
	rewound:        bool,
	critic:         Critic_Report,
	guard:          Target_Guard_Report,
	mute_result:    Mute_Result,
}

@(private = "file")
script_run_chunk :: proc(
	ctx: ^Mcp_Context,
	surface: string,
	agent: string,
	chunk: []json.Value,
	stop_ch: bool,
	find_q: string,
	max_chars: int,
	allocator := context.temp_allocator,
	harvested_out: ^[dynamic]string = nil,
	receipt_out: ^Script_Verify_Receipt = nil,
	pipe_results_out: ^[dynamic]string = nil,
	batch_critic := false,
	batch_auto_fix := false,
	batch_locked_input := false,
	fast_path := Fast_Path_Mode.Off,
) -> (out_text: string, executed: int, err_msg: string) {
	if len(chunk) == 0 do return "", 0, ""
	if len(surface) == 0 {
		return "", 0, strings.clone("no active surface; start with {\"op\":\"open\",...} or pass surface", allocator)
	}

	dyn_chunk := make([dynamic]json.Value, 0, len(chunk), context.temp_allocator)
	for item in chunk do append(&dyn_chunk, item)
	jarr, shot_err := shot_steps_to_page(surface, json.Array(dyn_chunk))
	if len(shot_err) > 0 do return "", 0, strings.clone(shot_err, allocator)

	if ext_is_surface(surface) {
		raw, merr := json.marshal(jarr, allocator = context.temp_allocator)
		if merr != nil do return "", 0, strings.clone("could not marshal actions", allocator)
		txt, err := ext_act(surface, string(raw), find_q, max_chars, allocator, false, fast_path)
		if len(err) > 0 do return txt, 0, strings.clone(err, allocator)
		return txt, len(chunk), ""
	}

	acts := mcp_parse_actions_array(jarr, context.temp_allocator, batch_critic, batch_auto_fix, batch_locked_input)
	if len(acts) == 0 do return "", 0, ""

	if surface_id_prefix(surface) == "tab" {
		sess, lerr := session_acquire(ctx.sm, surface, agent)
		if lerr != "" do return "", 0, strings.clone(lerr, allocator)
		txt, err := ab_act(surface, acts[:], find_q, max_chars, allocator, ctx.sm, sess, false, fast_path)
		if len(err) > 0 do return txt, 0, strings.clone(err, allocator)
		return txt, len(acts), ""
	}

	rep := session_act_batch(ctx.reg, ctx.sm, surface, agent, acts[:], stop_ch, allocator, false, batch_locked_input, fast_path)
	if harvested_out != nil {
		for row in rep.harvested {
			append(harvested_out, strings.clone(row, harvested_out.allocator))
		}
	}
	if pipe_results_out != nil && len(rep.pipe_summary) > 0 {
		append(pipe_results_out, strings.clone(rep.pipe_summary, pipe_results_out.allocator))
	}
	if receipt_out != nil {
		if rep.state_verified do receipt_out.state_verified = true
		if len(rep.observed_state) > 0 {
			receipt_out.observed_state = strings.clone(rep.observed_state, context.temp_allocator)
			receipt_out.state_sim = rep.state_sim
		}
		receipt_out.retried_stuck += rep.retried_stuck
		if rep.ood_detected do receipt_out.ood_detected = true
		if rep.rewound do receipt_out.rewound = true
		if rep.critic.ran do receipt_out.critic = rep.critic
		if rep.guard.active do receipt_out.guard = rep.guard
		if rep.mute_result.has_result {
			receipt_out.mute_result = Mute_Result{
				has_result = true,
				muted      = rep.mute_result.muted,
				persisted  = rep.mute_result.persisted,
				pid        = rep.mute_result.pid,
				surface    = strings.clone(rep.mute_result.surface, context.temp_allocator),
			}
		}
	}
	if len(rep.error_msg) > 0 {
		return rep.diff_text, rep.executed, rep.error_msg
	}
	return rep.diff_text, rep.executed, ""
}

@(private = "file")
script_collect_notes :: proc(notes: ^[dynamic]string, text: string) {
	for line in strings.split_lines(text, context.temp_allocator) {
		if strings.has_prefix(line, "[") do break // the page starts here
		if strings.has_prefix(line, STEP_NOTE_PREFIX) do append(notes, line[len(STEP_NOTE_PREFIX):])
	}
}

@(private = "file")
script_match_format_mark :: proc(obs_lower: string, want_tok: string) -> bool {
	tok := strings.trim_space(strings.to_lower(want_tok, context.temp_allocator))
	if len(tok) == 0 do return true
	switch tok {
	case "list":
		return strings.contains(obs_lower, "bullet_list(") || strings.contains(obs_lower, "ordered_list(")
	case "bullet", "ul", "bullet_list":
		return strings.contains(obs_lower, "bullet_list(")
	case "ordered", "ol", "numbered", "ordered_list":
		return strings.contains(obs_lower, "ordered_list(")
	case "bold", "strong":
		return strings.contains(obs_lower, "bold(") || strings.contains(obs_lower, "fmt=bold") || strings.contains(obs_lower, ",bold")
	case "italic", "em":
		return strings.contains(obs_lower, "italic(") || strings.contains(obs_lower, "fmt=italic") || strings.contains(obs_lower, ",italic")
	case "underline":
		return strings.contains(obs_lower, "underline(") || strings.contains(obs_lower, "fmt=underline") || strings.contains(obs_lower, ",underline")
	case "heading", "h1", "h2", "h3":
		return strings.contains(obs_lower, "heading(") || strings.contains(obs_lower, "block=h")
	case "code":
		return strings.contains(obs_lower, "code(")
	case "link":
		return strings.contains(obs_lower, "link(")
	}
	return strings.contains(obs_lower, tok)
}

script_check_assert :: proc(obs_text: string, want_text: string, absent_text: string, want_format: string) -> (ok: bool, reason: string) {
	low := strings.to_lower(obs_text, context.temp_allocator)
	norm_obs := ""
	if len(want_text) > 0 {
		// Support `a|b` OR alternatives just like `find`, with automatic multi-locale numeric
		// normalization fallback (`79.520` == `79,520` == `79520` == Eastern Arabic `٧٩٥٢٠`).
		matched := false
		for alt in strings.split(want_text, "|", context.temp_allocator) {
			a := strings.trim_space(strings.to_lower(alt, context.temp_allocator))
			if len(a) == 0 do continue
			if strings.contains(low, a) {
				matched = true
				break
			}
			if string_has_any_digit(a) {
				if len(norm_obs) == 0 {
					norm_obs = normalize_numeric_locale(low, context.temp_allocator)
				}
				na := normalize_numeric_locale(a, context.temp_allocator)
				if len(na) > 0 && strings.contains(norm_obs, na) {
					matched = true
					break
				}
			}
		}
		if !matched {
			return false, fmt.tprintf("expected text %q not found", want_text)
		}
	}
	if len(absent_text) > 0 {
		ab := strings.trim_space(strings.to_lower(absent_text, context.temp_allocator))
		if len(ab) > 0 {
			if strings.contains(low, ab) {
				return false, fmt.tprintf("unexpected text %q is still present", absent_text)
			}
			if string_has_any_digit(ab) {
				if len(norm_obs) == 0 {
					norm_obs = normalize_numeric_locale(low, context.temp_allocator)
				}
				nab := normalize_numeric_locale(ab, context.temp_allocator)
				if len(nab) > 0 && strings.contains(norm_obs, nab) {
					return false, fmt.tprintf("unexpected text %q is still present", absent_text)
				}
			}
		}
	}
	if len(want_format) > 0 {
		for tok in strings.split(want_format, ",", context.temp_allocator) {
			if !script_match_format_mark(low, tok) {
				return false, fmt.tprintf("expected rich-text format %q not found (observe a contenteditable ref)", strings.trim_space(tok))
			}
		}
	}
	return true, ""
}

@(private = "file")
script_find_switch_surface :: proc(
	ctx: ^Mcp_Context,
	cur_surface: string,
	want_sid: string,
	want_app: string,
	want_title: string,
	exclude_cur: bool,
	wait_ms: int,
	allocator := context.temp_allocator,
) -> string {
	if len(want_sid) > 0 {
		if !continuity_is_logical_alias(want_sid) {
			return strings.clone(want_sid, allocator)
		}
		limit := clamp(wait_ms > 0 ? wait_ms : 3000, 50, 15_000)
		t0 := time.tick_now()
		for {
			if resolved, rok, _ := continuity_resolve_surface(ctx.reg, ctx.sm, want_sid, allocator); rok {
				return resolved
			}
			if int(time.duration_milliseconds(time.tick_since(t0))) >= limit do break
			time.sleep(80 * time.Millisecond)
		}
		return ""
	}
	app_l := strings.to_lower(want_app, context.temp_allocator)
	title_l := strings.to_lower(want_title, context.temp_allocator)
	limit := clamp(wait_ms > 0 ? wait_ms : 3000, 50, 15_000)
	t0 := time.tick_now()
	for {
		list := registry_list_surfaces(ctx.reg, ctx.sm, "", context.temp_allocator)
		best := ""
		fallback := ""
		for s in list {
			al := strings.to_lower(s.app_or_url, context.temp_allocator)
			tl := strings.to_lower(s.title, context.temp_allocator)
			if len(app_l) > 0 && !strings.contains(al, app_l) do continue
			if len(title_l) > 0 && !strings.contains(tl, title_l) do continue
			if exclude_cur && s.id == cur_surface {
				if len(fallback) == 0 do fallback = s.id
				continue
			}
			best = s.id
			break
		}
		if len(best) > 0 do return strings.clone(best, allocator)
		if int(time.duration_milliseconds(time.tick_since(t0))) >= limit {
			if len(fallback) > 0 do return strings.clone(fallback, allocator)
			break
		}
		time.sleep(80 * time.Millisecond)
	}
	return ""
}

mcp_run_script :: proc(
	ctx: ^Mcp_Context,
	args: json.Object,
	arr: json.Array,
	initial_surface: string,
	agent: string,
	allocator := context.allocator,
) -> (result_json: string, is_err: bool) {
	t0 := time.tick_now()
	stop_ch := jbool(args, "stop_on_change", false)
	batch_critic := jbool(args, "critic", false)
	batch_auto_fix := jbool(args, "auto_fix", false)
	batch_locked_input := jbool(args, "locked_input", false)
	fast_path := mcp_parse_fast_path_arg(args)
	find_q := jstr(args, "find")
	max_chars := jint(args, "max_chars", 0)
	wait_for := jstr(args, "wait_for")

	cur_surface := strings.clone(initial_surface, context.temp_allocator)
	executed := 0
	skipped_opt := 0
	total := len(arr)
	failed_step := -1
	err_msg := ""
	last_diff := ""
	last_context_json := ""
	last_gather_json := ""

	reads := make([dynamic]string, 0, 4, context.temp_allocator)
	read_labels := make([dynamic]string, 0, 4, context.temp_allocator)
	harvested := make([dynamic]string, 0, 0, context.temp_allocator)
	pipe_results := make([dynamic]string, 0, 2, context.temp_allocator)
	handoff_results := make([dynamic]string, 0, 2, context.temp_allocator)
	notes := make([dynamic]string, 0, 4, context.temp_allocator) // from every chunk; `diff` is only the last one's
	receipt: Script_Verify_Receipt

	i := 0
	for i < len(arr) {
		aobj, ok := arr[i].(json.Object)
		if !ok {
			i += 1
			continue
		}
		op := script_step_op(aobj, context.temp_allocator)
		is_opt := jbool(aobj, "optional", false)

		if !is_opt && !script_is_orchestration_op(op, aobj, cur_surface) {
			// Greedily chunk consecutive required UI actions into one fast native batch.
			j := i + 1
			for j < len(arr) {
				nobj, nok := arr[j].(json.Object)
				if !nok do break
				if jbool(nobj, "optional", false) do break
				nop := script_step_op(nobj, context.temp_allocator)
				if script_is_orchestration_op(nop, nobj, cur_surface) do break
				j += 1
			}
			is_last := (j == len(arr))
			diff, n_exec, cerr := script_run_chunk(
				ctx, cur_surface, agent, arr[i:j], stop_ch,
				is_last ? find_q : "", is_last ? max_chars : 0, context.temp_allocator, &harvested, &receipt, &pipe_results,
				batch_critic, batch_auto_fix, batch_locked_input, fast_path,
			)
			if len(diff) > 0 do last_diff = diff
			script_collect_notes(&notes, diff)
			executed += n_exec
			if len(cerr) > 0 {
				failed_step = i + n_exec + 1
				err_msg = fmt.tprintf("step %d: %s", failed_step, cerr)
				break
			}
			i = j
			continue
		}

		// Optional normal UI step: run in isolation, skip cleanly on failure.
		if is_opt && !script_is_orchestration_op(op, aobj, cur_surface) {
			diff, n_exec, cerr := script_run_chunk(ctx, cur_surface, agent, arr[i:i+1], false, "", 0, context.temp_allocator, &harvested, &receipt, &pipe_results, batch_critic, batch_auto_fix, batch_locked_input, fast_path)
			if len(cerr) > 0 {
				skipped_opt += 1
			} else {
				if len(diff) > 0 do last_diff = diff
				script_collect_notes(&notes, diff)
				executed += max(1, n_exec)
			}
			i += 1
			continue
		}

		// Orchestration directives.
		switch op {
		case "open":
			if surface_id_prefix(cur_surface) == "mirror" {
				app_q := strings.trim_space(jstr(aobj, "app"))
				url_q := strings.trim_space(jstr(aobj, "url", jstr(aobj, "target")))
				target_u := len(app_q) > 0 ? fmt.tprintf("app:%s", app_q) : url_q
				if len(target_u) > 0 {
					one := [1]Action{Act_Goto{url = target_u}}
					rep := session_act_batch(ctx.reg, ctx.sm, cur_surface, agent, one[:], false, context.temp_allocator)
					if len(rep.error_msg) > 0 {
						if is_opt {
							skipped_opt += 1
						} else {
							failed_step = i + 1
							err_msg = fmt.tprintf("step %d (open): %s", failed_step, rep.error_msg)
							break
						}
					} else {
						if len(rep.diff_text) > 0 do last_diff = rep.diff_text
						executed += 1
					}
					i += 1
					continue
				}
			}
			open_args := make(json.Object, 8, context.temp_allocator)
			if u := jstr(aobj, "url", jstr(aobj, "path", jstr(aobj, "target"))); len(u) > 0 do open_args["url"] = json.String(u)
			if a := jstr(aobj, "app"); len(a) > 0 do open_args["app"] = json.String(a)
			if p := jstr(aobj, "profile"); len(p) > 0 do open_args["profile"] = json.String(p)
			if jbool(aobj, "foreground", false) do open_args["foreground"] = json.Boolean(true)
			if jbool(aobj, "new_document", false) do open_args["new_document"] = json.Boolean(true)
			open_args["agent_id"] = json.String(agent)
			otxt, oerr := mcp_dispatch_tool(ctx, "cua_open", open_args, context.temp_allocator)
			if oerr {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (open): %s", failed_step, otxt)
					break
				}
			} else {
				if sid := script_extract_surface_from_open(otxt, context.temp_allocator); len(sid) > 0 {
					cur_surface = sid
					mcp_set_last_surface(ctx, sid)
				}
				last_diff = otxt
				executed += 1
			}

		case "switch":
			want_sid := jstr(aobj, "surface")
			want_app := jstr(aobj, "app")
			want_title := jstr(aobj, "title", jstr(aobj, "filter", jstr(aobj, "name")))
			excl := jbool(aobj, "exclude_current", len(want_sid) == 0)
			wms := jint(aobj, "wait_ms", jint(aobj, "duration_ms", jint(aobj, "ms", 3000)))
			found := script_find_switch_surface(ctx, cur_surface, want_sid, want_app, want_title, excl, wms, context.temp_allocator)
			if len(found) == 0 {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (switch): no surface matched app=%q title=%q within %dms", failed_step, want_app, want_title, wms)
					break
				}
			} else {
				cur_surface = found
				mcp_set_last_surface(ctx, found)
				executed += 1
			}

		case "close":
			target_sid := jstr(aobj, "surface", cur_surface)
			close_args := make(json.Object, 5, context.temp_allocator)
			if len(target_sid) > 0 do close_args["surface"] = json.String(target_sid)
			if jbool(aobj, "close_app", false) do close_args["close_app"] = json.Boolean(true)
			if jbool(aobj, "force_user_window", false) do close_args["force_user_window"] = json.Boolean(true)
			if jbool(aobj, "discard_changes", false) do close_args["discard_changes"] = json.Boolean(true)
			ctxt, cerr := mcp_dispatch_tool(ctx, "cua_close", close_args, context.temp_allocator)
			if cerr && !is_opt {
				failed_step = i + 1
				err_msg = fmt.tprintf("step %d (close): %s", failed_step, ctxt)
				break
			}
			last_diff = ctxt
			if !strings.contains(ctxt, `"closed":false`) && target_sid == cur_surface {
				cur_surface = ""
			}
			executed += 1

		case "chapter":
			rec_args := make(json.Object, 4, context.temp_allocator)
			rec_args["action"] = json.String("chapter")
			rec_args["title"] = json.String(jstr(aobj, "title", jstr(aobj, "text", "Step")))
			if st := jstr(aobj, "status"); len(st) > 0 do rec_args["status"] = json.String(st)
			_, _ = mcp_dispatch_tool(ctx, "cua_record", rec_args, context.temp_allocator)
			executed += 1

		case "check":
			rec_args := make(json.Object, 4, context.temp_allocator)
			rec_args["action"] = json.String("check")
			rec_args["label"] = json.String(jstr(aobj, "label", jstr(aobj, "text", "Check")))
			rec_args["status"] = json.String(jstr(aobj, "status", "passed"))
			_, _ = mcp_dispatch_tool(ctx, "cua_record", rec_args, context.temp_allocator)
			executed += 1

		case "mute":
			want_m := jbool(aobj, "muted", true)
			persist_m := jbool(aobj, "persist", true)
			target_s := jstr(aobj, "surface", cur_surface)
			ok_m, pid_m, err_m := cua_audio_apply_mute(ctx.reg, target_s, want_m, persist_m, context.temp_allocator)
			if !ok_m {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (mute): %s", failed_step, err_m)
					break
				}
			} else {
				receipt.mute_result = Mute_Result{
					has_result = true,
					muted      = want_m,
					persisted  = persist_m,
					pid        = pid_m,
					surface    = strings.clone(target_s, context.temp_allocator),
				}
				executed += 1
			}

		case "read":
			if len(cur_surface) == 0 {
				if is_opt { skipped_opt += 1; i += 1; continue }
				failed_step = i + 1
				err_msg = fmt.tprintf("step %d (read): no active surface", failed_step)
				break
			}
			r_ref := jstr(aobj, "ref")
			r_find := jstr(aobj, "find", jstr(aobj, "name"))
			r_mode := jstr(aobj, "mode", len(r_ref) > 0 ? "" : "snapshot")
			r_lim := jint(aobj, "max_chars", 4000)
			r_sp := parse_spatial_anchor(aobj, context.temp_allocator)
			rtxt: string
			rerr: bool
			if len(r_ref) == 0 && spatial_anchor_active(r_sp) {
				f_args := make(json.Object, 12, context.temp_allocator)
				f_args["surface"] = json.String(cur_surface)
				f_args["agent_id"] = json.String(agent)
				if len(r_find) > 0 do f_args["find"] = json.String(r_find)
				if rr := jstr(aobj, "role"); len(rr) > 0 do f_args["role"] = json.String(rr)
				if len(r_sp.same_row_as) > 0 do f_args["same_row_as"] = json.String(r_sp.same_row_as)
				if len(r_sp.right_of) > 0 do f_args["right_of"] = json.String(r_sp.right_of)
				if len(r_sp.left_of) > 0 do f_args["left_of"] = json.String(r_sp.left_of)
				if len(r_sp.below) > 0 do f_args["below"] = json.String(r_sp.below)
				if len(r_sp.above) > 0 do f_args["above"] = json.String(r_sp.above)
				if len(r_sp.inside) > 0 do f_args["inside"] = json.String(r_sp.inside)
				if len(r_sp.near) > 0 do f_args["near"] = json.String(r_sp.near)
				if len(r_sp.icon) > 0 do f_args["icon"] = json.String(r_sp.icon)
				rtxt, rerr = mcp_dispatch_tool(ctx, "cua_find", f_args, context.temp_allocator)
			} else {
				rtxt, rerr = script_observe_surface(ctx, cur_surface, agent, r_ref, r_find, r_mode, r_lim, context.temp_allocator)
			}
			if rerr {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (read): %s", failed_step, rtxt)
					break
				}
			} else {
				r_into := strings.trim_space(jstr(aobj, "into", jstr(aobj, "into_pipe")))
				if len(r_into) > 0 {
					field_name := jstr(aobj, "as", jstr(aobj, "label", "value"))
					merge_key := strings.trim_space(jstr(aobj, "merge_key"))
					key_val := jstr(aobj, "key_value")
					dedupe_by := strings.trim_space(jstr(aobj, "dedupe_by"))
					prow := make(Pipe_Row, 4, context.temp_allocator)
					if fv, has_f := aobj["fields"]; has_f {
						if fo, ok_f := fv.(json.Object); ok_f {
							for fk, fval in pipe_row_from_json(fo, context.temp_allocator) {
								prow[fk] = fval
							}
						}
					}
					prow[field_name] = strings.trim_space(rtxt)
					if len(merge_key) > 0 && len(key_val) > 0 {
						prow[merge_key] = key_val
					}
					perr := ""
					if len(merge_key) > 0 {
						_, _, perr = pipe_upsert(r_into, prow, merge_key)
					} else {
						one := [1]Pipe_Row{prow}
						_, _, perr = pipe_append(r_into, one[:], dedupe_by)
					}
					if len(perr) > 0 {
						if is_opt {
							skipped_opt += 1
						} else {
							failed_step = i + 1
							err_msg = fmt.tprintf("step %d (read->pipe): %s", failed_step, perr)
							break
						}
					} else {
						if sum, serr := pipe_summary(r_into, 3, context.temp_allocator); len(serr) == 0 {
							append(&pipe_results, sum)
						}
						executed += 1
					}
				} else {
					lbl := jstr(aobj, "as", jstr(aobj, "label", fmt.tprintf("step_%d", i + 1)))
					append(&read_labels, lbl)
					append(&reads, rtxt)
					last_diff = rtxt
					executed += 1
				}
			}

		case "pipe":
			p_res, p_err := pipe_exec_act_op(aobj, context.temp_allocator)
			if len(p_err) > 0 {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (pipe): %s", failed_step, p_err)
					break
				}
			} else {
				append(&pipe_results, p_res)
				executed += 1
			}

		case "context":
			hc := human_context_read(context.temp_allocator)
			last_context_json = human_context_to_json(&hc, context.temp_allocator)
			if as_lbl := jstr(aobj, "as"); len(as_lbl) > 0 {
				append(&read_labels, as_lbl)
				append(&reads, last_context_json)
			}
			executed += 1

		case "gather":
			surf_list := make([dynamic]string, 0, 8, context.temp_allocator)
			if sv, has_s := aobj["surfaces"]; has_s {
				if sarr, ok_s := sv.(json.Array); ok_s {
					for se in sarr {
						if ss, is_str := se.(json.String); is_str && len(strings.trim_space(ss)) > 0 {
							append(&surf_list, ss)
						}
					}
				}
			}
			if len(surf_list) == 0 && len(cur_surface) > 0 {
				append(&surf_list, cur_surface)
			}
			g_find := jstr(aobj, "find", jstr(aobj, "name"))
			g_into := jstr(aobj, "into")
			g_lim := jint(aobj, "max_chars", 4000)
			grep := human_gather_surfaces(ctx.reg, ctx.sm, surf_list[:], g_find, g_into, g_lim, context.temp_allocator)
			last_gather_json = human_gather_to_json(&grep, context.temp_allocator)
			if as_lbl := jstr(aobj, "as"); len(as_lbl) > 0 {
				append(&read_labels, as_lbl)
				append(&reads, last_gather_json)
			}
			executed += 1

		case "handoff", "continuity":
			ho, herr := continuity_exec_handoff(ctx, aobj, cur_surface, agent, context.temp_allocator)
			if len(herr) > 0 {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (handoff): %s", failed_step, herr)
					break
				}
			} else {
				if len(ho.resolved_to) > 0 {
					cur_surface = ho.resolved_to
					mcp_set_last_surface(ctx, ho.resolved_to)
				}
				append(&handoff_results, ho.receipt_json)
				executed += 1
			}

		case "watch":
			wargs := aobj
			if len(jstr(aobj, "surface")) == 0 && len(cur_surface) > 0 && len(jstr(aobj, "watch_id")) == 0 {
				wcopy := make(json.Object, len(aobj) + 2, context.temp_allocator)
				for wk, wv in aobj do wcopy[wk] = wv
				wcopy["surface"] = json.String(cur_surface)
				if _, has_act := wcopy["action"]; !has_act {
					wcopy["action"] = json.String("wait")
				}
				wargs = wcopy
			}
			wres, werr := watch_dispatch_mcp(ctx, wargs, context.temp_allocator)
			if werr {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (watch): %s", failed_step, wres)
					break
				}
			} else {
				if as_lbl := jstr(aobj, "as", jstr(aobj, "label")); len(as_lbl) > 0 {
					append(&read_labels, as_lbl)
					append(&reads, wres)
				}
				executed += 1
			}

		case "stream":
			sargs := aobj
			if (len(jstr(aobj, "surface")) == 0 && len(cur_surface) > 0 && len(jstr(aobj, "stream_id")) == 0) || len(jstr(aobj, "action")) == 0 {
				scopy := make(json.Object, len(aobj) + 2, context.temp_allocator)
				for sk, sv in aobj do scopy[sk] = sv
				if len(jstr(scopy, "surface")) == 0 && len(cur_surface) > 0 && len(jstr(scopy, "stream_id")) == 0 {
					scopy["surface"] = json.String(cur_surface)
				}
				if _, has_act := scopy["action"]; !has_act {
					scopy["action"] = json.String("start")
				}
				sargs = scopy
			}
			sres, serr := stream_dispatch_mcp(ctx, sargs, context.temp_allocator)
			if serr {
				if is_opt {
					skipped_opt += 1
				} else {
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (stream): %s", failed_step, sres)
					break
				}
			} else {
				as_lbl := jstr(aobj, "as", jstr(aobj, "label", "stream"))
				append(&read_labels, as_lbl)
				append(&reads, sres)
				executed += 1
			}

		case "assert":
			if len(cur_surface) == 0 {
				if is_opt { skipped_opt += 1; i += 1; continue }
				failed_step = i + 1
				err_msg = fmt.tprintf("step %d (assert): no active surface", failed_step)
				break
			}
			a_ref := jstr(aobj, "ref")
			a_text := jstr(aobj, "text")
			a_absent := jstr(aobj, "absent")
			a_fmt := jstr(aobj, "format", jstr(aobj, "marks"))
			a_mode := jstr(aobj, "mode", len(a_ref) > 0 ? "" : "tree")
			t_lim := clamp(jint(aobj, "timeout_ms", jint(aobj, "duration_ms", jint(aobj, "ms", 2500))), 50, 15_000)
			at0 := time.tick_now()
			passed := false
			reason := ""
			obs_last := ""
			for {
				obs_txt, oerr := script_observe_surface(ctx, cur_surface, agent, a_ref, "", a_mode, 16000, context.temp_allocator)
				if !oerr {
					obs_last = obs_txt
					passed, reason = script_check_assert(obs_txt, a_text, a_absent, a_fmt)
					if passed do break
				} else {
					reason = obs_txt
				}
				if int(time.duration_milliseconds(time.tick_since(at0))) >= t_lim do break
				time.sleep(150 * time.Millisecond)
			}
			// Auto-log to active recording if `label` is provided.
			if albl := jstr(aobj, "label"); len(albl) > 0 {
				rec_args := make(json.Object, 4, context.temp_allocator)
				rec_args["action"] = json.String("check")
				rec_args["label"] = json.String(albl)
				rec_args["status"] = json.String(passed ? "passed" : "failed")
				_, _ = mcp_dispatch_tool(ctx, "cua_record", rec_args, context.temp_allocator)
			}
			if !passed {
				if is_opt {
					skipped_opt += 1
				} else {
					if len(obs_last) > 0 do last_diff = obs_last
					failed_step = i + 1
					err_msg = fmt.tprintf("step %d (assert): %s", failed_step, reason)
					break
				}
			} else {
				if len(obs_last) > 0 do last_diff = obs_last
				executed += 1
			}
		}

		if failed_step >= 0 do break
		i += 1
	}

	// Trailing `wait_for` support on top-level cua_act args.
	if failed_step < 0 && len(wait_for) > 0 && len(cur_surface) > 0 {
		wt0 := time.tick_now()
		found_wf := false
		for int(time.duration_milliseconds(time.tick_since(wt0))) < 5000 {
			obs_txt, oerr := script_observe_surface(ctx, cur_surface, agent, "", "", "tree", 8000, context.temp_allocator)
			if !oerr && strings.contains(strings.to_lower(obs_txt, context.temp_allocator), strings.to_lower(wait_for, context.temp_allocator)) {
				last_diff = obs_txt
				found_wf = true
				break
			}
			time.sleep(120 * time.Millisecond)
		}
		if !found_wf {
			failed_step = total
			err_msg = fmt.tprintf("wait_for %q did not appear within 5000ms", wait_for)
		}
	}

	// On mid-script failure, grab a fresh recovery snapshot right on the active surface so the
	// caller can adjust only the remaining steps in one fast follow-up turn.
	fail_snap := ""
	if failed_step >= 0 && len(cur_surface) > 0 {
		obs_txt, oerr := script_observe_surface(ctx, cur_surface, agent, "", "", "tree", 4000, context.temp_allocator)
		if !oerr do fail_snap = obs_txt
	}

	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, `{{"ok":%s,"script":true,"executed":%d,"total":%d,"elapsed_ms":%.1f`,
		failed_step < 0 ? "true" : "false", executed, total, elapsed_ms)
	if skipped_opt > 0 do fmt.sbprintf(&sb, `,"skipped_optional":%d`, skipped_opt)
	if len(cur_surface) > 0 {
		strings.write_string(&sb, `,"surface":`)
		write_json_string(&sb, cur_surface)
	}
	if len(notes) > 0 {
		strings.write_string(&sb, `,"notes":[`)
		for n, idx in notes {
			if idx > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, n)
		}
		strings.write_byte(&sb, ']')
	}
	if len(reads) > 0 {
		strings.write_string(&sb, `,"reads":{`)
		for r, idx in reads {
			if idx > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, read_labels[idx])
			strings.write_byte(&sb, ':')
			write_json_string(&sb, r)
		}
		strings.write_byte(&sb, '}')
	}
	if len(harvested) > 0 {
		strings.write_string(&sb, `,"harvested":[`)
		for row, idx in harvested {
			if idx > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, row)
		}
		strings.write_byte(&sb, ']')
	}
	if len(pipe_results) == 1 {
		strings.write_string(&sb, `,"pipe":`)
		strings.write_string(&sb, pipe_results[0])
	} else if len(pipe_results) > 1 {
		strings.write_string(&sb, `,"pipes":[`)
		for pr, idx in pipe_results {
			if idx > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, pr)
		}
		strings.write_byte(&sb, ']')
	}
	if len(handoff_results) == 1 {
		strings.write_string(&sb, `,"handoff":`)
		strings.write_string(&sb, handoff_results[0])
	} else if len(handoff_results) > 1 {
		strings.write_string(&sb, `,"handoffs":[`)
		for hr, idx in handoff_results {
			if idx > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, hr)
		}
		strings.write_byte(&sb, ']')
	}
	if receipt.state_verified do strings.write_string(&sb, `,"state_verified":true`)
	if len(receipt.observed_state) > 0 {
		strings.write_string(&sb, `,"observed_state":`)
		write_json_string(&sb, receipt.observed_state)
		fmt.sbprintf(&sb, `,"state_sim":%.3f`, receipt.state_sim)
	}
	if receipt.retried_stuck > 0 do fmt.sbprintf(&sb, `,"retried_stuck":%d`, receipt.retried_stuck)
	if receipt.ood_detected do strings.write_string(&sb, `,"ood_detected":true`)
	if receipt.rewound do strings.write_string(&sb, `,"rewound":true`)
	critic_write_json_fields(&sb, receipt.critic)
	target_guard_write_json_fields(&sb, receipt.guard)
	if receipt.mute_result.has_result {
		fmt.sbprintf(&sb, `,"muted":%s,"persisted":%s,"pid":%d`,
			receipt.mute_result.muted ? "true" : "false",
			receipt.mute_result.persisted ? "true" : "false",
			receipt.mute_result.pid,
		)
		if len(cur_surface) == 0 && len(receipt.mute_result.surface) > 0 {
			strings.write_string(&sb, `,"surface":`)
			write_json_string(&sb, receipt.mute_result.surface)
		}
	}
	if len(last_context_json) > 0 {
		strings.write_string(&sb, `,"context":`)
		strings.write_string(&sb, last_context_json)
	}
	if len(last_gather_json) > 0 {
		strings.write_string(&sb, `,"gather":`)
		strings.write_string(&sb, last_gather_json)
	}
	if failed_step >= 0 {
		fmt.sbprintf(&sb, `,"failed_step":%d,"error":`, failed_step)
		write_json_string(&sb, err_msg)
		if len(fail_snap) > 0 {
			strings.write_string(&sb, `,"snapshot":`)
			write_json_string(&sb, fail_snap)
		}
		strings.write_string(&sb, `,"hint":"Stopped on unexpected state; inspect snapshot and send one follow-up cua_act for the remaining steps."`)
	} else if len(last_diff) > 0 {
		strings.write_string(&sb, `,"diff":`)
		write_json_string(&sb, last_diff)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), failed_step >= 0
}
