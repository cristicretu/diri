package diri

// A plugin's tab: opening it, what the pane shows, and where its clicks, keys and scrolling go. The
// plugin itself runs in a process of its own (plugin_host.odin). All of this works from the last frame
// it sent (plugin_view.odin), so a plugin that is busy or stuck never holds up the window.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"

PLUGIN_ID_CAP         :: 64
PLUGIN_EVENT_EVERY    :: 500 * time.Millisecond // threads change with every word an agent writes
PLUGIN_MEASURE_BUDGET :: 2 * time.Millisecond   // of the window's frame, for widths a plugin asks for

Plugin_Field :: struct {
	id:    string,
	text:  ^Text_Field, // 64 KB, so only for fields that were drawn
	sent:  u64,         // hash of what the plugin was last told is in it
	shown: bool,
}

// A tab showing a plugin. Lives as long as its row does.
Plugin_Instance :: struct {
	id:       string,
	tab:      u64, // its number, which the row has
	running:  ^Plugin_Proc, // nil: the plugin is off, not approved or not installed
	serial:   i64, // of this run
	frame:    Plugin_Frame, // on screen
	shown:    u32, // the frame the plugin was last told is on screen
	state:    [dynamic]u8, // the State message it was last sent
	vp:       Rect,
	drawn:    bool, // in the frame being made
	visible:  bool, // in the one before
	drew:     int,  // commands drawn when the time for them ran out; 0: all of them
	cursor:   Cursor_Kind,
	button_r: Rect, // the one button of a stopped or missing plugin
	act:      Plugin_Tab_Act, // what it does

	fields: [dynamic]Plugin_Field,
	focus:  int, // -1: none

	scrolls:    [PLUGIN_SCROLLS]Scroll_Area,
	scroll_vps: [PLUGIN_SCROLLS]Rect,
	scroll_n:   int,

	inbox:     [dynamic]u8, // messages for the window, taken from the process
	widths:    [dynamic]f32, // answered so far of the Measure being worked on

	cwd:       string,
	cwd_rev:   u64,
	shown_rev: u64,
	wants:     bit_set[Plugin_Event], // diri.on
	seen:      [Plugin_Event]u64,
	told_at:   [Plugin_Event]time.Tick,
	looked:    u64, // plugin_work_stamp, when its folder was last looked at

	clicked_at:   time.Tick,
	click_unused: bool, // plugin_use_click
	sent_at:      [3]time.Tick, // messages to agents
	dragging:     bool, // a press the plugin was told of is still down
	moved:        Plugin_Moves, // not sent yet
}

// Where a drag got to and how far the wheel turned in this frame. A fast mouse says so many times.
Plugin_Moves :: struct {
	drag, wheel: bool,
	drag_at:     [2]f32, // in the window, like the rest
	drag_mods:   u32,
	wheel_at:    [2]f32,
	wheel_by:    [2]f32,
	zoom:        f32,
	wheel_mods:  u32,
}

Plugin_Tab_Act :: enum { None, Start, Turn_On, Settings, Review }

g_plugins: [dynamic]^Plugin_Instance

@(private = "file") g_plugin_serial: i64
@(private = "file") g_plugin_tabs: u64 // opened so far
@(private = "file") g_plugin_app_active: bool
g_plugin_returns: u64 // times the person came back from another app

// ── What is installed (plugin_settings.odin keeps the list) ──────────────────

plugin_entry :: proc(id: string) -> ^Plugin_Lock_Entry {
	if !g_plugin_set.loaded do plugin_settings_refresh()
	for &e in g_plugin_set.entries do if e.id == id do return &e
	return nil
}

plugin_name :: proc(id: string) -> string {
	e := plugin_entry(id)
	return e != nil && len(e.name) > 0 ? e.name : id
}

plugin_ui_icon :: proc(id: string) -> UI_Icon {
	e := plugin_entry(id)
	return e != nil ? e.icon : .Puzzle
}

// ── Starting and ending ──────────────────────────────────────────────────────

