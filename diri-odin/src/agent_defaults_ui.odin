package diri

import "core:fmt"
import "core:strings"

// Settings › General › Agents: per-agent enable/disable toggle, live CLI diagnostics
// (resolved binary path + version + Check), default model, reasoning effort, custom
// executable path override, CLI arguments, and per-provider environment variables,
// plus enable/disable toggles for detected ACP agents.
// Persisted in ~/.diri-odin/agent-defaults.json (and effort.json) and synced to the daemon.

@(private = "file")
Agent_Def_Menu :: enum u8 {
	None,
	Model,
	Effort,
	Style, // Claude's output style
}

@(private = "file")
AGENT_DEF_OPT_MAX :: 256 // a menu taller than the page scrolls
@(private = "file")
AGENT_DEF_ACP_MAX :: 24

@(private = "file")
AGENT_DEF_PROVS := [4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}

// 3 text fields per built-in provider: 0 = binary_path, 1 = extra_args, 2 = env_vars.
@(private = "file")
AGENT_DEF_FIELDS_PER :: 3

Agent_Def_UI :: struct {
	synced:        bool,
	probed:        bool,
	fields:        [4 * AGENT_DEF_FIELDS_PER]Text_Field,
	focus_slot:    int, // -1 = none, 0..11 = prov*3 + kind
	menu:          Agent_Def_Menu,
	menu_idx:      int,
	menu_r:        Rect,
	opt_r:         [AGENT_DEF_OPT_MAX]Rect,
	opt_ids:       [AGENT_DEF_OPT_MAX]string,
	opt_eff:       [AGENT_DEF_OPT_MAX]Effort_Level,
	opt_n:         int,
	menu_scroll:   f32,
	menu_full_h:   f32,
	menu_opened:   bool, // just opened: scroll to the current choice
	toggle_r:      [4]Rect,
	check_r:       [4]Rect,
	model_r:       [4]Rect,
	effort_r:      [4]Rect,
	style_r:       Rect, // Claude's (claude_cli.odin), like the two below
	sandbox_r:     Rect,
	strict_r:      Rect,
	suggest_r:     [4]Rect, // Suggest next message; only agents that send predictions (prompt_suggestion.odin)
	field_r:       [4 * AGENT_DEF_FIELDS_PER]Rect,
	field_tx:      [4 * AGENT_DEF_FIELDS_PER]f32,
	acp_r:         [AGENT_DEF_ACP_MAX]Rect,
	acp_ids:       [AGENT_DEF_ACP_MAX]string,
	acp_n:         int,
}

g_adui := Agent_Def_UI{focus_slot = -1}

@(private = "file")
adui_load_field :: proc(f: ^Text_Field, val: string) {
	f^ = {}
	b := field_bytes(f)
	f.len = copy(b, val)
	f.cursor = f.len
	f.sel_anchor = -1
}

agent_defaults_ui_sync :: proc() {
	u := &g_adui
	u.focus_slot = -1
	u.menu = .None
	for p, i in AGENT_DEF_PROVS {
		adui_load_field(&u.fields[i * AGENT_DEF_FIELDS_PER + 0], agent_defaults_binary_path(p, context.temp_allocator))
		adui_load_field(&u.fields[i * AGENT_DEF_FIELDS_PER + 1], agent_defaults_extra_args(p, context.temp_allocator))
		adui_load_field(&u.fields[i * AGENT_DEF_FIELDS_PER + 2], agent_defaults_env_vars(p, context.temp_allocator))
	}
	u.synced = true
	models_refresh_maybe() // what the CLIs say they offer, if one changed
	if !u.probed {
		u.probed = true
		agent_diag_refresh_all_async()
	}
}

