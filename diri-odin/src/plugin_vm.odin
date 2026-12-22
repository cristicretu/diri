package diri

// ═════════════════════════════════════════════════════════════════════════════
// DUAL MICRO-VM RUNTIME & NATIVE 120HZ GPU UI BRIDGE
//
// Hosts both QuickJS-NG (.js) and wasm3 (.wasm) plugins on ONE flat Odin ABI:
//   - Hard 32 MiB memory limit + 512 KiB stack limit.
//   - Hard 4 ms per-frame render deadline (QuickJS interrupt / wasm3 gas metering).
//   - Zero JSON serialization on draw.* and ui.* hot paths: pushes directly into
//     Diri's cross-platform GPU Draw_List (Metal / GLES 3 / D3D11).
//   - Opinionated Fluid Functionalism UI components + curated theme & series[8]
//     palette so plugins stay visually in line with Diri.
// ═════════════════════════════════════════════════════════════════════════════

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

PLUGIN_MEM_LIMIT_BYTES   :: 32 * 1024 * 1024
PLUGIN_STACK_LIMIT_BYTES :: 512 * 1024
PLUGIN_RENDER_BUDGET_MS  :: u32(4)
PLUGIN_INIT_BUDGET_MS    :: u32(300)
PLUGIN_EVENT_BUDGET_MS   :: u32(250)
PLUGIN_WASM_RENDER_GAS   :: u64(2_000_000 * 10_000) // ~2M gas units per frame
PLUGIN_WASM_INIT_GAS     :: u64(10_000_000 * 10_000)
PLUGIN_MAX_INPUTS        :: 8
PLUGIN_MAX_CLIPS         :: 16
PLUGIN_SEND_RATE_MAX     :: 3
PLUGIN_SEND_RATE_WIN_S   :: i64(60)

Diri_Qjs_Vm  :: struct {}
Diri_Wasm_Vm :: struct {}

Plugin_Ui_Op :: enum i32 {
	Rect         = 1,
	Line         = 2,
	Curve        = 3,
	Text         = 4,
	Text_Measure = 5,
	Clip_Push    = 6,
	Clip_Pop     = 7,
	Button       = 8,
	Tab          = 9,
	Row          = 10,
	Pill         = 11,
	Divider      = 12,
	Input        = 13,
	Checkbox     = 14,
	Metric       = 15,
	Surface      = 16,
	Icon         = 17,
	Theme_Color  = 18,
	Set_Cursor   = 19,
	Scroll_Info  = 20,
	Input_Clear  = 21,
}

Plugin_Ui_Args :: struct {
	f:       [10]f32,
	c0:      u32,
	c1:      u32,
	s0:      cstring,
	s0_len:  i32,
	s1:      cstring,
	s1_len:  i32,
	s2:      cstring,
	s2_len:  i32,
	out_f0:  f32,
	out_buf: [^]u8,
	out_cap: i32,
	out_len: i32,
}

Plugin_Ui_Fn :: #type proc "c" (user_data: rawptr, op: i32, args: ^Plugin_Ui_Args) -> i32
Plugin_Host_Fn :: #type proc "c" (
	user_data: rawptr,
	op_name: cstring, op_len: i32,
	arg_json: cstring, arg_len: i32,
	out_buf: [^]u8, out_cap: i32, out_len: ^i32,
) -> i32

foreign import plugin_vm_lib { PLATFORM_LIB }

@(default_calling_convention = "c")
foreign plugin_vm_lib {
	diri_qjs_new      :: proc(mem_limit, stack_limit: c.size_t, ui_fn: Plugin_Ui_Fn, host_fn: Plugin_Host_Fn, user_data: rawptr) -> ^Diri_Qjs_Vm ---
	diri_qjs_free     :: proc(vm: ^Diri_Qjs_Vm) ---
	diri_qjs_load     :: proc(vm: ^Diri_Qjs_Vm, code: cstring, code_len: c.size_t, filename: cstring, budget_ms: u32, err_buf: [^]u8, err_cap: i32) -> i32 ---
	diri_qjs_call     :: proc(vm: ^Diri_Qjs_Vm, fn_name: cstring, arg_json: cstring, arg_len: i32, budget_ms: u32, out_buf: [^]u8, out_cap: i32, out_len: ^i32, err_buf: [^]u8, err_cap: i32) -> i32 ---
	diri_qjs_mem_used :: proc(vm: ^Diri_Qjs_Vm) -> c.size_t ---

	diri_wasm_new      :: proc(mem_limit: u64, ui_fn: Plugin_Ui_Fn, host_fn: Plugin_Host_Fn, user_data: rawptr) -> ^Diri_Wasm_Vm ---
	diri_wasm_free     :: proc(vm: ^Diri_Wasm_Vm) ---
	diri_wasm_load     :: proc(vm: ^Diri_Wasm_Vm, wasm_bytes: [^]u8, wasm_len: c.size_t, gas_limit: u64, err_buf: [^]u8, err_cap: i32) -> i32 ---
	diri_wasm_call_ii  :: proc(vm: ^Diri_Wasm_Vm, fn_name: cstring, gas_budget: u64, arg0, arg1: i32, out_ret: ^i32, err_buf: [^]u8, err_cap: i32) -> i32 ---
	diri_wasm_call_v   :: proc(vm: ^Diri_Wasm_Vm, fn_name: cstring, gas_budget: u64, out_ret: ^i32, err_buf: [^]u8, err_cap: i32) -> i32 ---
	diri_wasm_mem_used :: proc(vm: ^Diri_Wasm_Vm) -> u64 ---
}