@(private = "file")
plugin_instance_stop :: proc(inst: ^Plugin_Instance) {
	plugin_proc_close(inst.running)
	inst.running = nil
	plugin_frame_destroy(&inst.frame)
	for &f in inst.fields {
		delete(f.id)
		free(f.text)
	}
	clear(&inst.fields)
	clear(&inst.state)
	clear(&inst.inbox)
	clear(&inst.widths)
	inst.shown, inst.drew, inst.focus, inst.scroll_n = 0, 0, -1, 0
	inst.scrolls, inst.wants, inst.seen, inst.told_at = {}, {}, {}, {}
	inst.click_unused, inst.visible, inst.cursor = false, false, .Arrow
	inst.dragging, inst.moved = false, {}
}

@(private = "file")
plugin_instance_start :: proc(app: ^App_State, row: int, inst: ^Plugin_Instance) {
	plugin_instance_stop(inst)
	g_plugin_serial += 1
	inst.serial = g_plugin_serial
	replace_str(&inst.cwd, plugin_row_cwd(app, row))
	if e := plugin_entry(inst.id); e != nil && e.approved && e.enabled do inst.running = plugin_proc_start(e, inst.cwd)
	diri_os_request_render()
}

plugin_instance_destroy :: proc(inst: ^Plugin_Instance) {
	for p, i in g_plugins do if p == inst {
		unordered_remove(&g_plugins, i)
		plugin_instance_stop(inst)
		delete(inst.fields)
		delete(inst.state)
		delete(inst.inbox)
		delete(inst.widths)
		delete(inst.cwd)
		delete(inst.id)
		free(inst)
		return
	}
}

// The row's plugin, started if it isn't. nil: not a plugin's row.
app_plugin_for_agent :: proc(app: ^App_State, idx: int) -> ^Plugin_Instance {
	if app == nil || idx < 0 || idx >= app.agent_count do return nil
	a := &app.agents[idx]
	pd, is_plugin := &a.data.(Plugin_Data)
	if !is_plugin do return nil
	if inst := row_plugin(a); inst != nil do return inst
	inst := new(Plugin_Instance)
	inst.id = strings.clone(row_plugin_id(a))
	g_plugin_tabs += 1
	inst.tab = g_plugin_tabs
	append(&g_plugins, inst)
	pd.tab = inst.tab
	plugin_instance_start(app, idx, inst)
	return inst
}

@(private = "file")
plugin_row_of :: proc(app: ^App_State, inst: ^Plugin_Instance) -> int {
	for &a, i in app.agents[:app.agent_count] do if row_plugin(&a) == inst do return i
	return -1
}

// Its files, approval or switch changed: open tabs start over, or show that it is off.
plugin_page_invalidate :: proc(id: string) {
	for inst in g_plugins do if inst.id == id do plugin_instance_start(&g_app, plugin_row_of(&g_app, inst), inst)
}

plugin_page_destroy_all :: proc() {
	for len(g_plugins) > 0 do plugin_instance_destroy(g_plugins[len(g_plugins) - 1])
	plugin_storage_close()
}

plugin_find_agent_by_plugin_id :: proc(app: ^App_State, plugin_id: string) -> int {
	if app == nil || len(plugin_id) == 0 do return -1
	for &a, i in app.agents[:app.agent_count] do if row_plugin_id(&a) == plugin_id do return i
	return -1
}

// Opens the plugin's tab, or goes to it if it is open. -1: it isn't installed, approved and on.
plugin_open_tab :: proc(app: ^App_State, id: string, group_idx: int = -2, select_now: bool = true) -> int {
	if app == nil || len(id) == 0 do return -1
	e := plugin_entry(id)
	// One that is off can't be opened, but its tab comes back after a restart and says so.
	if e == nil || (select_now && (!e.approved || !e.enabled)) do return -1
	if select_now do sched_page_close()

	if existing := plugin_find_agent_by_plugin_id(app, id); existing >= 0 {
		if select_now do select_agent(app, existing)
		diri_os_request_render()
		return existing
	}

	gidx := group_idx
	if gidx == -2 do gidx = app.active_agent >= 0 && app.active_agent < app.agent_count ? app.agents[app.active_agent].group : app.new_chat_group
	gidx = gidx >= 0 && app.group_count > 0 ? clamp(gidx, 0, app.group_count - 1) : -1

	idx := select_now ? alloc_agent_at_front(app) : app.agent_count
	if idx < 0 || idx >= MAX_AGENTS do return -1
	if !select_now do app.agent_count += 1
	a := &app.agents[idx]
	a^ = Agent_Thread{data = Plugin_Data{}, group = gidx, sort_ts = diri_now_unix()}
	pd := &a.data.(Plugin_Data)
	pd.id_len = set_buf(pd.id_buf[:], id)
	if gidx >= 0 do a.project_path_len = set_buf(a.project_path_buf[:], string(app.groups[gidx].path_buf[:app.groups[gidx].path_len]))
	a.id_len = len(fmt.bprintf(a.id_buf[:], "plugin-%s", id))
	a.title_len = set_buf(a.title_buf[:], plugin_name(id))

	if select_now {
		_ = app_plugin_for_agent(app, idx)
		expand_project_if_valid(app, gidx)
		select_agent(app, idx)
		diri_os_request_render()
	}
	return idx
}

