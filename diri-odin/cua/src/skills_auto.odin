package cua

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// UNIFIED WEB + NATIVE SKILLS & PASSIVE AUTOMATIC REPETITION DETECTOR
//
// Passively observes successful `cua_act` calls across both web apps (origin-keyed
// `web.<host>`) and native macOS apps (`<bundle_id>`). When the same multi-step
// structural sequence (e.g. opening a modal dialog and filling 5 heterogeneous
// fields) is repeated >= 2 times with different inputs, it automatically:
//   1. Aligns the occurrences and identifies every varying input slot
//   2. Names clean snake_case parameters from field labels (`title`, `due_date`, ...)
//   3. Builds a ready-to-save parameterized skill draft (`detected` / `save_detected`)
//   4. Emits a 1-line hint on `cua_act` so the agent can immediately switch to
//      zero-LLM batched replay (`cua_skills(action:"run", args_list:[...])`)
// ═════════════════════════════════════════════════════════════════════════════

SKILL_AUTO_LOG_CAP :: 160

Skill_Auto_Step :: struct {
	app_key:   string,
	app_name:  string,
	surface:   string,
	op:        string,
	role:      string,
	name:      string,
	nth:       int,
	mode:      string,
	key:       string,
	mods:      int,
	submit:    bool,
	double:    bool,
	right:     bool,
	from_role: string,
	from_name: string,
	to_role:   string,
	to_name:   string,
	literal:   string,
	wait_ms:   int,
	sig:       string,
}

Skill_Detected_Draft :: struct {
	valid:             bool,
	hint_emitted_at:   int,
	app:               Skill_App_Ref,
	surface:           string,
	occurrences:       int,
	step_count:        int,
	params:            [dynamic]Skill_Param,
	steps_json:        string,
	example_args_json: string,
	pattern_sig:       string,
}

skills_auto_step_destroy :: proc(s: ^Skill_Auto_Step) {
	delete(s.app_key)
	delete(s.app_name)
	delete(s.surface)
	delete(s.op)
	delete(s.role)
	delete(s.name)
	delete(s.mode)
	delete(s.key)
	delete(s.from_role)
	delete(s.from_name)
	delete(s.to_role)
	delete(s.to_name)
	delete(s.literal)
	delete(s.sig)
	s^ = {}
}

skills_detected_clear :: proc(d: ^Skill_Detected_Draft) {
	delete(d.app.bundle_id)
	delete(d.app.name)
	delete(d.surface)
	for p in d.params {
		delete(p.name)
		delete(p.description)
	}
	delete(d.params)
	delete(d.steps_json)
	delete(d.example_args_json)
	delete(d.pattern_sig)
	d^ = {}
}

skills_auto_destroy :: proc(eng: ^Skill_Engine) {
	for &s in eng.auto_log do skills_auto_step_destroy(&s)
	delete(eng.auto_log)
	eng.auto_log = nil
	for r in eng.passive_rows {
		delete(r.ref_key)
		delete(r.role)
		delete(r.label)
	}
	delete(eng.passive_rows)
	eng.passive_rows = nil
	skills_detected_clear(&eng.detected)
}

// Normalizes a URL or web app identifier into a valid `web.<host>` bundle_id.
skills_web_origin_key :: proc(raw: string, allocator := context.temp_allocator) -> (bundle_id, display: string, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 do return "", "", false
	low := strings.to_lower(s, context.temp_allocator)
	host := ""
	if strings.has_prefix(low, "http://") {
		host = low[7:]
	} else if strings.has_prefix(low, "https://") {
		host = low[8:]
	} else if strings.has_prefix(low, "web:") {
		host = low[4:]
	} else if strings.has_prefix(low, "web.") {
		host = low[4:]
	} else {
		return "", "", false
	}
	if slash := strings.index_byte(host, '/'); slash >= 0 do host = host[:slash]
	if q := strings.index_byte(host, '?'); q >= 0 do host = host[:q]
	if h := strings.index_byte(host, '#'); h >= 0 do host = host[:h]
	if at := strings.last_index_byte(host, '@'); at >= 0 do host = host[at + 1:]
	// Strip ephemeral port (e.g. 127.0.0.1:54321 -> 127.0.0.1) so skills survive dev server restarts.
	if colon := strings.last_index_byte(host, ':'); colon >= 0 {
		host = host[:colon]
	}
	host = strings.trim_space(host)
	if len(host) == 0 do return "", "", false

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "web.")
	for i := 0; i < len(host); i += 1 {
		c := host[i]
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_' {
			strings.write_byte(&sb, c)
		} else {
			strings.write_byte(&sb, '_')
		}
	}
	bid := strings.to_string(sb)
	if !skills_valid_bundle_id(bid) do return "", "", false
	return strings.clone(bid, allocator), strings.clone(host, allocator), true
}