Plugin_Input_Slot :: struct {
	used:      bool,
	id_buf:    [48]u8,
	id_len:    int,
	field:     Text_Field,
	rect:      Rect,
	submitted: bool,
	changed:   bool,
}

Plugin_Render_Ctx :: struct {
	dl:           ^Draw_List,
	th:           ^Theme,
	vp:           Rect,
	mx, my:       f32,
	clicked:      bool,
	click_x:      f32,
	click_y:      f32,
	interactive:  bool,
	cursor:       Cursor_Kind,
	clip_stack:   [PLUGIN_MAX_CLIPS]Rect,
	clip_depth:   int,
	quad_budget:  int, // safety cap so a plugin cannot exhaust Draw_List
	quads_pushed: int,
}

Plugin_Instance :: struct {
	manifest:         Plugin_Manifest,
	entry:            Plugin_Lock_Entry,
	qjs:              ^Diri_Qjs_Vm,
	wasm:             ^Diri_Wasm_Vm,
	loaded:           bool,
	faulted:          bool,
	fault_msg:        string,
	in_user_gesture:  bool,
	send_times:       [PLUGIN_SEND_RATE_MAX]i64,
	send_idx:         int,
	url_times:        [PLUGIN_SEND_RATE_MAX]i64,
	url_idx:          int,
	scroll:           Scroll_Area,
	scroll_vp:        Rect,
	inputs:           ^[PLUGIN_MAX_INPUTS]Plugin_Input_Slot, // lazy-allocated so Plugin_Instance stays < 1 KB
	focused_input:    int,
	last_render_us:   f64,
	render_frames:    u64,
	side_context:     string,
	rctx:             ^Plugin_Render_Ctx, // non-nil only during active render()
	app:              ^App_State,         // host app pointer for nav/threads/events
	test_cwd:         string,             // optional cwd override for isolated unit tests
	owner_cwd_buf:    [256]u8,            // owning tab / project cwd (split-aware)
	owner_cwd_len:    int,
	pending_click:    bool,
	click_x:          f32,
	click_y:          f32,
	last_vp:          Rect,
	last_cursor:      Cursor_Kind,
}

// ── Color Packing & Curated Anti-Slop Theme Palette ──────────────────────────

plugin_pack_rgba :: proc(col: Color) -> u32 {
	r := u32(clamp(col[0], 0, 1) * 255.0 + 0.5)
	g := u32(clamp(col[1], 0, 1) * 255.0 + 0.5)
	b := u32(clamp(col[2], 0, 1) * 255.0 + 0.5)
	a := u32(clamp(col[3], 0, 1) * 255.0 + 0.5)
	return (r << 24) | (g << 16) | (b << 8) | a
}

plugin_unpack_rgba :: proc(packed: u32) -> Color {
	return Color{
		f32((packed >> 24) & 0xFF) / 255.0,
		f32((packed >> 16) & 0xFF) / 255.0,
		f32((packed >> 8) & 0xFF) / 255.0,
		f32(packed & 0xFF) / 255.0,
	}
}

