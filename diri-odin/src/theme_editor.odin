package diri

// Theme editor: a floating panel over the live app (no dimming, so every surface recolours
// behind it while you drag). Opened from Settings › Appearance ("+" or the selected custom
// swatch). Layout, top to bottom:
//
//   name field
//   colour canvas: x = hue, y = vivid → grey; 1-3 draggable dots (first = accent and sheet,
//                  second = sidebar, third = syntax keywords)
//   −  [auto | light | dark]  +
//   ‹  six preset swatches  ›
//   intensity: a wave whose amplitude is the value
//   Delete            Cancel  Done
//
// Pointer drags spring-follow (dots lag a touch and lift while held); keyboard changes apply
// instantly with no animation. Idle editor = no frames (springs settle, caret blinks on demand).
// Every change re-derives the theme (themes.odin, ~30 us) through the preview seed.

import "core:fmt"
import "core:math"
import "core:testing"

TE_W :: f32(340)
TE_PAD :: f32(16)
TE_CANVAS_H :: f32(184)
TE_DOT_R :: f32(9)
TE_PRESETS_PER_PAGE :: 6

Te_Focus :: enum u8 {
	None,
	Name,
	Canvas,
	Remove,
	Add,
	Mode,
	Presets,
	Intensity,
	Delete,
	Cancel,
	Done,
}

Theme_Editor :: struct {
	open:          bool,
	editing:       int, // index in g_themes, -1 = new theme
	seed:          Theme_Seed,
	name:          Text_Field,
	focus:         Te_Focus,
	focus_visible: bool, // keyboard navigation shows rings; a click hides them
	active_pt:     int,
	drag_pt:       int, // -1 = none
	slider_drag:   bool,
	dot_x, dot_y:  [THEME_MAX_POINTS]Spring,
	dot_lift:      [THEME_MAX_POINTS]Spring,
	preset_page:   int,
	preset_sel:    int, // -1 = none (the seed was moved off the preset)
	pressed:       Te_Focus,
	scale:         Spring,
	win_w, win_h:  f32,
	mx, my:        f32,
	// Preset swatch colours for the visible page, re-derived when the page or mode changes.
	sw_key:        u32,
	sw_bg:         [TE_PRESETS_PER_PAGE]Color,
	sw_acc:        [TE_PRESETS_PER_PAGE]Color,
}

g_te := Theme_Editor{drag_pt = -1, preset_sel = -1}

// ── Copy (kept here so the shared i18n tables stay untouched) ────────────────

Te_Str :: enum u8 {
	Auto,
	Match_System,
	New_Theme,
	Edit_Theme,
	Name_Placeholder,
	Add_Color,
	Remove_Color,
	Intensity,
	Previous,
	Next,
	Done,
	Cancel,
	Delete,
}

TE_STRINGS := [Locale][Te_Str]string{
	.EN = {
		.Auto = "Auto", .Match_System = "Match system", .New_Theme = "New theme", .Edit_Theme = "Edit theme",
		.Name_Placeholder = "Theme name", .Add_Color = "Add color", .Remove_Color = "Remove color",
		.Intensity = "Intensity", .Previous = "Previous", .Next = "Next", .Done = "Done", .Cancel = "Cancel",
		.Delete = "Delete",
	},
	.ES = {
		.Auto = "Automático", .Match_System = "Según el sistema", .New_Theme = "Nuevo tema", .Edit_Theme = "Editar tema",
		.Name_Placeholder = "Nombre del tema", .Add_Color = "Añadir color", .Remove_Color = "Quitar color",
		.Intensity = "Intensidad", .Previous = "Anterior", .Next = "Siguiente", .Done = "Listo", .Cancel = "Cancelar",
		.Delete = "Eliminar",
	},
	.ZH = {
		.Auto = "自动", .Match_System = "跟随系统", .New_Theme = "新建主题", .Edit_Theme = "编辑主题",
		.Name_Placeholder = "主题名称", .Add_Color = "添加颜色", .Remove_Color = "移除颜色",
		.Intensity = "强度", .Previous = "上一页", .Next = "下一页", .Done = "完成", .Cancel = "取消",
		.Delete = "删除",
	},
}

te_tr :: proc(loc: Locale, id: Te_Str) -> string {
	return TE_STRINGS[loc][id]
}

// ── Geometry ─────────────────────────────────────────────────────────────────

Te_Geom :: struct {
	panel:      Rect,
	name:       Rect,
	canvas:     Rect,
	remove:     Rect,
	add:        Rect,
	mode:       Rect,
	mode_seg:   [3]Rect,
	prev:       Rect,
	next:       Rect,
	presets:    [TE_PRESETS_PER_PAGE]Rect,
	slider:     Rect,
	delete_r:   Rect,
	cancel:     Rect,
	done:       Rect,
}

