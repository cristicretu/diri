package diri

import "core:fmt"
import "core:strings"

Note_Chat_Row :: struct {
	label: string,
	logo: Logo_Kind,
	working: bool,
}

// The sidebar also calls background commands "Working". Only a confirmed,
// running turn gets a progress mark in the note.
note_chat_row :: proc(app: ^App_State, tid: string) -> (row: Note_Chat_Row) {
	row.logo = .None
	title := ""
	status := Note_Chat_Str.Open
	p := send_instant_find(&app.client, tid)
	if p != nil && p.phase != .Resolved {
		status = p.phase == .Failed ? .Unknown : .Pending
		if p.journal_failed do status = .Failed
		row.logo = model_spec_by_id(p.model_id).logo_id
		title = clean_provisional_title(p.prompt, context.temp_allocator)
	} else if !daemon_client_connected(&app.client) {
		status = .Offline
	} else if ai := find_agent_idx_by_id(app, tid); ai >= 0 && row_kind(&app.agents[ai]) == .Chat {
		a := &app.agents[ai]
		title = string(a.title_buf[:a.title_len])
		switch resolve_thread_status(app, ai) {
		case .Working: status = .Working
		case .Left_On: status = .Background
		case .Failed: status = .Failed
		case .Connecting: status = .Queued
		case .Pending_Approval, .Awaiting_Input, .Plan_Ready: status = .Waiting
		case .Completed: status = .Unread
		case .Idle: status = .Idle
		}
		if live := app_store_thread_for_agent(app, ai); live != nil {
			if status == .Working && !live.running do status = .Background
			if status == .Idle && len(live.last_error) > 0 do status = .Failed
			row.logo = model_spec_by_id(live.model_id).logo_id
			row.working = status == .Working && live.running
		}
	}
	if g_search.pending_open_note && string(g_search.pending_open_tid[:g_search.pending_open_len]) == tid do status = .Opening
	row.label = note_chat_words(status)
	if len(title) > 0 do row.label = fmt.tprintf("%s · %s", row.label, title)
	return
}

note_chat_action_w :: proc(b: ^Note_Block, room: f32) -> f32 {
	if b.checked && b.chat.n == 0 do return 0
	return min(b.chat.n > 0 ? f32(218) : 102, max(0, room - 48), room * 0.48)
}

note_chat_action :: proc(dl: ^Draw_List, ed: ^Note_Editor_State, i: int, ts: Note_Typeset, th: ^Theme, mx, my: f32, blocked, show: bool, row: Note_Chat_Row) {
	b, g := &ed.doc.blocks[i], &ed.geom[i]
	if b.kind != .Todo_Item do return
	linked := b.chat.n > 0
	if !linked && (!show || b.checked || len(strings.trim_space(b.text)) == 0) do return
	r := g.block
	w := note_chat_action_w(b, r.w - ts.check_sz - ts.check_gap - f32(b.indent) * ts.sub_indent)
	if w < 1 do return
	r = {r.x + r.w - w, r.y, w, ts.body_lh}
	if !blocked && !ed.drag_active && !ed.blk.sel_active && !ed.slash.open {
		g.action, g.action_id, g.action_offset = r, text_hash(b.id), scroll_shown(&ed.scroll)
	}
	label := note_chat_words(.Start)
	if linked do label = row.label
	hot := !blocked && rect_contains(r, mx, my)
	ink := hot ? th.text : th.text_secondary
	pad := f32(3)
	if linked && row.logo != .None && w > 100 {
		draw_agent_logo(dl, row.logo, r.x + 8, r.y + r.h * 0.5, 12, ink)
		pad = 19
	}
	draw_text_ellipsized(dl, label, r.x + pad, r, w - pad, ts.caption_pt, ink, .Medium)
	if hot {
		key := ODIN_OS == .Darwin ? "⌘↩" : "Ctrl+Enter"
		if linked do key = fmt.tprintf("%s · %s %s", key, ODIN_OS == .Darwin ? "⌥" : "Alt", note_chat_words(.Unlink))
		tip_hov(true, r, label, key, 1580 + i)
	}
}