// Resolves the canonical Skill_App_Ref (`web.<host>` or macOS bundle id) for a live surface ID.
skills_surface_app_ref :: proc(ctx: ^Mcp_Context, surface: string, allocator := context.temp_allocator) -> (ref: Skill_App_Ref, ok: bool) {
	if len(surface) == 0 do return {}, false
	// 1. Mock surface
	for &m in ctx.reg.mocks {
		if m.info.id == surface {
			bid := skills_valid_bundle_id(m.info.app_or_url) ? m.info.app_or_url : fmt.tprintf("mock.%s", m.info.id)
			return Skill_App_Ref{
				bundle_id = strings.clone(bid, allocator),
				name      = strings.clone(len(m.info.title) > 0 ? m.info.title : bid, allocator),
			}, true
		}
	}
	// 2. Browser tab (headless or extension)
	if ext_is_surface(surface) || surface_id_prefix(surface) == "tab" {
		if t := ab_tab_find(surface); t != nil && len(t.last_url) > 0 {
			if bid, disp, wok := skills_web_origin_key(t.last_url, allocator); wok {
				return Skill_App_Ref{bundle_id = bid, name = disp}, true
			}
		}
		return Skill_App_Ref{bundle_id = strings.clone("web.browser", allocator), name = strings.clone("browser", allocator)}, true
	}
	// 3. Desktop window (`win:<wid>`) or mirrored phone (`mirror:<wid>`, e.g. Device Hub / iPhone Mirroring)
	pref := surface_id_prefix(surface)
	if (pref == "win" || pref == "mirror") && !ctx.reg.mock_only {
		colon := strings.index_byte(surface, ':')
		wid := colon > 0 ? u32(strconv.parse_int(surface[colon + 1:]) or_else 0) : 0
		if wid > 0 {
			w: Cua_Window_Info
			if cua_hal_get_window_info(wid, &w) {
				wbid := cstr_buf_to_string(w.bundle_id[:])
				wapp := cstr_buf_to_string(w.app_name[:])
				if len(wbid) > 0 && skills_valid_bundle_id(wbid) {
					return Skill_App_Ref{
						bundle_id = strings.clone(wbid, allocator),
						name      = strings.clone(len(wapp) > 0 ? wapp : wbid, allocator),
					}, true
				}
				if bid, nm, _, bok := skills_bundle_info_for_pid(w.pid, allocator); bok && skills_valid_bundle_id(bid) {
					return Skill_App_Ref{bundle_id = bid, name = len(nm) > 0 ? nm : bid}, true
				}
			}
		}
	}
	return {}, false
}

// Locates an open browser tab matching a `web.<host>` bundle_id.
skills_locate_web_app :: proc(ctx: ^Mcp_Context, bundle_id, app_name: string, allocator := context.temp_allocator) -> (t: Skill_Target, found: bool) {
	if !strings.has_prefix(bundle_id, "web.") do return {}, false
	// Prefer ctx.last_surface if it's a browser tab matching this web origin.
	if len(ctx.last_surface) > 0 && (ext_is_surface(ctx.last_surface) || surface_id_prefix(ctx.last_surface) == "tab") {
		if tb := ab_tab_find(ctx.last_surface); tb != nil {
			if bid, disp, wok := skills_web_origin_key(tb.last_url, context.temp_allocator); wok && (bid == bundle_id || bundle_id == "web.browser") {
				return Skill_Target{
					surface     = strings.clone(tb.surface_id, allocator),
					app_name    = strings.clone(disp, allocator),
					bundle_id   = strings.clone(bundle_id, allocator),
					app_version = strings.clone("web", allocator),
				}, true
			}
		}
	}
	// Scan all tracked open browser tabs (headless + extension).
	for &tb in g_ab.tabs {
		if len(tb.last_url) == 0 do continue
		if bid, disp, wok := skills_web_origin_key(tb.last_url, context.temp_allocator); wok && (bid == bundle_id || bundle_id == "web.browser") {
			return Skill_Target{
				surface     = strings.clone(tb.surface_id, allocator),
				app_name    = strings.clone(disp, allocator),
				bundle_id   = strings.clone(bundle_id, allocator),
				app_version = strings.clone("web", allocator),
			}, true
		}
	}
	// Fallback: if last_surface is an open browser tab and bundle_id is web.*, use it if nothing else matched.
	if len(ctx.last_surface) > 0 && (ext_is_surface(ctx.last_surface) || surface_id_prefix(ctx.last_surface) == "tab") {
		return Skill_Target{
			surface     = strings.clone(ctx.last_surface, allocator),
			app_name    = strings.clone(len(app_name) > 0 ? app_name : bundle_id, allocator),
			bundle_id   = strings.clone(bundle_id, allocator),
			app_version = strings.clone("web", allocator),
		}, true
	}
	return {}, false
}

@(private = "file")
skills_passive_upsert_row :: proc(eng: ^Skill_Engine, ref_k, role, label: string) {
	for &r in eng.passive_rows {
		if r.ref_key == ref_k {
			delete(r.role)
			delete(r.label)
			r.role = strings.clone(role)
			r.label = strings.clone(label)
			return
		}
	}
	append(&eng.passive_rows, Skill_Rec_Row{
		ref_key = strings.clone(ref_k),
		role    = strings.clone(role),
		label   = strings.clone(label),
	})
}