plugin_theme_token_color :: proc(th: ^Theme, tok: i32) -> Color {
	if th == nil do return Color{1, 1, 1, 1}
	switch tok {
	case 0:  return th.surfaces[1] // inset workspace sheet surface (matches Chat & Note)
	case 1:  return th.surfaces[2]
	case 2:  return th.surfaces[3]
	case 3:  return th.border
	case 4:  return th.border_strong
	case 5:  return th.text
	case 6:  return th.text_secondary
	case 7:  return th.text_muted
	case 8:  return th.focus_ring
	case 9:  return th.status_ready
	case 10: return th.status_waiting
	case 11: return th.dark ? Color{0.93, 0.42, 0.40, 1.0} : Color{0.78, 0.22, 0.22, 1.0}
	case 12: return th.hover_fill
	case 13: return th.active_fill
	case 14: return th.primary_bg
	case 15: return th.primary_fg
	// Curated 8-color graph/lane series calibrated for Light & Dark readability (matches visual_render)
	case 16: return th.dark ? Color{0.44, 0.68, 0.96, 1.0} : Color{0.15, 0.44, 0.80, 1.0}
	case 17: return th.dark ? Color{0.42, 0.80, 0.58, 1.0} : Color{0.14, 0.56, 0.34, 1.0}
	case 18: return th.dark ? Color{0.92, 0.68, 0.36, 1.0} : Color{0.76, 0.46, 0.10, 1.0}
	case 19: return th.dark ? Color{0.82, 0.54, 0.90, 1.0} : Color{0.56, 0.26, 0.68, 1.0}
	case 20: return th.dark ? Color{0.92, 0.48, 0.50, 1.0} : Color{0.76, 0.24, 0.28, 1.0}
	case 21: return th.dark ? Color{0.38, 0.78, 0.82, 1.0} : Color{0.10, 0.52, 0.58, 1.0}
	case 22: return th.dark ? Color{0.86, 0.78, 0.40, 1.0} : Color{0.62, 0.52, 0.10, 1.0}
	case 23: return th.dark ? Color{0.68, 0.72, 0.78, 1.0} : Color{0.40, 0.44, 0.50, 1.0}
	}
	return th.text
}

@(private = "file")
cstr_slice :: proc(p: cstring, n: i32) -> string {
	if p == nil || n <= 0 do return ""
	return string(([^]u8)(p)[:int(n)])
}

@(private = "file")
plugin_find_or_alloc_input :: proc(inst: ^Plugin_Instance, id: string) -> int {
	if inst.inputs == nil {
		inst.inputs = new([PLUGIN_MAX_INPUTS]Plugin_Input_Slot)
	}
	for i in 0 ..< PLUGIN_MAX_INPUTS {
		if inst.inputs[i].used && string(inst.inputs[i].id_buf[:inst.inputs[i].id_len]) == id {
			return i
		}
	}
	for i in 0 ..< PLUGIN_MAX_INPUTS {
		if !inst.inputs[i].used {
			inst.inputs[i] = Plugin_Input_Slot{used = true}
			n := min(len(id), len(inst.inputs[i].id_buf))
			copy(inst.inputs[i].id_buf[:n], id[:n])
			inst.inputs[i].id_len = n
			return i
		}
	}
	return -1
}

// ── Native 120Hz GPU UI Callback (called from QuickJS-NG and wasm3) ──────────