NOTE_CHAT_PERMS := [?]Perm_Mode{.Ask, .Auto, .Full, .Plan}

note_chat_option :: proc(i: int) -> string {
	f := &g_note_chat
	if f.menu == .Permission do return perm_mode_label(NOTE_CHAT_PERMS[i])
	return f.paths[i]
}

note_chat_pick :: proc(app: ^App_State, i: int) {
	f := &g_note_chat
	if i < 0 || i >= f.list.n do return
	if f.menu == .Project {
		note_replace_str(&f.cwd, f.paths[i])
		if !f.perm_picked do note_chat_default_perm(app)
	} else {
		f.perm = perm_mode_effective(model_spec_by_id(f.model).provider, NOTE_CHAT_PERMS[i])
		f.perm_picked = true
	}
	f.menu = .Message
}

note_chat_activate :: proc(app: ^App_State, control: Note_Chat_Control) {
	f := &g_note_chat
	f.focus, f.error = control, ""
	switch control {
	case .Message:
	case .Cancel: note_chat_close()
	case .Confirm: note_chat_confirm(app)
	case .Agent:
		f.menu = control
		model_picker_open_scoped(model_catalog_slice(), f.model, f.effort)
	case .Permission:
		f.menu = control
		cur := -1
		for m, i in NOTE_CHAT_PERMS do if m == f.perm do cur = i
		ff_list_open(&f.list, len(NOTE_CHAT_PERMS), cur)
	case .Project:
		for path in f.paths do delete(path)
		clear(&f.paths)
		cur := -1
		for &g in app.client.state.groups {
			if !path_abs(g.path) do continue
			if g.path == f.cwd do cur = len(f.paths)
			append(&f.paths, strings.clone(g.path))
		}
		if len(f.paths) == 0 {
			f.error = note_chat_words(.Choose)
			return
		}
		f.menu = control
		ff_list_open(&f.list, len(f.paths), cur)
	}
}

