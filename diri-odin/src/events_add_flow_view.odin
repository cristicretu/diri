package diri

import "core:fmt"
import "core:strings"

// Drawing + clicks for the add-source form (events_add_flow.odin holds the state and rules).

@(private = "file")
FLOW_FIELD_H :: f32(32.0)

@(private = "file")
label_at :: proc(dl: ^Draw_List, s: string, x, y, w: f32, th: ^Theme) {
	draw_text_ellipsized(dl, s, x, Rect{x, y, w, 18}, w, 12.0, th.text_muted, .Regular)
}

// One labelled input; returns the height it used (taller when it shows a hint).
@(private = "file")
draw_flow_field :: proc(dl: ^Draw_List, f: ^Events_Add_Flow, i: int, x, y, w: f32, th: ^Theme) -> f32 {
	loc := g_app.locale
	k := f.field_kinds[i]
	lbl, ph := events_flow_field_label(f, k, loc)
	label_at(dl, lbl, x, y, w, th)
	r := Rect{x, y + 20, w, FLOW_FIELD_H}
	f.field_r[i] = r
	ime: [4]f32
	draw_ff_text_input(dl, r, &f.fields[i], ph, f.focus == i, th, &ime, 9.0)
	h: f32 = 20 + FLOW_FIELD_H + 14
	if hint := events_field_hint(k, strings.trim_space(field_str(&f.fields[i])), loc); len(hint) > 0 {
		draw_text_ellipsized(dl, hint, x, Rect{x, r.y + r.h + 4, w, 16}, w, 11.5, rgba_hex(0xEF4444), .Regular)
		h += 16
	}
	return h
}

// Copyable value: mono text + ghost Copy. Returns the Copy rect.
@(private = "file")
draw_copy_row :: proc(dl: ^Draw_List, value: string, x, y, w: f32, copied: bool, th: ^Theme, mx, my: f32, live: bool, is_link := true) -> Rect {
	loc := g_app.locale
	lbl := tr(loc, copied ? .Ev_Copied : (is_link ? .Ev_Copy_Link : .Ev_Copy))
	cw := measure_text(lbl, 12.0, .Regular) + 20.0
	vw := min(measure_text(value, 12.0, .Mono) + 2.0, w - cw - 10.0)
	draw_text_ellipsized(dl, value, x, Rect{x, y, vw, 26}, vw, 12.0, th.text, .Mono)
	cr := Rect{x + vw + 8.0, y + 1, cw, 24}
	draw_ff_button(dl, cr, lbl, .Ghost, th, .Compact, live && rect_contains(cr, mx, my), false, false)
	return cr
}

@(private = "file")
draw_select :: proc(dl: ^Draw_List, r: Rect, value: string, th: ^Theme, mx, my: f32, live: bool) {
	open := g_app.events_view.menu.open && g_app.events_view.menu.anchor == r
	draw_ff_select_trigger(dl, r, value, open, live && rect_contains(r, mx, my), false, th)
}

@(private = "file")
draw_link :: proc(dl: ^Draw_List, label: string, x, y: f32, th: ^Theme, mx, my: f32, live: bool) -> Rect {
	w := measure_text(label, 12.0, .Regular) + 20.0
	r := Rect{x, y, w, 22}
	hov := live && rect_contains(r, mx, my)
	draw_text_centered_y(dl, label, x, r, 12.0, hov ? th.text : th.text_secondary, .Regular)
	draw_ui_icon(dl, .Link_External_01, x + w - 7.0, y + 11.0, 11.0, hov ? th.text : th.text_muted)
	return r
}

