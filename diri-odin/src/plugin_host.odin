package diri

// A plugin's own process: `diri-odin --plugin-host`, started by plugin_proc.odin with a socket as its
// stdin and stdout. It holds the plugin's code and nothing else: no files, no network, no window.
// It asks Diri for data with Call messages, and answers with the list of things to draw.
//
// Diri never waits for it. Whatever happens in here, the window keeps the last frame it got.
//
// The plugin draws again after any of its code has run, and when what it draws by changes (size,
// theme, scrolling, the row under the pointer). One frame at a time: the next waits for Shown, so an
// animation runs at the screen's pace and a plugin in a hidden window at none.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash/xxhash"
import "core:math"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

PLUGIN_MEMORY      :: 64 << 20
PLUGIN_STACK       :: 512 << 10
PLUGIN_LOAD_MS     :: 1000 when ODIN_TEST else 5000 // processor time for loading it, and for init
PLUGIN_RUN_MS      :: 400 when ODIN_TEST else 1000  // for one event, timer or frame
PLUGIN_MEASURE_MAX :: 4      // rounds of asking for text widths before drawing with guesses
PLUGIN_WIDTHS_MAX  :: 20_000 // texts whose width is kept
PLUGIN_HIDDEN_TICK :: time.Second // timers of a plugin nobody sees run at most this often

PLUGIN_EXIT_FAULT    :: 70
PLUGIN_EXIT_TOO_LONG :: 71 // EXIT_TOO_LONG in plugin_sandbox.c
PLUGIN_EXIT_UNSAFE   :: 72 // the system wouldn't close the process off

Diri_Qjs :: struct {}

Plugin_Js_Args :: struct {
	f:     [10]f64,
	color: [2]u32,
	s:     [3]cstring,
	n:     [3]c.size_t,
	out:   cstring,
	out_n: c.size_t,
}

Plugin_Js_Fn   :: enum i32 { Init, Render, Key, Pointer, Wheel, Settle, Event, Tick, Next, Shown, Context }
Plugin_Js_Send :: enum i32 { Call, Log, Error, Fail }

foreign import plugin_lib { PLATFORM_LIB }

@(default_calling_convention = "c")
foreign plugin_lib {
	diri_qjs_new   :: proc(memory, stack: c.size_t, api: cstring, api_n: c.size_t, ui: proc "c" (rawptr, i32, ^Plugin_Js_Args) -> f64, name: proc "c" (rawptr, i32, [^]u8, c.size_t) -> f64, send: proc "c" (rawptr, i32, f64, [^]u8, c.size_t, [^]u8, c.size_t), user: rawptr) -> ^Diri_Qjs ---
	diri_qjs_load  :: proc(vm: ^Diri_Qjs, code: cstring, n: c.size_t, name: cstring, budget_ms: u32) -> i32 ---
	diri_qjs_call  :: proc(vm: ^Diri_Qjs, which: Plugin_Js_Fn, a: [^]u8, an: c.size_t, b: [^]u8, bn: c.size_t, nums: ^[5]f64, budget_ms: u32, num: ^f64, out: ^[^]u8, out_n: ^c.size_t) -> i32 ---
	diri_qjs_error :: proc(vm: ^Diri_Qjs) -> cstring ---
	diri_qjs_too_long :: proc(vm: ^Diri_Qjs) -> b32 ---
	diri_qjs_abi_info :: proc(out: [^]c.size_t) ---
	diri_plugin_lock_down :: proc() -> i32 ---
	diri_plugin_cpu_limit :: proc(ms: u32) ---
	diri_plugin_cpu_ns :: proc() -> u64 --- // of this thread
	diri_plugin_exit_too_long :: proc() -> i32 ---
}

@(private = "file")
PLUGIN_API_JS := #load("plugin_api.js", cstring)

@(private = "file")
Want_Text :: struct { style: u32, size: f32, text: string }