@(private = "file")
skills_passive_remove_row :: proc(eng: ^Skill_Engine, ref_k: string) {
	for i := len(eng.passive_rows) - 1; i >= 0; i -= 1 {
		if eng.passive_rows[i].ref_key == ref_k {
			delete(eng.passive_rows[i].ref_key)
			delete(eng.passive_rows[i].role)
			delete(eng.passive_rows[i].label)
			ordered_remove(&eng.passive_rows, i)
		}
	}
}

skills_passive_ingest_rows :: proc(eng: ^Skill_Engine, text: string, is_diff := false) {
	// Detect diff output automatically so partial `+ @eN` diffs never wipe existing refs!
	diff_mode := is_diff || strings.contains(text, "\n+ @") || strings.contains(text, "\n- @") || strings.contains(text, "\\n+ @")
	if !diff_mode {
		for r in eng.passive_rows {
			delete(r.ref_key)
			delete(r.role)
			delete(r.label)
		}
		clear(&eng.passive_rows)
	}
	// Support both plain multi-line browser text and JSON-escaped desktop `diff` payloads.
	normalized := text
	if strings.contains(text, "\\n") {
		s1, _ := strings.replace_all(text, "\\n", "\n", context.temp_allocator)
		s2, _ := strings.replace_all(s1, "\\\"", "\"", context.temp_allocator)
		normalized = s2
	}
	// Pass 1: apply `- ` removals first so ref reuse/re-numbering never leaves stale duplicate labels behind!
	it_rem := normalized
	for line in strings.split_lines_iterator(&it_rem) {
		t := strings.trim_space(line)
		if !strings.has_prefix(t, "- ") do continue
		t = strings.trim_space(t[2:])
		if strings.has_prefix(t, "@") {
			sp := strings.index_byte(t, ' ')
			if sp > 1 do skills_passive_remove_row(eng, t[1:sp])
		}
		scan := t
		for len(scan) > 0 {
			open_b := strings.index_byte(scan, '[')
			if open_b < 0 do break
			after_b := scan[open_b + 1:]
			close_b := strings.index(after_b, "](@")
			if close_b < 0 do break
			after_at := after_b[close_b + 3:]
			close_p := strings.index_byte(after_at, ')')
			if close_p <= 0 do break
			skills_passive_remove_row(eng, strings.trim_space(after_at[:close_p]))
			scan = after_at[close_p + 1:]
		}
	}
	// Pass 2: upsert live / added rows.
	it := normalized
	for line in strings.split_lines_iterator(&it) {
		t := strings.trim_space(line)
		if strings.has_prefix(t, "+ ") {
			t = strings.trim_space(t[2:])
		} else if strings.has_prefix(t, "- ") {
			continue
		}
		// 1. Standard `@ref role "label"` row
		if strings.has_prefix(t, "@") {
			sp := strings.index_byte(t, ' ')
			if sp > 1 {
				ref_k := t[1:sp]
				rest := strings.trim_space(t[sp + 1:])
				if len(rest) > 0 {
					sp2 := strings.index_byte(rest, ' ')
					role := sp2 > 0 ? rest[:sp2] : rest
					label := ""
					if q1 := strings.index_byte(rest, '"'); q1 >= 0 {
						after := rest[q1 + 1:]
						if q2 := strings.index_byte(after, '"'); q2 >= 0 {
							label = after[:q2]
						}
					}
					skills_passive_upsert_row(eng, ref_k, role, label)
				}
			}
		}
		// 2. Inline browser `[Label](@e14)` buttons/links/checkboxes on the same line
		scan := t
		for len(scan) > 0 {
			open_b := strings.index_byte(scan, '[')
			if open_b < 0 do break
			after_b := scan[open_b + 1:]
			close_b := strings.index(after_b, "](@")
			if close_b < 0 do break
			lbl := strings.trim_space(after_b[:close_b])
			after_at := after_b[close_b + 3:]
			close_p := strings.index_byte(after_at, ')')
			if close_p <= 0 do break
			ref_k := strings.trim_space(after_at[:close_p])
			if len(ref_k) > 0 && len(lbl) > 0 {
				skills_passive_upsert_row(eng, ref_k, "", lbl)
			}
			scan = after_at[close_p + 1:]
		}
	}
}

skills_passive_resolve_ref :: proc(eng: ^Skill_Engine, ref_key: string) -> (role, label: string, nth: int, ok: bool) {
	idx := -1
	for r, i in eng.passive_rows {
		if r.ref_key == ref_key {
			idx = i
			break
		}
	}
	if idx < 0 do return "", "", 0, false
	target := eng.passive_rows[idx]
	if len(strings.trim_space(target.label)) == 0 do return "", "", 0, false
	same_before := 0
	for i := 0; i < idx; i += 1 {
		if strings.equal_fold(eng.passive_rows[i].role, target.role) && strings.equal_fold(eng.passive_rows[i].label, target.label) {
			same_before += 1
		}
	}
	return target.role, target.label, same_before, true
}