plugin_ui_callback :: proc "c" (user_data: rawptr, op_i: i32, a: ^Plugin_Ui_Args) -> i32 {
	context = runtime.default_context()
	inst := (^Plugin_Instance)(user_data)
	if inst == nil || a == nil do return -1
	rc := inst.rctx
	op := Plugin_Ui_Op(op_i)

	if op == .Theme_Color {
		th := rc != nil ? rc.th : nil
		return i32(plugin_pack_rgba(plugin_theme_token_color(th, i32(a.f[0]))))
	}

	if rc == nil || rc.dl == nil || rc.th == nil do return 0
	if rc.quads_pushed >= rc.quad_budget && op != .Clip_Pop && op != .Text_Measure && op != .Scroll_Info {
		return 0
	}

	dl := rc.dl
	th := rc.th
	ox := rc.vp.x
	oy := rc.vp.y

	switch op {
	case .Rect:
		r := Rect{ox + a.f[0], oy + a.f[1], max(0, a.f[2]), max(0, a.f[3])}
		fill := plugin_unpack_rgba(a.c0)
		bdr := plugin_unpack_rgba(a.c1)
		draw_rect(dl, r, fill, a.f[4], bdr, a.f[5])
		rc.quads_pushed += 1

	case .Line:
		p0 := [2]f32{ox + a.f[0], oy + a.f[1]}
		p1 := [2]f32{ox + a.f[2], oy + a.f[3]}
		w := clamp(a.f[4], 0.5, 16.0)
		col := a.c0 != 0 ? plugin_unpack_rgba(a.c0) : th.border_strong
		draw_line_piece(dl, p0, p1, w, 1.0, 0, 0, 0, col)
		rc.quads_pushed += 1

	case .Curve:
		// Cubic Bezier tessellated into smooth anti-aliased Quad kind-22 segments.
		p0 := [2]f32{ox + a.f[0], oy + a.f[1]}
		c0 := [2]f32{ox + a.f[2], oy + a.f[3]}
		c1 := [2]f32{ox + a.f[4], oy + a.f[5]}
		p1 := [2]f32{ox + a.f[6], oy + a.f[7]}
		w := clamp(a.f[8], 0.5, 12.0)
		col := a.c0 != 0 ? plugin_unpack_rgba(a.c0) : th.border_strong
		SEGS :: 12
		prev := p0
		for s in 1 ..= SEGS {
			t := f32(s) / f32(SEGS)
			u := 1.0 - t
			uu := u * u
			tt := t * t
			pt := [2]f32{
				uu * u * p0.x + 3 * uu * t * c0.x + 3 * u * tt * c1.x + tt * t * p1.x,
				uu * u * p0.y + 3 * uu * t * c0.y + 3 * u * tt * c1.y + tt * t * p1.y,
			}
			draw_line_piece(dl, prev, pt, w, 1.0, 0, 0, 0, col)
			prev = pt
		}
		rc.quads_pushed += SEGS

	case .Text:
		txt := cstr_slice(a.s0, a.s0_len)
		if len(txt) == 0 do return 0
		x := ox + a.f[0]
		y := oy + a.f[1]
		max_w := a.f[2] > 0 ? a.f[2] : max(0, rc.vp.w - a.f[0])
		pt := clamp(a.f[3], 9.0, 32.0)
		col := a.c0 != 0 ? plugin_unpack_rgba(a.c0) : th.text
		style := Font_Style.Regular
		switch i32(a.f[4]) {
		case 1: style = .Medium
		case 2: style = .Semibold
		case 3: style = .Mono
		case 4: style = .Tabular
		}
		box := Rect{x, y, max_w, pt * 1.45}
		if i32(a.f[5]) == 1 {
			draw_text_center(dl, txt, box, pt, col, style)
		} else if i32(a.f[5]) == 2 {
			draw_text_right(dl, txt, box, 0, pt, col, style)
		} else {
			draw_text_ellipsized(dl, txt, x, box, max_w, pt, col, style)
		}
		rc.quads_pushed += min(len(txt), 64)

	case .Text_Measure:
		txt := cstr_slice(a.s0, a.s0_len)
		pt := clamp(a.f[0], 9.0, 32.0)
		style := Font_Style.Regular
		switch i32(a.f[1]) {
		case 1: style = .Medium
		case 2: style = .Semibold
		case 3: style = .Mono
		case 4: style = .Tabular
		}
		a.out_f0 = measure_text(txt, pt, style)

	case .Clip_Push:
		if rc.clip_depth < PLUGIN_MAX_CLIPS {
			cr := Rect{ox + a.f[0], oy + a.f[1], max(0, a.f[2]), max(0, a.f[3])}
			rc.clip_stack[rc.clip_depth] = clip_push(dl, cr)
			rc.clip_depth += 1
		}

	case .Clip_Pop:
		if rc.clip_depth > 0 {
			rc.clip_depth -= 1
			dl.clip = rc.clip_stack[rc.clip_depth]
		}

	case .Button:
		label := cstr_slice(a.s1, a.s1_len)
		r := Rect{ox + a.f[0], oy + a.f[1], max(24, a.f[2]), max(22, a.f[3])}
		disabled := a.f[5] > 0.5
		hov := !disabled && rc.interactive && rect_contains(r, rc.mx, rc.my)
		if hov do rc.cursor = .Pointer
		v := Button_Variant.Secondary
		switch i32(a.f[4]) {
		case 0: v = .Primary
		case 1: v = .Secondary
		case 2: v = .Outline
		case 3: v = .Ghost
		}
		draw_ff_button(dl, r, label, v, th, .Default, hov, false, false)
		rc.quads_pushed += 8
		if !disabled && rc.clicked && rect_contains(r, rc.click_x, rc.click_y) {
			return 1
		}

	case .Tab:
		label := cstr_slice(a.s1, a.s1_len)
		r := Rect{ox + a.f[0], oy + a.f[1], max(32, a.f[2]), max(22, a.f[3])}
		active := a.f[4] > 0.5
		hov := rc.interactive && rect_contains(r, rc.mx, rc.my)
		if hov do rc.cursor = .Pointer
		if active {
			draw_rect(dl, r, th.active_fill, r.h * 0.5)
		} else if hov {
			draw_rect(dl, r, th.hover_fill, r.h * 0.5)
		}
		// Strictly .Regular weight on selected tab (Fluid Functionalism rule)
		draw_text_center(dl, label, r, 12.5, active ? th.text : th.text_secondary, .Regular)
		rc.quads_pushed += 8
		if rc.clicked && rect_contains(r, rc.click_x, rc.click_y) {
			return 1
		}

	case .Row:
		r := Rect{ox + a.f[0], oy + a.f[1], max(0, a.f[2]), max(20, a.f[3])}
		sel := a.f[4] > 0.5
		hov := rc.interactive && rect_contains(r, rc.mx, rc.my)
		if hov do rc.cursor = .Pointer
		if sel {
			draw_rect(dl, r, th.active_fill, 8.0)
		} else if hov {
			draw_rect(dl, r, th.hover_fill, 8.0)
		}
		rc.quads_pushed += 1
		res: i32 = 0
		if hov do res |= 2
		if rc.clicked && rect_contains(r, rc.click_x, rc.click_y) do res |= 1
		return res

	case .Pill:
		label := cstr_slice(a.s0, a.s0_len)
		h := clamp(a.f[2], 16.0, 26.0)
		tw := measure_text(label, 11.0, .Regular)
		w := tw + 14.0
		r := Rect{ox + a.f[0], oy + a.f[1], w, h}
		tone := i32(a.f[3])
		fg := th.text_secondary
		fill := th.hover_fill
		switch tone {
		case 1: // accent/info
			fg = plugin_theme_token_color(th, 16)
			fill = Color{fg[0], fg[1], fg[2], th.dark ? 0.16 : 0.11}
		case 2: // good
			fg = plugin_theme_token_color(th, 9)
			fill = Color{fg[0], fg[1], fg[2], th.dark ? 0.16 : 0.11}
		case 3: // warn
			fg = plugin_theme_token_color(th, 10)
			fill = Color{fg[0], fg[1], fg[2], th.dark ? 0.16 : 0.11}
		case 4: // bad
			fg = plugin_theme_token_color(th, 11)
			fill = Color{fg[0], fg[1], fg[2], th.dark ? 0.16 : 0.11}
		}
		draw_rect(dl, r, fill, h * 0.5)
		draw_text_center(dl, label, r, 11.0, fg, .Regular)
		a.out_f0 = w
		rc.quads_pushed += 8

	case .Divider:
		draw_rect(dl, Rect{ox + a.f[0], oy + a.f[1], max(0, a.f[2]), 1.0}, th.border)
		rc.quads_pushed += 1

	case .Input:
		id := cstr_slice(a.s0, a.s0_len)
		ph := cstr_slice(a.s1, a.s1_len)
		r := Rect{ox + a.f[0], oy + a.f[1], max(60, a.f[2]), max(28, a.f[3])}
		slot_i := plugin_find_or_alloc_input(inst, id)
		if slot_i < 0 do return 0
		slot := &inst.inputs[slot_i]
		slot.rect = r
		hov := rc.interactive && rect_contains(r, rc.mx, rc.my)
		if hov do rc.cursor = .IBeam
		if rc.clicked && rect_contains(r, rc.click_x, rc.click_y) {
			inst.focused_input = slot_i
		}
		focused := inst.focused_input == slot_i
		draw_rect(dl, r, th.surfaces[1], 8.0, focused ? th.focus_ring : th.border, focused ? 1.5 : 1.0)
		val_s := field_str(&slot.field)
		inner := Rect{r.x + 10, r.y, max(0, r.w - 20), r.h}
		if len(val_s) > 0 {
			draw_text_ellipsized(dl, val_s, inner.x, inner, inner.w, 13.0, th.text, .Regular)
			if focused {
				cx := inner.x + min(inner.w - 2, measure_text(val_s[:min(slot.field.cursor, len(val_s))], 13.0, .Regular))
				draw_rect(dl, Rect{cx, r.y + 7, 1.5, r.h - 14}, th.text)
			}
		} else {
			draw_text_ellipsized(dl, ph, inner.x, inner, inner.w, 13.0, th.text_muted, .Regular)
			if focused {
				draw_rect(dl, Rect{inner.x, r.y + 7, 1.5, r.h - 14}, th.text)
			}
		}
		if a.out_buf != nil && a.out_cap > 0 {
			n := min(len(val_s), int(a.out_cap) - 1)
			if n > 0 do copy(a.out_buf[:n], val_s[:n])
			a.out_buf[n] = 0
			a.out_len = i32(n)
		}
		res: i32 = 0
		if slot.submitted { res |= 1; slot.submitted = false }
		if slot.changed { res |= 2; slot.changed = false }
		rc.quads_pushed += 12
		return res

	case .Checkbox:
		label := cstr_slice(a.s1, a.s1_len)
		checked := a.f[2] > 0.5
		box := Rect{ox + a.f[0], oy + a.f[1], 16, 16}
		lw := len(label) > 0 ? measure_text(label, 13.0, .Regular) + 8 : 0
		hit := Rect{box.x - 2, box.y - 4, box.w + lw + 4, 24}
		hov := rc.interactive && rect_contains(hit, rc.mx, rc.my)
		if hov do rc.cursor = .Pointer
		if checked {
			draw_rect(dl, box, th.primary_bg, 4.5)
			// crisp checkmark
			draw_line_piece(dl, {box.x + 4, box.y + 8.5}, {box.x + 6.8, box.y + 11.2}, 1.6, 1, 0, 0, 0, th.primary_fg)
			draw_line_piece(dl, {box.x + 6.8, box.y + 11.2}, {box.x + 12.2, box.y + 5.2}, 1.6, 1, 0, 0, 0, th.primary_fg)
		} else {
			draw_rect(dl, box, hov ? th.hover_fill : Color{0, 0, 0, 0}, 4.5, hov ? th.border_strong : th.border, 1.2)
		}
		if len(label) > 0 {
			draw_text_ellipsized(dl, label, box.x + 24, Rect{box.x + 24, box.y - 2, max(0, rc.vp.w - a.f[0] - 28), 20}, max(0, rc.vp.w - a.f[0] - 28), 13.0, checked ? th.text_muted : th.text, .Regular)
		}
		rc.quads_pushed += 8
		if rc.clicked && rect_contains(hit, rc.click_x, rc.click_y) do return 1

	case .Metric:
		label := cstr_slice(a.s0, a.s0_len)
		val := cstr_slice(a.s1, a.s1_len)
		delta := cstr_slice(a.s2, a.s2_len)
		r := Rect{ox + a.f[0], oy + a.f[1], max(80, a.f[2]), max(46, a.f[3])}
		draw_rect(dl, r, th.surfaces[1], 10.0, th.border, 1.0)
		draw_text_ellipsized(dl, label, r.x + 12, Rect{r.x + 12, r.y + 8, r.w - 24, 16}, r.w - 24, 11.5, th.text_muted, .Regular)
		draw_text_ellipsized(dl, val, r.x + 12, Rect{r.x + 12, r.y + 24, r.w - 24, 24}, r.w - 24, 18.0, th.text, .Tabular)
		if len(delta) > 0 {
			dc := th.text_secondary
			if i32(a.f[4]) == 2 do dc = plugin_theme_token_color(th, 9)
			else if i32(a.f[4]) == 4 do dc = plugin_theme_token_color(th, 11)
			draw_text_right(dl, delta, Rect{r.x + 12, r.y + 27, r.w - 24, 18}, 0, 11.5, dc, .Tabular)
		}
		rc.quads_pushed += 16

	case .Surface:
		r := Rect{ox + a.f[0], oy + a.f[1], max(0, a.f[2]), max(0, a.f[3])}
		lvl := clamp(int(a.f[4]), 0, 5)
		rad := clamp(a.f[5], 0, 16)
		draw_rect(dl, r, th.surfaces[lvl], rad, th.border, 1.0)
		rc.quads_pushed += 1

	case .Icon:
		x := ox + a.f[0]
		y := oy + a.f[1]
		sz := clamp(a.f[2], 10.0, 24.0)
		col := a.c0 != 0 ? plugin_unpack_rgba(a.c0) : th.text_muted
		draw_ui_icon(dl, UI_Icon(i32(a.f[3])), x, y, sz, col)
		rc.quads_pushed += 1

	case .Set_Cursor:
		c_id := i32(a.f[0])
		if c_id >= 0 && c_id <= 4 do rc.cursor = Cursor_Kind(c_id)

	case .Scroll_Info:
		inst.scroll_vp = Rect{ox + a.f[0], oy + a.f[1], max(0, a.f[2]), max(0, a.f[3])}
		inst.scroll.content_h = max(0, a.f[4])
		max_off := max(f32(0), inst.scroll.content_h - inst.scroll_vp.h)
		inst.scroll.offset = clamp(inst.scroll.offset, 0, max_off)
		a.out_f0 = inst.scroll.offset

	case .Input_Clear:
		if inst.inputs != nil {
			id := cstr_slice(a.s0, a.s0_len)
			for i in 0 ..< PLUGIN_MAX_INPUTS {
				if inst.inputs[i].used && string(inst.inputs[i].id_buf[:inst.inputs[i].id_len]) == id {
					field_clear(&inst.inputs[i].field)
					break
				}
			}
		}

	case .Theme_Color:
	}
	return 0
}