@(private = "file")
Host :: struct {
	vm:       ^Diri_Qjs,
	out:      [dynamic]u8, // to Diri, written once per turn
	frame:    Plugin_Frame, // being drawn
	last:     Plugin_Frame, // what Diri has
	seq:      u32,
	on_way:   bool, // a frame Diri hasn't shown yet
	animate:  bool, // the plugin waits for the next frame
	dirty:    bool,
	ready:    bool, // init has run
	state:    Plugin_State,
	have:     bool, // a state has come
	hover:    [dynamic]string,
	clicked:  string, // the widget this pass answers for
	input_id: string, // and the text field
	input_on: Plugin_Input_Flags,
	values:   map[string]string, // text fields
	widths:   map[u64]f32,
	want:     [dynamic]Want_Text,
	want_arena: runtime.Arena,
	asked:    [dynamic]u64, // sent in Measure, in order
	rounds:   int,
	ctx_text: string,
	cursor:   i32,
	tick_at:  time.Tick,
	ticking:  bool,
	ticked:   time.Tick,
}

@(private = "file") h: Host

// ── The socket ───────────────────────────────────────────────────────────────

@(private = "file")
Inbox :: struct {
	mu:   sync.Mutex,
	cond: sync.Cond,
	data: [dynamic]u8,
}

@(private = "file") inbox: Inbox

// Reads on its own thread, so waiting for a message and for a timer is one wait, on every system.
@(private = "file")
host_reader :: proc(_: ^thread.Thread) {
	chunk := make([]u8, 64 << 10)
	for {
		n, err := os.read(os.stdin, chunk)
		if n <= 0 || err != nil do os.exit(0) // Diri closed the tab, or is gone
		sync.mutex_lock(&inbox.mu)
		append(&inbox.data, ..chunk[:n])
		sync.mutex_unlock(&inbox.mu)
		sync.cond_signal(&inbox.cond)
	}
}

// Moves what has arrived to the end of `into`; waits for something until `until`.
@(private = "file")
host_receive :: proc(into: ^[dynamic]u8, until: Maybe(time.Tick)) {
	sync.mutex_lock(&inbox.mu)
	defer sync.mutex_unlock(&inbox.mu)
	for len(inbox.data) == 0 {
		at, timed := until.?
		if !timed {
			sync.cond_wait(&inbox.cond, &inbox.mu)
			continue
		}
		left := time.tick_diff(time.tick_now(), at)
		if left <= 0 || !sync.cond_wait_with_timeout(&inbox.cond, &inbox.mu, left) do break
	}
	append(into, ..inbox.data[:])
	clear(&inbox.data)
}

@(private = "file")
host_flush :: proc() {
	rest := h.out[:]
	for len(rest) > 0 {
		n, err := os.write(os.stdout, rest)
		if n <= 0 || err != nil do os.exit(0)
		rest = rest[n:]
	}
	clear(&h.out)
}

@(private = "file")
host_fail :: proc(why: string, too_long := false) -> ! {
	at := wire_begin(&h.out, .Fault)
	wire_put(&h.out, b32(too_long))
	wire_put_str(&h.out, why)
	wire_end(&h.out, at)
	host_flush()
	os.exit(PLUGIN_EXIT_FAULT)
}

@(private = "file")
host_js_failed :: proc() -> ! {
	host_fail(string(diri_qjs_error(h.vm)), bool(diri_qjs_too_long(h.vm)))
}

// ── Calling the plugin ───────────────────────────────────────────────────────

@(private = "file")
js :: proc(fn: Plugin_Js_Fn, a := "", b := "", nums: [5]f64 = {}, budget: u32 = PLUGIN_RUN_MS) -> f64 {
	nums := nums
	num: f64
	if diri_qjs_call(h.vm, fn, raw_data(a), c.size_t(len(a)), raw_data(b), c.size_t(len(b)), &nums, budget, &num, nil, nil) != 0 {
		host_js_failed()
	}
	return num
}

plugin_host_main :: proc() -> int {
	// The rest speaks this build's own format. Diri may have been replaced on disk since it started.
	if os.args[len(os.args) - 1] != PLUGIN_HOST_BUILD do return PLUGIN_EXIT_OTHER_BUILD
	diri_posix_ignore_sigpipe()
	th := thread.create(host_reader)
	thread.start(th)
	if diri_plugin_lock_down() == 0 do return PLUGIN_EXIT_UNSAFE

	h.cursor = -1
	h.vm = diri_qjs_new(PLUGIN_MEMORY, PLUGIN_STACK, PLUGIN_API_JS, c.size_t(len(PLUGIN_API_JS)), host_ui, host_name, host_send, nil)
	if h.vm == nil do return PLUGIN_EXIT_FAULT

	data: [dynamic]u8
	for {
		until: Maybe(time.Tick)
		if h.ticking do until = h.state.visible ? h.tick_at : max_tick(h.tick_at, time.tick_add(h.ticked, PLUGIN_HIDDEN_TICK))
		host_receive(&data, until)
		pos := 0
		for {
			kind, body, ok, bad := wire_next(data[:], &pos)
			if bad do return PLUGIN_EXIT_FAULT
			if !ok do break
			host_message(kind, body)
		}
		remove_range(&data, 0, pos)
		if at, timed := until.?; timed && time.tick_diff(time.tick_now(), at) <= 0 do h.dirty = true
		if h.dirty && h.ready do host_turn()
		host_flush()
		free_all(context.temp_allocator)
	}
}

