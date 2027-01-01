package diri

import "core:fmt"

Changes_Bar :: struct {
	seq: u64,
	stage, unstage, discard, commit, cancel, input: Rect,
}

changes_button :: proc(dl: ^Draw_List, th: ^Theme, x: ^f32, y: f32, label: string, variant: Button_Variant, mx, my: f32, blocked: bool) -> Rect {
	w := measure_text(label, 12.5, .Regular)+22
	r := Rect{x^-w, y, w, 26}
	x^ = r.x - 6
	draw_ff_button(dl, r, label, variant, th, .Compact, !blocked && rect_contains(r, mx, my), false, false)
	return r
}

changes_bar_height :: proc(v: ^Diff_View, w: f32) -> f32 {
	if !changes_writable(v) && !changes_form_open(v) do return 0
	m := v.multi
	return m.commit || m.failed || w < 470 ? 72 : 40
}

changes_draw_bar :: proc(dl: ^Draw_List, th: ^Theme, v: ^Diff_View, r: Rect, mx, my: f32, focused, blocked: bool, ime: ^[4]f32) -> bool {
	m := v.multi
	m.bar = {}
	if !changes_writable(v) && !changes_form_open(v) do return false
	f := &m.snap.files[m.selected]
	root := &m.snap.roots[f.root]
	if !skin_draw_toolbar_strip(dl, r, th) do draw_rect(dl, Rect{r.x, r.y, r.w, 1}, th.border)
	x, y := r.x+r.w - 10, r.y+r.h - 33
	b := &m.bar
	b.seq = m.seq
	label := root.prefix
	if m.failed && m.error != "" do label = fmt.tprintf("%s    %s", root.prefix, m.error)
	else if m.failed do label = fmt.tprintf("%s    Action failed. Refresh to check changes.", root.prefix)
	else if m.commit do label = fmt.tprintf("%s    Staged changes only", root.prefix)
	if g_changes_write != nil || g_dga.busy_op != .None {
		draw_text_ellipsized(dl, root.prefix, r.x + 14, r, r.w - 56, 12, th.text, .Medium)
		draw_matrix_loader(dl, x - 14, r.y+r.h/2, g_app.elapsed_sec, th.text_muted)
		return true
	}
	if m.confirm {
		w := min(f32(420), r.w - 24)
		_, text_h := measure_text_wrapped(f.project, w - 32, 12, 17, .Mono)
		h := min(text_h + 90, v.body_r.h - 18)
		if h < 102 do return false
		box := Rect{r.x+(r.w-w)/2, v.body_r.y+(v.body_r.h-h)/2, w, h}
		draw_surface(dl, box, 3, 10, th, 2)
		title := fmt.tprintf(changes_text("Discard changes in %s?", "¿Descartar cambios en %s?", "丢弃 %s 中的更改？", "%s の変更を破棄しますか？", "%s의 변경 사항을 버릴까요?"), root.prefix)
		draw_text_ellipsized(dl, title, box.x + 16, Rect{box.x, box.y + 6, w, 26}, w - 32, 13, th.text, .Medium)
		old := clip_push(dl, Rect{box.x + 16, box.y + 34, w - 32, h - 82})
		_ = draw_text_wrapped(dl, f.project, box.x + 16, box.y + 34, w - 32, 12, 17, th.text_secondary, .Mono)
		dl.clip = old
		tip_hov(!blocked && rect_contains(box, mx, my), box, f.project)
		bx, by := box.x+w - 12, box.y+h - 38
		b.discard = changes_button(dl, th, &bx, by,"Confirm discard", .Primary, mx, my, blocked)
		b.cancel = changes_button(dl, th, &bx, by,"Cancel", .Secondary, mx, my, blocked)
	} else if m.commit {
		b.commit = changes_button(dl, th, &x, y,"Commit staged", .Primary, mx, my, blocked)
		b.cancel = changes_button(dl, th, &x, y,"Cancel", .Secondary, mx, my, blocked)
		{
			b.input = {r.x + 12, y, max(30, x-r.x - 14), 26}
			well := b.input
			if !skin_draw_input_well(dl, well, 6, th, focused && !blocked) do draw_rect(dl, well, th.hover_fill, 6, th.border, 1)
			im: [4]f32
			_ = ff_line_draw(dl, Rect{well.x + 6, y, max(12, well.w - 12), well.h}, &m.input,"Commit message", focused && !blocked, th, &im, 12.5)
			if ime != nil && focused && !blocked do ime^ = im
		}
	} else {
		if root.staged do b.commit = changes_button(dl, th, &x, y,"Commit staged", .Primary, mx, my, blocked)
		if f.unstaged do b.stage = changes_button(dl, th, &x, y,"Stage", .Secondary, mx, my, blocked)
		if f.staged do b.unstage = changes_button(dl, th, &x, y,"Unstage", .Secondary, mx, my, blocked)
		b.discard = changes_button(dl, th, &x, y,"Discard", .Ghost, mx, my, blocked)
	}
	lr := Rect{r.x + 14, r.y, r.h > 40 ? r.w - 26 : x-r.x - 16, r.h > 40 ? 34 : r.h}
	draw_text_ellipsized(dl, label, lr.x, lr, lr.w, 12, th.text, .Medium)
	tip_hov(!blocked && rect_contains(lr, mx, my), lr, label)
	return false
}

changes_bar_click :: proc(app: ^App_State, v: ^Diff_View, x, y: f32) -> bool {
	m := v.multi
	if !changes_writable(v) || m.bar.seq != m.seq || g_changes_write != nil do return false
	b := &m.bar
	if rect_contains(b.cancel, x, y) {
		changes_cancel_form(m)
	} else if rect_contains(b.commit, x, y) {
		if m.commit do changes_start(app, v, .Commit)
		else {
			changes_cancel_form(m)
			m.commit = true
			g_df.focused = false
			m.tree_focus = false
		}
	} else if rect_contains(b.discard, x, y) {
		if m.confirm do changes_start(app, v, .Discard_File)
		else {
			changes_cancel_form(m)
			m.confirm = true
		}
	} else if rect_contains(b.stage, x, y) do changes_start(app, v, .Stage_File)
	else if rect_contains(b.unstage, x, y) do changes_start(app, v, .Unstage_File)
	else if rect_contains(b.input, x, y) do return true
	else {
		was_confirm := m.confirm
		if m.confirm || m.commit do changes_cancel_form(m)
		return was_confirm && rect_contains(v.body_r, x, y)
	}
	return true
}

changes_bar_key :: proc(app: ^App_State, v: ^Diff_View, ev: Event) -> bool {
	m := v.multi
	if g_changes_write != nil && (m.commit || m.confirm) do return true
	if !changes_writable(v) && !changes_form_open(v) || g_changes_write != nil do return false
	if m.commit || m.confirm {
		if ev.kind == .Key_Down && ev.key == .Escape do changes_cancel_form(m)
		else if m.commit {
			if ev.kind == .Key_Down && ev.key == .Enter && m.input.marked_len == 0 do changes_start(app, v, .Commit)
			else do _ = field_handle_event(&m.input, ev)
		}
		return true
	}
	if !g_df.focused && ev.kind == .Text && ev.text_len == 1 && ev.text[0]=='s' && ev.phase & KEY_PHASE_REPEAT == 0 {
		f := &m.snap.files[m.selected]
		changes_start(app, v, f.unstaged ? .Stage_File : .Unstage_File)
		return true
	}
	return false
}