note_chat_event :: proc(app: ^App_State, ev: Event) -> bool {
	f := &g_note_chat
	if ev.kind == .Mouse_Up {
		app.mouse_down, f.drag = false, false
		model_picker_release()
		return true
	}
	key := ev.kind == .Key_Down
	if key && ev.key == .Escape {
		if f.menu != .Message do f.menu = .Message
		else do note_chat_close()
		return true
	}
	if f.menu != .Message {
		r := f.popup
		inside := rect_contains(r, ev.x, ev.y)
		if ev.kind == .Mouse_Down && !inside {
			f.menu = .Message
			return true
		}
		if f.menu == .Agent {
			cat := model_catalog_slice()
			pick := ""
			#partial switch ev.kind {
			case .Mouse_Move: model_picker_hover(r, cat, ev.x, ev.y, true)
			case .Scroll: model_picker_wheel(r, cat, ev.x, ev.y, ev.dy, true)
			case .Mouse_Down: pick, _ = model_picker_click(r, cat, ev.x, ev.y, true, int(ev.key), ev.mods)
			case .Key_Down, .IME_Marked, .Text: pick, _ = model_picker_event(r, cat, ev, true)
			}
			if len(pick) > 0 {
				note_replace_str(&f.model, pick)
				f.perm = perm_mode_effective(model_spec_by_id(pick).provider, f.perm)
				f.menu = .Message
			}
			f.effort = effort_clamp(model_spec_by_id(f.model), model_picker_scoped_effort())
		} else {
			#partial switch ev.kind {
			case .Mouse_Move: if i := ff_list_at(&f.list, r, ev.x, ev.y); i >= 0 do f.list.at = i
			case .Scroll: f.list.scroll = clamp(f.list.scroll - ev.dy, 0, ff_list_max_scroll(&f.list, r.h))
			case .Mouse_Down: note_chat_pick(app, ff_list_at(&f.list, r, ev.x, ev.y))
			case .Key_Down:
				if ev.key == .Enter do note_chat_pick(app, f.list.at)
				else do _ = ff_list_key(&f.list, ev.key, r.h)
			}
		}
		return true
	}
	if ev.kind == .Mouse_Down {
		for r, c in f.controls do if r.w > 0 && rect_contains(r, ev.x, ev.y) {
			if c != .Message && int(ev.key) > 1 do return true
			note_chat_activate(app, c)
			if c == .Message {
				f.anchor = ff_area_index(&f.prompt, f.text, ev.x, ev.y)
				if n := int(ev.key); n >= 2 {
					lo, hi := text_unit_range(field_str(&f.prompt), f.anchor, n)
					pointer_select(&f.prompt, lo, hi)
					return true
				}
				field_move_cursor(&f.prompt, f.anchor, false)
				f.drag = true
			}
			break
		}
	} else if ev.kind == .Mouse_Move && f.drag {
		pointer_select(&f.prompt, f.anchor, ff_area_index(&f.prompt, f.text, ev.x, ev.y))
	} else if ev.kind == .Scroll {
		f.scroll = clamp(f.scroll - ev.dy, 0, f.max_scroll)
	} else if key && ev.key == .Tab {
		first := f.unlink.n > 0 ? int(Note_Chat_Control.Cancel) : 0
		next := int(f.focus) + ((ev.mods & MOD_SHIFT) != 0 ? -1 : 1)
		last := int(Note_Chat_Control.Confirm)
		f.focus = Note_Chat_Control(next < first ? last : next > last ? first : next)
	} else if key && ev.key == .Enter && f.focus != .Message {
		note_chat_activate(app, f.focus)
	} else if f.focus == .Message && (key || ev.kind == .Text || ev.kind == .IME_Marked) {
		h := field_history_for(&f.prompt, g_note_chat_seq)
		field_history_sync(h, app.elapsed_sec)
		if cmd := edit_cmd_from_key(ev.key, ev.mods); key && cmd != .None {
			_, _ = edit_field_apply(&f.prompt, cmd, true, h, app.elapsed_sec)
		} else if key && ev.key == .Enter {
			if (ev.mods & MOD_CMD) == 0 do _ = field_append_text(&f.prompt, "\n", true)
		} else {
			_ = field_handle_event(&f.prompt, ev)
		}
		f.error, f.reveal = "", true
	}
	return true
}

note_chat_cursor :: proc(x, y: f32) -> Cursor_Kind {
	f := &g_note_chat
	if f.menu != .Message {
		if !rect_contains(f.popup, x, y) do return .Arrow
		if f.menu == .Agent && y < f.popup.y + PICKER_PAD + PICKER_SEARCH_H do return .IBeam
		return .Pointer
	}
	for r, c in f.controls do if r.w > 0 && rect_contains(r, x, y) do return c == .Message ? .IBeam : .Pointer
	return .Arrow
}