@(private = "file")
max_tick :: proc(a, b: time.Tick) -> time.Tick {
	return time.tick_diff(a, b) > 0 ? b : a
}

// Runs the timers that are due, then draws if it may.
@(private = "file")
host_turn :: proc() {
	h.ticked = time.tick_now()
	js(.Tick)
	if h.state.visible && !h.on_way && len(h.asked) == 0 {
		h.dirty = false
		host_draw()
	}
	// Asked last: a timer, what waited for one, and the drawing can each start another.
	wait := js(.Next)
	h.ticking = wait >= 0
	if h.ticking do h.tick_at = time.tick_add(time.tick_now(), time.Duration(wait * f64(time.Millisecond)))
}

@(private = "file")
host_message :: proc(kind: Plugin_Msg, body: []u8) {
	r := Wire_Reader{data = body}
	if kind != .Load && kind != .State && !h.ready do return
	#partial switch kind {
	case .Load:
		if h.ready do return
		name := strings.clone_to_cstring(wire_get_str(&r))
		code := strings.clone_to_cstring(wire_get_str(&r)) // the engine reads the zero after it
		if diri_qjs_load(h.vm, code, c.size_t(len(code)), name, PLUGIN_LOAD_MS) != 0 do host_js_failed()
		delete(code)
		js(.Init, budget = PLUGIN_LOAD_MS)
		h.ready = true
	case .State:
		fonts := h.state.fonts
		h.state = wire_get(&r, Plugin_State)
		if h.state.fonts != fonts do clear(&h.widths) // measured again as they are asked for
		host_hover(&r)
		h.have = true
	case .Click:
		h.clicked = strings.clone(wire_get_str(&r), context.temp_allocator)
		host_hover(&r)
		host_pass()
		h.clicked = ""
	case .Input:
		h.input_on = wire_get(&r, Plugin_Input_Flags)
		h.input_id = strings.clone(wire_get_str(&r), context.temp_allocator)
		host_set_value(h.input_id, wire_get_str(&r))
		host_pass()
		h.input_id, h.input_on = "", {}
	case .Key:
		js(.Key, wire_get_str(&r))
	case .Pointer:
		js(.Pointer, wire_get_str(&r))
	case .Wheel:
		js(.Wheel, wire_get_str(&r))
	case .Reply:
		id, ok := wire_get(&r, u32), wire_get(&r, b32)
		js(.Settle, wire_get_str(&r), "", {f64(id), ok ? 1 : 0, 0, 0, 0})
	case .Event:
		name := wire_get_str(&r)
		js(.Event, name, wire_get_str(&r))
	case .Shown:
		h.on_way = false
		if !h.animate do return // nothing has changed since
		h.animate = js(.Shown) != 0
	case .Widths:
		if len(h.widths) > PLUGIN_WIDTHS_MAX do clear(&h.widths)
		for key in h.asked do h.widths[key] = wire_get(&r, f32)
		clear(&h.asked)
	case:
		return
	}
	h.dirty = true
}

@(private = "file")
host_hover :: proc(r: ^Wire_Reader) {
	for s in h.hover do delete(s)
	clear(&h.hover)
	for !r.bad && len(r.data) > 0 do append(&h.hover, strings.clone(wire_get_str(r)))
}

