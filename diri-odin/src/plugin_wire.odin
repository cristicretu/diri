package diri

// What Diri and a plugin's own process (plugin_host.odin) say to each other, over one socket:
//
//   u32 length of the rest | u8 Plugin_Msg | body
//
// Both ends are the same build, so records cross as they lie in memory. Plugin code runs at the far
// end, so Diri checks every length, index and number it reads from there.

import "core:math"
import "core:mem"

PLUGIN_MSG_MAX    :: 8 << 20
PLUGIN_OPS_MAX    :: 20_000 // drawing commands in a frame
PLUGIN_SCROLLS    :: 4
PLUGIN_INPUTS_MAX :: 16
PLUGIN_HOVER_MAX  :: 8
PLUGIN_COLORS     :: 24

Plugin_Msg :: enum u8 {
	// Diri to the plugin
	Load,      // name, code
	State,     // Plugin_State, then the ids under the pointer
	Click,     // id, then the ids under the pointer
	Input,     // Plugin_Input_Flags, id, value
	Key,       // json
	Pointer,   // json: {type:"down"|"move"|"up", x, y, hit, shift, ctrl, alt, meta}
	Wheel,     // json: {x, y, dx, dy, zoom, shift, ctrl, alt, meta}
	Widths,    // f32 per text of the last Measure
	Reply,     // u32 call, b32 ok, json or what went wrong
	Event,     // name, json
	Shown,     // u32 frame: it is on screen, the next one can come
	// The plugin to Diri
	Frame,     // Plugin_Frame_Head, ops, text
	Measure,   // per text: u32 style, f32 size, text
	Call,      // u32 call, name, json
	Context,   // what the plugin tells the agent beside it
	Set_Input, // id, value
	Scroll_To, // u32 which, f32 offset
	Log,       // u32 1 for an error, text
	Fault,     // b32 it took too long, what went wrong and where; the process ends after it
}

// Everything a plugin draws by. Sent when any of it changes.
Plugin_State :: struct {
	w, h:    f32,
	mx, my:  f32, // -1 when the pointer is elsewhere, or the plugin never asks
	scroll:  [PLUGIN_SCROLLS]f32,
	colors:  [PLUGIN_COLORS]u32,
	dark:    b32,
	visible: b32,
	fonts:   u32, // text_fonts_gen: the widths Diri told of are for these
}

Plugin_Input_Flag :: enum u32 { Changed, Submitted }
Plugin_Input_Flags :: bit_set[Plugin_Input_Flag; u32]

// Same order as UI_FNS in plugin_qjs.c. The ones after `Hit` answer the plugin and are never drawn.
Plugin_Op_Kind :: enum u8 {
	Rect, Line, Curve, Text, Clip_Push, Clip_Pop, Button, Tab, Row, Pill, Divider, Input, Checkbox, Metric, Surface, Icon, Scroll, Image, Hit,
	Measure, Theme_Color, Cursor, Hovered, Set_Input, Scroll_To,
}
PLUGIN_OP_LAST_DRAWN :: Plugin_Op_Kind.Hit

Plugin_Str_Ref :: struct { at, len: u32 }

Plugin_Op :: struct {
	f:    [9]f32,
	c:    [2]u32,            // packed colours; 0: the default
	s:    [3]Plugin_Str_Ref, // in the frame's text; s[0] is the id of what can be clicked
	kind: Plugin_Op_Kind,
	n:    u8,  // which style, variant, tone, level or scroll area
	m:    u8,  // alignment
	on:   b8,  // disabled, active, selected or checked
	icon: u32, // or the number of a picture
}

Plugin_Frame_Flag :: enum u32 { Wants_Mouse, Wants_Keys, Wants_Pointer, Wants_Wheel }
Plugin_Frame_Flags :: bit_set[Plugin_Frame_Flag; u32]

Plugin_Frame_Head :: struct {
	seq:    u32,
	us:     u32, // what drawing it took
	ops:    u32,
	text:   u32,
	cursor: i32, // Cursor_Kind asked for; -1: none
	flags:  Plugin_Frame_Flags,
}

Plugin_Frame :: struct {
	head: Plugin_Frame_Head,
	ops:  [dynamic]Plugin_Op,
	text: [dynamic]u8,
}

plugin_frame_destroy :: proc(f: ^Plugin_Frame) {
	delete(f.ops)
	delete(f.text)
	f^ = {}
}

plugin_frame_str :: proc(f: ^Plugin_Frame, r: Plugin_Str_Ref) -> string {
	return string(f.text[r.at:][:r.len])
}