te_geom :: proc(win_w, win_h: f32, loc: Locale, editing: bool) -> Te_Geom {
	g: Te_Geom
	h := TE_PAD + 34 + 12 + TE_CANVAS_H + 12 + 32 + 14 + 28 + 14 + 28 + 18 + 32 + TE_PAD
	x := win_w - TE_W - 20
	if x < 12 do x = max(12, (win_w - TE_W) * 0.5)
	y := clamp(f32(56), 12, max(12, win_h - h - 12))
	g.panel = Rect{x, y, TE_W, h}
	ix := x + TE_PAD
	iw := TE_W - TE_PAD * 2
	cy := y + TE_PAD
	g.name = Rect{ix, cy, iw, 34}
	cy += 34 + 12
	g.canvas = Rect{ix, cy, iw, TE_CANVAS_H}
	cy += TE_CANVAS_H + 12
	g.remove = Rect{ix, cy, 32, 32}
	g.add = Rect{ix + iw - 32, cy, 32, 32}
	mw: f32 = 3 * 34 + 6
	g.mode = Rect{ix + (iw - mw) * 0.5, cy, mw, 32}
	for i in 0 ..< 3 do g.mode_seg[i] = Rect{g.mode.x + 3 + f32(i) * 34, cy + 3, 34, 26}
	cy += 32 + 14
	g.prev = Rect{ix, cy, 28, 28}
	g.next = Rect{ix + iw - 28, cy, 28, 28}
	sw: f32 = 26
	span := iw - 28 * 2 - 16
	gap := (span - sw * TE_PRESETS_PER_PAGE) / (TE_PRESETS_PER_PAGE - 1)
	for i in 0 ..< TE_PRESETS_PER_PAGE {
		g.presets[i] = Rect{ix + 28 + 8 + f32(i) * (sw + gap), cy + 1, sw, sw}
	}
	cy += 28 + 14
	g.slider = Rect{ix, cy, iw, 28}
	cy += 28 + 18
	done_w := measure_text(te_tr(loc, .Done), 13.0, .Regular) + 32
	cancel_w := measure_text(te_tr(loc, .Cancel), 13.0, .Regular) + 28
	g.done = Rect{ix + iw - done_w, cy, done_w, 32}
	g.cancel = Rect{g.done.x - 8 - cancel_w, cy, cancel_w, 32}
	if editing {
		del_w := measure_text(te_tr(loc, .Delete), 13.0, .Regular) + 24
		g.delete_r = Rect{ix - 8, cy, del_w, 32} // ghost: its label lines up with the panel edge
	}
	return g
}

te_preset_pages :: proc() -> int {
	return (len(THEME_PRESET_SEEDS) + TE_PRESETS_PER_PAGE - 1) / TE_PRESETS_PER_PAGE
}

// ── Open / close ─────────────────────────────────────────────────────────────

theme_editor_is_open :: proc() -> bool {
	return g_te.open
}

theme_editor_open :: proc(app: ^App_State, idx: int) {
	te := &g_te
	te.open = true
	te.editing = (idx >= 0 && idx < g_themes.count) ? idx : -1
	field_clear(&te.name)
	if te.editing >= 0 {
		ct := &g_themes.items[te.editing]
		te.seed = ct.seed
		_ = field_append_text(&te.name, custom_theme_name(ct), false)
	} else {
		mode := theme_active_mode(app)
		if s, ok := theme_selected_seed(); ok {
			te.seed = s
		} else {
			te.seed = theme_preset_seed(int(app.theme_preset), mode)
		}
		te.seed.mode = mode
		nb: [32]u8
		_ = field_append_text(&te.name, themes_next_name(&g_themes, nb[:]), false)
	}
	seed_sanitize(&te.seed)
	te.focus = .Canvas
	te.focus_visible = false
	te.active_pt = 0
	te.drag_pt = -1
	te.slider_drag = false
	te.pressed = .None
	te.preset_sel = -1
	te.preset_page = 0
	te.sw_key = 0
	for i in 0 ..< THEME_MAX_POINTS {
		te.dot_x[i] = spring_init(te.seed.pts[i][0])
		te.dot_y[i] = spring_init(te.seed.pts[i][1])
		te.dot_lift[i] = spring_init(1)
	}
	te.scale = spring_init(0.97)
	te.scale.target = 1
	g_themes.preview = te.seed
	g_themes.preview_on = true
	themes_bump()
}

@(private = "file")
te_close :: proc(app: ^App_State) {
	g_te.open = false
	g_te.drag_pt = -1
	g_te.slider_drag = false
	g_themes.preview_on = false
	themes_bump()
	// Back to where it was opened from.
	app.settings_tab = 1
	sg := compute_settings_geom(app, g_te.win_w, g_te.win_h)
	_ = behavior_open_overlay(&app.beh, Overlay_Layer{
		id = ID_SETTINGS_DIALOG, kind = .Modal,
		bounds = sg.dlg_r,
		trigger_id = ID_SETTINGS_TRIG, initial_focus_id = ID_SETTINGS_CLOSE,
		trap_focus = true,
	})
}

@(private = "file")
te_commit :: proc(app: ^App_State) {
	te := &g_te
	name := field_str(&te.name)
	nb: [32]u8
	if len(name) == 0 do name = themes_next_name(&g_themes, nb[:])
	idx := themes_upsert(&g_themes, te.editing, name, te.seed)
	if idx >= 0 do g_themes.selected = idx
	te_close(app)
	themes_save()
	persist_prefs_to_daemon(app)
}

@(private = "file")
te_delete :: proc(app: ^App_State) {
	if g_te.editing < 0 do return
	themes_delete(&g_themes, g_te.editing)
	te_close(app)
	themes_save()
	persist_prefs_to_daemon(app)
}

// Seed changed: preview it. `snap` = keyboard (no animation).
@(private = "file")
te_changed :: proc(snap: bool) {
	te := &g_te
	seed_sanitize(&te.seed)
	for i in 0 ..< THEME_MAX_POINTS {
		te.dot_x[i].target = te.seed.pts[i][0]
		te.dot_y[i].target = te.seed.pts[i][1]
		if snap {
			te.dot_x[i] = spring_init(te.seed.pts[i][0])
			te.dot_y[i] = spring_init(te.seed.pts[i][1])
		}
	}
	g_themes.preview = te.seed
	themes_bump()
}