// ── The project it is about ──────────────────────────────────────────────────

// The chat or terminal in the pane beside it says which; alone, the tab's own project does.
@(private = "file")
plugin_row_cwd :: proc(app: ^App_State, row: int) -> string {
	if row < 0 || row >= app.agent_count do return ""
	if si, mine := find_split_for_agent(app, row); si >= 0 {
		sp := &app.splits[si]
		for ai, pi in sp.panes[:sp.pane_count] {
			if pi == mine || ai < 0 || ai >= app.agent_count do continue
			other := &app.agents[ai]
			#partial switch row_kind(other) {
			case .Chat:
				if th := app_store_thread_for_agent(app, ai); th != nil && len(th.cwd) > 0 do return th.cwd
			case .Terminal:
				if ts := app_term_for_agent(app, ai); ts != nil && ts.tn.cwd_len > 0 do return string(ts.tn.cwd_buf[:ts.tn.cwd_len])
				if len(row_cwd(other)) > 0 do return row_cwd(other)
			case:
				continue
			}
			if p := group_path(app, other.group); len(p) > 0 do return p
		}
	}
	a := &app.agents[row]
	if p := group_path(app, a.group); len(p) > 0 do return p
	return string(a.project_path_buf[:a.project_path_len])
}

@(private = "file")
group_path :: proc(app: ^App_State, g: int) -> string {
	return g >= 0 && g < app.group_count ? string(app.groups[g].path_buf[:app.groups[g].path_len]) : ""
}

// The chat in the pane beside the plugin.
plugin_neighbour_thread :: proc(app: ^App_State, inst: ^Plugin_Instance) -> ^Store_Thread {
	si, _ := find_split_for_agent(app, plugin_row_of(app, inst))
	if si < 0 do return nil
	sp := &app.splits[si]
	for ai in sp.panes[:sp.pane_count] do if th := app_store_thread_for_agent(app, ai); th != nil do return th
	return nil
}

// ── Once a frame, after everything is drawn ──────────────────────────────────

plugins_tick :: proc(app: ^App_State, th: ^Theme) {
	plugin_settings_tick(app)
	active := diri_os_app_is_active()
	if active && !g_plugin_app_active do g_plugin_returns += 1
	g_plugin_app_active = active
	for inst in g_plugins {
		drawn := inst.drawn
		inst.drawn = false
		if inst.running == nil do continue
		if inst.visible != drawn {
			inst.visible = drawn
			if drawn do inst.shown_rev += 1
			else {
				inst.dragging, inst.moved = false, {}
				plugin_view_send_state(inst, th, -1, -1, nil, false)
			}
		}
		if drawn {
			// One that runs from its author's folder starts over by itself when they, or an agent, changed it.
			if work := plugin_work_stamp(app) + inst.shown_rev; work != inst.looked {
				inst.looked = work
				plugin_proc_check_folder(inst.running)
			}
			if plugin_proc_outdated(inst.running) {
				plugin_instance_start(app, plugin_row_of(app, inst), inst)
				continue
			}
		}
		if cwd := plugin_row_cwd(app, plugin_row_of(app, inst)); cwd != inst.cwd {
			replace_str(&inst.cwd, cwd)
			inst.cwd_rev += 1
			plugin_proc_set_cwd(inst.running, cwd)
		}
		if why, _ := plugin_proc_stopped(inst.running); why != .None {
			inst.dragging, inst.moved = false, {}
			continue
		}
		if inst.focus >= 0 do plugin_field_sync(inst, inst.focus)
		plugin_moves_send(inst)
		plugin_messages(app, inst)
		if drawn do plugin_events_push(app, inst) // otherwise when it is next in view
	}
}