@(private = "file")
skills_slugify_param :: proc(label: string, fallback_idx: int, used: ^map[string]bool, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(context.temp_allocator)
	prev_us := false
	for i := 0; i < len(label); i += 1 {
		c := label[i]
		if c >= 'A' && c <= 'Z' do c += 32
		if (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') {
			if strings.builder_len(sb) == 0 && (c >= '0' && c <= '9') {
				strings.write_string(&sb, "p_")
			}
			strings.write_byte(&sb, c)
			prev_us = false
		} else if !prev_us && strings.builder_len(sb) > 0 {
			strings.write_byte(&sb, '_')
			prev_us = true
		}
		if strings.builder_len(sb) >= 24 do break
	}
	base := strings.trim_right(strings.to_string(sb), "_")
	if len(base) == 0 || !skills_valid_param_name(base) {
		base = fmt.tprintf("input_%d", fallback_idx + 1)
	}
	cand := base
	suffix := 2
	for used[cand] {
		cand = fmt.tprintf("%s_%d", base, suffix)
		suffix += 1
	}
	used[cand] = true
	return strings.clone(cand, allocator)
}

@(private = "file")
skills_auto_step_to_json :: proc(sb: ^strings.Builder, st: ^Skill_Auto_Step, text_override: string, name_override := "") {
	strings.write_string(sb, `{"op":`)
	write_json_string(sb, st.op)
	if len(st.role) > 0 {
		strings.write_string(sb, `,"role":`)
		write_json_string(sb, st.role)
	}
	eff_name := len(name_override) > 0 ? name_override : st.name
	if len(eff_name) > 0 {
		strings.write_string(sb, `,"name":`)
		write_json_string(sb, eff_name)
	}
	if st.nth > 0 do fmt.sbprintf(sb, `,"nth":%d`, st.nth)
	if len(st.mode) > 0 {
		strings.write_string(sb, `,"mode":`)
		write_json_string(sb, st.mode)
	}
	val := len(text_override) > 0 ? text_override : st.literal
	if len(val) > 0 {
		if st.op == "menu" {
			strings.write_string(sb, `,"path":`)
		} else {
			strings.write_string(sb, `,"text":`)
		}
		write_json_string(sb, val)
	}
	if st.op == "wait" && st.wait_ms > 0 {
		fmt.sbprintf(sb, `,"ms":%d`, st.wait_ms)
	}
	if len(st.key) > 0 {
		strings.write_string(sb, `,"key":`)
		write_json_string(sb, st.key)
	}
	if st.mods > 0 do fmt.sbprintf(sb, `,"mods":%d`, st.mods)
	if st.submit do strings.write_string(sb, `,"submit":true`)
	if st.double do strings.write_string(sb, `,"double":true`)
	if st.right do strings.write_string(sb, `,"right":true`)
	if len(st.from_role) > 0 {
		strings.write_string(sb, `,"from_role":`)
		write_json_string(sb, st.from_role)
	}
	if len(st.from_name) > 0 {
		strings.write_string(sb, `,"from_name":`)
		write_json_string(sb, st.from_name)
	}
	if len(st.to_role) > 0 {
		strings.write_string(sb, `,"to_role":`)
		write_json_string(sb, st.to_role)
	}
	if len(st.to_name) > 0 {
		strings.write_string(sb, `,"to_name":`)
		write_json_string(sb, st.to_name)
	}
	strings.write_string(sb, `,"intent":`)
	write_json_string(sb, skills_default_intent(st.op, st.role, eff_name, st.key, val))
	strings.write_byte(sb, '}')
}

@(private = "file")
skills_steps_structurally_align :: proc(a, b: ^Skill_Auto_Step) -> (exact: bool, flex_click: bool) {
	if a.sig == b.sig do return true, false
	// Allow a parameterized click target (e.g. clicking different TikTok creator handles in
	// a repeated outreach flow) when role/modifiers/click flags match and both have labels.
	if a.op == "click" && b.op == "click" && len(a.name) > 0 && len(b.name) > 0 &&
	   a.nth == 0 && b.nth == 0 && a.double == b.double && a.right == b.right &&
	   strings.equal_fold(a.role, b.role) {
		return false, true
	}
	return false, false
}