// ── Plugin Lifecycle: Load (with Integrity Check), Render, Destroy ───────────

plugin_instance_destroy :: proc(inst: ^Plugin_Instance) {
	if inst.qjs != nil {
		diri_qjs_free(inst.qjs)
		inst.qjs = nil
	}
	if inst.wasm != nil {
		diri_wasm_free(inst.wasm)
		inst.wasm = nil
	}
	if inst.inputs != nil {
		free(inst.inputs)
		inst.inputs = nil
	}
	delete(inst.fault_msg)
	delete(inst.side_context)
	plugin_manifest_destroy(&inst.manifest)
	plugin_lock_entry_destroy(&inst.entry)
	inst^ = {}
	inst.focused_input = -1
}

plugin_instance_load :: proc(inst: ^Plugin_Instance, entry: ^Plugin_Lock_Entry, app: ^App_State = nil) -> (ok: bool, err: string) {
	plugin_instance_destroy(inst)
	inst.focused_input = -1
	inst.app = app
	inst.entry = clone_lock_entry(entry)

	if !entry.approved {
		inst.faulted = true
		inst.fault_msg = strings.clone("Plugin is pending approval")
		return false, inst.fault_msg
	}
	// Single-pass TOCTOU-free verification: hashes tree and returns exact hashed bytes in memory!
	_, code, m, vok, verr := plugin_hash_and_load_verified(entry.install_dir, entry.tree_sha256, context.temp_allocator)
	if !vok {
		inst.faulted = true
		inst.fault_msg = strings.clone(verr)
		return false, inst.fault_msg
	}
	inst.manifest = m

	// Ensure manifest permissions are a subset of what the user actually approved!
	for req in inst.manifest.perms.raw {
		found := false
		for ap in entry.approved_perms do if ap == req { found = true; break }
		if !found {
			inst.faulted = true
			inst.fault_msg = fmt.aprintf("Permission '%s' was not approved; re-approval required", req)
			return false, inst.fault_msg
		}
	}

	err_buf: [512]u8
	switch inst.manifest.runtime {
	case .QuickJS:
		inst.qjs = diri_qjs_new(PLUGIN_MEM_LIMIT_BYTES, PLUGIN_STACK_LIMIT_BYTES, plugin_ui_callback, plugin_host_callback, inst)
		if inst.qjs == nil {
			inst.faulted = true
			inst.fault_msg = strings.clone("Failed to initialize QuickJS sandbox")
			return false, inst.fault_msg
		}
		rc := diri_qjs_load(inst.qjs, cstring(raw_data(code)), c.size_t(len(code)), strings.clone_to_cstring(inst.manifest.entry, context.temp_allocator), PLUGIN_INIT_BUDGET_MS, raw_data(err_buf[:]), i32(len(err_buf)))
		if rc != 0 {
			inst.faulted = true
			inst.fault_msg = strings.clone(plugin_redact_secrets(string(cstring(raw_data(err_buf[:])))))
			return false, inst.fault_msg
		}
		out_len: i32
		rc2 := diri_qjs_call(inst.qjs, "init", "{}", 2, PLUGIN_INIT_BUDGET_MS, nil, 0, &out_len, raw_data(err_buf[:]), i32(len(err_buf)))
		if rc2 < 0 {
			inst.faulted = true
			inst.fault_msg = strings.clone(plugin_redact_secrets(string(cstring(raw_data(err_buf[:])))))
			return false, inst.fault_msg
		}

	case .Wasm:
		// Statically validate exact in-memory WASM bytes BEFORE feeding them to wasm3 (zero TOCTOU!)
		audit: Plugin_Audit_Report
		defer plugin_audit_report_destroy(&audit)
		plugin_audit_scan_wasm(&audit, inst.manifest.entry, code)
		if audit.level == .Blocked {
			inst.faulted = true
			msg := len(audit.findings) > 0 ? audit.findings[0].message : "WASM blocked by static check"
			inst.fault_msg = strings.clone(msg)
			return false, inst.fault_msg
		}
		inst.wasm = diri_wasm_new(PLUGIN_MEM_LIMIT_BYTES, plugin_ui_callback, plugin_host_callback, inst)
		if inst.wasm == nil {
			inst.faulted = true
			inst.fault_msg = strings.clone("Failed to initialize WASM sandbox")
			return false, inst.fault_msg
		}
		rc := diri_wasm_load(inst.wasm, raw_data(code), c.size_t(len(code)), PLUGIN_WASM_INIT_GAS, raw_data(err_buf[:]), i32(len(err_buf)))
		if rc != 0 {
			inst.faulted = true
			inst.fault_msg = strings.clone(plugin_redact_secrets(string(cstring(raw_data(err_buf[:])))))
			return false, inst.fault_msg
		}
		ret_v: i32
		rc2 := diri_wasm_call_v(inst.wasm, "init", PLUGIN_WASM_INIT_GAS, &ret_v, raw_data(err_buf[:]), i32(len(err_buf)))
		if rc2 < 0 {
			inst.faulted = true
			inst.fault_msg = strings.clone(plugin_redact_secrets(string(cstring(raw_data(err_buf[:])))))
			return false, inst.fault_msg
		}
	}

	inst.loaded = true
	return true, ""
}