@(private = "file")
adui_send_daemon :: proc(
	app: ^App_State, p: Agent_Provider,
	send_enabled := false,
	send_model := false,
	send_effort := false,
	send_args := false,
	send_bin := false,
	send_env := false,
	send_claude := false, // output style and sandbox
) {
	if !daemon_client_connected(&app.client) do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"agent_defaults_set","agent":`)
	json_write_str(&sb, provider_name(p))
	if send_enabled {
		strings.write_string(&sb, `,"enabled":`)
		strings.write_string(&sb, agent_defaults_enabled(p) ? "true" : "false")
	}
	if send_model {
		strings.write_string(&sb, `,"default_model":`)
		json_write_str(&sb, agent_defaults_model(p, context.temp_allocator))
	}
	if send_effort {
		e := effort_selected(p)
		strings.write_string(&sb, `,"effort":`)
		json_write_str(&sb, e == .Default ? "default" : effort_wire(e))
	}
	if send_args {
		strings.write_string(&sb, `,"extra_args":`)
		json_write_str(&sb, agent_defaults_extra_args(p, context.temp_allocator))
	}
	if send_bin {
		strings.write_string(&sb, `,"binary_path":`)
		json_write_str(&sb, agent_defaults_binary_path(p, context.temp_allocator))
	}
	if send_env {
		strings.write_string(&sb, `,"env_vars":`)
		json_write_str(&sb, agent_defaults_env_vars(p, context.temp_allocator))
	}
	if send_claude {
		style, sandbox := agent_defaults_claude()
		strings.write_string(&sb, `,"output_style":`)
		json_write_str(&sb, style)
		strings.write_string(&sb, `,"sandbox":`)
		json_write_str(&sb, sandbox == .Off ? "off" : claude_sandbox_wire(sandbox))
	}
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

@(private = "file")
adui_send_acp_toggle :: proc(app: ^App_State, acp_id: string, on: bool) {
	if !daemon_client_connected(&app.client) do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"agent_defaults_set","acp_agent":`)
	json_write_str(&sb, acp_id)
	strings.write_string(&sb, `,"enabled":`)
	strings.write_string(&sb, on ? "true" : "false")
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
}

// Whether this agent has the switch, and where it stands (Store_Prefs: prompt_suggestions,
// codex_suggestions_off).
@(private = "file")
adui_suggest_on :: proc(app: ^App_State, p: Agent_Provider) -> (on, has: bool) {
	#partial switch p {
	case .Claude: return app.prompt_suggestions, true
	case .Codex:  return !app.codex_suggestions_off, true
	}
	return false, false
}

// Off also takes away a suggestion already showing for that agent; on applies from the next reply.
@(private = "file")
adui_suggest_set :: proc(app: ^App_State, p: Agent_Provider, on: bool) {
	#partial switch p {
	case .Claude: app.prompt_suggestions = on
	case .Codex:  app.codex_suggestions_off = !on
	case:         return
	}
	if !on do prompt_suggestion_clear_for(&app.client.state, p) // prompt_suggestion.odin
	persist_prefs_to_daemon(app)
}

@(private = "file")
adui_model_options :: proc(p: Agent_Provider, labels: ^[AGENT_DEF_OPT_MAX]string, ids: ^[AGENT_DEF_OPT_MAX]string) -> (n: int, cur: int) {
	labels[0] = "CLI default"
	ids[0] = ""
	n = 1
	cur = 0
	dm := agent_defaults_model(p, context.temp_allocator)
	for m in model_catalog_slice() {
		if m.provider != p || n >= AGENT_DEF_OPT_MAX do continue
		labels[n] = m.label
		ids[n] = m.id
		if dm == m.id do cur = n
		n += 1
	}
	return
}

@(private = "file")
adui_effort_options :: proc(p: Agent_Provider, labels: ^[AGENT_DEF_OPT_MAX]string, effs: ^[AGENT_DEF_OPT_MAX]Effort_Level) -> (n: int, cur: int) {
	supported := provider_supported_efforts(p)
	labels[0] = "CLI default"
	effs[0] = .Default
	n = 1
	cur = 0
	sel := effort_selected(p)
	for e in Effort_Level {
		if e == .Default || e not_in supported || n >= AGENT_DEF_OPT_MAX do continue
		labels[n] = effort_label(e)
		effs[n] = e
		if sel == e do cur = n
		n += 1
	}
	return
}