// Scans the recent action log for the current app/web-origin and detects repeated
// multi-step sequences with varying inputs, auto-compiling a parameterized skill draft.
skills_auto_detect_repetition :: proc(eng: ^Skill_Engine, app: Skill_App_Ref, surface: string) -> (newly_hint: string) {
	// Collect indices of recent steps belonging to `app.bundle_id`.
	idxs := make([dynamic]int, 0, 64, context.temp_allocator)
	for i := len(eng.auto_log) - 1; i >= 0 && len(idxs) < 80; i -= 1 {
		if eng.auto_log[i].app_key != app.bundle_id do break
		append(&idxs, i)
	}
	n := len(idxs)
	if n < 6 do return "" // Need at least 2 occurrences of >= 3 steps
	// Reverse to chronological order.
	for i := 0; i < n / 2; i += 1 {
		idxs[i], idxs[n - 1 - i] = idxs[n - 1 - i], idxs[i]
	}

	best_len := 0
	best_occs := make([dynamic]int, 0, 8, context.temp_allocator)

	max_l := min(n / 2, 32)
	for l := max_l; l >= 3; l -= 1 {
		tail_start := n - l
		// Match non-overlapping occurrences scanning backward from tail_start.
		occs := make([dynamic]int, 0, 8, context.temp_allocator)
		append(&occs, tail_start)
		cursor := tail_start - l
		for cursor >= 0 {
			// Check exact structural match at cursor (allowing up to 4 stray steps gap between runs).
			matched_at := -1
			for gap := 0; gap <= 4 && cursor - gap >= 0; gap += 1 {
				pos := cursor - gap
				ok := true
				exact_anchors := 0
				flex_clicks := 0
				for j := 0; j < l; j += 1 {
					ex, fc := skills_steps_structurally_align(&eng.auto_log[idxs[pos + j]], &eng.auto_log[idxs[tail_start + j]])
					if ex {
						if eng.auto_log[idxs[tail_start + j]].op != "wait" do exact_anchors += 1
					} else if fc {
						flex_clicks += 1
					} else {
						ok = false
						break
					}
				}
				// Require >=2 non-wait fixed anchor steps whenever any click target varies so
				// unrelated click sequences never falsely merge into a skill.
				if ok && (flex_clicks == 0 || (exact_anchors >= 2 && flex_clicks <= 2)) {
					matched_at = pos
					break
				}
			}
			if matched_at < 0 do break
			append(&occs, matched_at)
			cursor = matched_at - l
		}
		if len(occs) >= 2 {
			best_len = l
			clear(&best_occs)
			for o in occs do append(&best_occs, o)
			break
		}
	}
	if best_len < 3 || len(best_occs) < 2 do return ""

	// Identify which steps varied across occurrences (auto-parameterize both varying
	// text inputs AND varying click target names like creator handles!).
	used_names := make(map[string]bool, 16, context.temp_allocator)
	param_for_step := make([]string, best_len, context.temp_allocator)
	param_is_name := make([]bool, best_len, context.temp_allocator)
	params := make([dynamic]Skill_Param, 0, 8)
	varying_count := 0

	latest_start := best_occs[0]
	for j := 0; j < best_len; j += 1 {
		st_latest := &eng.auto_log[idxs[latest_start + j]]
		is_input_op := st_latest.op == "fill" || st_latest.op == "type" || st_latest.op == "select"
		if is_input_op {
			varied := false
			for k := 1; k < len(best_occs); k += 1 {
				st_prev := &eng.auto_log[idxs[best_occs[k] + j]]
				if st_prev.literal != st_latest.literal {
					varied = true
					break
				}
			}
			if varied {
				pname := skills_slugify_param(len(st_latest.name) > 0 ? st_latest.name : "message", varying_count, &used_names, context.allocator)
				param_for_step[j] = pname
				varying_count += 1
				append(&params, Skill_Param{
					name        = pname,
					kind        = .String,
					description = fmt.aprintf("Value for %s", len(st_latest.name) > 0 ? st_latest.name : st_latest.op),
				})
			}
		} else if st_latest.op == "click" && len(st_latest.name) > 0 {
			varied_name := false
			for k := 1; k < len(best_occs); k += 1 {
				st_prev := &eng.auto_log[idxs[best_occs[k] + j]]
				if !strings.equal_fold(st_prev.name, st_latest.name) {
					varied_name = true
					break
				}
			}
			if varied_name {
				pname := skills_slugify_param("target", varying_count, &used_names, context.allocator)
				param_for_step[j] = pname
				param_is_name[j] = true
				varying_count += 1
				append(&params, Skill_Param{
					name        = pname,
					kind        = .String,
					description = strings.clone("Target element or item label to click"),
				})
			}
		}
	}
	if varying_count == 0 && best_len < 4 {
		for p in params {
			delete(p.name)
			delete(p.description)
		}
		delete(params)
		return ""
	}

	// Build pattern signature, steps_json, and example_args_json.
	psb := strings.builder_make(context.temp_allocator)
	ssb := strings.builder_make(context.temp_allocator)
	esb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&ssb, '[')
	strings.write_byte(&esb, '{')
	ec := 0
	for j := 0; j < best_len; j += 1 {
		st := &eng.auto_log[idxs[latest_start + j]]
		if j > 0 {
			strings.write_byte(&psb, ';')
			strings.write_byte(&ssb, ',')
		}
		if param_is_name[j] {
			strings.write_string(&psb, "click|*")
		} else {
			strings.write_string(&psb, st.sig)
		}
		text_override := ""
		name_override := ""
		if len(param_for_step[j]) > 0 {
			placeholder := fmt.tprintf("{{%s}}", param_for_step[j])
			if param_is_name[j] {
				name_override = placeholder
			} else {
				text_override = placeholder
			}
			if ec > 0 do strings.write_byte(&esb, ',')
			ec += 1
			write_json_string(&esb, param_for_step[j])
			strings.write_byte(&esb, ':')
			write_json_string(&esb, param_is_name[j] ? st.name : st.literal)
		}
		skills_auto_step_to_json(&ssb, st, text_override, name_override)
	}
	strings.write_byte(&ssb, ']')
	strings.write_byte(&esb, '}')
	pat_sig := strings.to_string(psb)

	same_pat := eng.detected.valid && eng.detected.pattern_sig == pat_sig && eng.detected.app.bundle_id == app.bundle_id
	prev_hint_at := same_pat ? eng.detected.hint_emitted_at : 0

	skills_detected_clear(&eng.detected)
	eng.detected = Skill_Detected_Draft{
		valid             = true,
		hint_emitted_at   = prev_hint_at,
		app               = Skill_App_Ref{bundle_id = strings.clone(app.bundle_id), name = strings.clone(app.name)},
		surface           = strings.clone(surface),
		occurrences       = len(best_occs),
		step_count        = best_len,
		params            = params,
		steps_json        = strings.clone(strings.to_string(ssb)),
		example_args_json = strings.clone(strings.to_string(esb)),
		pattern_sig       = strings.clone(pat_sig),
	}

	if prev_hint_at < 2 {
		eng.detected.hint_emitted_at = len(best_occs)
		plist := strings.builder_make(context.temp_allocator)
		for p, i in eng.detected.params {
			if i > 0 do strings.write_string(&plist, ", ")
			strings.write_string(&plist, p.name)
		}
		return fmt.tprintf(
			`[skill_detected: repeated %d-step workflow on %s (%dx) with params (%s) — call cua_skills(action:"save_detected", name:"...", verify:"none") then cua_skills(action:"run", args_list:[...]) for zero-LLM replay]`,
			best_len, app.bundle_id, len(best_occs), strings.to_string(plist),
		)
	}
	return ""
}