// ── Writing ──────────────────────────────────────────────────────────────────

wire_begin :: proc(b: ^[dynamic]u8, kind: Plugin_Msg) -> (at: int) {
	at = len(b)
	wire_put(b, u32(0))
	append(b, u8(kind))
	return
}

wire_end :: proc(b: ^[dynamic]u8, at: int) {
	n := u32(len(b) - at - 4)
	mem.copy(&b[at], &n, 4)
}

wire_put :: proc(b: ^[dynamic]u8, v: $T) {
	v := v
	append(b, ..mem.ptr_to_bytes(&v))
}

wire_put_str :: proc(b: ^[dynamic]u8, s: string) {
	wire_put(b, u32(len(s)))
	append(b, s)
}

// ── Reading ──────────────────────────────────────────────────────────────────

Wire_Reader :: struct {
	data: []u8,
	bad:  bool, // ran past the end: everything read since is zero
}

wire_get :: proc(r: ^Wire_Reader, $T: typeid) -> (v: T) {
	if r.bad || len(r.data) < size_of(T) {
		r.bad = true
		return
	}
	mem.copy(&v, raw_data(r.data), size_of(T))
	r.data = r.data[size_of(T):]
	return
}

wire_get_bytes :: proc(r: ^Wire_Reader, n: int) -> []u8 {
	if r.bad || n < 0 || len(r.data) < n {
		r.bad = true
		return nil
	}
	out := r.data[:n]
	r.data = r.data[n:]
	return out
}

wire_get_str :: proc(r: ^Wire_Reader) -> string {
	return string(wire_get_bytes(r, int(wire_get(r, u32))))
}

// The next whole message in `b` from `pos` on. ok=false: the rest hasn't arrived. bad: not our format.
wire_next :: proc(b: []u8, pos: ^int) -> (kind: Plugin_Msg, body: []u8, ok, bad: bool) {
	rest := b[pos^:]
	if len(rest) < 5 do return
	n: u32
	mem.copy(&n, raw_data(rest), 4)
	if n < 1 || n > PLUGIN_MSG_MAX || rest[4] > u8(max(Plugin_Msg)) do return {}, nil, false, true
	if len(rest) - 4 < int(n) do return
	pos^ += 4 + int(n)
	return Plugin_Msg(rest[4]), rest[5:4 + n], true, false
}

// A frame from the plugin's process, checked: every index inside its text, every number finite.
plugin_frame_read :: proc(body: []u8, f: ^Plugin_Frame) -> bool {
	r := Wire_Reader{data = body}
	h := wire_get(&r, Plugin_Frame_Head)
	if r.bad || h.ops > PLUGIN_OPS_MAX || h.text > PLUGIN_MSG_MAX do return false
	ops := wire_get_bytes(&r, int(h.ops) * size_of(Plugin_Op))
	text := wire_get_bytes(&r, int(h.text))
	if r.bad do return false
	f.head = h
	if h.cursor < -1 || h.cursor > i32(max(Cursor_Kind)) do f.head.cursor = -1
	resize(&f.ops, int(h.ops))
	if len(ops) > 0 do mem.copy(raw_data(f.ops), raw_data(ops), len(ops))
	clear(&f.text)
	append(&f.text, ..text)
	for &op in f.ops {
		if op.kind > PLUGIN_OP_LAST_DRAWN do return false
		for s in op.s do if u64(s.at) + u64(s.len) > u64(h.text) do return false
		for &v in op.f {
			if math.is_nan(v) || math.is_inf(v) do v = 0
			v = clamp(v, -1e6, 1e6)
		}
		// Enforce per-op numeric bounds host-side rather than trusting the plugin process.
		#partial switch op.kind {
		case .Text:    op.f[3] = clamp(op.f[3], 9, 32)
		case .Icon:    op.f[2] = clamp(op.f[2], 10, 24)
		case .Image:   op.f[4] = clamp(op.f[4], 0, 32)
		case .Pill:    op.f[2] = clamp(op.f[2], 16, 26)
		case .Surface: op.f[4] = clamp(op.f[4], 0, 16)
		case .Line:    op.f[4] = clamp(op.f[4], 0.5, 16)
		case .Curve:   op.f[8] = clamp(op.f[8], 0.5, 12)
		}
		op.on = op.on != false // any byte but 0 and 1 is not a bool
		if op.kind != .Image && op.icon > u32(max(UI_Icon)) do op.icon = 0
		if op.kind == .Scroll && op.n >= PLUGIN_SCROLLS do return false
	}
	return true
}
