package cua

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// SESSION-OWNED VIRTUAL DISPLAYS (macOS CGVirtualDisplay; stubs elsewhere)
//
// Lets an agent host desktop windows on an isolated offscreen virtual display
// with zero focus steal and zero physical cursor movement, while guaranteeing
// deterministic teardown on session release, idle reap, or process exit.
// ═════════════════════════════════════════════════════════════════════════════

MAX_VIRTUAL_DISPLAYS :: 8

Virtual_Display_Info :: struct {
	display_id:  u32,
	width:       i32,
	height:      i32,
	origin_x:    f32,
	origin_y:    f32,
	hi_dpi:      bool,
	name:        string,
	owner_agent: string,
	surface_id:  string,
}

Virtual_Display_Owner :: struct {
	active:       bool,
	display_id:   u32,
	width:        i32,
	height:       i32,
	origin_x:     f32,
	origin_y:     f32,
	hi_dpi:       bool,
	name:         string,
	agent_id:     string,
	surface_id:   string,
	last_used_at: time.Time,
}

// Dependency-injection table so unit tests can simulate unavailability,
// lifecycle, ownership/cleanup, and error paths deterministically.
Virtual_Display_Ops :: struct {
	available:   proc() -> bool,
	create:      proc(width, height: i32, name: string, allocator := context.temp_allocator) -> (info: Virtual_Display_Info, ok: bool, err: string),
	list:        proc(allocator := context.temp_allocator) -> []Virtual_Display_Info,
	remove:      proc(display_id: u32, allocator := context.temp_allocator) -> (ok: bool, err: string),
	remove_all:  proc(),
	move_window: proc(pid: i32, window_id, display_id: u32, allocator := context.temp_allocator) -> (ok: bool, err: string),
}

@(private = "file")
g_vdisp_ops_override: ^Virtual_Display_Ops

@(private = "file")
g_vdisp_live_count: int // atomic hint so cua_list_surfaces pays 0 cost when no virtual display exists

vdisp_set_ops_override :: proc(ops: ^Virtual_Display_Ops) -> ^Virtual_Display_Ops {
	prev := g_vdisp_ops_override
	g_vdisp_ops_override = ops
	return prev
}

@(private = "file")
vdisp_native_available :: proc() -> bool {
	return cua_hal_virtual_display_available()
}

@(private = "file")
vdisp_native_create :: proc(width, height: i32, name: string, allocator := context.temp_allocator) -> (info: Virtual_Display_Info, ok: bool, err: string) {
	raw: Cua_Virtual_Display_Info
	ebuf: [160]u8
	cname := len(name) > 0 ? strings.clone_to_cstring(name, context.temp_allocator) : cstring(nil)
	if !cua_hal_virtual_display_create(width, height, cname, &raw, &ebuf[0], i32(len(ebuf))) {
		msg := cstr_buf_to_string(ebuf[:])
		if len(msg) == 0 do msg = "failed to create virtual display"
		return {}, false, strings.clone(msg, allocator)
	}
	info = Virtual_Display_Info{
		display_id = raw.display_id,
		width      = raw.width,
		height     = raw.height,
		origin_x   = raw.origin_x,
		origin_y   = raw.origin_y,
		hi_dpi     = raw.hi_dpi,
		name       = strings.clone(cstr_buf_to_string(raw.name[:]), allocator),
	}
	return info, true, ""
}

@(private = "file")
vdisp_native_list :: proc(allocator := context.temp_allocator) -> []Virtual_Display_Info {
	raw: [MAX_VIRTUAL_DISPLAYS]Cua_Virtual_Display_Info
	n := cua_hal_virtual_display_list(&raw[0], i32(len(raw)))
	if n <= 0 do return nil
	out := make([]Virtual_Display_Info, int(n), allocator)
	for i in 0 ..< int(n) {
		out[i] = Virtual_Display_Info{
			display_id = raw[i].display_id,
			width      = raw[i].width,
			height     = raw[i].height,
			origin_x   = raw[i].origin_x,
			origin_y   = raw[i].origin_y,
			hi_dpi     = raw[i].hi_dpi,
			name       = strings.clone(cstr_buf_to_string(raw[i].name[:]), allocator),
		}
	}
	return out
}

@(private = "file")
vdisp_native_remove :: proc(display_id: u32, allocator := context.temp_allocator) -> (ok: bool, err: string) {
	ebuf: [160]u8
	if !cua_hal_virtual_display_remove(display_id, &ebuf[0], i32(len(ebuf))) {
		msg := cstr_buf_to_string(ebuf[:])
		if len(msg) == 0 do msg = "failed to remove virtual display"
		return false, strings.clone(msg, allocator)
	}
	return true, ""
}