@(private = "file")
te_add_point :: proc(snap: bool) {
	te := &g_te
	s := &te.seed
	if s.count >= THEME_MAX_POINTS do return
	// A third of the way round the wheel from the last dot, same vividness.
	src := s.pts[s.count - 1]
	np := [2]f32{math.mod(src[0] + 0.33, 1.0), src[1]}
	s.pts[s.count] = np
	te.active_pt = s.count
	s.count += 1
	te.dot_x[te.active_pt] = spring_init(np[0])
	te.dot_y[te.active_pt] = spring_init(np[1])
	te.dot_lift[te.active_pt] = spring_init(snap ? 1 : 0.6)
	te.dot_lift[te.active_pt].target = 1
	te.preset_sel = -1
	te_changed(snap)
}

@(private = "file")
te_remove_point :: proc() {
	te := &g_te
	s := &te.seed
	if s.count <= 1 do return
	k := clamp(te.active_pt, 0, s.count - 1)
	if k == 0 do k = s.count - 1 // the first dot is the accent: remove the newest instead
	for j in k ..< s.count - 1 {
		s.pts[j] = s.pts[j + 1]
		te.dot_x[j] = te.dot_x[j + 1]
		te.dot_y[j] = te.dot_y[j + 1]
	}
	s.count -= 1
	te.active_pt = min(te.active_pt, s.count - 1)
	te.preset_sel = -1
	te_changed(false)
}

@(private = "file")
te_apply_preset :: proc(i: int, snap: bool) {
	te := &g_te
	if i < 0 || i >= len(THEME_PRESET_SEEDS) do return
	mode := te.seed.mode
	te.seed = theme_preset_seed(i, mode)
	te.preset_sel = i
	te.preset_page = i / TE_PRESETS_PER_PAGE
	te.active_pt = 0
	te_changed(snap)
}

@(private = "file")
te_set_mode :: proc(m: Theme_Mode) {
	g_te.seed.mode = m
	te_changed(true)
}

@(private = "file")
te_focus_enabled :: proc(f: Te_Focus) -> bool {
	#partial switch f {
	case .None:   return false
	case .Remove: return g_te.seed.count > 1
	case .Add:    return g_te.seed.count < THEME_MAX_POINTS
	case .Delete: return g_te.editing >= 0
	}
	return true
}

@(private = "file")
te_focus_step :: proc(dir: int) {
	te := &g_te
	n := len(Te_Focus)
	f := int(te.focus)
	for _ in 0 ..< n {
		f = (f + dir + n) % n
		if te_focus_enabled(Te_Focus(f)) {
			te.focus = Te_Focus(f)
			return
		}
	}
}

@(private = "file")
te_activate :: proc(app: ^App_State, f: Te_Focus) {
	#partial switch f {
	case .Remove: te_remove_point()
	case .Add:    te_add_point(true)
	case .Delete: te_delete(app)
	case .Cancel: te_close(app)
	case .Done:   te_commit(app)
	}
}

// ── Events ───────────────────────────────────────────────────────────────────