// The styles this Claude Code offers. "CLI default" is whatever it uses by itself; its own "default" is
// listed next to that only when the two differ.
@(private = "file")
adui_style_options :: proc(labels: ^[AGENT_DEF_OPT_MAX]string, ids: ^[AGENT_DEF_OPT_MAX]string) -> (n: int, cur: int) {
	f := claude_facts()
	style, _ := agent_defaults_claude()
	labels[0], ids[0] = "CLI default", ""
	n = 1
	known := len(style) == 0
	for s in f.styles {
		if n >= AGENT_DEF_OPT_MAX - 1 do break
		if s == "default" && (len(f.style) == 0 || f.style == s) && style != s do continue
		labels[n], ids[n] = adui_style_label(s), s
		if s == style do cur, known = n, true
		n += 1
	}
	if !known { // chosen with another version, or one of the person's own that is gone
		labels[n], ids[n] = style, style
		cur = n
		n += 1
	}
	return
}

@(private = "file")
adui_style_label :: proc(s: string) -> string {
	switch s {
	case "":        return "CLI default"
	case "default": return "Default"
	}
	return s
}

@(private = "file")
adui_model_label :: proc(p: Agent_Provider) -> string {
	dm := agent_defaults_model(p, context.temp_allocator)
	if len(dm) == 0 do return "CLI default"
	return model_spec_by_id(dm).label
}

@(private = "file")
adui_effort_label :: proc(p: Agent_Provider) -> string {
	e := effort_selected(p)
	return e == .Default ? "CLI default" : effort_label(e)
}

@(private = "file")
adui_diag_text :: proc(d: Agent_Diag, p: Agent_Provider) -> (text: string, dot_col: Color, is_err: bool) {
	switch d.state {
	case .Checking:
		return "Checking CLI…", {}, false
	case .Ready:
		if len(d.version) > 0 && len(d.path) > 0 {
			return fmt.tprintf("%s · %s", d.version, d.path), {}, false
		}
		if len(d.path) > 0 do return d.path, {}, false
		return "Ready", {}, false
	case .Custom_Missing:
		return fmt.tprintf("Not found: %s", d.path), {}, true
	case .Not_Found:
		return fmt.tprintf("“%s” not found on PATH", agent_provider_bin_name(p)), {}, true
	case .Unknown:
		st := model_provider_status(p)
		if st == .Ok do return "Ready", {}, false
		if st == .Unavailable do return fmt.tprintf("“%s” not found on PATH", agent_provider_bin_name(p)), {}, true
		return "Not checked yet", {}, false
	}
	return "", {}, false
}