// Answers what only the window can: text widths, the text fields, scrolling, and calls that act on it.
@(private = "file")
plugin_messages :: proc(app: ^App_State, inst: ^Plugin_Instance) {
	if len(inst.inbox) < PLUGIN_BACKLOG do plugin_proc_take_window(inst.running, &inst.inbox)
	if len(inst.inbox) == 0 do return
	begun := time.tick_now()
	pos := 0
	for {
		start := pos
		kind, body, ok, _ := wire_next(inst.inbox[:], &pos)
		if !ok do break
		r := Wire_Reader{data = body}
		#partial switch kind {
		case .Measure:
			if !plugin_measure(inst, &r, begun) {
				pos = start // the rest of it in the next frame
				diri_os_request_render()
				remove_range(&inst.inbox, 0, pos)
				return
			}
		case .Set_Input:
			i := plugin_field_index(inst, wire_get_str(&r), true)
			value := wire_get_str(&r)
			if r.bad || i < 0 do break
			f := &inst.fields[i]
			field_clear(f.text)
			if len(value) > 0 do field_append_text(f.text, value)
			f.sent = plugin_field_hash(f)
		case .Scroll_To:
			which, to := wire_get(&r, u32), wire_get(&r, f32)
			if r.bad || which >= PLUGIN_SCROLLS || math.is_nan(to) do break
			sa := &inst.scrolls[which]
			scroll_area_still(sa)
			sa.offset = clamp(to, 0, 1e6) // to the end of the content once it is drawn
		case .Call:
			plugin_call_in_window(app, inst, body)
		}
	}
	clear(&inst.inbox)
	diri_os_request_render()
}

// False: out of time. The widths so far are kept.
@(private = "file")
plugin_measure :: proc(inst: ^Plugin_Instance, r: ^Wire_Reader, begun: time.Tick) -> bool {
	for i := 0; len(r.data) > 0 && !r.bad; i += 1 {
		style, size, text := wire_get(r, u32), wire_get(r, f32), wire_get_str(r)
		if r.bad do break
		if i < len(inst.widths) do continue
		if time.tick_since(begun) > PLUGIN_MEASURE_BUDGET do return false
		if math.is_nan(size) || math.is_inf(size) do size = 13
		append(&inst.widths, measure_text(text, clamp(size, 9, 32), PLUGIN_STYLES[min(int(style), len(PLUGIN_STYLES) - 1)]))
	}
	if r.bad {
		clear(&inst.widths)
		return true
	}
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, .Widths)
	for w in inst.widths do wire_put(&b, w)
	wire_end(&b, at)
	plugin_proc_send(inst.running, b[:])
	clear(&inst.widths)
	return true
}

// ── The pane ─────────────────────────────────────────────────────────────────