theme_editor_event :: proc(app: ^App_State, ev: Event, width, height: f32) -> bool {
	te := &g_te
	if !te.open do return false
	te.win_w, te.win_h = width, height
	g := te_geom(width, height, app.locale, te.editing >= 0)

	#partial switch ev.kind {
	case .Key_Down:
		shift := (ev.mods & MOD_SHIFT) != 0
		cmd := (ev.mods & MOD_CMD) != 0
		if ev.key == .Escape {
			te_close(app)
			return true
		}
		if ev.key == .Tab {
			te.focus_visible = true
			te_focus_step(shift ? -1 : 1)
			return true
		}
		if ev.key == .Enter {
			#partial switch te.focus {
			case .Remove, .Add, .Delete, .Cancel: te_activate(app, te.focus)
			case:                                 te_commit(app)
			}
			return true
		}
		if te.focus == .Name {
			if cmd && ev.key == .V {
				buf: [256]u8
				pn := int(diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf))))
				if pn > 0 do _ = field_append_text(&te.name, string(buf[:pn]), false)
				return true
			}
			_ = field_handle_event(&te.name, ev)
			if te.name.len > THEME_NAME_CAP {
				te.name.len = THEME_NAME_CAP
				te.name.cursor = min(te.name.cursor, te.name.len)
			}
			return true
		}
		if cmd do return true
		te.focus_visible = true
		step: f32 = shift ? 0.05 : 0.01
		#partial switch ev.key {
		case .Space:
			te_activate(app, te.focus)
			return true
		case .Equal:
			te_add_point(true)
			return true
		case .Minus:
			te_remove_point()
			return true
		case .Num_1, .Num_2, .Num_3:
			k := int(ev.key) - int(Key_Code.Num_1)
			if k < te.seed.count {
				te.active_pt = k
				te.focus = .Canvas
			}
			return true
		}
		dx, dy: f32
		#partial switch ev.key {
		case .Left:  dx = -1
		case .Right: dx = 1
		case .Up:    dy = -1
		case .Down:  dy = 1
		case .LBracket, .RBracket:
			if te.focus == .Canvas {
				d := ev.key == .RBracket ? 1 : te.seed.count - 1
				te.active_pt = (te.active_pt + d) % te.seed.count
			}
			return true
		case:
			return true
		}
		#partial switch te.focus {
		case .Canvas:
			k := clamp(te.active_pt, 0, te.seed.count - 1)
			p := &te.seed.pts[k]
			p[0] = math.mod(p[0] + dx * step + 1.0, 1.0)
			p[1] = clamp(p[1] + dy * step, 0, 1)
			te.preset_sel = -1
			te_changed(true)
		case .Mode:
			d := int(dx != 0 ? dx : dy)
			te_set_mode(Theme_Mode((int(te.seed.mode) + d + 3) % 3))
		case .Presets:
			d := int(dx != 0 ? dx : dy)
			cur := te.preset_sel >= 0 ? te.preset_sel : te.preset_page * TE_PRESETS_PER_PAGE - (d > 0 ? 1 : 0)
			te_apply_preset(clamp(cur + d, 0, len(THEME_PRESET_SEEDS) - 1), true)
		case .Intensity:
			d := dx != 0 ? dx : -dy
			te.seed.intensity = clamp(te.seed.intensity + d * (shift ? 0.1 : 0.05), 0, 1)
			te.preset_sel = -1
			te_changed(true)
		}
		return true

	case .Text, .IME_Marked:
		if te.focus == .Name {
			_ = field_handle_event(&te.name, ev)
			if te.name.len > THEME_NAME_CAP do te.name.len = THEME_NAME_CAP
		}
		return true

	case .Mouse_Move:
		inside := rect_contains(g.panel, ev.x, ev.y) || te.drag_pt >= 0 || te.slider_drag
		app.mouse_x, app.mouse_y = inside ? ev.x : -1000, inside ? ev.y : -1000
		te.mx, te.my = ev.x, ev.y
		if te.drag_pt >= 0 {
			te_drag_point(&g, ev.x, ev.y)
		} else if te.slider_drag {
			te_slider_set(&g, ev.x)
		}
		return true

	case .Mouse_Down:
		te.mx, te.my = ev.x, ev.y
		app.mouse_x, app.mouse_y = ev.x, ev.y
		te.focus_visible = false
		if !rect_contains(g.panel, ev.x, ev.y) do return true // the app stays put behind the editor
		te.pressed = .None
		switch {
		case rect_contains(g.name, ev.x, ev.y):
			te.focus = .Name
		case rect_contains(rect_inset(g.canvas, -TE_DOT_R), ev.x, ev.y):
			te.focus = .Canvas
			te.drag_pt = te_nearest_point(&g, ev.x, ev.y)
			te.active_pt = te.drag_pt
			te.dot_lift[te.drag_pt].target = 1.18
			te_drag_point(&g, ev.x, ev.y)
		case rect_contains(g.remove, ev.x, ev.y):
			te.focus = .Remove
			te.pressed = .Remove
		case rect_contains(g.add, ev.x, ev.y):
			te.focus = .Add
			te.pressed = .Add
		case rect_contains(g.mode, ev.x, ev.y):
			te.focus = .Mode
			for i in 0 ..< 3 {
				if rect_contains(g.mode_seg[i], ev.x, ev.y) do te_set_mode(Theme_Mode(i))
			}
		case rect_contains(g.prev, ev.x, ev.y):
			te.focus = .Presets
			te.preset_page = max(0, te.preset_page - 1)
		case rect_contains(g.next, ev.x, ev.y):
			te.focus = .Presets
			te.preset_page = min(te_preset_pages() - 1, te.preset_page + 1)
		case rect_contains(Rect{g.slider.x - 8, g.slider.y, g.slider.w + 16, g.slider.h}, ev.x, ev.y):
			te.focus = .Intensity
			te.slider_drag = true
			te_slider_set(&g, ev.x)
		case g.delete_r.w > 0 && rect_contains(g.delete_r, ev.x, ev.y):
			te.pressed = .Delete
		case rect_contains(g.cancel, ev.x, ev.y):
			te.pressed = .Cancel
		case rect_contains(g.done, ev.x, ev.y):
			te.pressed = .Done
		case:
			for i in 0 ..< TE_PRESETS_PER_PAGE {
				pi := te.preset_page * TE_PRESETS_PER_PAGE + i
				if pi < len(THEME_PRESET_SEEDS) && rect_contains(g.presets[i], ev.x, ev.y) {
					te.focus = .Presets
					te_apply_preset(pi, false)
				}
			}
		}
		return true

	case .Mouse_Up:
		if te.drag_pt >= 0 {
			te.dot_lift[te.drag_pt].target = 1
			te.drag_pt = -1
		}
		te.slider_drag = false
		// Buttons act on release over the same button.
		if te.pressed != .None {
			p := te.pressed
			te.pressed = .None
			r: Rect
			#partial switch p {
			case .Remove: r = g.remove
			case .Add:    r = g.add
			case .Delete: r = g.delete_r
			case .Cancel: r = g.cancel
			case .Done:   r = g.done
			}
			if rect_contains(r, ev.x, ev.y) do te_activate(app, p)
		}
		return true

	case .Scroll, .Right_Mouse_Down:
		return true
	}
	return true
}

@(private = "file")
te_nearest_point :: proc(g: ^Te_Geom, x, y: f32) -> int {
	te := &g_te
	best, best_d := 0, f32(1e9)
	for i in 0 ..< te.seed.count {
		px := g.canvas.x + te.seed.pts[i][0] * g.canvas.w
		py := g.canvas.y + te.seed.pts[i][1] * g.canvas.h
		d := (px - x) * (px - x) + (py - y) * (py - y)
		if d < best_d {
			best, best_d = i, d
		}
	}
	return best
}

