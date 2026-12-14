package diri

import "core:fmt"
import "core:strings"

// Settings › General › Agents: per-agent default model, reasoning effort, and optional CLI
// launch arguments. Persisted in ~/.diri-odin/agent-defaults.json (and effort.json) and synced
// to the daemon immediately so sessions and schedules pick changes up without restarting.

@(private = "file")
Agent_Def_Menu :: enum u8 {
	None,
	Model,
	Effort,
}

@(private = "file")
AGENT_DEF_OPT_MAX :: 16

@(private = "file")
AGENT_DEF_PROVS := [3]Agent_Provider{.Claude, .Codex, .Gemini}

@(private = "file")
Agent_Def_UI :: struct {
	synced:     bool,
	fields:     [3]Text_Field,
	focus_idx:  int, // -1 = none, 0..2 = Claude/Codex/Gemini CLI args field
	menu:       Agent_Def_Menu,
	menu_idx:   int,
	menu_r:     Rect,
	opt_r:      [AGENT_DEF_OPT_MAX]Rect,
	opt_ids:    [AGENT_DEF_OPT_MAX]string,
	opt_eff:    [AGENT_DEF_OPT_MAX]Effort_Level,
	opt_n:      int,
	model_r:    [3]Rect,
	effort_r:   [3]Rect,
	args_r:     [3]Rect,
	args_tx:    [3]f32,
}

@(private = "file")
g_adui := Agent_Def_UI{focus_idx = -1}

agent_defaults_ui_sync :: proc() {
	u := &g_adui
	u.focus_idx = -1
	u.menu = .None
	for p, i in AGENT_DEF_PROVS {
		val := agent_defaults_extra_args(p, context.temp_allocator)
		u.fields[i] = {}
		b := field_bytes(&u.fields[i])
		u.fields[i].len = copy(b, val)
		u.fields[i].cursor = u.fields[i].len
		u.fields[i].sel_anchor = -1
	}
	u.synced = true
}