@(private = "file")
host_set_value :: proc(id, value: string) {
	if old, ok := &h.values[id]; ok {
		delete(old^)
		old^ = strings.clone(value)
	} else {
		h.values[strings.clone(id)] = strings.clone(value)
	}
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
host_render :: proc() -> (flags: Plugin_Frame_Flags) {
	clear(&h.frame.ops)
	clear(&h.frame.text)
	h.cursor = -1
	runtime.arena_free_all(&h.want_arena)
	h.want = make([dynamic]Want_Text, runtime.arena_allocator(&h.want_arena))
	st := &h.state
	r := int(js(.Render, nums = {f64(st.w), f64(st.h), st.dark ? 1 : 0, f64(st.mx), f64(st.my)}))
	if r & 1 != 0 do flags += {.Wants_Mouse}
	if r & 2 != 0 do flags += {.Wants_Keys}
	if r & 4 != 0 do flags += {.Wants_Pointer}
	if r & 8 != 0 do flags += {.Wants_Wheel}
	return
}

// A click or typed text is answered by drawing once with it and throwing the picture away: what was
// drawn before the answering widget is out of date by the time it answers.
@(private = "file")
host_pass :: proc() {
	if h.ready && h.have do _ = host_render()
}

@(private = "file")
host_draw :: proc() {
	if !h.have || h.state.w <= 0 || h.state.h <= 0 do return
	t0 := time.tick_now()
	flags := host_render()
	if len(h.want) > 0 && h.rounds < PLUGIN_MEASURE_MAX {
		// Widths of texts never measured before: Diri has the fonts. The frame waits for them.
		h.rounds += 1
		at := wire_begin(&h.out, .Measure)
		for w in h.want {
			append(&h.asked, width_key(w.text, w.size, w.style))
			wire_put(&h.out, w.style)
			wire_put(&h.out, w.size)
			wire_put_str(&h.out, w.text)
		}
		wire_end(&h.out, at)
		return
	}
	h.rounds = 0
	h.animate = js(.Shown, "peek") != 0

	f := &h.frame
	f.head = {us = u32(time.duration_microseconds(time.tick_since(t0))), ops = u32(len(f.ops)), text = u32(len(f.text)), cursor = h.cursor, flags = flags}
	same := h.seq > 0 && f.head.flags == h.last.head.flags && f.head.cursor == h.last.head.cursor &&
		string(slice.to_bytes(f.ops[:])) == string(slice.to_bytes(h.last.ops[:])) && string(f.text[:]) == string(h.last.text[:])
	if !same || h.animate { // an animation needs the next Shown even when nothing moved
		h.seq += 1
		f.head.seq = h.seq
		at := wire_begin(&h.out, .Frame)
		wire_put(&h.out, f.head)
		append(&h.out, ..slice.to_bytes(f.ops[:]))
		append(&h.out, ..f.text[:])
		wire_end(&h.out, at)
		h.on_way = true
		h.frame, h.last = h.last, h.frame
	}

	out: [^]u8
	n: c.size_t
	none: [5]f64
	if diri_qjs_call(h.vm, .Context, nil, 0, nil, 0, &none, PLUGIN_RUN_MS, nil, &out, &n) != 0 do host_js_failed()
	if text := string(out[:n]); text != h.ctx_text {
		delete(h.ctx_text)
		h.ctx_text = strings.clone(text)
		at := wire_begin(&h.out, .Context)
		wire_put_str(&h.out, text)
		wire_end(&h.out, at)
	}
}

@(private = "file")
width_key :: proc(text: string, size: f32, style: u32) -> u64 {
	return xxhash.XXH3_64_with_seed(transmute([]u8)text, u64(transmute(u32)size) << 8 | u64(style))
}

@(private = "file")
host_width :: proc(text: string, size: f32, style: u32) -> f32 {
	if len(text) == 0 do return 0
	if w, ok := h.widths[width_key(text, size, style)]; ok do return w
	for w in h.want do if w.size == size && w.style == style && w.text == text do return f32(len(text)) * size * 0.5
	append(&h.want, Want_Text{style, size, strings.clone(text, runtime.arena_allocator(&h.want_arena))})
	return f32(len(text)) * size * 0.5
}

@(private = "file")
js_str :: proc(a: ^Plugin_Js_Args, i: int) -> string {
	return string(([^]u8)(rawptr(a.s[i]))[:a.n[i]])
}

// Every draw.* and ui.* function: adds one command to the frame, or answers from what Diri sent.
@(private = "file")
host_ui :: proc "c" (_: rawptr, op_i: i32, a: ^Plugin_Js_Args) -> f64 {
	context = runtime.default_context()
	kind := Plugin_Op_Kind(op_i)
	#partial switch kind {
	case .Measure:
		return f64(host_width(js_str(a, 0), clamp(f32(a.f[0]), 9, 32), u32(a.f[1])))
	case .Theme_Color:
		return f64(h.state.colors[clamp(int(a.f[0]), 0, PLUGIN_COLORS - 1)])
	case .Cursor:
		h.cursor = i32(clamp(a.f[0], 0, f64(max(Cursor_Kind))))
		return 0
	case .Hovered:
		return is_hovered(js_str(a, 0)) ? 1 : 0
	case .Set_Input:
		id, value := js_str(a, 0), js_str(a, 1)
		host_set_value(id, value)
		at := wire_begin(&h.out, .Set_Input)
		wire_put_str(&h.out, id)
		wire_put_str(&h.out, value)
		wire_end(&h.out, at)
		return 0
	case .Scroll_To:
		which := clamp(int(a.f[1]), 0, PLUGIN_SCROLLS - 1)
		at := wire_begin(&h.out, .Scroll_To)
		wire_put(&h.out, u32(which))
		wire_put(&h.out, f32(a.f[0]))
		wire_end(&h.out, at)
		return 0
	}

	if len(h.frame.ops) >= PLUGIN_OPS_MAX do return 0
	op := Plugin_Op{kind = kind, c = a.color}
	for &v, i in op.f do v = f32(a.f[i])
	id := js_str(a, 0)
	ret: f64
	#partial switch kind {
	case .Text:
		op.f[3] = clamp(op.f[3], 9, 32)
		op.n, op.m = u8(clamp(a.f[4], 0, 4)), u8(clamp(a.f[5], 0, 2))
	case .Button:
		op.f[2], op.f[3] = max(24, op.f[2]), max(22, op.f[3])
		op.n, op.on = u8(clamp(a.f[4], 0, 3)), a.f[5] != 0
		ret = !op.on && h.clicked == id ? 1 : 0
	case .Tab:
		op.f[2], op.f[3] = max(32, op.f[2]), max(22, op.f[3])
		op.on = a.f[4] != 0
		ret = h.clicked == id ? 1 : 0
	case .Row:
		op.f[3] = max(20, op.f[3])
		op.on = a.f[4] != 0
		ret = (h.clicked == id ? 1 : 0) + (is_hovered(id) ? 2 : 0)
	case .Hit:
		ret = h.clicked == id ? 1 : 0
	case .Pill:
		op.f[2] = clamp(op.f[2], 16, 26)
		op.n = u8(clamp(a.f[3], 0, 4))
		op.f[3] = host_width(id, 11, 0) + 14
		ret = f64(op.f[3])
	case .Input:
		op.f[2], op.f[3] = max(60, op.f[2]), max(28, op.f[3])
		if value, ok := h.values[id]; ok do a.out, a.out_n = cstring(raw_data(value)), c.size_t(len(value))
		if h.input_id == id do ret = f64(transmute(u32)h.input_on)
	case .Checkbox:
		label := js_str(a, 1)
		op.on = a.f[2] != 0
		op.f[2] = len(label) > 0 ? host_width(label, 13, 0) + 8 : 0
		ret = h.clicked == id ? 1 : 0
	case .Metric:
		op.f[2], op.f[3] = max(80, op.f[2]), max(46, op.f[3])
		op.n = u8(clamp(a.f[4], 0, 4))
	case .Surface:
		op.n, op.f[4] = u8(clamp(a.f[4], 0, 5)), clamp(f32(a.f[5]), 0, 16)
	case .Icon:
		op.f[2] = clamp(op.f[2], 10, 24)
		op.icon = u32(clamp(a.f[3], 0, f64(max(UI_Icon))))
	case .Image:
		op.f[4], op.f[5] = clamp(op.f[4], 0, 32), 0
		op.icon = u32(clamp(a.f[5], 0, PLUGIN_IMAGES))
	case .Scroll:
		which := 0
		for o in h.frame.ops do if o.kind == .Scroll do which += 1
		if which >= PLUGIN_SCROLLS do return 0
		op.n = u8(which)
		op.f[5] = clamp(h.state.scroll[which], 0, max(0, op.f[4] - op.f[3])) // what this frame is drawn at
		ret = f64(op.f[5])
	}
	for i in 0 ..< 3 {
		if a.n[i] == 0 do continue
		op.s[i] = {u32(len(h.frame.text)), u32(a.n[i])}
		append(&h.frame.text, js_str(a, i))
	}
	append(&h.frame.ops, op)
	return ret
}