note_chat_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, vw, vh, mx, my, dt: f32, ime: ^[4]f32) -> (anim: bool) {
	f := &g_note_chat
	if !f.open do return
	unlink := f.unlink.n > 0
	w, h := min(f32(548), vw - 32), min(unlink ? f32(184) : 480, vh - 28)
	box := Rect{(vw-w)*0.5, (vh-h)*0.5, w, h}
	draw_rect(dl, Rect{0, 0, vw, vh}, ff_alpha(th.text, th.dark ? 0.1 : 0.20))
	draw_surface(dl, box, 5, 16, th, 3)
	body := rect_inset(box, 22)
	x, y := body.x, body.y
	ui := &f.controls
	title := note_chat_words(unlink ? .Unlink : .Start)
	draw_text_centered_y(dl, title, x, Rect{x, y, body.w, 24}, 16, th.text, .Semibold)
	y += 36
	foot := body.y + body.h - 34
	if unlink {
		_ = draw_text_wrapped(dl, note_chat_words(.Warning), x, y, body.w, 13, 19, th.text_secondary, .Regular)
	} else {
		pr := Rect{x, y, body.w, max(42, foot-y-175)}
		ui[.Message] = pr
		active := f.focus == .Message && !layer_blocked(app, .Note_Chat)
		ff_field_box(dl, pr, active, rect_contains(pr, mx, my), th, 12)
		inner := rect_inset(pr, 12)
		old := clip_push(dl, inner)
		f.max_scroll = max(0, ff_area_height(field_str(&f.prompt), inner.w) - inner.h)
		f.scroll = clamp(f.scroll, 0, f.max_scroll)
		f.text = inner
		f.text.y -= f.scroll
		caret := ff_area_draw(dl, f.text, &f.prompt, "", active, th, ime)
		if f.reveal {
			f.reveal = false
			shift := min(0, caret.y - inner.y) + max(0, caret.y + caret.h - inner.y - inner.h)
			f.scroll = clamp(f.scroll + shift, 0, f.max_scroll)
			anim ||= shift != 0
		}
		dl.clip = old
		y += pr.h + 12
		for c in ([3]Note_Chat_Control{.Project, .Agent, .Permission}) {
			label, value := "", ""
			#partial switch c {
			case .Project:
				label = sched_tr(app.locale, .Project)
				value = len(f.cwd) > 0 ? f.cwd : note_chat_words(.Choose)
			case .Agent:
				label, value = sched_tr(app.locale, .Agent), sched_agent_words(f.model, f.effort)
			case .Permission:
				label, value = note_chat_words(.Permission), perm_mode_label(f.perm)
			}
			r := Rect{x + 104, y, body.w - 104, 32}
			ui[c] = r
			draw_text_ellipsized(dl, label, x, Rect{x, y, 100, r.h}, 100, 13, th.text, .Regular)
			hot := f.menu == .Message && rect_contains(r, mx, my)
			draw_ff_select_trigger(dl, r, value, f.menu == c, hot, f.focus == c, th)
			if hot && measure_text(value, 13, .Regular) > r.w - 34 do tip_hov(true, r, value, "", 1569)
			y += 42
		}
	}
	msg := len(f.error) > 0 ? f.error : unlink ? "" : note_chat_words(.History)
	draw_text_ellipsized(dl, msg, x, Rect{x, foot-31, body.w, 21}, body.w, 12, th.text_secondary, .Regular)
	right := x + body.w
	for c in ([2]Note_Chat_Control{.Confirm, .Cancel}) {
		ok := c == .Confirm
		label := ok ? note_chat_words(unlink ? .Unlink : .Send) : sched_tr(app.locale, .Cancel)
		bw := max(84, measure_text(label, 14, .Regular) + 32)
		r := Rect{right-bw, foot, bw, 34}
		right = r.x - 8
		ui[c] = r
		draw_ff_button(dl, r, label, ok ? .Primary : .Ghost, th, app.size_tier, f.menu == .Message && rect_contains(r, mx, my), false, f.focus == c)
	}
	if f.menu != .Message {
		trig := ui[f.menu]
		pw, ph := trig.w, ff_list_h(f.list.n)
		if f.menu == .Agent do pw, ph = model_picker_size(model_catalog_slice(), true)
		pw, ph = min(pw, vw-16), min(ph, vh-16)
		r := Rect{clamp(trig.x + trig.w - pw, 8, vw-pw-8), max(8, trig.y-ph-4), pw, ph}
		f.popup = r
		ff_popup_surface(dl, r, trig, 1, th)
		if f.menu == .Agent {
			old := clip_push(dl, r)
			anim |= draw_model_picker(dl, r, model_catalog_slice(), f.model, mx, my, th, 13, dt, true)
			dl.clip = old
		} else {
			anim |= ff_list_draw(dl, &f.list, r, note_chat_option, th, dt)
		}
	}
	return
}