@(private = "file")
adui_send_daemon :: proc(app: ^App_State, p: Agent_Provider, send_model, send_effort, send_args: bool) {
	if !app.client.connected do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"agent_defaults_set","agent":`)
	json_write_str(&sb, provider_name(p))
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
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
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

agent_defaults_settings_draw :: proc(dl: ^Draw_List, app: ^App_State, px, y0, pw: f32, vp: Rect, th: ^Theme, mx, my: f32, is_top: bool, out_ime: ^[4]f32 = nil) -> f32 {
	u := &g_adui
	if !u.synced do agent_defaults_ui_sync()
	for i in 0 ..< 3 {
		u.model_r[i], u.effort_r[i], u.args_r[i] = {}, {}, {}
	}
	u.menu_r = {}
	u.opt_n = 0

	live := is_top && rect_contains(vp, mx, my)
	live_rows := live && u.menu == .None
	ctl_w := min(f32(236), pw * 0.52)
	ctl_x := px + pw - ctl_w
	row_h: f32 = 34
	pitch := SETTINGS_GENERAL_PITCH
	cy := y0
	ime: [4]f32

	for p, i in AGENT_DEF_PROVS {
		if i > 0 do cy += 14
		// Agent section heading
		logo := model_logo_for_provider(p)
		if logo >= 0 do draw_agent_logo(dl, logo, px + 7, cy + 9, 13.0, agent_logo_tint(logo, th))
		draw_text_ellipsized(dl, agent_provider_label(p), px + 22, Rect{px + 22, cy, pw - 22, 18}, pw - 22, 12.5, th.text_muted, .Medium)
		cy += 28

		// 1. Default model
		mr := Rect{ctl_x, cy, ctl_w, row_h}
		u.model_r[i] = mr
		draw_text_ellipsized(dl, "Default model", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.5, th.text, .Regular)
		m_open := u.menu == .Model && u.menu_idx == i
		draw_ff_select_trigger(dl, mr, adui_model_label(p), m_open, live_rows && rect_contains(mr, mx, my), false, th)
		cy += pitch

		// 2. Reasoning effort (only when the agent's catalog reports effort levels)
		if provider_supported_efforts(p) != {} {
			draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
			er := Rect{ctl_x, cy, ctl_w, row_h}
			u.effort_r[i] = er
			draw_text_ellipsized(dl, "Reasoning effort", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.5, th.text, .Regular)
			e_open := u.menu == .Effort && u.menu_idx == i
			draw_ff_select_trigger(dl, er, adui_effort_label(p), e_open, live_rows && rect_contains(er, mx, my), false, th)
			cy += pitch
		}

		// 3. CLI arguments
		draw_rect(dl, Rect{px, cy - SETTINGS_GENERAL_GAP, pw, 1}, th.border)
		ar := Rect{ctl_x, cy, ctl_w, row_h}
		u.args_r[i] = ar
		draw_text_ellipsized(dl, "CLI arguments", px, Rect{px, cy, ctl_x - px - 12, row_h}, ctl_x - px - 12, 13.5, th.text, .Regular)
		focused := is_top && u.focus_idx == i
		ff_field_box(dl, ar, focused, live_rows && rect_contains(ar, mx, my), th)
		u.args_tx[i] = ff_line_draw(dl, Rect{ar.x + 12, ar.y, ar.w - 24, ar.h}, &u.fields[i], "Optional", focused, th, &ime)
		cy += pitch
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
		} else {
			n, cur = adui_effort_options(p, &labels, &u.opt_eff)
			anchor = u.effort_r[u.menu_idx]
		}
		h := f32(n) * 30 + 12
		my_y := anchor.y + anchor.h + 4
		if my_y + h > vp.y + vp.h && anchor.y - 4 - h >= vp.y do my_y = anchor.y - 4 - h
		u.menu_r = Rect{anchor.x, my_y, anchor.w, h}
		draw_surface(dl, u.menu_r, 4, 12.0, th, 2)
		for k in 0 ..< n {
			ir := Rect{u.menu_r.x + 6, u.menu_r.y + 6 + f32(k) * 30, u.menu_r.w - 12, 28}
			h_on := live && rect_contains(ir, mx, my)
			if h_on do draw_rect(dl, ir, th.hover_fill, 8.0)
			draw_text_ellipsized(dl, labels[k], ir.x + 10, ir, max(0, ir.w - 34), 12.5, (h_on || k == cur) ? th.text : th.text_secondary, .Regular)
			if k == cur do draw_text_right(dl, "✓", ir, 10, 12.0, th.text_secondary, .Regular)
			u.opt_r[k] = ir
		}
		u.opt_n = n
	}

	return cy
}

agent_defaults_settings_click :: proc(app: ^App_State, x, y: f32) -> bool {
	u := &g_adui
	if u.menu != .None {
		p := AGENT_DEF_PROVS[u.menu_idx]
		for k in 0 ..< u.opt_n {
			if rect_contains(u.opt_r[k], x, y) {
				if u.menu == .Model {
					agent_defaults_set_model(p, u.opt_ids[k])
					adui_send_daemon(app, p, true, false, false)
				} else {
					effort_select(p, u.opt_eff[k])
					adui_send_daemon(app, p, false, true, false)
				}
				break
			}
		}
		u.menu = .None
		return true
	}

	hit :: proc(r: Rect, x, y: f32) -> bool {return r.w > 0 && rect_contains(r, x, y)}
	for i in 0 ..< len(AGENT_DEF_PROVS) {
		if hit(u.model_r[i], x, y) {
			u.focus_idx = -1
			u.menu = .Model
			u.menu_idx = i
			return true
		}
		if hit(u.effort_r[i], x, y) {
			u.focus_idx = -1
			u.menu = .Effort
			u.menu_idx = i
			return true
		}
		if hit(u.args_r[i], x, y) {
			u.focus_idx = i
			at := ff_text_index(field_str(&u.fields[i]), x - u.args_tx[i], 13.5)
			field_move_cursor(&u.fields[i], at, false)
			return true
		}
	}
	u.focus_idx = -1
	return false
}

@(private = "file")
adui_active :: proc(app: ^App_State) -> bool {
	return app.settings_tab == 0 && g_set_gen.sub == .Agents && behavior_is_open(&app.beh, ID_SETTINGS_DIALOG)
}

agent_defaults_settings_escape :: proc(app: ^App_State) -> bool {
	if !adui_active(app) do return false
	u := &g_adui
	if u.menu != .None {
		u.menu = .None
		return true
	}
	if u.focus_idx >= 0 {
		u.focus_idx = -1
		return true
	}
	return false
}

agent_defaults_settings_key :: proc(app: ^App_State, ev: Event) -> bool {
	if !adui_active(app) do return false
	u := &g_adui
	if u.focus_idx < 0 || u.focus_idx >= len(AGENT_DEF_PROVS) do return false
	if ev.key == .Escape do return false // handled by agent_defaults_settings_escape
	if ev.key == .Enter {
		u.focus_idx = -1
		return true
	}
	if ev.key == .Tab {
		dir := (ev.mods & MOD_SHIFT) != 0 ? -1 : 1
		u.focus_idx = (u.focus_idx + dir + len(AGENT_DEF_PROVS)) % len(AGENT_DEF_PROVS)
		return true
	}
	f := &u.fields[u.focus_idx]
	before := strings.clone(field_str(f), context.temp_allocator)
	if field_handle_event(f, ev) {
		after := field_str(f)
		if after != before {
			p := AGENT_DEF_PROVS[u.focus_idx]
			agent_defaults_set_extra_args(p, after)
			adui_send_daemon(app, p, false, false, true)
		}
		return true
	}
	return false
}

agent_defaults_settings_text :: proc(app: ^App_State, ev: Event) -> bool {
	if !adui_active(app) do return false
	u := &g_adui
	if u.focus_idx < 0 || u.focus_idx >= len(AGENT_DEF_PROVS) do return false
	f := &u.fields[u.focus_idx]
	before := strings.clone(field_str(f), context.temp_allocator)
	if field_handle_event(f, ev) {
		after := field_str(f)
		if after != before {
			p := AGENT_DEF_PROVS[u.focus_idx]
			agent_defaults_set_extra_args(p, after)
			adui_send_daemon(app, p, false, false, true)
		}
		return true
	}
	return false
}