// `keys`: the keyboard is this pane's.
plugin_tab_draw :: proc(dl: ^Draw_List, app: ^App_State, idx: int, vp: Rect, th: ^Theme, mx, my: f32, interactive, keys: bool, dt: f32, ime: ^[4]f32) -> (anim: bool) {
	inst := app_plugin_for_agent(app, idx)
	if inst == nil do return
	inst.button_r, inst.act = {}, .None
	if vp.w <= 1 || vp.h <= 1 do return
	inst.vp = vp
	inst.drawn = true
	mx, my := mx, my
	if !interactive do mx, my = -1e9, -1e9

	if inst.running == nil {
		e := plugin_entry(inst.id)
		switch {
		case e == nil:    plugin_panel(dl, app, inst, th, mx, my, .Tab_Missing, .Tab_Open_Settings, .Settings)
		case !e.approved: plugin_panel(dl, app, inst, th, mx, my, .Tab_Needs_Review, .Review, .Review)
		case:             plugin_panel(dl, app, inst, th, mx, my, .Tab_Off, .Turn_On, .Turn_On)
		}
		return
	}
	why, detail := plugin_proc_stopped(inst.running)
	switch why {
	case .None:
	case .Changed:  plugin_panel(dl, app, inst, th, mx, my, .Stop_Changed, .Review, .Review)
	case .Error:    plugin_panel(dl, app, inst, th, mx, my, .Stop_Error, .Start_Again, .Start, detail)
	case .Too_Long: plugin_panel(dl, app, inst, th, mx, my, .Stop_Too_Long, .Start_Again, .Start, detail)
	case .Crashed:  plugin_panel(dl, app, inst, th, mx, my, .Stop_Crashed, .Start_Again, .Start)
	case .Refused:  plugin_panel(dl, app, inst, th, mx, my, .Stop_Refused, .Start_Again, .Start)
	case .Updated:  plugin_panel(dl, app, inst, th, mx, my, .Stop_Updated, .Start_Again, .None)
	}
	if why != .None do return

	plugin_proc_take_frame(inst.running, &inst.frame)
	anim = plugin_view_scroll_step(inst, dt)
	for &f in inst.fields do f.shown = false
	under := make([dynamic]u8, context.temp_allocator)
	cut, bars := plugin_view_draw(dl, inst, th, mx, my, keys, dt, ime, &under)
	anim |= cut || bars
	if inst.focus >= 0 && !cut && !inst.fields[inst.focus].shown do inst.focus = -1
	if inst.frame.head.seq != inst.shown {
		inst.shown = inst.frame.head.seq
		b := make([dynamic]u8, context.temp_allocator)
		at := wire_begin(&b, .Shown)
		wire_put(&b, inst.shown)
		wire_end(&b, at)
		plugin_proc_send(inst.running, b[:])
	}
	plugin_view_send_state(inst, th, mx, my, under[:], true)
	return
}

// In place of the plugin: one sentence, one button. `detail`: the error, for whoever wrote it.
@(private = "file")
plugin_panel :: proc(dl: ^Draw_List, app: ^App_State, inst: ^Plugin_Instance, th: ^Theme, mx, my: f32, say, label: Plugin_Str, act: Plugin_Tab_Act, detail := "") {
	old := clip_push(dl, inst.vp)
	defer dl.clip = old
	msg, text := plugin_say(app.locale, say, plugin_name(inst.id)), pltr(app.locale, label)
	w := min(max(measure_text(msg, 14), measure_text(detail, 12, .Mono)) + 1, 440, inst.vp.w - 48)
	if w < 80 do return
	x := inst.vp.x + (inst.vp.w - w) * 0.5
	_, msg_h := measure_text_wrapped(msg, w, 14, 21)
	_, det_h := measure_text_wrapped(detail, w, 12, 18, .Mono)
	if len(detail) == 0 do det_h = 0
	det_h = min(det_h, 18 * 6)
	total := msg_h + (det_h > 0 ? det_h + 10 : 0) + (act != .None ? 16 + 32 : 0)
	y := inst.vp.y + max(24, (inst.vp.h - total) * 0.42)
	draw_text_wrapped(dl, msg, x, y, w, 14, 21, th.text)
	y += msg_h
	if det_h > 0 {
		clip := clip_push(dl, {x, y + 10, w, det_h})
		draw_text_wrapped(dl, detail, x, y + 10, w, 12, 18, th.text_muted, .Mono)
		dl.clip = clip
		y += 10 + det_h
	}
	inst.cursor = .Arrow
	if act == .None do return
	inst.button_r = {x, y + 16, measure_text(text, 13, .Medium) + 32, 32}
	inst.act = act
	hov := rect_contains(inst.button_r, mx, my)
	if hov do inst.cursor = .Pointer
	draw_ff_button(dl, inst.button_r, text, .Secondary, th, .Default, hov, false, false)
}

@(private = "file")
plugin_tab_act :: proc(app: ^App_State, idx: int, inst: ^Plugin_Instance) {
	switch inst.act {
	case .None:
	case .Start:
		plugin_instance_start(app, idx, inst)
	case .Turn_On:
		id := strings.clone(inst.id, context.temp_allocator)
		plugin_set_enabled(id, true)
		plugin_settings_refresh()
		plugins_client_changed(app)
	case .Settings, .Review:
		plugin_settings_show(app, inst.act == .Review ? inst.id : "", inst.button_r)
	}
}

// ── Pointer, wheel and keys ──────────────────────────────────────────────────