@(private = "file")
vdisp_native_remove_all :: proc() {
	cua_hal_virtual_display_remove_all()
}

@(private = "file")
vdisp_native_move_window :: proc(pid: i32, window_id, display_id: u32, allocator := context.temp_allocator) -> (ok: bool, err: string) {
	ebuf: [160]u8
	if !cua_hal_move_window_to_display(pid, window_id, display_id, &ebuf[0], i32(len(ebuf))) {
		msg := cstr_buf_to_string(ebuf[:])
		if len(msg) == 0 do msg = "failed to move window to virtual display"
		return false, strings.clone(msg, allocator)
	}
	return true, ""
}

vdisp_ops_native :: proc() -> Virtual_Display_Ops {
	return Virtual_Display_Ops{
		available   = vdisp_native_available,
		create      = vdisp_native_create,
		list        = vdisp_native_list,
		remove      = vdisp_native_remove,
		remove_all  = vdisp_native_remove_all,
		move_window = vdisp_native_move_window,
	}
}

@(private = "file")
vdisp_effective_ops :: proc() -> Virtual_Display_Ops {
	if g_vdisp_ops_override != nil do return g_vdisp_ops_override^
	return vdisp_ops_native()
}

vdisp_is_available :: proc() -> bool {
	ops := vdisp_effective_ops()
	if ops.available == nil do return false
	return ops.available()
}

@(private = "file")
vdisp_clear_owner_slot :: proc(slot: ^Virtual_Display_Owner) {
	if slot == nil || !slot.active do return
	delete(slot.name)
	delete(slot.agent_id)
	delete(slot.surface_id)
	slot^ = {}
	sync.atomic_sub(&g_vdisp_live_count, 1)
}

vdisp_active_count :: proc(sm: ^Session_Manager) -> int {
	if sm == nil do return 0
	n := 0
	for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
		if sm.virtual_displays[i].active do n += 1
	}
	return n
}

vdisp_find_owner :: proc(sm: ^Session_Manager, display_id: u32) -> ^Virtual_Display_Owner {
	if sm == nil || display_id == 0 do return nil
	for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
		if sm.virtual_displays[i].active && sm.virtual_displays[i].display_id == display_id {
			return &sm.virtual_displays[i]
		}
	}
	return nil
}

// Returns the virtual display ID hosting a window at CG bounds `(x, y, w, h)`, or 0.
// Zero-overhead fast path when no virtual display is active.
vdisp_id_for_window_rect :: proc(x, y, w, h: f32) -> u32 {
	if sync.atomic_load(&g_vdisp_live_count) <= 0 do return 0
	ops := vdisp_effective_ops()
	if ops.list == nil do return 0
	list := ops.list(context.temp_allocator)
	cx := x + w * 0.5
	cy := y + h * 0.5
	for d in list {
		if d.width <= 0 || d.height <= 0 do continue
		if cx >= d.origin_x && cx < d.origin_x + f32(d.width) &&
		   cy >= d.origin_y && cy < d.origin_y + f32(d.height) {
			return d.display_id
		}
	}
	return 0
}

// Creates a session-owned virtual display and records its owner in `sm`.
vdisp_create :: proc(
	sm: ^Session_Manager,
	width: i32,
	height: i32,
	name: string,
	agent_id: string,
	surface_id := "",
	allocator := context.temp_allocator,
) -> (info: Virtual_Display_Info, ok: bool, err: string) {
	ops := vdisp_effective_ops()
	if ops.create == nil {
		return {}, false, strings.clone("virtual display backend not configured", allocator)
	}
	eff_agent := len(agent_id) > 0 ? agent_id : DEFAULT_AGENT_ID

	free_idx := -1
	if sm != nil {
		for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
			if !sm.virtual_displays[i].active {
				free_idx = i
				break
			}
		}
		if free_idx < 0 {
			return {}, false, fmt.aprintf("all %d virtual display slots are in use", MAX_VIRTUAL_DISPLAYS, allocator = allocator)
		}
	}

	created, cok, cerr := ops.create(width, height, name, allocator)
	if !cok {
		return {}, false, cerr
	}
	created.owner_agent = strings.clone(eff_agent, allocator)
	if len(surface_id) > 0 {
		created.surface_id = strings.clone(surface_id, allocator)
	}

	if sm != nil && free_idx >= 0 {
		slot := &sm.virtual_displays[free_idx]
		slot^ = Virtual_Display_Owner{
			active       = true,
			display_id   = created.display_id,
			width        = created.width,
			height       = created.height,
			origin_x     = created.origin_x,
			origin_y     = created.origin_y,
			hi_dpi       = created.hi_dpi,
			name         = strings.clone(created.name),
			agent_id     = strings.clone(eff_agent),
			surface_id   = len(surface_id) > 0 ? strings.clone(surface_id) : "",
			last_used_at = time.now(),
		}
		sync.atomic_add(&g_vdisp_live_count, 1)
	}
	return created, true, ""
}