@(private = "file")
draw_flow_switch_row :: proc(dl: ^Draw_List, label: string, on: bool, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> Rect {
	draw_text_ellipsized(dl, label, x, Rect{x, y, w - 50, 22}, w - 50, 12.5, th.text_secondary, .Regular)
	r := Rect{x + w - skin_switch_w(), y + 1, skin_switch_w(), 20}
	draw_settings_switch(dl, r, on, live && rect_contains(r, mx, my), th)
	return r
}

events_flow_model_label :: proc(f: ^Events_Add_Flow) -> string {
	return model_spec_by_id(events_flow_model(f)).label
}

events_flow_group_label :: proc(f: ^Events_Add_Flow) -> string {
	if f.group >= 0 && f.group < len(g_app.client.state.groups) do return g_app.client.state.groups[f.group].name
	return tr(g_app.locale, .Ev_No_Project)
}

draw_events_flow :: proc(
	dl: ^Draw_List,
	pane: Rect,
	snap: ^Events_Client_Snapshot,
	ev_ui: ^Events_View_State,
	th: ^Theme,
	mx, my: f32,
	live: bool,
	dt: f32,
) -> (anim: bool, cursor_pointer: bool) {
	f := &ev_ui.flow
	loc := g_app.locale
	events_flow_reset_rects(f)
	if f.copied_t > 0 {
		f.copied_t = max(0, f.copied_t - dt)
		if f.copied_t == 0 do f.copied = 0
		anim = true
	}
	px := pane.x + 28.0
	pw := max(260.0, pane.w - 56.0)
	fw := min(pw, 440.0)

	// Header: back, the kind's mark, its name.
	y := pane.y + 62.0
	f.back_r = Rect{px - 7, y, 28, 28}
	bh := live && rect_contains(f.back_r, mx, my)
	if bh do draw_rect(dl, f.back_r, th.hover_fill, 8.0)
	draw_ui_icon(dl, .Arrow_Left, f.back_r.x + 14, f.back_r.y + 14, 14.0, bh ? th.text : th.text_muted)
	tip_hov(bh, f.back_r, tr(loc, .Ev_Back), "Esc")
	events_draw_kind_icon(dl, f.kind, px + 38, y + 14, 15.0, th, false)
	draw_text_ellipsized(dl, event_source_kind_label(f.kind), px + 54, Rect{px + 54, y + 3, pw - 60, 22}, pw - 60, 14.0, th.text, .Medium)
	y += 50

	name := events_flow_name(f)
	// Where events come in: the URL (and Diri's own secret) to paste on the other side.
	if event_source_is_webhook_kind(f.kind) {
		url_lbl := f.kind == .Webhook ? "URL" : fmt.tprintf(tr(loc, .Ev_Paste_Url), event_source_kind_label(f.kind))
		label_at(dl, url_lbl, px, y, fw, th)
		f.copy_url_r = draw_copy_row(dl, events_source_url(snap, name), px, y + 18, pw, f.copied == 1, th, mx, my, live)
		y += 54
		if events_kind_generates_secret(f.kind) {
			label_at(dl, tr(loc, .Ev_Secret), px, y, fw, th)
			f.copy_secret_r = draw_copy_row(dl, events_flow_secret(f), px, y + 18, pw, f.copied == 2, th, mx, my, live, false)
			y += 54
		}
	}

	if !f.created {
		for i in 0 ..< EVENTS_FLOW_FIELDS {
			k := f.field_kinds[i]
			if k == .None || events_field_is_advanced(k) do continue
			y += draw_flow_field(dl, f, i, px, y, fw, th)
		}
		#partial switch f.kind {
		case .Folder:
			label_at(dl, event_source_kind_label(.Folder), px, y, fw, th)
			p := events_flow_path(f)
			lbl := len(p) > 0 ? p : tr(loc, .Ev_Choose_Folder)
			bw := min(fw, measure_text(lbl, 12.5, .Regular) + 32.0)
			f.choose_r = Rect{px, y + 20, bw, 30}
			draw_ff_button(dl, f.choose_r, lbl, .Outline, th, .Compact, live && rect_contains(f.choose_r, mx, my), false, false)
			y += 64
		case .Git:
			label_at(dl, tr(loc, .Ev_Repo), px, y, fw, th)
			f.repo_r = Rect{px, y + 20, 240, 30}
			draw_select(dl, f.repo_r, events_flow_group_label(f), th, mx, my, live)
			label_at(dl, tr(loc, .Ev_Git_On), px + 256, y, fw, th)
			f.mode_r = Rect{px + 256, y + 20, 240, 30}
			keys := [3]Str_Id{.Ev_Git_Both, .Ev_Git_Commits, .Ev_Git_Branches}
			draw_select(dl, f.mode_r, tr(loc, keys[clamp(f.git_mode, 0, 2)]), th, mx, my, live)
			y += 64
		case .Command:
			draw_text_ellipsized(dl, tr(loc, .Ev_Cmd_Hint), px, Rect{px, y - 12, fw, 16}, fw, 11.5, th.text_muted, .Regular)
			y += 12
			label_at(dl, tr(loc, .Ev_Every), px, y, fw, th)
			f.interval_r = Rect{px, y + 20, 160, 30}
			keys := [4]Str_Id{.Ev_Int_30s, .Ev_Int_1m, .Ev_Int_5m, .Ev_Int_15m}
			draw_select(dl, f.interval_r, tr(loc, keys[clamp(f.interval, 0, 3)]), th, mx, my, live)
			y += 64
		}
		if url := events_kind_help_url(f.kind); len(url) > 0 {
			f.link_r = draw_link(dl, tr(loc, .Ev_How_To), px, y - 6, th, mx, my, live)
			y += 26
		}

		// What it starts.
		label_at(dl, tr(loc, .Ev_Starts_Label), px, y, fw, th)
		f.model_r = Rect{px, y + 20, 220, 30}
		draw_select(dl, f.model_r, events_flow_model_label(f), th, mx, my, live)
		in_s := tr(loc, .Ev_In)
		in_w := measure_text(in_s, 12.5, .Regular)
		draw_text_centered_y(dl, in_s, px + 230, Rect{px + 230, y + 20, in_w + 4, 30}, 12.5, th.text_muted, .Regular)
		f.group_r = Rect{px + 240 + in_w, y + 20, 200, 30}
		draw_select(dl, f.group_r, events_flow_group_label(f), th, mx, my, live)
		y += 66

		// Everything optional behind one disclosure.
		has_adv := f.kind == .Webhook || f.kind == .Command
		for i in 0 ..< EVENTS_FLOW_FIELDS do if events_field_is_advanced(f.field_kinds[i]) do has_adv = true
		if has_adv {
			al := tr(loc, .Ev_More_Options)
			f.adv_r = Rect{px - 4, y - 4, measure_text(al, 12.5, .Regular) + 30, 24}
			ah := live && rect_contains(f.adv_r, mx, my)
			draw_ui_icon(dl, f.adv_open ? .Chevron_Down : .Chevron_Right, px + 5, y + 8, 12.0, ah ? th.text : th.text_muted)
			draw_text_centered_y(dl, al, px + 18, Rect{px + 18, y - 3, 200, 22}, 12.5, ah ? th.text : th.text_secondary, .Regular)
			y += 28
			if f.adv_open {
				for i in 0 ..< EVENTS_FLOW_FIELDS {
					if !events_field_is_advanced(f.field_kinds[i]) do continue
					y += draw_flow_field(dl, f, i, px, y, fw, th)
				}
				if f.kind == .Webhook {
					f.toggle_r = draw_flow_switch_row(dl, tr(loc, .Ev_Accept_Unsigned), f.open_unsigned, px, y, fw, th, mx, my, live)
					y += 34
				} else if f.kind == .Command {
					f.toggle_r = draw_flow_switch_row(dl, tr(loc, .Ev_Also_Changes), f.also_changes, px, y, fw, th, mx, my, live)
					y += 34
				}
			}
		}

		y += 8
		valid := events_flow_valid(f)
		add_l := tr(loc, .Ev_Add)
		f.primary_r = Rect{px, y, measure_text(add_l, 12.5, .Medium) + 36, 32}
		if valid {
			draw_ff_button(dl, f.primary_r, add_l, .Primary, th, .Compact, live && rect_contains(f.primary_r, mx, my), false, false)
		} else {
			draw_rect(dl, f.primary_r, th.hover_fill, 16.0)
			draw_text_center(dl, add_l, f.primary_r, 12.5, th.text_muted, .Regular)
		}
		cl := tr(loc, .Ev_Cancel)
		f.cancel_r = Rect{f.primary_r.x + f.primary_r.w + 8, y, measure_text(cl, 12.5, .Regular) + 28, 32}
		draw_ff_button(dl, f.cancel_r, cl, .Ghost, th, .Compact, live && rect_contains(f.cancel_r, mx, my), false, false)
	} else {
		// Connection state: grey while waiting, green once it works, red with the reason if not.
		green := th.dark ? rgba_hex(0x34D399) : rgba_hex(0x059669)
		dot := th.text_muted
		line := tr(loc, .Ev_Waiting)
		if f.kind == .Slack {
			for &s in snap.sources {
				if s.name != name do continue
				switch s.status {
				case "live":       dot, line = green, tr(loc, .Ev_Connected)
				case "connecting": line = tr(loc, .Ev_Connecting)
				case "error":      dot, line = rgba_hex(0xEF4444), fmt.tprintf(tr(loc, .Ev_Fix_Slack_Rejected), s.last_error)
				}
			}
		} else if et, ok := events_flow_first_event(snap, name); ok {
			dot, line = green, fmt.tprintf(tr(loc, .Ev_Received), et)
		} else {
			anim = true // the waiting dot breathes until something arrives
		}
		a: f32 = 1.0
		if dot == th.text_muted do a = 0.55 + 0.45 * abs(f32(fract_f(f64(g_app.elapsed_sec) * 0.8)) * 2.0 - 1.0)
		draw_rect(dl, Rect{px, y + 7, 8, 8}, {dot[0], dot[1], dot[2], dot[3] * a}, 4.0)
		draw_text_ellipsized(dl, line, px + 16, Rect{px + 16, y, pw - 16, 22}, pw - 16, 12.5, th.text_secondary, .Regular)
		y += 40
		done_l := tr(loc, .Ev_Done)
		f.primary_r = Rect{px, y, measure_text(done_l, 12.5, .Medium) + 36, 32}
		draw_ff_button(dl, f.primary_r, done_l, .Primary, th, .Compact, live && rect_contains(f.primary_r, mx, my), false, false)
		if events_kind_has_test(f.kind) {
			tl := tr(loc, .Ev_Send_Test)
			f.test_r = Rect{f.primary_r.x + f.primary_r.w + 8, y, measure_text(tl, 12.5, .Regular) + 28, 32}
			draw_ff_button(dl, f.test_r, tl, .Ghost, th, .Compact, live && rect_contains(f.test_r, mx, my), false, false)
		}
	}
	for r in ([?]Rect{f.back_r, f.primary_r, f.cancel_r, f.adv_r, f.link_r, f.model_r, f.group_r, f.choose_r, f.repo_r, f.mode_r, f.interval_r, f.copy_url_r, f.copy_secret_r, f.test_r, f.toggle_r}) {
		if live && r.w > 0 && rect_contains(r, mx, my) do cursor_pointer = true
	}
	return
}