plugin_tab_click :: proc(app: ^App_State, idx: int, x, y: f32, mods: u32 = 0) -> bool {
	inst := app_plugin_for_agent(app, idx)
	if inst == nil do return false
	diri_os_request_render()
	if inst.act != .None {
		if rect_contains(inst.button_r, x, y) do plugin_tab_act(app, idx, inst)
		return true
	}
	for i in 0 ..< inst.scroll_n do if scroll_area_pointer_down(&inst.scrolls[i], inst.scroll_vps[i], x, y) do return true
	inst.focus = -1
	op := plugin_view_hit(inst, x, y)
	if inst.running == nil do return true
	if op != nil && op.kind == .Input {
		id := plugin_frame_str(&inst.frame, op.s[0])
		inst.focus = plugin_field_index(inst, id, true)
		return true
	}
	hit_id := op != nil ? plugin_frame_str(&inst.frame, op.s[0]) : ""
	if (op == nil || op.kind == .Hit) && .Wants_Pointer in inst.frame.head.flags {
		plugin_gesture(inst)
		plugin_moves_send(inst)
		inst.dragging = true
		plugin_send_pointer(inst, "down", {x, y}, hit_id, mods)
	}
	if op == nil do return true
	plugin_gesture(inst)
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, .Click)
	wire_put_str(&b, hit_id)
	plugin_view_under(inst, x, y, &b)
	wire_end(&b, at)
	plugin_proc_send(inst.running, b[:])
	return true
}

@(private = "file")
plugin_gesture :: proc(inst: ^Plugin_Instance) {
	inst.clicked_at = time.tick_now()
	inst.click_unused = true
}

@(private = "file")
plugin_send_pointer :: proc(inst: ^Plugin_Instance, type: string, at: [2]f32, hit: string, mods: u32) {
	Pointer :: struct { type: string, x, y: f32, hit: string, shift, ctrl, alt, meta: bool }
	plugin_send_json(inst, .Pointer, Pointer{type, at.x - inst.vp.x, at.y - inst.vp.y, hit, mods & MOD_SHIFT != 0, mods & MOD_CTRL != 0, mods & MOD_ALT != 0, mods & MOD_CMD != 0})
}

@(private = "file")
plugin_moves_send :: proc(inst: ^Plugin_Instance) {
	m := inst.moved
	inst.moved = {}
	if inst.running == nil do return
	if m.drag && inst.dragging do plugin_send_pointer(inst, "move", m.drag_at, "", m.drag_mods)
	if m.wheel {
		Wheel :: struct { x, y, dx, dy, zoom: f32, shift, ctrl, alt, meta: bool }
		mods := m.wheel_mods
		plugin_send_json(inst, .Wheel, Wheel{m.wheel_at.x - inst.vp.x, m.wheel_at.y - inst.vp.y, m.wheel_by.x, m.wheel_by.y, m.zoom, mods & MOD_SHIFT != 0, mods & MOD_CTRL != 0, mods & MOD_ALT != 0, mods & MOD_CMD != 0})
	}
}

@(private = "file")
plugin_send_json :: proc(inst: ^Plugin_Instance, kind: Plugin_Msg, v: any) {
	body, err := json.marshal(v, allocator = context.temp_allocator)
	if err != nil do return
	b := make([dynamic]u8, context.temp_allocator)
	at := wire_begin(&b, kind)
	wire_put_str(&b, string(body))
	wire_end(&b, at)
	plugin_proc_send(inst.running, b[:])
}

@(private = "file")
plugin_wheel :: proc(inst: ^Plugin_Instance, ev: Event, by: [2]f32, zoom: f32) {
	m := &inst.moved
	m.wheel, m.wheel_at, m.wheel_mods = true, {ev.x, ev.y}, ev.mods
	m.wheel_by += by
	m.zoom += zoom
	diri_os_request_render()
}

// A scroll bar being dragged, or a drag the plugin follows, in any plugin's pane.
plugins_pointer_move :: proc(x, y: f32, mods: u32) -> bool {
	for inst in g_plugins {
		if !inst.visible || inst.act != .None || inst.running == nil do continue
		for i in 0 ..< inst.scroll_n do if scroll_area_pointer_move(&inst.scrolls[i], inst.scroll_vps[i], y) do return true
		if inst.dragging {
			inst.moved.drag, inst.moved.drag_at, inst.moved.drag_mods = true, {x, y}, mods
			diri_os_request_render()
			return true
		}
	}
	return false
}