// Lists currently live virtual displays merged with session ownership metadata,
// pruning any tracked slot that macOS terminated externally.
vdisp_list :: proc(sm: ^Session_Manager, allocator := context.temp_allocator) -> []Virtual_Display_Info {
	ops := vdisp_effective_ops()
	live := ops.list != nil ? ops.list(context.temp_allocator) : nil

	if sm != nil {
		for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
			slot := &sm.virtual_displays[i]
			if !slot.active do continue
			still_live := false
			for d in live {
				if d.display_id == slot.display_id {
					still_live = true
					slot.width = d.width
					slot.height = d.height
					slot.origin_x = d.origin_x
					slot.origin_y = d.origin_y
					break
				}
			}
			if !still_live {
				vdisp_clear_owner_slot(slot)
			}
		}
	}

	if len(live) == 0 do return nil
	out := make([]Virtual_Display_Info, len(live), allocator)
	for d, idx in live {
		item := Virtual_Display_Info{
			display_id = d.display_id,
			width      = d.width,
			height     = d.height,
			origin_x   = d.origin_x,
			origin_y   = d.origin_y,
			hi_dpi     = d.hi_dpi,
			name       = strings.clone(d.name, allocator),
		}
		if slot := vdisp_find_owner(sm, d.display_id); slot != nil {
			item.owner_agent = strings.clone(slot.agent_id, allocator)
			item.surface_id = strings.clone(slot.surface_id, allocator)
		}
		out[idx] = item
	}
	return out
}

// Removes a virtual display after verifying ownership.
vdisp_remove :: proc(
	sm: ^Session_Manager,
	display_id: u32,
	agent_id := "",
	allocator := context.temp_allocator,
) -> (ok: bool, err: string) {
	if display_id == 0 {
		return false, strings.clone("display_id is required", allocator)
	}
	slot := vdisp_find_owner(sm, display_id)
	if slot != nil && len(agent_id) > 0 && len(slot.agent_id) > 0 && slot.agent_id != agent_id {
		return false, fmt.aprintf("virtual display %d is owned by %s", display_id, slot.agent_id, allocator = allocator)
	}
	ops := vdisp_effective_ops()
	if ops.remove == nil {
		return false, strings.clone("virtual display backend not configured", allocator)
	}
	rok, rerr := ops.remove(display_id, allocator)
	if !rok do return false, rerr
	if slot != nil {
		vdisp_clear_owner_slot(slot)
	}
	return true, ""
}

// Binds an existing virtual display to `surface_id` so releasing/closing the surface
// automatically tears down the virtual display.
vdisp_bind_surface :: proc(
	sm: ^Session_Manager,
	display_id: u32,
	surface_id: string,
	agent_id := "",
	allocator := context.temp_allocator,
) -> (ok: bool, err: string) {
	if sm == nil || display_id == 0 || len(surface_id) == 0 do return true, ""
	slot := vdisp_find_owner(sm, display_id)
	if slot == nil do return true, ""
	if len(agent_id) > 0 && len(slot.agent_id) > 0 && slot.agent_id != agent_id {
		return false, fmt.aprintf("virtual display %d is owned by %s", display_id, slot.agent_id, allocator = allocator)
	}
	if slot.surface_id != surface_id {
		delete(slot.surface_id)
		slot.surface_id = strings.clone(surface_id)
	}
	slot.last_used_at = time.now()
	return true, ""
}

vdisp_touch_surface :: proc(sm: ^Session_Manager, surface_id: string) {
	if sm == nil || len(surface_id) == 0 do return
	now := time.now()
	for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
		slot := &sm.virtual_displays[i]
		if slot.active && slot.surface_id == surface_id {
			slot.last_used_at = now
		}
	}
}