@(private = "file")
is_hovered :: proc(id: string) -> bool {
	for s in h.hover do if s == id do return true
	return false
}

// A name given where a number goes. Letters as in UI_FNS (plugin_qjs.c). -1: no such name.
@(private = "file")
host_name :: proc "c" (_: rawptr, what: i32, p: [^]u8, n: c.size_t) -> f64 {
	context = runtime.default_context()
	return plugin_name_value(u8(what), string(p[:n]), &h.state.colors)
}

plugin_name_value :: proc(what: u8, name: string, colors: ^[PLUGIN_COLORS]u32) -> f64 {
	@(static, rodata) STYLES := [?]string{"regular", "medium", "semibold", "mono", "tabular"}
	@(static, rodata) ALIGN := [?]string{"left", "center", "right"}
	@(static, rodata) VARIANTS := [?]string{"primary", "secondary", "outline", "ghost"}
	@(static, rodata) TONES := [?]string{"neutral", "info", "good", "warn", "bad"}
	@(static, rodata) CURSORS := [?]string{"arrow", "pointer", "text", "ew-resize", "ns-resize"}
	@(static, rodata) COLORS := [PLUGIN_COLORS]string{
		"bg", "surface", "elevated", "border", "border-strong", "text", "secondary", "muted", "accent", "good", "warn", "bad", "hover", "active", "primary-bg", "primary-fg",
		"series-0", "series-1", "series-2", "series-3", "series-4", "series-5", "series-6", "series-7",
	}
	names: []string
	switch what {
	case 'y': names = STYLES[:]
	case 'a': names = ALIGN[:]
	case 'v': names = VARIANTS[:]
	case 't': names = TONES[:]
	case 'u': names = CURSORS[:]
	case 'k', 'c': names = COLORS[:]
	case 'i': return f64(plugin_icon_by_name(name))
	}
	for s, i in names do if s == name do return what == 'c' ? f64(colors[i]) : f64(i)
	if what == 'c' && len(name) > 1 && name[0] == '#' {
		v, ok := strconv.parse_u64_of_base(name[1:], 16)
		if ok && len(name) == 7 do return f64(v << 8 | 0xff)
		if ok && len(name) == 9 do return f64(v)
	}
	return -1
}