@(private = "file")
te_drag_point :: proc(g: ^Te_Geom, x, y: f32) {
	te := &g_te
	k := te.drag_pt
	if k < 0 || k >= te.seed.count do return
	te.seed.pts[k] = {clamp((x - g.canvas.x) / g.canvas.w, 0, 1), clamp((y - g.canvas.y) / g.canvas.h, 0, 1)}
	te.preset_sel = -1
	te_changed(false)
}

@(private = "file")
te_slider_set :: proc(g: ^Te_Geom, x: f32) {
	g_te.seed.intensity = clamp((x - g.slider.x) / g.slider.w, 0, 1)
	g_te.preset_sel = -1
	te_changed(true) // the thumb sits under the pointer: following it is the feedback
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
te_focus_ring :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, f: Te_Focus) {
	if g_te.focus == f && g_te.focus_visible {
		draw_rect(dl, rect_inset(r, -2), Color{0, 0, 0, 0}, radius + 2, th.focus_ring, 2)
	}
}

@(private = "file")
te_icon_button :: proc(dl: ^Draw_List, r: Rect, th: ^Theme, enabled: bool, f: Te_Focus, minus: bool) {
	te := &g_te
	hov := enabled && rect_contains(r, te.mx, te.my)
	pr := te.pressed == f && hov
	if pr {
		draw_rect(dl, r, th.pressed_fill, r.h * 0.5)
	} else if hov {
		draw_rect(dl, r, th.hover_fill, r.h * 0.5)
	}
	col := enabled ? (hov ? th.text : th.text_secondary) : Color{th.text_muted[0], th.text_muted[1], th.text_muted[2], 0.4}
	cx, cy := r.x + r.w * 0.5, r.y + r.h * 0.5
	if minus {
		draw_rect(dl, Rect{math.round(cx - 5.5), math.round(cy) - 0.75, 11, 1.5}, col, 0.75)
	} else {
		draw_plus_icon(dl, cx, cy, col, 5.0)
	}
	te_focus_ring(dl, r, r.h * 0.5, th, f)
}

// Half-filled circle: "follow the system".
@(private = "file")
te_auto_icon :: proc(dl: ^Draw_List, cx, cy: f32, col: Color) {
	rr: f32 = 6.5
	old := clip_push(dl, Rect{cx - rr - 1, cy - rr - 1, rr + 1, rr * 2 + 2})
	draw_rect(dl, Rect{cx - rr, cy - rr, rr * 2, rr * 2}, col, rr)
	dl.clip = old
	draw_rect(dl, Rect{cx - rr, cy - rr, rr * 2, rr * 2}, Color{0, 0, 0, 0}, rr, col, 1.4)
}