@(private = "file")
fract_f :: proc(v: f64) -> f64 {
	return v - f64(i64(v))
}

@(private = "file")
open_pick_menu :: proc(ev: ^Events_View_State, anchor: Rect, pane: Rect, action: Events_Menu_Action, args: []int) {
	ev.menu = {}
	ev.menu.target = -1
	for a in args {
		if ev.menu.count >= len(ev.menu.items) do break
		ev.menu.items[ev.menu.count] = Events_Menu_Item{action = action, arg = a}
		ev.menu.count += 1
	}
	menu_open_at(ev, anchor, pane, false)
}

events_flow_handle_click :: proc(ev: ^Events_View_State, daemon: ^Daemon_Client, mx, my: f32, pane: Rect) -> bool {
	f := &ev.flow
	snap := &daemon.events
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		if f.field_r[i].w > 0 && rect_contains(f.field_r[i], mx, my) {
			f.focus = i
			return true
		}
	}
	f.focus = -1
	hit :: proc(r: Rect, x, y: f32) -> bool { return r.w > 0 && rect_contains(r, x, y) }
	switch {
	case hit(f.back_r, mx, my), hit(f.cancel_r, mx, my):
		events_flow_close(f)
	case hit(f.primary_r, mx, my):
		if f.created do events_flow_close(f)
		else do events_flow_submit(f, daemon)
	case hit(f.copy_url_r, mx, my):
		url := events_source_url(snap, events_flow_name(f))
		b := transmute([]u8)url
		diri_os_clipboard_set(raw_data(b), i32(len(b)))
		f.copied, f.copied_t = 1, 1.6
	case hit(f.copy_secret_r, mx, my):
		sec := events_flow_secret(f)
		b := transmute([]u8)sec
		diri_os_clipboard_set(raw_data(b), i32(len(b)))
		f.copied, f.copied_t = 2, 1.6
	case hit(f.link_r, mx, my):
		diri_os_open_url(strings.clone_to_cstring(events_kind_help_url(f.kind), context.temp_allocator))
	case hit(f.adv_r, mx, my):
		f.adv_open = !f.adv_open
	case hit(f.toggle_r, mx, my):
		if f.kind == .Webhook do f.open_unsigned = !f.open_unsigned
		else do f.also_changes = !f.also_changes
	case hit(f.test_r, mx, my):
		_ = daemon_client_events_emit_test(daemon, event_source_kind_str(f.kind))
	case hit(f.choose_r, mx, my):
		buf: [512]u8
		n := diri_os_pick_folder(raw_data(buf[:]), i32(len(buf)))
		if n > 0 {
			k := min(int(n), len(f.path))
			copy(f.path[:k], buf[:k])
			f.path_n = k
			// Default the project to the one that holds this folder, if any.
			p := string(f.path[:k])
			for &g, gi in daemon.state.groups do if len(g.path) > 0 && strings.has_prefix(p, g.path) do f.group = gi
		}
	case hit(f.model_r, mx, my):
		b := model_catalog_slice()
		args := make([dynamic]int, 0, len(b), context.temp_allocator)
		for m, i in b do if !m.more do append(&args, i)
		open_pick_menu(ev, f.model_r, pane, .Pick_Model, args[:])
	case hit(f.group_r, mx, my), hit(f.repo_r, mx, my):
		anchor := hit(f.group_r, mx, my) ? f.group_r : f.repo_r
		args := make([]int, len(daemon.state.groups) + 1, context.temp_allocator)
		n := 0
		if anchor == f.group_r {
			args[0] = -1
			n = 1
		}
		for gi in 0 ..< len(daemon.state.groups) {
			args[n] = gi
			n += 1
		}
		open_pick_menu(ev, anchor, pane, anchor == f.group_r ? .Pick_Group : .Pick_Repo, args[:n])
	case hit(f.mode_r, mx, my):
		open_pick_menu(ev, f.mode_r, pane, .Pick_Git_Mode, {0, 1, 2})
	case hit(f.interval_r, mx, my):
		open_pick_menu(ev, f.interval_r, pane, .Pick_Interval, {0, 1, 2, 3})
	}
	return true
}