plugin_icon_name :: proc(icon: UI_Icon) -> string {
	name, _ := reflect.enum_name_from_value(icon)
	out, _ := strings.replace_all(strings.to_lower(name, context.temp_allocator), "_", "-", context.temp_allocator)
	return out
}

// "git-branch-02" for .Git_Branch_02; -1: none.
plugin_icon_by_name :: proc(name: string) -> int {
	fields := reflect.enum_fields_zipped(UI_Icon)
	for f in fields {
		if len(f.name) != len(name) do continue
		same := true
		for i in 0 ..< len(name) {
			ch := f.name[i]
			if ch == '_' do ch = '-'
			if ch >= 'A' && ch <= 'Z' do ch += 'a' - 'A'
			if ch != name[i] {
				same = false
				break
			}
		}
		if same do return int(f.value)
	}
	return -1
}

@(private = "file")
host_send :: proc "c" (_: rawptr, what: i32, id: f64, a: [^]u8, an: c.size_t, b: [^]u8, bn: c.size_t) {
	context = runtime.default_context()
	first, second := string(a[:an]), string(b[:bn])
	switch Plugin_Js_Send(what) {
	case .Call:
		at := wire_begin(&h.out, .Call)
		wire_put(&h.out, u32(id))
		wire_put_str(&h.out, first)
		wire_put_str(&h.out, second)
		wire_end(&h.out, at)
	case .Log, .Error:
		at := wire_begin(&h.out, .Log)
		wire_put(&h.out, u32(Plugin_Js_Send(what) == .Error ? 1 : 0))
		wire_put_str(&h.out, first[:min(len(first), 4096)])
		wire_end(&h.out, at)
	case .Fail:
		host_fail(first)
	}
}