// Returns a compact 1-line hint when saved skills already exist for the opened app/website,
// or "" when none exist (zero token tax).
skills_saved_hint_for_surface :: proc(ctx: ^Mcp_Context, surface: string, allocator := context.temp_allocator) -> string {
	if ctx == nil || ctx.skills == nil || len(surface) == 0 do return ""
	app_ref, ok := skills_surface_app_ref(ctx, surface, context.temp_allocator)
	if !ok || len(app_ref.bundle_id) == 0 do return ""
	names := skills_store_list_names(ctx.skills, app_ref.bundle_id, context.temp_allocator)
	if len(names) == 0 do return ""

	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, "[saved_skills for %s: ", app_ref.bundle_id)
	shown := 0
	for nm in names {
		sk, sok := skills_store_load(ctx.skills, app_ref.bundle_id, nm, 0, context.temp_allocator)
		if !sok || sk.status == .Broken do continue
		if shown > 0 do strings.write_string(&sb, ", ")
		shown += 1
		strings.write_string(&sb, sk.name)
		strings.write_byte(&sb, '(')
		for p, pi in sk.params {
			if pi > 0 do strings.write_string(&sb, ", ")
			strings.write_string(&sb, p.name)
		}
		strings.write_byte(&sb, ')')
		if shown >= 5 do break
	}
	if shown == 0 do return ""
	strings.write_string(&sb, ` — replay in 0 LLM calls via cua_skills(action:"run")]`)
	return strings.clone(strings.to_string(sb), allocator)
}