// Automatically tears down every virtual display bound to `surface_id` (called on session release).
vdisp_release_for_surface :: proc(sm: ^Session_Manager, surface_id: string) -> int {
	if sm == nil || len(surface_id) == 0 do return 0
	ops := vdisp_effective_ops()
	removed := 0
	for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
		slot := &sm.virtual_displays[i]
		if !slot.active || slot.surface_id != surface_id do continue
		did := slot.display_id
		if ops.remove != nil {
			_, _ = ops.remove(did, context.temp_allocator)
		}
		vdisp_clear_owner_slot(slot)
		removed += 1
	}
	return removed
}

// Reaps any standalone or bound virtual display idle longer than `max_idle`.
vdisp_release_idle :: proc(sm: ^Session_Manager, max_idle: time.Duration, skip_surface := "") -> int {
	if sm == nil || max_idle <= 0 do return 0
	ops := vdisp_effective_ops()
	now := time.now()
	removed := 0
	for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
		slot := &sm.virtual_displays[i]
		if !slot.active do continue
		if len(skip_surface) > 0 && slot.surface_id == skip_surface do continue
		if time.diff(slot.last_used_at, now) >= max_idle {
			did := slot.display_id
			if ops.remove != nil {
				_, _ = ops.remove(did, context.temp_allocator)
			}
			vdisp_clear_owner_slot(slot)
			removed += 1
		}
	}
	return removed
}

// Deterministic teardown of every virtual display owned by `sm` (called on Session_Manager destroy).
vdisp_release_all :: proc(sm: ^Session_Manager) {
	ops := vdisp_effective_ops()
	if sm != nil {
		for i := 0; i < MAX_VIRTUAL_DISPLAYS; i += 1 {
			slot := &sm.virtual_displays[i]
			if !slot.active do continue
			did := slot.display_id
			if ops.remove != nil {
				_, _ = ops.remove(did, context.temp_allocator)
			}
			vdisp_clear_owner_slot(slot)
		}
	}
	if ops.remove_all != nil {
		ops.remove_all()
	}
}

// Moves a desktop window (`win:<wid>` or `mirror:<wid>`) onto `display_id` and binds
// session ownership so releasing/closing the surface tears down the virtual display.
vdisp_move_surface_to_display :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	surface_id: string,
	display_id: u32,
	agent_id := "",
	allocator := context.temp_allocator,
) -> (ok: bool, err: string) {
	if len(surface_id) == 0 {
		return false, strings.clone("surface is required", allocator)
	}
	if display_id == 0 {
		return false, strings.clone("display_id is required", allocator)
	}
	if slot := vdisp_find_owner(sm, display_id); slot != nil && len(agent_id) > 0 && len(slot.agent_id) > 0 && slot.agent_id != agent_id {
		return false, fmt.aprintf("virtual display %d is owned by %s", display_id, slot.agent_id, allocator = allocator)
	}

	info, found := registry_resolve_surface(reg, sm, surface_id, context.temp_allocator)
	if !found {
		return false, fmt.aprintf("surface not found: %s", surface_id, allocator = allocator)
	}
	if info.kind != .Desktop_Window && info.kind != .Iphone_Mirror && info.kind != .Mock_Surface {
		return false, fmt.aprintf("cannot move %s surface %s to a virtual display (desktop windows only)", surface_kind_str(info.kind), surface_id, allocator = allocator)
	}

	ops := vdisp_effective_ops()
	if ops.move_window == nil {
		return false, strings.clone("virtual display backend not configured", allocator)
	}
	mok, merr := ops.move_window(info.pid, info.window_id, display_id, allocator)
	if !mok do return false, merr
	_, berr := vdisp_bind_surface(sm, display_id, surface_id, agent_id, allocator)
	if len(berr) > 0 do return false, berr
	return true, ""
}

vdisp_write_info_json :: proc(sb: ^strings.Builder, d: Virtual_Display_Info) {
	fmt.sbprintf(sb, `{{"display_id":%d,"name":`, d.display_id)
	write_json_string(sb, d.name)
	fmt.sbprintf(sb, `,"width":%d,"height":%d,"origin_x":%.0f,"origin_y":%.0f,"hi_dpi":%s`,
		d.width, d.height, d.origin_x, d.origin_y, d.hi_dpi ? "true" : "false")
	if len(d.owner_agent) > 0 {
		strings.write_string(sb, `,"owner_agent":`)
		write_json_string(sb, d.owner_agent)
	}
	if len(d.surface_id) > 0 {
		strings.write_string(sb, `,"surface":`)
		write_json_string(sb, d.surface_id)
	}
	strings.write_byte(sb, '}')
}