theme_editor_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, width, height, dt: f32, out_ime_rect: ^[4]f32) -> bool {
	te := &g_te
	if !te.open do return false
	te.win_w, te.win_h = width, height
	loc := app.locale
	g := te_geom(width, height, loc, te.editing >= 0)
	anim := spring_step(&te.scale, dt, 0.12)
	for i in 0 ..< te.seed.count {
		anim |= spring_step(&te.dot_x[i], dt, 0.09)
		anim |= spring_step(&te.dot_y[i], dt, 0.09)
		anim |= spring_step(&te.dot_lift[i], dt, 0.12)
	}
	blocked := false
	mx, my := te.mx, te.my

	// Panel: scales in from 0.97 (pointer-opened, occasional), never dims the app behind.
	pr := rect_scale_center(g.panel, te.scale.value)
	draw_surface(dl, pr, 5, 16.0, th, 3)
	// Opaque underlay: glass would let the sidebar's text ghost through the controls.
	draw_rect(dl, rect_inset(pr, 1), opaque_color(th.surfaces[5]), 15.0)
	old := clip_push(dl, pr)
	defer dl.clip = old

	// Name
	draw_ff_text_input(dl, g.name, &te.name, te_tr(loc, .Name_Placeholder), te.focus == .Name, th, out_ime_rect, 10)

	// Canvas: the OKLCH field itself (shader kind 9), hairline on top.
	cv := g.canvas
	draw_push(dl, Quad{
		x = cv.x, y = cv.y, w = cv.w, h = cv.h,
		r = 1, g = 1, b = 1, a = 1,
		corner_radius = 12,
		kind = 9,
		u0 = THEME_CANVAS_L, u1 = THEME_CANVAS_L, v0 = THEME_CANVAS_CMAX, v1 = THEME_CANVAS_CMAX,
	})
	draw_rect(dl, cv, Color{0, 0, 0, 0}, 12, th.border, 1)
	if te.focus == .Canvas && te.focus_visible {
		draw_rect(dl, rect_inset(cv, -2), Color{0, 0, 0, 0}, 14, th.focus_ring, 2)
	}
	// Dots: the accent dot is drawn last so it stays on top.
	dclip := clip_push(dl, rect_inset(cv, -TE_DOT_R * 1.5))
	for n := te.seed.count - 1; n >= 0; n -= 1 {
		i := n
		dx := cv.x + te.dot_x[i].value * cv.w
		dy := cv.y + te.dot_y[i].value * cv.h
		rad := TE_DOT_R * te.dot_lift[i].value
		dr := Rect{dx - rad, dy - rad, rad * 2, rad * 2}
		draw_shadow(dl, dr, rad, 6, 1.5, Color{0, 0, 0, 0.30})
		draw_rect(dl, dr, Color{1, 1, 1, 1}, rad)
		inner := rect_inset(dr, 2.5)
		draw_rect(dl, inner, theme_point_color(te.seed.pts[i]), inner.w * 0.5)
		if i == te.active_pt && te.focus == .Canvas && te.focus_visible {
			draw_rect(dl, rect_inset(dr, -3), Color{0, 0, 0, 0}, rad + 3, Color{1, 1, 1, 0.9}, 1.5)
		}
	}
	dl.clip = dclip
	if rect_contains(cv, mx, my) && te.drag_pt < 0 do diri_os_set_cursor(i32(Cursor_Kind.Pointer))

	// − mode +
	te_icon_button(dl, g.remove, th, te.seed.count > 1, .Remove, true)
	te_icon_button(dl, g.add, th, te.seed.count < THEME_MAX_POINTS, .Add, false)
	tip(g.remove, te_tr(loc, .Remove_Color), "-", 0, blocked)
	tip(g.add, te_tr(loc, .Add_Color), "=", 0, blocked)
	draw_rect(dl, g.mode, th.hover_fill, g.mode.h * 0.5, th.border, 1)
	mode_tips := [3]string{te_tr(loc, .Match_System), tr(loc, .Theme_Light), tr(loc, .Theme_Dark)}
	for i in 0 ..< 3 {
		sr := g.mode_seg[i]
		sel := int(te.seed.mode) == i
		hov := rect_contains(sr, mx, my)
		if sel {
			draw_rect(dl, sr, th.dark ? th.surfaces[3] : th.surfaces[1], sr.h * 0.5, th.border, 0.5)
		} else if hov {
			draw_rect(dl, sr, th.hover_fill, sr.h * 0.5)
		}
		col := sel || hov ? th.text : th.text_muted
		cx, cy := sr.x + sr.w * 0.5, sr.y + sr.h * 0.5
		switch i {
		case 0: te_auto_icon(dl, cx, cy, col)
		case 1: draw_ui_icon(dl, .Sun, cx, cy, 14.0, col)
		case 2: draw_ui_icon(dl, .Moon_01, cx, cy, 14.0, col)
		}
		tip(sr, mode_tips[i], "", 0, blocked)
	}
	te_focus_ring(dl, g.mode, g.mode.h * 0.5, th, .Mode)

	// Presets: derived swatches (sheet colour ring, accent centre) for the visible page.
	dark := th.dark
	key := u32(te.preset_page) << 1 | u32(dark)
	key |= 0x8000
	if te.sw_key != key {
		te.sw_key = key
		for i in 0 ..< TE_PRESETS_PER_PAGE {
			pi := te.preset_page * TE_PRESETS_PER_PAGE + i
			if pi >= len(THEME_PRESET_SEEDS) do break
			pt := theme_derive(theme_preset_seed(pi, .Auto), dark)
			te.sw_bg[i] = opaque_color(pt.surfaces[0])
			te.sw_acc[i] = pt.primary_bg
		}
	}
	pages := te_preset_pages()
	for side in 0 ..< 2 {
		r := side == 0 ? g.prev : g.next
		enabled := side == 0 ? te.preset_page > 0 : te.preset_page < pages - 1
		hov := enabled && rect_contains(r, mx, my)
		if hov do draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		col := enabled ? (hov ? th.text : th.text_secondary) : Color{th.text_muted[0], th.text_muted[1], th.text_muted[2], 0.35}
		draw_ui_icon(dl, side == 0 ? .Arrow_Left : .Arrow_Right, r.x + r.w * 0.5, r.y + r.h * 0.5, 12.5, col)
		if enabled do tip(r, te_tr(loc, side == 0 ? .Previous : .Next), "", 0, blocked)
	}
	for i in 0 ..< TE_PRESETS_PER_PAGE {
		pi := te.preset_page * TE_PRESETS_PER_PAGE + i
		if pi >= len(THEME_PRESET_SEEDS) do break
		r := g.presets[i]
		hov := rect_contains(r, mx, my)
		theme_swatch_paint(dl, r, te.sw_bg[i], te.sw_acc[i], pi == te.preset_sel, hov, th)
		tip(r, THEME_PRESET_SEEDS[pi].name, "", pi, blocked)
	}
	if te.focus == .Presets && te.focus_visible {
		fr := Rect{g.prev.x, g.prev.y - 1, g.next.x + g.next.w - g.prev.x, g.prev.h + 2}
		draw_rect(dl, rect_inset(fr, -2), Color{0, 0, 0, 0}, fr.h * 0.5 + 2, th.focus_ring, 2)
	}

	// Intensity: the stroke up to the thumb is a wave whose amplitude is the value (shader kind 10).
	sl := g.slider
	v := te.seed.intensity
	tx := sl.x + v * sl.w
	cy := sl.y + sl.h * 0.5
	knob_r: f32 = 8
	amp := 0.6 + 4.4 * v
	wave_w := max(0, tx - knob_r - 3 - sl.x)
	if wave_w > 1 {
		hh := amp * 2 + 4
		draw_push(dl, Quad{
			x = sl.x, y = cy - hh * 0.5, w = wave_w, h = hh,
			r = th.primary_bg[0], g = th.primary_bg[1], b = th.primary_bg[2], a = 1,
			border_width = 2,
			kind = 10,
			u0 = amp, u1 = amp, v0 = 15, v1 = 15,
		})
	}
	rest_x := tx + knob_r + 3
	if rest_x < sl.x + sl.w do draw_rect(dl, Rect{rest_x, cy - 1, sl.x + sl.w - rest_x, 2}, th.border_strong, 1)
	kr := Rect{tx - knob_r, cy - knob_r, knob_r * 2, knob_r * 2}
	draw_shadow(dl, kr, knob_r, 4, 1, Color{0, 0, 0, th.dark ? 0.4 : 0.18})
	draw_rect(dl, kr, Color{1, 1, 1, 1}, knob_r, Color{0, 0, 0, 0.12}, 0.5)
	if te.focus == .Intensity && te.focus_visible {
		draw_rect(dl, rect_inset(kr, -3), Color{0, 0, 0, 0}, knob_r + 3, th.focus_ring, 2)
	}
	tip(Rect{sl.x, sl.y, sl.w, sl.h}, te_tr(loc, .Intensity), "", 0, blocked || te.slider_drag)
	if rect_contains(Rect{sl.x - 8, sl.y, sl.w + 16, sl.h}, mx, my) do diri_os_set_cursor(i32(Cursor_Kind.Pointer))

	// Footer
	if g.delete_r.w > 0 {
		hov := rect_contains(g.delete_r, mx, my)
		draw_ff_button(dl, g.delete_r, te_tr(loc, .Delete), .Ghost, th, .Compact, hov, te.pressed == .Delete && hov, te.focus == .Delete && te.focus_visible)
	}
	c_hov := rect_contains(g.cancel, mx, my)
	draw_ff_button(dl, g.cancel, te_tr(loc, .Cancel), .Outline, th, .Compact, c_hov, te.pressed == .Cancel && c_hov, te.focus == .Cancel && te.focus_visible)
	tip(g.cancel, te_tr(loc, .Cancel), "Esc", 0, blocked)
	d_hov := rect_contains(g.done, mx, my)
	draw_ff_button(dl, g.done, te_tr(loc, .Done), .Primary, th, .Compact, d_hov, te.pressed == .Done && d_hov, te.focus == .Done && te.focus_visible)
	tip(g.done, te_tr(loc, .Done), "↩", 0, blocked)

	if rect_contains(g.name, mx, my) do diri_os_set_cursor(i32(Cursor_Kind.IBeam))
	return anim
}