agent_defaults_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y0, pw: f32, vp: Rect, th: ^Theme, mx, my: f32, is_top: bool, out_ime: ^[4]f32 = nil) -> f32 {
	u := &g_adui
	if !u.synced do agent_defaults_ui_sync()
	for i in 0 ..< len(AGENT_DEF_PROVS) {
		u.toggle_r[i], u.check_r[i], u.model_r[i], u.effort_r[i], u.suggest_r[i] = {}, {}, {}, {}, {}
	}
	u.style_r, u.sandbox_r, u.strict_r = {}, {}, {}
	for k in 0 ..< len(u.field_r) do u.field_r[k] = {}
	u.acp_n = 0
	u.menu_r = {}
	u.opt_n = 0

	live := is_top && rect_contains(vp, mx, my)
	live_rows := live && u.menu == .None
	ctl_w := min(f32(256), pw * 0.56)
	ctl_x := px + pw - ctl_w
	row_h: f32 = 34
	pitch := SETTINGS_GENERAL_PITCH
	cy := y0
	ime: [4]f32
	_, err_red := wl_counts_colors(th)

	for p, i in AGENT_DEF_PROVS {
		if i > 0 do cy += 18
		enabled := agent_defaults_enabled(p)

		// Provider header row: logo + name + enable/disable switch
		logo := model_logo_for_provider(p)
		if logo != .None do draw_agent_logo(dl, logo, px + 7, cy + 11, 13.5, agent_logo_tint(logo, th))
		draw_text_ellipsized(dl, agent_provider_label(p), px + 23, Rect{px + 23, cy, pw - 70, 22}, pw - 70, 13.5, enabled ? th.text : th.text_muted, .Medium)

		sw_r := Rect{px + pw - skin_switch_w(), cy + 1.0, skin_switch_w(), 20.0}
		u.toggle_r[i] = sw_r
		draw_settings_switch(dl, sw_r, enabled, live_rows && rect_contains(sw_r, mx, my), th)
		cy += 24

		if !enabled {
			draw_text_ellipsized(dl, "Hidden from the model picker", px, Rect{px, cy, pw, 20}, pw, 12.0, th.text_muted, .Regular)
			cy += 24
			continue
		}

		// Live diagnostic line: status dot + version/path + quiet Check action
		diag := agent_diag_get(p, context.temp_allocator)
		dtxt, _, is_err := adui_diag_text(diag, p)
		chk_lbl := diag.state == .Checking ? "Checking…" : "Check"
		chk_w := measure_text(chk_lbl, 11.5, .Regular) + 12.0
		chk_r := Rect{px + pw - chk_w, cy, chk_w, 20.0}
		u.check_r[i] = chk_r
		chk_hov := live_rows && diag.state != .Checking && rect_contains(chk_r, mx, my)
		if chk_hov do draw_rect(dl, chk_r, th.hover_fill, 5.0)
		draw_text_center(dl, chk_lbl, chk_r, 11.5, chk_hov ? th.text : th.text_muted, .Regular)

		dot_col := th.text_muted
		if diag.state == .Ready || (diag.state == .Unknown && model_provider_status(p) == .Ok) {
			dot_col = th.status_active
		} else if is_err {
			dot_col = err_red
		}
		draw_rect(dl, Rect{px + 2, cy + 7.0, 6.0, 6.0}, dot_col, 3.0)
		diag_w := max(40.0, chk_r.x - (px + 14.0) - 8.0)
		draw_text_ellipsized(dl, dtxt, px + 14.0, Rect{px + 14.0, cy, diag_w, 20.0}, diag_w, 11.5, is_err ? err_red : th.text_muted, .Mono)
		cy += 26

		// 1. Default model
		mr := Rect{ctl_x, cy, ctl_w, row_h}
		u.model_r[i] = mr
		draw_text_ellipsized(dl, "Default model", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.0, th.text, .Regular)
		m_open := u.menu == .Model && u.menu_idx == i
		draw_ff_select_trigger(dl, mr, adui_model_label(p), m_open, live_rows && rect_contains(mr, mx, my), false, th)
		cy += pitch

		// 2. Reasoning effort (only when the agent's catalog reports effort levels)
		if provider_supported_efforts(p) != {} {
			draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
			er := Rect{ctl_x, cy, ctl_w, row_h}
			u.effort_r[i] = er
			draw_text_ellipsized(dl, "Reasoning effort", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.0, th.text, .Regular)
			e_open := u.menu == .Effort && u.menu_idx == i
			draw_ff_select_trigger(dl, er, adui_effort_label(p), e_open, live_rows && rect_contains(er, mx, my), false, th)
			cy += pitch
		}

		// Suggest next message: the agents whose CLI was seen to send one (Claude, Codex)
		if on, has := adui_suggest_on(app, p); has {
			draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
			// Each one is another full-context request on the chat's own model (measured: Claude about
			// the conversation's size in cache reads, Codex the same in cached input).
			sub := p == .Claude ? "Each suggestion counts toward your Claude usage" : "Each suggestion counts toward your Codex usage"
			lbl_w := pw - 50
			row: f32 = 38
			draw_text_ellipsized(dl, "Suggest next message", px, Rect{px, cy, lbl_w, 20}, lbl_w, 13.0, th.text, .Regular)
			draw_text_ellipsized(dl, sub, px, Rect{px, cy + 19, lbl_w, 18}, lbl_w, 11.5, th.text_muted, .Regular)
			sw_r := Rect{px + pw - skin_switch_w(), cy + (row - 20.0) * 0.5, skin_switch_w(), 20.0}
			u.suggest_r[i] = sw_r
			draw_settings_switch(dl, sw_r, on, live_rows && rect_contains(sw_r, mx, my), th)
			cy += pitch + (row - row_h)
		}

		// Claude's output style and sandbox, for sessions started from now on
		if p == .Claude {
			style, sandbox := agent_defaults_claude()
			if len(claude_facts().styles) > 0 || len(style) > 0 {
				draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
				u.style_r = Rect{ctl_x, cy, ctl_w, row_h}
				draw_text_ellipsized(dl, "Output style", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.0, th.text, .Regular)
				draw_ff_select_trigger(dl, u.style_r, adui_style_label(style), u.menu == .Style, live_rows && rect_contains(u.style_r, mx, my), false, th)
				cy += pitch
			}
			if CLAUDE_HAS_SANDBOX {
				toggle :: proc(dl: ^Draw_List, label, about: string, on: bool, px, pw: f32, cy: ^f32, live: bool, mx, my: f32, th: ^Theme) -> (r: Rect) {
					draw_rect(dl, Rect{px, cy^ - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
					r = Rect{px + pw - skin_switch_w(), cy^ + 7, skin_switch_w(), 20}
					w := draw_text_ellipsized(dl, label, px, Rect{px, cy^, pw - 50, 34}, pw - 50, 13.0, th.text, .Regular)
					if live do tip(Rect{px, cy^, w, 34}, about)
					draw_settings_switch(dl, r, on, live && rect_contains(r, mx, my), th)
					cy^ += SETTINGS_GENERAL_PITCH
					return
				}
				u.sandbox_r = toggle(dl, "Use local sandbox in new sessions", "Limits what commands Claude runs on this computer can change and reach", sandbox != .Off, px, pw, &cy, live_rows, mx, my, th)
				if sandbox != .Off {
					u.strict_r = toggle(dl, "Strict sandbox", "No command can ask to run outside the sandbox", sandbox == .Strict, px, pw, &cy, live_rows, mx, my, th)
				}
			}
		}

		// 3. Executable path override
		draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		slot_bin := i * AGENT_DEF_FIELDS_PER + 0
		br := Rect{ctl_x, cy, ctl_w, row_h}
		u.field_r[slot_bin] = br
		draw_text_ellipsized(dl, "Executable path", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.0, th.text, .Regular)
		foc_b := is_top && u.focus_slot == slot_bin
		ff_field_box(dl, br, foc_b, live_rows && rect_contains(br, mx, my), th)
		bin_ph := len(diag.path) > 0 && !diag.custom ? diag.path : "Auto-detect"
		u.field_tx[slot_bin] = ff_line_draw(dl, Rect{br.x + 12, br.y, br.w - 24, br.h}, &u.fields[slot_bin], bin_ph, foc_b, th, &ime)
		cy += pitch

		// 4. CLI arguments
		draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		slot_args := i * AGENT_DEF_FIELDS_PER + 1
		ar := Rect{ctl_x, cy, ctl_w, row_h}
		u.field_r[slot_args] = ar
		draw_text_ellipsized(dl, "CLI arguments", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.0, th.text, .Regular)
		foc_a := is_top && u.focus_slot == slot_args
		ff_field_box(dl, ar, foc_a, live_rows && rect_contains(ar, mx, my), th)
		u.field_tx[slot_args] = ff_line_draw(dl, Rect{ar.x + 12, ar.y, ar.w - 24, ar.h}, &u.fields[slot_args], "Optional", foc_a, th, &ime)
		cy += pitch

		// 5. Environment variables (KEY=VALUE)
		draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		slot_env := i * AGENT_DEF_FIELDS_PER + 2
		evr := Rect{ctl_x, cy, ctl_w, row_h}
		u.field_r[slot_env] = evr
		draw_text_ellipsized(dl, "Environment", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.0, th.text, .Regular)
		foc_e := is_top && u.focus_slot == slot_env
		ff_field_box(dl, evr, foc_e, live_rows && rect_contains(evr, mx, my), th)
		u.field_tx[slot_env] = ff_line_draw(dl, Rect{evr.x + 12, evr.y, evr.w - 24, evr.h}, &u.fields[slot_env], "KEY=VALUE …", foc_e, th, &ime)
		cy += pitch
	}

	// Detected ACP agents: enable/disable toggles
	acp_list := make([dynamic]Model_Spec, 0, 8, context.temp_allocator)
	for m in model_catalog_slice() {
		if m.provider == .Acp do append(&acp_list, m)
	}
	if len(acp_list) > 0 {
		cy += 18
		draw_text_ellipsized(dl, "ACP agents", px, Rect{px, cy, pw, 20}, pw, 12.5, th.text_muted, .Medium)
		cy += 26
		for m, idx in acp_list {
			if u.acp_n >= AGENT_DEF_ACP_MAX do break
			if idx > 0 do draw_rect(dl, Rect{px, cy - 6, pw, 1}, th.border)
			on := agent_defaults_acp_enabled(m.id)
			draw_text_ellipsized(dl, m.label, px, Rect{px, cy, pw - 50, 30}, pw - 50, 13.0, on ? th.text : th.text_muted, .Regular)
			sw_r := Rect{px + pw - skin_switch_w(), cy + 5.0, skin_switch_w(), 20.0}
			draw_settings_switch(dl, sw_r, on, live_rows && rect_contains(sw_r, mx, my), th)
			u.acp_r[u.acp_n] = sw_r
			u.acp_ids[u.acp_n] = m.id
			u.acp_n += 1
			cy += 38
		}
	}

	if out_ime != nil && ime != {} do out_ime^ = ime

	// Open dropdown menu
	if u.menu != .None && u.menu_idx >= 0 && u.menu_idx < len(AGENT_DEF_PROVS) {
		p := AGENT_DEF_PROVS[u.menu_idx]
		labels: [AGENT_DEF_OPT_MAX]string
		n, cur: int
		anchor: Rect
		if u.menu == .Model {
			n, cur = adui_model_options(p, &labels, &u.opt_ids)
			anchor = u.model_r[u.menu_idx]
		} else if u.menu == .Style {
			n, cur = adui_style_options(&labels, &u.opt_ids)
			anchor = u.style_r
		} else {
			n, cur = adui_effort_options(p, &labels, &u.opt_eff)
			anchor = u.effort_r[u.menu_idx]
		}
		h := f32(n) * 30 + 12
		my_y := anchor.y + anchor.h + 4
		if my_y + h > vp.y + vp.h && anchor.y - 4 - h >= vp.y do my_y = anchor.y - 4 - h
		u.menu_full_h = h
		if h > vp.h - 16 {
			h, my_y = vp.h - 16, vp.y + 8
		} else if my_y + h > vp.y + vp.h && h > anchor.y - 4 - vp.y {
			my_y = vp.y + vp.h - h - 8 // fits on neither side of its button
		}
		if u.menu_opened do u.menu_scroll = f32(cur) * 30 + 21 - h * 0.5
		u.menu_opened = false
		u.menu_scroll = clamp(u.menu_scroll, 0, max(0, u.menu_full_h - h))
		u.menu_r = Rect{anchor.x, my_y, anchor.w, h}
		draw_surface(dl, u.menu_r, 4, 12.0, th, 2)
		old_clip, old_fade := dl.clip, dl.fade
		defer dl.clip, dl.fade = old_clip, old_fade
		if u.menu_full_h > h {
			_ = clip_push(dl, u.menu_r)
			_ = scroll_fade_push(dl, u.menu_r, u.menu_scroll, u.menu_full_h)
		}
		for k in 0 ..< n {
			ir := Rect{u.menu_r.x + 6, u.menu_r.y + 6 + f32(k) * 30 - u.menu_scroll, u.menu_r.w - 12, 28}
			u.opt_r[k] = ir
			if ir.y + ir.h < u.menu_r.y || ir.y > u.menu_r.y + u.menu_r.h do continue
			h_on := live && rect_contains(u.menu_r, mx, my) && rect_contains(ir, mx, my)
			if h_on do draw_rect(dl, ir, th.hover_fill, 8.0)
			draw_text_ellipsized(dl, labels[k], ir.x + 10, ir, max(0, ir.w - 34), 12.5, (h_on || k == cur) ? th.text : th.text_secondary, .Regular)
			if k == cur do draw_text_right(dl, "✓", ir, 10, 12.0, th.text_secondary, .Regular)
		}
		u.opt_n = n
	}

	return cy
}

@(private = "file")
adui_commit_field :: proc(app: ^App_State, slot: int, after: string) {
	pi := slot / AGENT_DEF_FIELDS_PER
	fk := slot % AGENT_DEF_FIELDS_PER
	if pi < 0 || pi >= len(AGENT_DEF_PROVS) do return
	p := AGENT_DEF_PROVS[pi]
	switch fk {
	case 0:
		agent_defaults_set_binary_path(p, after)
		adui_send_daemon(app, p, send_bin = true)
	case 1:
		agent_defaults_set_extra_args(p, after)
		adui_send_daemon(app, p, send_args = true)
	case 2:
		agent_defaults_set_env_vars(p, after)
		adui_send_daemon(app, p, send_env = true)
	}
}

agent_defaults_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_adui
	if u.menu != .None {
		p := AGENT_DEF_PROVS[u.menu_idx]
		for k in 0 ..< u.opt_n {
			if rect_contains(u.menu_r, x, y) && rect_contains(u.opt_r[k], x, y) {
				if u.menu == .Model {
					agent_defaults_set_model(p, u.opt_ids[k])
					adui_send_daemon(app, p, send_model = true)
				} else if u.menu == .Style {
					agent_defaults_set_output_style(u.opt_ids[k])
					adui_send_daemon(app, p, send_claude = true)
				} else {
					effort_select(p, u.opt_eff[k])
					adui_send_daemon(app, p, send_effort = true)
				}
				break
			}
		}
		u.menu = .None
		return true
	}

	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	for i in 0 ..< len(AGENT_DEF_PROVS) {
		p := AGENT_DEF_PROVS[i]
		if hit(u.toggle_r[i], x, y) {
			u.focus_slot = -1
			agent_defaults_set_enabled(p, !agent_defaults_enabled(p))
			adui_send_daemon(app, p, send_enabled = true)
			return true
		}
		if hit(u.suggest_r[i], x, y) {
			u.focus_slot = -1
			on, _ := adui_suggest_on(app, p)
			adui_suggest_set(app, p, !on)
			return true
		}
		if hit(u.check_r[i], x, y) {
			u.focus_slot = -1
			agent_diag_refresh_one_async(p)
			return true
		}
		if hit(u.model_r[i], x, y) {
			u.focus_slot = -1
			u.menu = .Model
			u.menu_idx = i
			u.menu_opened = true
			return true
		}
		if hit(u.effort_r[i], x, y) {
			u.focus_slot = -1
			u.menu = .Effort
			u.menu_idx = i
			u.menu_opened = true
			return true
		}
		if p == .Claude {
			_, sandbox := agent_defaults_claude()
			if hit(u.style_r, x, y) {
				u.focus_slot = -1
				u.menu, u.menu_idx, u.menu_opened = .Style, i, true
				return true
			}
			next := sandbox
			if hit(u.sandbox_r, x, y) do next = sandbox == .Off ? .On : .Off
			else if hit(u.strict_r, x, y) do next = sandbox == .Strict ? .On : .Strict
			if next != sandbox {
				u.focus_slot = -1
				agent_defaults_set_sandbox(next)
				adui_send_daemon(app, p, send_claude = true)
				return true
			}
		}
		for fk in 0 ..< AGENT_DEF_FIELDS_PER {
			slot := i * AGENT_DEF_FIELDS_PER + fk
			if hit(u.field_r[slot], x, y) {
				u.focus_slot = slot
				at := ff_text_index(field_str(&u.fields[slot]), x - u.field_tx[slot], 13.5)
				field_move_cursor(&u.fields[slot], at, false)
				return true
			}
		}
	}
	for k in 0 ..< u.acp_n {
		if hit(u.acp_r[k], x, y) {
			u.focus_slot = -1
			next_on := !agent_defaults_acp_enabled(u.acp_ids[k])
			agent_defaults_set_acp_enabled(u.acp_ids[k], next_on)
			adui_send_acp_toggle(app, u.acp_ids[k], next_on)
			return true
		}
	}
	u.focus_slot = -1
	return false
}

@(private = "file")
adui_active :: proc(app: ^App_State) -> bool {
	return app.settings_tab == .General && g_set_gen.sub == .Agents && settings_on_top(app)
}

agent_defaults_settings_wheel :: proc(app: ^App_State, x, y, dy: f32) -> bool {
	u := &g_adui
	if !adui_active(app) || u.menu == .None || !rect_contains(u.menu_r, x, y) do return false
	u.menu_scroll -= dy // kept in range when drawn
	return true
}

agent_defaults_settings_escape :: proc(app: ^App_State) -> bool {
	if !adui_active(app) do return false
	u := &g_adui
	if u.menu != .None {
		u.menu = .None
		return true
	}
	if u.focus_slot >= 0 {
		u.focus_slot = -1
		return true
	}
	return false
}

agent_defaults_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !adui_active(app) do return false
	u := &g_adui
	if u.focus_slot < 0 || u.focus_slot >= len(u.fields) do return false
	if ev.key == .Escape do return false // handled by agent_defaults_settings_escape
	if ev.key == .Enter {
		if u.focus_slot % AGENT_DEF_FIELDS_PER == 0 {
			agent_diag_refresh_one_async(AGENT_DEF_PROVS[u.focus_slot / AGENT_DEF_FIELDS_PER])
		}
		u.focus_slot = -1
		return true
	}
	if ev.key == .Tab {
		dir := (ev.mods & MOD_SHIFT) != 0 ? -1 : 1
		n := len(u.fields)
		for _ in 0 ..< n {
			u.focus_slot = (u.focus_slot + dir + n) % n
			if u.field_r[u.focus_slot].w > 0 do break
		}
		return true
	}
	f := &u.fields[u.focus_slot]
	before := strings.clone(field_str(f), context.temp_allocator)
	h := field_history_for(f)
	field_history_sync(h, app.elapsed_sec)
	// ⌘X/⌘C/⌘V/⌘A/⌘Z: edit_dispatch never edits under an overlay, so the page applies them itself.
	if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
		_, _ = edit_field_apply(f, cmd, false, h, app.elapsed_sec)
	} else if !field_handle_event(f, ev) {
		return false
	}
	after := field_str(f)
	if after != before do adui_commit_field(app, u.focus_slot, after)
	return true
}

agent_defaults_settings_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !adui_active(app) do return false
	u := &g_adui
	if u.focus_slot < 0 || u.focus_slot >= len(u.fields) do return false
	f := &u.fields[u.focus_slot]
	before := strings.clone(field_str(f), context.temp_allocator)
	if ev.kind == .Text do field_history_sync(field_history_for(f), app.elapsed_sec)
	if field_handle_event(f, ev) {
		after := field_str(f)
		if after != before do adui_commit_field(app, u.focus_slot, after)
		return true
	}
	return false
}