// Passively observes every tool call (even outside `learn` mode) to maintain the
// selector table and detect repetitive parameterized workflows automatically.
skills_auto_observe :: proc(ctx: ^Mcp_Context, tool_name: string, args: json.Object, payload: string, is_err: bool) -> string {
	if ctx.skills == nil || is_err do return ""
	eng := ctx.skills

	switch tool_name {
	case "cua_open", "cua_observe", "cua_find":
		surface := mcp_resolve_surface_arg(ctx, args)
		if s := session_find_by_surface(ctx.sm, surface); s != nil {
			if snap := session_curr_snapshot(s); snap != nil && len(snap.nodes) > 0 {
				for r in eng.passive_rows {
					delete(r.ref_key); delete(r.role); delete(r.label)
				}
				clear(&eng.passive_rows)
				for n in snap.nodes {
					append(&eng.passive_rows, Skill_Rec_Row{
						ref_key = fmt.aprintf("%d", n.ref),
						role    = strings.clone(node_role_short(n.role)),
						label   = strings.clone(n.label),
					})
				}
				if tool_name == "cua_open" || (tool_name == "cua_observe" && surface_id_prefix(surface) == "mirror" && s.seq == 1 && !strings.equal_fold(jstr(args, "mode"), "screenshot")) {
					return skills_saved_hint_for_surface(ctx, surface)
				}
				return ""
			}
		}
		skills_passive_ingest_rows(eng, payload)
		if tool_name == "cua_open" || (tool_name == "cua_observe" && surface_id_prefix(surface) == "mirror") {
			return skills_saved_hint_for_surface(ctx, surface)
		}
		return ""

	case "cua_act":
		arr_v, has_a := args["actions"]
		if !has_a do return ""
		arr, ok_a := arr_v.(json.Array)
		if !ok_a || len(arr) == 0 do return ""

		surface := mcp_resolve_surface_arg(ctx, args)
		app_ref, aok := skills_surface_app_ref(ctx, surface, context.temp_allocator)
		if !aok do return ""
		is_mirror := surface_id_prefix(surface) == "mirror"

		recorded_any := false
		for item in arr {
			aobj, ok_o := item.(json.Object)
			if !ok_o do continue
			op := strings.to_lower(jstr(aobj, "op"), context.temp_allocator)
			if len(op) == 0 do continue
			if op == "wait" && !is_mirror do continue
			if op == "key" || op == "press" {
				kl := strings.to_lower(strings.trim_space(jstr(aobj, "key")), context.temp_allocator)
				if kl == "arrowleft" || kl == "arrowright" || kl == "arrowup" || kl == "arrowdown" || kl == "left" || kl == "right" || kl == "up" || kl == "down" || kl == "home" || kl == "end" || kl == "pageup" || kl == "pagedown" || kl == "escape" || kl == "esc" {
					continue
				}
			}

			role := jstr(aobj, "role")
			name := jstr(aobj, "name")
			nth := max(0, jint(aobj, "nth", 0))
			mode := jstr(aobj, "mode")
			key := jstr(aobj, "key")
			mods := int(parse_mods_value(aobj))
			wait_ms := op == "wait" ? max(0, jint(aobj, "ms", jint(aobj, "duration_ms", 0))) : 0
			literal := op == "menu" ? jstr(aobj, "path", jstr(aobj, "text")) : jstr(aobj, "text")
			from_role := jstr(aobj, "from_role")
			from_name := jstr(aobj, "from_name")
			to_role := jstr(aobj, "to_role")
			to_name := jstr(aobj, "to_name")

			rn, rs := jref(aobj)
			ref_key := rn > 0 ? fmt.tprintf("%d", rn) : rs
			if len(ref_key) > 0 && len(name) == 0 {
				if rr, rl, rnth, rok := skills_passive_resolve_ref(eng, ref_key); rok {
					role, name, nth = rr, rl, rnth
				}
			}

			// Normalize role aliases for structural signature comparison.
			sig_role := strings.to_lower(strings.trim_space(role), context.temp_allocator)
			if sig_role == "input" || sig_role == "textfield" || sig_role == "textarea" do sig_role = "textbox"
			if sig_role == "btn" do sig_role = "button"
			sig := op == "wait" ? fmt.aprintf("wait|%s|%d", strings.to_lower(strings.trim_space(literal), context.temp_allocator), wait_ms > 0 ? 1 : 0) : fmt.aprintf(
				"%s|%s|%s|%d|%s|%s|%d|%s|%s",
				op, sig_role, strings.to_lower(strings.trim_space(name), context.temp_allocator),
				nth, strings.to_lower(strings.trim_space(mode), context.temp_allocator),
				strings.to_lower(strings.trim_space(key), context.temp_allocator), mods,
				strings.to_lower(strings.trim_space(from_name), context.temp_allocator),
				strings.to_lower(strings.trim_space(to_name), context.temp_allocator),
			)

			if len(eng.auto_log) >= SKILL_AUTO_LOG_CAP {
				skills_auto_step_destroy(&eng.auto_log[0])
				ordered_remove(&eng.auto_log, 0)
			}
			append(&eng.auto_log, Skill_Auto_Step{
				app_key   = strings.clone(app_ref.bundle_id),
				app_name  = strings.clone(app_ref.name),
				surface   = strings.clone(surface),
				op        = strings.clone(op),
				role      = strings.clone(role),
				name      = strings.clone(name),
				nth       = nth,
				mode      = strings.clone(mode),
				key       = strings.clone(key),
				mods      = mods,
				submit    = jbool(aobj, "submit", false),
				double    = jbool(aobj, "double", false),
				right     = jbool(aobj, "right", false),
				from_role = strings.clone(from_role),
				from_name = strings.clone(from_name),
				to_role   = strings.clone(to_role),
				to_name   = strings.clone(to_name),
				literal   = strings.clone(literal),
				wait_ms   = wait_ms,
				sig       = sig,
			})
			recorded_any = true
		}

		// Update passive rows from post-action snapshot/diff for the next call.
		if s := session_find_by_surface(ctx.sm, surface); s != nil {
			if snap := session_curr_snapshot(s); snap != nil && len(snap.nodes) > 0 {
				for r in eng.passive_rows {
					delete(r.ref_key); delete(r.role); delete(r.label)
				}
				clear(&eng.passive_rows)
				for n in snap.nodes {
					append(&eng.passive_rows, Skill_Rec_Row{
						ref_key = fmt.aprintf("%d", n.ref),
						role    = strings.clone(node_role_short(n.role)),
						label   = strings.clone(n.label),
					})
				}
			} else if len(payload) > 0 {
				skills_passive_ingest_rows(eng, payload, true)
			}
		} else if len(payload) > 0 {
			skills_passive_ingest_rows(eng, payload, true)
		}

		if recorded_any {
			return skills_auto_detect_repetition(eng, app_ref, surface)
		}
	}
	return ""
}