plugin_instance_render :: proc(
	inst: ^Plugin_Instance,
	dl: ^Draw_List,
	vp: Rect,
	th: ^Theme,
	mx, my: f32,
	clicked: bool,
	click_x, click_y: f32,
	interactive: bool,
) -> (cursor: Cursor_Kind) {
	if inst.faulted {
		draw_rect(dl, Rect{vp.x + 24, vp.y + 24, max(0, vp.w - 48), 76}, th.surfaces[1], 10.0, th.border, 1.0)
		draw_text_ellipsized(dl, fmt.tprintf("%s stopped", inst.manifest.name), vp.x + 40, Rect{vp.x + 40, vp.y + 36, max(0, vp.w - 80), 20}, max(0, vp.w - 80), 13.5, th.text, .Medium)
		draw_text_ellipsized(dl, inst.fault_msg, vp.x + 40, Rect{vp.x + 40, vp.y + 60, max(0, vp.w - 80), 20}, max(0, vp.w - 80), 12.5, th.text_secondary, .Regular)
		return .Arrow
	}
	if !inst.loaded do return .Arrow

	t0 := time.tick_now()
	rc := Plugin_Render_Ctx{
		dl          = dl,
		th          = th,
		vp          = vp,
		mx          = mx,
		my          = my,
		clicked     = clicked,
		click_x     = click_x,
		click_y     = click_y,
		interactive = interactive,
		cursor      = .Arrow,
		quad_budget = 6000,
	}
	inst.rctx = &rc
	inst.in_user_gesture = clicked
	defer {
		for rc.clip_depth > 0 {
			rc.clip_depth -= 1
			dl.clip = rc.clip_stack[rc.clip_depth]
		}
		inst.rctx = nil
		inst.in_user_gesture = false
	}

	old_clip := clip_push(dl, vp)
	defer dl.clip = old_clip

	err_buf: [512]u8
	switch inst.manifest.runtime {
	case .QuickJS:
		if inst.qjs == nil do return .Arrow
		arg := fmt.tprintf(`{{"w":%.1f,"h":%.1f,"mx":%.1f,"my":%.1f,"dark":%v,"clicked":%v}}`, vp.w, vp.h, mx - vp.x, my - vp.y, th.dark, clicked)
		out_len: i32
		budget := clicked ? PLUGIN_EVENT_BUDGET_MS : PLUGIN_RENDER_BUDGET_MS
		res := diri_qjs_call(inst.qjs, "render", cstring(raw_data(arg)), i32(len(arg)), budget, nil, 0, &out_len, raw_data(err_buf[:]), i32(len(err_buf)))
		if res < 0 {
			inst.faulted = true
			inst.fault_msg = strings.clone(plugin_redact_secrets(string(cstring(raw_data(err_buf[:])))))
		}
	case .Wasm:
		if inst.wasm == nil do return .Arrow
		ret_v: i32
		res := diri_wasm_call_ii(inst.wasm, "render", PLUGIN_WASM_RENDER_GAS, i32(vp.w), i32(vp.h), &ret_v, raw_data(err_buf[:]), i32(len(err_buf)))
		if res < 0 {
			inst.faulted = true
			inst.fault_msg = strings.clone(plugin_redact_secrets(string(cstring(raw_data(err_buf[:])))))
		}
	}

	inst.last_render_us = f64(time.duration_microseconds(time.tick_since(t0)))
	inst.render_frames += 1
	return rc.cursor
}

plugin_instance_side_context :: proc(inst: ^Plugin_Instance, allocator := context.temp_allocator) -> string {
	if inst == nil || !inst.loaded || inst.faulted do return ""
	if inst.manifest.runtime != .QuickJS || inst.qjs == nil do return ""
	out_buf: [2048]u8
	err_buf: [256]u8
	out_len: i32
	rc := diri_qjs_call(inst.qjs, "paneContext", "{}", 2, PLUGIN_RENDER_BUDGET_MS, raw_data(out_buf[:]), i32(len(out_buf)), &out_len, raw_data(err_buf[:]), i32(len(err_buf)))
	if rc != 0 || out_len <= 0 do return ""
	return plugin_sanitize_side_pane_context(inst.manifest.id, string(out_buf[:out_len]), allocator)
}