plugins_pointer_up :: proc(x, y: f32, mods: u32) {
	for inst in g_plugins {
		for &sa in inst.scrolls do scroll_area_pointer_up(&sa)
		if !inst.dragging do continue
		plugin_moves_send(inst)
		inst.dragging = false
		if inst.running != nil do plugin_send_pointer(inst, "up", {x, y}, "", mods)
		diri_os_request_render()
	}
}

// A pinch over a plugin that takes the wheel.
plugins_magnify :: proc(ev: Event) -> bool {
	for inst in g_plugins {
		if !inst.visible || inst.act != .None || .Wants_Wheel not_in inst.frame.head.flags || !rect_contains(inst.vp, ev.x, ev.y) do continue
		if ev.dx != 0 do plugin_wheel(inst, ev, {}, ev.dx)
		return true
	}
	return false
}

plugin_tab_scroll :: proc(app: ^App_State, idx: int, ev: Event) {
	inst := app_plugin_for_agent(app, idx)
	if inst == nil || inst.act != .None do return
	// The area under the pointer, else the plugin's wheel function. Without one, its only area takes the wheel anywhere.
	takes := .Wants_Wheel in inst.frame.head.flags
	which := inst.scroll_n == 1 && !takes ? 0 : -1
	for i in 0 ..< inst.scroll_n do if rect_contains(inst.scroll_vps[i], ev.x, ev.y) do which = i
	if which >= 0 {
		scroll_area_wheel(&inst.scrolls[which], ev.dy, inst.scroll_vps[which].h, ev.phase)
	} else if takes {
		if ev.mods & (MOD_CMD | MOD_CTRL) != 0 do plugin_wheel(inst, ev, {}, -ev.dy * 0.004) // as in canvas.odin
		else do plugin_wheel(inst, ev, {ev.dx, ev.dy}, 0)
	}
	diri_os_request_render()
}

// The text field with the keyboard (edit_commands.odin). `run`: tells one run of the plugin from another.
plugin_focus_field :: proc(app: ^App_State, idx: int) -> (f: ^Text_Field, run: i64) {
	if idx < 0 || idx >= app.agent_count do return
	inst := row_plugin(&app.agents[idx])
	if inst == nil || inst.act != .None || inst.focus < 0 do return
	return inst.fields[inst.focus].text, inst.serial
}

plugin_tab_key :: proc(app: ^App_State, idx: int, ev: Event) -> bool {
	inst := app_plugin_for_agent(app, idx)
	if inst == nil do return false
	defer diri_os_request_render()
	if ev.key == .R && ev.mods == MOD_CMD | MOD_SHIFT {
		plugin_instance_start(app, idx, inst)
		return true
	}
	if inst.act != .None {
		if ev.key == .Enter do plugin_tab_act(app, idx, inst)
		return ev.key == .Enter
	}
	if inst.running == nil do return false
	if inst.focus >= 0 {
		#partial switch ev.key {
		case .Escape:
			inst.focus = -1
			return true
		case .Tab:
			step := ev.mods & MOD_SHIFT != 0 ? len(inst.fields) - 1 : 1
			for _ in 0 ..< len(inst.fields) {
				inst.focus = (inst.focus + step) % len(inst.fields)
				if inst.fields[inst.focus].shown do break
			}
			return true
		case .Enter:
			plugin_gesture(inst)
			plugin_field_send(inst, inst.focus, {.Submitted})
			return true
		}
		return field_handle_event(inst.fields[inst.focus].text, ev)
	}
	if ev.mods & MOD_CMD != 0 do return false
	if .Wants_Keys in inst.frame.head.flags {
		if name := plugin_key_name(ev.key); len(name) > 0 {
			plugin_send_key(inst, name, ev.mods)
			return true
		}
		return false
	}
	return plugin_scroll_key(inst, ev.key)
}

plugin_tab_text :: proc(app: ^App_State, idx: int, ev: Event) -> bool {
	inst := app_plugin_for_agent(app, idx)
	if inst == nil || inst.act != .None || inst.running == nil do return false
	diri_os_request_render()
	if inst.focus >= 0 do return field_handle_event(inst.fields[inst.focus].text, ev)
	if ev.kind == .Text && ev.text_len > 0 && .Wants_Keys in inst.frame.head.flags {
		text := ev.text
		plugin_send_key(inst, string(text[:ev.text_len]), ev.mods)
		return true
	}
	return false
}