skills_action_detected :: proc(eng: ^Skill_Engine, allocator := context.allocator) -> (string, bool) {
	d := &eng.detected
	if !d.valid {
		return strings.clone(`{"detected":false}`, allocator), false
	}
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"detected":true,"app":`)
	write_json_string(&sb, d.app.bundle_id)
	strings.write_string(&sb, `,"app_name":`)
	write_json_string(&sb, d.app.name)
	fmt.sbprintf(&sb, `,"occurrences":%d,"step_count":%d,"params":[`, d.occurrences, d.step_count)
	for p, i in d.params {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"name":`)
		write_json_string(&sb, p.name)
		strings.write_string(&sb, `,"type":`)
		write_json_string(&sb, skill_param_kind_str(p.kind))
		strings.write_string(&sb, `,"description":`)
		write_json_string(&sb, p.description)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"steps":`)
	strings.write_string(&sb, len(d.steps_json) > 0 ? d.steps_json : "[]")
	strings.write_string(&sb, `,"example_args":`)
	strings.write_string(&sb, len(d.example_args_json) > 0 ? d.example_args_json : "{}")
	strings.write_byte(&sb, '}')
	return strings.to_string(sb), false
}

skills_action_save_detected :: proc(ctx: ^Mcp_Context, args: json.Object, agent: string, allocator := context.allocator) -> (string, bool) {
	eng := ctx.skills
	d := &eng.detected
	if !d.valid {
		return strings.clone("computer_skill_invalid: no repeated workflow detected yet; perform a repeatable multi-step task at least twice first", allocator), true
	}
	name := strings.trim_space(jstr(args, "name", jstr(args, "skill")))
	if len(name) == 0 do name = "auto_workflow"
	if !skills_valid_name(name) {
		return fmt.aprintf("computer_skill_invalid: skill name %q must be snake_case", name, allocator = allocator), true
	}
	goal := strings.trim_space(jstr(args, "goal"))
	if len(goal) == 0 {
		goal = fmt.tprintf("Auto-learned %d-step workflow on %s", d.step_count, d.app.name)
	}

	sv, serr := json.parse(transmute([]u8)d.steps_json, allocator = context.temp_allocator)
	if serr != .None {
		return strings.clone("driver_error: could not parse detected steps", allocator), true
	}
	steps_arr, ok_st := sv.(json.Array)
	if !ok_st {
		return strings.clone("driver_error: detected steps is not an array", allocator), true
	}
	has_pixel, cerr := skills_compile_draft(d.params[:], steps_arr, nil, nil, context.temp_allocator)
	if len(cerr) > 0 {
		return fmt.aprintf("computer_skill_invalid: %s", cerr, allocator = allocator), true
	}

	verify_mode := strings.to_lower(strings.trim_space(jstr(args, "verify", "none")), context.temp_allocator)
	do_verify := verify_mode == "full" || verify_mode == "until_last"

	sk := Skill_Record{
		schema_version  = SKILL_SCHEMA_VERSION,
		name            = name,
		app             = d.app,
		goal            = goal,
		params          = d.params,
		steps_json      = d.steps_json,
		step_count      = d.step_count,
		has_pixel_steps = has_pixel,
		status          = .Unverified,
		saved_at        = skills_now_ms(),
	}
	if loc, lok := skills_locate_app(ctx, d.app.bundle_id, d.app.name, context.temp_allocator); lok {
		sk.app_version = loc.app_version
	}
	if do_verify {
		ex_v, perr := json.parse(transmute([]u8)d.example_args_json, allocator = context.temp_allocator)
		ex_obj, _ := ex_v.(json.Object)
		if perr == .None {
			target, terr := skills_ensure_running(ctx, d.app, context.temp_allocator)
			if len(terr) > 0 do return fmt.aprintf("driver_error: %s", terr, allocator = allocator), true
			reach := verify_mode == "until_last" ? Skill_Reach.Until_Last : Skill_Reach.Full
			rok, rfail := skills_run_once(ctx, &sk, ex_obj, reach, target.surface, agent)
			if !rok {
				return fmt.aprintf("computer_skill_verify_failed: step %d (%s): %s", rfail.index + 1, rfail.code, rfail.message, allocator = allocator), true
			}
			if !sk.has_pixel_steps do sk.status = .Verified
		}
	}

	ver, sok := skills_store_save_new_version(eng, &sk)
	if !sok do return strings.clone("driver_error: could not save detected skill", allocator), true
	skills_store_note_app(eng, d.app, sk.app_version)

	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"saved":true,"app":`)
	write_json_string(&sb, d.app.bundle_id)
	strings.write_string(&sb, `,"skill":`)
	write_json_string(&sb, name)
	fmt.sbprintf(&sb, `,"version":%d,"step_count":%d,"status":`, ver, d.step_count)
	write_json_string(&sb, skill_status_str(sk.status))
	strings.write_string(&sb, `,"params":[`)
	for p, i in d.params {
		if i > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, p.name)
	}
	strings.write_string(&sb, "]}")
	skills_detected_clear(d)
	return strings.to_string(sb), false
}