// ── Inline fix-it inside a source row ──

events_fix_height :: proc(f: ^Events_Add_Flow) -> f32 {
	h: f32 = 0
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		if f.field_kinds[i] == .None do continue
		h += 20 + FLOW_FIELD_H + 14
		if len(events_field_hint(f.field_kinds[i], strings.trim_space(field_str(&f.fields[i])), g_app.locale)) > 0 do h += 16
	}
	return h + 44
}

draw_events_fix_fields :: proc(dl: ^Draw_List, f: ^Events_Add_Flow, x, y, w: f32, th: ^Theme, mx, my: f32, live: bool) -> f32 {
	events_flow_reset_rects(f)
	loc := g_app.locale
	fw := min(w, 420.0)
	cy := y
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		if f.field_kinds[i] == .None do continue
		cy += draw_flow_field(dl, f, i, x, cy, fw, th)
	}
	sl := tr(loc, .Ev_Save)
	f.primary_r = Rect{x, cy, measure_text(sl, 12.5, .Medium) + 32, 30}
	if events_flow_valid(f) {
		draw_ff_button(dl, f.primary_r, sl, .Primary, th, .Compact, live && rect_contains(f.primary_r, mx, my), false, false)
	} else {
		draw_rect(dl, f.primary_r, th.hover_fill, 15.0)
		draw_text_center(dl, sl, f.primary_r, 12.5, th.text_muted, .Regular)
	}
	if url := events_kind_help_url(f.kind); len(url) > 0 {
		f.link_r = draw_link(dl, tr(loc, .Ev_How_To), f.primary_r.x + f.primary_r.w + 14, cy + 4, th, mx, my, live)
	}
	return cy + 44 - y
}

events_fix_handle_click :: proc(ev: ^Events_View_State, daemon: ^Daemon_Client, mx, my: f32) -> bool {
	f := &ev.flow
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		if f.field_r[i].w > 0 && rect_contains(f.field_r[i], mx, my) {
			f.focus = i
			return true
		}
	}
	if f.primary_r.w > 0 && rect_contains(f.primary_r, mx, my) {
		events_flow_submit(f, daemon)
		if f.edit_src == 0 do ev.expanded = 0
		return true
	}
	if f.link_r.w > 0 && rect_contains(f.link_r, mx, my) {
		diri_os_open_url(strings.clone_to_cstring(events_kind_help_url(f.kind), context.temp_allocator))
		return true
	}
	return false
}