// The keys that type nothing, by the names browsers use. What is typed goes by itself.
@(private = "file")
plugin_key_name :: proc(k: Key_Code) -> string {
	#partial switch k {
	case .Escape:    return "Escape"
	case .Enter:     return "Enter"
	case .Tab:       return "Tab"
	case .Backspace: return "Backspace"
	case .Delete:    return "Delete"
	case .Left:      return "ArrowLeft"
	case .Right:     return "ArrowRight"
	case .Up:        return "ArrowUp"
	case .Down:      return "ArrowDown"
	case .Home:      return "Home"
	case .End:       return "End"
	case .Page_Up:   return "PageUp"
	case .Page_Down: return "PageDown"
	}
	return ""
}

@(private = "file")
plugin_send_key :: proc(inst: ^Plugin_Instance, name: string, mods: u32) {
	Key :: struct { key: string, shift, ctrl, alt: bool }
	plugin_gesture(inst)
	plugin_send_json(inst, .Key, Key{name, mods & MOD_SHIFT != 0, mods & MOD_CTRL != 0, mods & MOD_ALT != 0})
}

@(private = "file")
plugin_scroll_key :: proc(inst: ^Plugin_Instance, k: Key_Code) -> bool {
	if inst.scroll_n == 0 do return false
	sa, h := &inst.scrolls[0], inst.scroll_vps[0].h
	end := max(0, sa.content_h - h)
	to := sa.offset
	#partial switch k {
	case .Up:        to -= 40
	case .Down:      to += 40
	case .Page_Up:   to -= h * 0.9
	case .Page_Down: to += h * 0.9
	case .Home:      to = 0
	case .End:       to = end
	case:            return false
	}
	scroll_area_still(sa)
	sa.offset = clamp(to, 0, end)
	return true
}

plugin_tab_cursor :: proc(app: ^App_State, mx, my: f32) -> Cursor_Kind {
	for inst in g_plugins do if inst.drawn && rect_contains(inst.vp, mx, my) do return inst.cursor
	return .Arrow
}

// ── What the agent in the next pane is told (side_panes.odin) ────────────────

plugin_tab_side_context :: proc(app: ^App_State, idx: int) -> string {
	if idx < 0 || idx >= app.agent_count do return ""
	inst := row_plugin(&app.agents[idx])
	if inst == nil || inst.running == nil do return ""
	said := plugin_proc_side(inst.running)
	return len(said) > 0 ? plugin_sanitize_side_context(inst.id, said) : ""
}

// ── ⌘K ───────────────────────────────────────────────────────────────────────

plugin_cmd_append :: proc(query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	n := n_in
	plugin_settings_listed()
	for &e, i in g_plugin_set.entries {
		if !e.approved || !e.enabled || n >= len(out) do continue
		if !contains_ci(e.name, query) && !contains_ci(e.id, query) && !contains_ci("plugin", query) do continue
		out[n] = Cmd_Entry{kind = .Plugin, agent_idx = -1, label = e.name, search_idx = i}
		n += 1
	}
	return n
}

plugin_cmd_icon :: proc(entry: Cmd_Entry) -> UI_Icon {
	if entry.search_idx < 0 || entry.search_idx >= len(g_plugin_set.entries) do return .Puzzle
	return g_plugin_set.entries[entry.search_idx].icon
}

// `beside`: in a split with what is open now (⇧Return).
plugin_cmd_execute :: proc(app: ^App_State, entry: Cmd_Entry, beside: bool) {
	if entry.search_idx < 0 || entry.search_idx >= len(g_plugin_set.entries) do return
	now := app.active_agent >= 0 && app.active_agent < app.agent_count ? strings.clone(agent_id(&app.agents[app.active_agent]), context.temp_allocator) : ""
	idx := plugin_open_tab(app, g_plugin_set.entries[entry.search_idx].id)
	if !beside || idx < 0 || len(now) == 0 do return
	other := find_agent_idx_by_id(app, now) // opening it moved the rows
	if si, _ := find_split_for_agent(app, idx); si >= 0 {
		if at, _ := find_split_for_agent(app, other); at == si do return // they are together already
	}
	_ = split_put(app, idx, other, .Right)
}