opaque_color :: proc(c: Color) -> Color {
	return Color{c[0], c[1], c[2], 1}
}

// A theme as a swatch: its frame colour with the accent in the middle.
theme_swatch_paint :: proc(dl: ^Draw_List, r: Rect, bg, acc: Color, selected, hovered: bool, th: ^Theme) {
	rad := r.w * 0.5
	if selected {
		draw_rect(dl, rect_inset(r, -3), Color{0, 0, 0, 0}, rad + 3, th.text, 1.5)
	} else if hovered {
		draw_rect(dl, rect_inset(r, -3), Color{0, 0, 0, 0}, rad + 3, th.border_strong, 1.5)
	}
	draw_rect(dl, r, bg, rad, th.border_strong, 1)
	inner := rect_inset(r, r.w * 0.3)
	draw_rect(dl, inner, acc, inner.w * 0.5)
}

// ── Settings › Appearance swatch row ─────────────────────────────────────────
// Built-ins, then custom themes, then "+": right-aligned on the row, vertically on its control.

THEME_SW :: f32(22)
THEME_SW_GAP :: f32(10)
THEME_SW_GROUP_GAP :: f32(10)

Theme_Swatch_Row :: struct {
	rects: [6 + THEME_MAX_CUSTOM + 1]Rect,
	count: int,
	plus:  int, // index of "+", -1 when the theme list is full
}

theme_swatch_row :: proc(sel_r: Rect, custom_count: int) -> Theme_Swatch_Row {
	row: Theme_Swatch_Row
	n := 6 + custom_count
	row.plus = -1
	if custom_count < THEME_MAX_CUSTOM {
		row.plus = n
		n += 1
	}
	row.count = n
	// Built-ins and your own themes read as two groups: a wider gap after the sixth.
	right := sel_r.x + sel_r.w - 4
	cy := sel_r.y + sel_r.h * 0.5
	x := right - f32(n) * THEME_SW - f32(n - 1) * THEME_SW_GAP - (n > 6 ? THEME_SW_GROUP_GAP : 0)
	for i in 0 ..< n {
		if i == 6 do x += THEME_SW_GROUP_GAP
		row.rects[i] = Rect{x, cy - THEME_SW * 0.5, THEME_SW, THEME_SW}
		x += THEME_SW + THEME_SW_GAP
	}
	return row
}

@(private = "file")
Swatch_Cache :: struct {
	rev:  u32,
	dark: bool,
	tint: bool,
	ok:   bool,
	bg:   [6 + THEME_MAX_CUSTOM]Color,
	acc:  [6 + THEME_MAX_CUSTOM]Color,
}

@(private = "file")
g_sw_cache: Swatch_Cache

@(private = "file")
swatch_cache_refresh :: proc(app: ^App_State, dark: bool) {
	c := &g_sw_cache
	if c.ok && c.rev == g_themes.rev && c.dark == dark && c.tint == app.tint_surfaces do return
	c.ok, c.rev, c.dark, c.tint = true, g_themes.rev, dark, app.tint_surfaces
	for p in Theme_Preset {
		bt := theme_build(p, dark, true) // the swatch shows the theme's own colour either way
		c.bg[int(p)] = opaque_color(bt.surfaces[1])
		c.acc[int(p)] = bt.primary_bg
	}
	for i in 0 ..< g_themes.count {
		s := g_themes.items[i].seed
		d := dark
		if s.mode == .Light do d = false
		if s.mode == .Dark do d = true
		dt := theme_derive(s, d)
		c.bg[6 + i] = opaque_color(dt.surfaces[0])
		c.acc[6 + i] = dt.primary_bg
	}
}

theme_swatches_draw :: proc(dl: ^Draw_List, app: ^App_State, sel_r: Rect, th: ^Theme, mx, my: f32, is_top: bool) {
	row := theme_swatch_row(sel_r, g_themes.count)
	swatch_cache_refresh(app, th.dark)
	loc := app.locale
	preset_names := [6]Str_Id{.Preset_Neutral, .Preset_Rose_Pine, .Preset_Catppuccin, .Preset_Tokyo_Night, .Preset_Nord, .Preset_Gruvbox}
	for i in 0 ..< row.count {
		r := row.rects[i]
		hov := is_top && rect_contains(rect_inset(r, -4), mx, my)
		if i == row.plus {
			draw_rect(dl, r, hov ? th.hover_fill : Color{0, 0, 0, 0}, r.w * 0.5, hov ? th.border_strong : th.border, 1)
			draw_plus_icon(dl, r.x + r.w * 0.5, r.y + r.h * 0.5, hov ? th.text : th.text_muted, 4.0)
			tip(rect_inset(r, -4), te_tr(loc, .New_Theme), "", 900, !is_top)
			continue
		}
		selected := false
		label: string
		if i < 6 {
			selected = g_themes.selected < 0 && int(app.theme_preset) == i
			label = tr(loc, preset_names[i])
		} else {
			ci := i - 6
			selected = g_themes.selected == ci
			label = selected ? te_tr(loc, .Edit_Theme) : custom_theme_name(&g_themes.items[ci])
		}
		theme_swatch_paint(dl, r, g_sw_cache.bg[i], g_sw_cache.acc[i], selected, hov, th)
		tip(rect_inset(r, -4), label, "", 800 + i, !is_top)
		if hov do diri_os_set_cursor(i32(Cursor_Kind.Pointer))
	}
}

// Click on the Appearance swatch row. True when it hit something.
theme_swatches_click :: proc(app: ^App_State, sel_r: Rect, x, y: f32) -> bool {
	row := theme_swatch_row(sel_r, g_themes.count)
	for i in 0 ..< row.count {
		if !rect_contains(rect_inset(row.rects[i], -4), x, y) do continue
		switch {
		case i == row.plus:
			te_open_from_settings(app, -1)
		case i < 6:
			themes_select_builtin(app, Theme_Preset(i))
		case g_themes.selected == i - 6:
			te_open_from_settings(app, i - 6)
		case:
			themes_select_custom(app, i - 6)
		}
		return true
	}
	return false
}

@(private = "file")
te_open_from_settings :: proc(app: ^App_State, idx: int) {
	// The editor floats over the app itself, so Settings steps aside while it is open.
	for behavior_is_open(&app.beh, ID_SETTINGS_DIALOG) {
		if _, ok := behavior_dismiss_top(&app.beh); !ok do break
	}
	theme_editor_open(app, idx)
}

@(test)
test_theme_swatch_row_layout :: proc(t: ^testing.T) {
	row := theme_swatch_row(Rect{500, 100, 172, 34}, 2)
	testing.expect_value(t, row.count, 9)
	testing.expect_value(t, row.plus, 8)
	last := row.rects[row.count - 1]
	testing.expect(t, abs(last.x + last.w - 668) < 0.01, "row ends at the control's right edge")
	for i in 1 ..< row.count {
		want := THEME_SW + THEME_SW_GAP + (i == 6 ? THEME_SW_GROUP_GAP : 0)
		testing.expect(t, abs(row.rects[i].x - row.rects[i - 1].x - want) < 0.01)
	}
	full := theme_swatch_row(Rect{500, 100, 172, 34}, THEME_MAX_CUSTOM)
	testing.expect_value(t, full.plus, -1)
}

@(test)
test_theme_editor_keyboard_snaps :: proc(t: ^testing.T) {
	saved_t, saved_e := g_themes, g_te
	defer {
		g_themes = saved_t
		g_te = saved_e
	}
	te := &g_te
	te^ = Theme_Editor{open = true, editing = -1, drag_pt = -1, preset_sel = -1, focus = .Canvas}
	te.seed = seed_default()
	te_changed(true)
	before := te.seed.pts[0]
	te.win_w, te.win_h = 1200, 800
	// Keyboard nudges move the dot with no animation: display == model on the same frame.
	te.seed.pts[0][0] += 0.05
	te_changed(true)
	testing.expect_value(t, te.dot_x[0].value, te.seed.pts[0][0])
	testing.expect(t, te.seed.pts[0] != before)
	testing.expect(t, g_themes.preview_on == false || g_themes.preview == te.seed)
	te_add_point(true)
	testing.expect_value(t, te.seed.count, 2)
	testing.expect_value(t, te.dot_lift[1].value, f32(1))
	te_remove_point()
	testing.expect_value(t, te.seed.count, 1)
	// Focus order skips controls that cannot act.
	te.focus = .Canvas
	te_focus_step(1)
	testing.expect_value(t, te.focus, Te_Focus.Add) // Remove is disabled with one dot
	te_apply_preset(7, true)
	testing.expect_value(t, te.preset_page, 1)
	testing.expect_value(t, te.preset_sel, 7)
}
