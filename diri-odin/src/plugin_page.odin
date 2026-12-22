package diri

// ═════════════════════════════════════════════════════════════════════════════
// FIRST-CLASS PLUGIN TAB & SPLIT-PANE HOST (Session_Kind.Plugin)
//
// Plugins live as native sidebar tabs alongside Chat, Terminal, Browser, Note,
// and Changes (.Diff). Every plugin tab:
//   - Renders inside Diri's native pane viewport under toolbar_pane_header
//     (zero custom top toolbar, zero overlay sheet, zero traffic-light overlap).
//   - Can be pinned, reordered, dragged into splits (⌘D / drop zones), closed
//     with ⌘W, undone with ⌘Z, navigated via Back/Forward, and restored on restart.
//   - Exports sanitized side-pane context to adjacent Chat/Terminal agents.
// ═════════════════════════════════════════════════════════════════════════════

import "core:fmt"
import "core:strings"

PLUGIN_POOL_MAX :: 16

Plugin_Pool_State :: struct {
	instances: [PLUGIN_POOL_MAX]Plugin_Instance,
	used:      [PLUGIN_POOL_MAX]bool,
}

g_plugin_pool: Plugin_Pool_State

plugin_agent_id_str :: proc(a: ^Agent_Thread) -> string {
	if a == nil || a.plugin_id_len <= 0 do return ""
	return string(a.plugin_id_buf[:a.plugin_id_len])
}

plugin_ui_icon :: proc(plugin_id: string) -> UI_Icon {
	switch plugin_id {
	case "agenda":    return .Calendar
	case "git-graph": return .Git_Branch_02
	}
	return .Package
}

@(private = "file")
plugin_sync_owner_cwd :: proc(app: ^App_State, agent_idx: int, inst: ^Plugin_Instance) {
	if app == nil || inst == nil || agent_idx < 0 || agent_idx >= app.agent_count do return
	a := &app.agents[agent_idx]
	cwd := ""
	// 1. If this plugin is split beside a Chat or Terminal pane, follow that sibling's live cwd first!
	if si, my_pi := find_split_for_agent(app, agent_idx); si >= 0 {
		sp := &app.splits[si]
		for pi in 0 ..< sp.pane_count {
			if pi == my_pi do continue
			oa := sp.panes[pi]
			if oa < 0 || oa >= app.agent_count do continue
			other := &app.agents[oa]
			if other.kind == .Chat {
				if st := app_store_thread_for_agent(app, oa); st != nil && len(st.cwd) > 0 {
					cwd = st.cwd
					break
				}
			} else if other.kind == .Terminal {
				if ts := app_term_for_agent(app, oa); ts != nil && ts.tn.cwd_len > 0 {
					cwd = string(ts.tn.cwd_buf[:ts.tn.cwd_len])
					break
				}
				if other.term_cwd_len > 0 {
					cwd = string(other.term_cwd_buf[:other.term_cwd_len])
					break
				}
			}
			if other.group >= 0 && other.group < app.group_count && app.groups[other.group].path_len > 0 {
				cwd = string(app.groups[other.group].path_buf[:app.groups[other.group].path_len])
				break
			}
		}
	}
	// 2. Otherwise use the plugin tab's own project group path
	if len(cwd) == 0 && a.term_group_path_len > 0 {
		cwd = string(a.term_group_path_buf[:a.term_group_path_len])
	}
	if len(cwd) == 0 && a.group >= 0 && a.group < app.group_count && app.groups[a.group].path_len > 0 {
		cwd = string(app.groups[a.group].path_buf[:app.groups[a.group].path_len])
	}
	n := min(len(cwd), len(inst.owner_cwd_buf))
	if n > 0 do copy(inst.owner_cwd_buf[:n], cwd[:n])
	inst.owner_cwd_len = n
}

@(private = "file")
plugin_alloc_pool_slot :: proc(app: ^App_State, agent_idx: int, plugin_id: string) -> int {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	idx := plugin_lock_find(&lf, plugin_id)
	if idx < 0 do return 0
	e := &lf.entries[idx]
	if !e.approved || !e.enabled do return 0

	slot := -1
	for i in 0 ..< PLUGIN_POOL_MAX {
		if !g_plugin_pool.used[i] { slot = i; break }
	}
	if slot < 0 do return 0

	g_plugin_pool.used[slot] = true
	inst := &g_plugin_pool.instances[slot]
	inst^ = {}
	inst.focused_input = -1
	inst.app = app
	if app != nil && agent_idx >= 0 && agent_idx < app.agent_count {
		plugin_sync_owner_cwd(app, agent_idx, inst)
	}
	_, _ = plugin_instance_load(inst, e, app)
	return slot + 1 // 1-based so zero-initialized Agent_Thread.plugin_slot == 0 means none
}

app_plugin_for_agent :: proc(app: ^App_State, idx: int) -> ^Plugin_Instance {
	if app == nil || idx < 0 || idx >= app.agent_count do return nil
	a := &app.agents[idx]
	if a.kind != .Plugin do return nil

	if a.plugin_slot >= 1 && a.plugin_slot <= PLUGIN_POOL_MAX && g_plugin_pool.used[a.plugin_slot - 1] {
		inst := &g_plugin_pool.instances[a.plugin_slot - 1]
		inst.app = app
		plugin_sync_owner_cwd(app, idx, inst)
		return inst
	}

	pid := plugin_agent_id_str(a)
	if len(pid) == 0 do return nil
	slot1 := plugin_alloc_pool_slot(app, idx, pid)
	if slot1 <= 0 do return nil
	a.plugin_slot = slot1
	inst := &g_plugin_pool.instances[slot1 - 1]
	if !a.named && len(inst.manifest.name) > 0 {
		a.title_len = set_buf(a.title_buf[:], inst.manifest.name)
	}
	return inst
}

plugin_release_agent_slot :: proc(a: ^Agent_Thread) {
	if a == nil || a.kind != .Plugin do return
	if a.plugin_slot >= 1 && a.plugin_slot <= PLUGIN_POOL_MAX && g_plugin_pool.used[a.plugin_slot - 1] {
		plugin_instance_destroy(&g_plugin_pool.instances[a.plugin_slot - 1])
		g_plugin_pool.used[a.plugin_slot - 1] = false
	}
	a.plugin_slot = 0
}

plugin_reload_agent :: proc(app: ^App_State, idx: int) -> bool {
	if app == nil || idx < 0 || idx >= app.agent_count do return false
	a := &app.agents[idx]
	if a.kind != .Plugin do return false
	plugin_release_agent_slot(a)
	inst := app_plugin_for_agent(app, idx)
	diri_os_request_render()
	return inst != nil
}

plugin_find_agent_by_plugin_id :: proc(app: ^App_State, plugin_id: string) -> int {
	if app == nil || len(plugin_id) == 0 do return -1
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if a.kind == .Plugin && plugin_agent_id_str(a) == plugin_id {
			return i
		}
	}
	return -1
}

// Opens (or focuses) a plugin as a first-class Session_Kind.Plugin tab in the sidebar.
plugin_open_tab :: proc(
	app: ^App_State,
	id: string,
	group_idx: int = -2,
	select_now: bool = true,
	force_reload: bool = false,
) -> int {
	if app == nil || len(id) == 0 do return -1
	sched_page_close()

	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	lidx := plugin_lock_find(&lf, id)
	if lidx < 0 do return -1
	e := &lf.entries[lidx]
	if !e.approved || !e.enabled do return -1

	if existing := plugin_find_agent_by_plugin_id(app, id); existing >= 0 {
		if force_reload do _ = plugin_reload_agent(app, existing)
		if select_now do select_agent(app, existing)
		diri_os_request_render()
		return existing
	}

	gidx := group_idx
	if gidx == -2 {
		if app.active_agent >= 0 && app.active_agent < app.agent_count {
			gidx = app.agents[app.active_agent].group
		} else {
			gidx = app.new_chat_group
		}
	}
	if gidx >= 0 {
		if app.group_count > 0 do gidx = clamp(gidx, 0, app.group_count - 1)
		else do gidx = -1
	}

	proj := ""
	if gidx >= 0 && gidx < app.group_count && app.groups[gidx].path_len > 0 {
		proj = string(app.groups[gidx].path_buf[:app.groups[gidx].path_len])
	}

	idx := select_now ? alloc_agent_at_front(app) : app.agent_count
	if idx < 0 || idx >= MAX_AGENTS do return -1
	if !select_now do app.agent_count += 1

	a := &app.agents[idx]
	a^ = Agent_Thread{
		kind         = .Plugin,
		term_slot    = -1,
		browser_slot = -1,
		note_slot    = -1,
		plugin_slot  = 0,
		group        = gidx,
		sort_ts      = diri_now_unix(),
	}
	if len(proj) > 0 {
		a.term_group_path_len = set_buf(a.term_group_path_buf[:], proj)
	}
	a.plugin_id_len = set_buf(a.plugin_id_buf[:], id)
	id_str := fmt.bprintf(a.id_buf[:], "plugin-%s", id)
	a.id_len = len(id_str)
	title := len(e.name) > 0 ? e.name : id
	a.title_len = set_buf(a.title_buf[:], title)

	if select_now {
		_ = app_plugin_for_agent(app, idx)
		expand_project_if_valid(app, gidx)
		select_agent(app, idx)
		diri_os_request_render()
	}
	return idx
}

// Convenience wrapper used by Settings › Plugins, ⌘K, and tests.
plugin_page_open :: proc(app: ^App_State, id: string, force_reload: bool = false) -> bool {
	return plugin_open_tab(app, id, -2, true, force_reload) >= 0
}

// Destroys cached VM instances for `id` (e.g. on disable, uninstall, or re-install).
plugin_page_invalidate :: proc(id: string) {
	for i in 0 ..< PLUGIN_POOL_MAX {
		if g_plugin_pool.used[i] && (g_plugin_pool.instances[i].entry.id == id || g_plugin_pool.instances[i].manifest.id == id) {
			plugin_instance_destroy(&g_plugin_pool.instances[i])
			g_plugin_pool.used[i] = false
		}
	}
	for i in 0 ..< g_app.agent_count {
		a := &g_app.agents[i]
		if a.kind == .Plugin && plugin_agent_id_str(a) == id {
			a.plugin_slot = 0
		}
	}
}

plugin_page_destroy_all :: proc() {
	for i in 0 ..< PLUGIN_POOL_MAX {
		if g_plugin_pool.used[i] {
			plugin_instance_destroy(&g_plugin_pool.instances[i])
			g_plugin_pool.used[i] = false
		}
	}
	plugin_storage_close()
}

// ── Per-Pane Native Rendering & Interaction ──────────────────────────────────

plugin_tab_draw :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	agent_idx: int,
	vp: Rect,
	th: ^Theme,
	mx, my: f32,
	interactive: bool,
) -> bool {
	if vp.w <= 1 || vp.h <= 1 do return false
	// No background fill here: plugins live directly on the inset workspace sheet
	// (surfaces[1]) with no header rule or two-tone toolbar strip, matching Chat & Note.

	inst := app_plugin_for_agent(app, agent_idx)
	if inst == nil {
		msg := "Plugin is disabled or not installed."
		draw_text_ellipsized(dl, msg, vp.x + 24, Rect{vp.x + 24, vp.y + 24, max(80, vp.w - 48), 24}, max(80, vp.w - 48), 13.5, th.text_muted)
		return false
	}

	inst.last_vp = vp
	clicked := inst.pending_click
	cx, cy := inst.click_x, inst.click_y
	inst.pending_click = false

	inst.last_cursor = plugin_instance_render(inst, dl, vp, th, mx, my, clicked, cx, cy, interactive)
	return false
}

plugin_tab_click :: proc(app: ^App_State, agent_idx: int, x, y: f32) -> bool {
	inst := app_plugin_for_agent(app, agent_idx)
	if inst == nil do return false
	inst.focused_input = -1
	inst.pending_click = true
	inst.click_x = x
	inst.click_y = y
	diri_os_request_render()
	return true
}

plugin_tab_scroll :: proc(app: ^App_State, agent_idx: int, x, y, dy: f32) -> bool {
	inst := app_plugin_for_agent(app, agent_idx)
	if inst == nil do return false
	_ = x; _ = y
	max_off := max(f32(0), inst.scroll.content_h - inst.scroll_vp.h)
	inst.scroll.offset = clamp(inst.scroll.offset - dy, 0, max_off)
	diri_os_request_render()
	return true
}

plugin_tab_key :: proc(app: ^App_State, agent_idx: int, ev: Event) -> bool {
	inst := app_plugin_for_agent(app, agent_idx)
	if inst == nil do return false

	// ⌘R reloads the focused plugin VM cleanly without extra toolbar clutter
	if (ev.mods & MOD_CMD) != 0 && ev.key == .R {
		_ = plugin_reload_agent(app, agent_idx)
		return true
	}

	if ev.key == .Escape {
		if inst.focused_input >= 0 {
			inst.focused_input = -1
			diri_os_request_render()
			return true
		}
		return false
	}

	if inst.inputs != nil && inst.focused_input >= 0 && inst.focused_input < PLUGIN_MAX_INPUTS {
		slot := &inst.inputs[inst.focused_input]
		if (ev.mods & MOD_CMD) != 0 && ev.key == .V {
			pbuf: [1024]u8
			pn := diri_os_clipboard_get(raw_data(pbuf[:]), i32(len(pbuf)))
			if pn > 0 {
				if field_append_text(&slot.field, string(pbuf[:pn]), false) {
					slot.changed = true
					diri_os_request_render()
				}
			}
			return true
		}
		if ev.key == .Enter {
			slot.submitted = true
			diri_os_request_render()
			return true
		}
		if field_handle_event(&slot.field, ev) {
			slot.changed = true
			diri_os_request_render()
			return true
		}
	}
	return false
}

plugin_tab_text :: proc(app: ^App_State, agent_idx: int, ev: Event) -> bool {
	inst := app_plugin_for_agent(app, agent_idx)
	if inst == nil || inst.inputs == nil || inst.focused_input < 0 || inst.focused_input >= PLUGIN_MAX_INPUTS do return false
	if ev.text_len <= 0 do return false
	slot := &inst.inputs[inst.focused_input]
	if field_handle_event(&slot.field, ev) {
		slot.changed = true
		diri_os_request_render()
		return true
	}
	return false
}

plugin_tab_cursor :: proc(app: ^App_State, active_si: int, is_home: bool, mx, my: f32) -> Cursor_Kind {
	if app == nil do return .Arrow
	if active_si >= 0 && active_si < MAX_SPLITS && app.splits[active_si].active {
		sp := &app.splits[active_si]
		for pi in 0 ..< sp.pane_count {
			ai := sp.panes[pi]
			if ai < 0 || ai >= app.agent_count || app.agents[ai].kind != .Plugin do continue
			if inst := app_plugin_for_agent(app, ai); inst != nil && rect_contains(inst.last_vp, mx, my) {
				return inst.last_cursor
			}
		}
	} else if !is_home && app.active_agent >= 0 && app.active_agent < app.agent_count && app.agents[app.active_agent].kind == .Plugin {
		if inst := app_plugin_for_agent(app, app.active_agent); inst != nil && rect_contains(inst.last_vp, mx, my) {
			return inst.last_cursor
		}
	}
	return .Arrow
}

// Exported sanitized context for adjacent agents (side_panes.odin).
plugin_tab_side_context :: proc(app: ^App_State, agent_idx: int, allocator := context.temp_allocator) -> string {
	inst := app_plugin_for_agent(app, agent_idx)
	if inst == nil do return ""
	return plugin_instance_side_context(inst, allocator)
}

// Command palette (⌘K) entries for enabled plugins.
plugin_cmd_append :: proc(app: ^App_State, query: string, out: ^[48]Cmd_Entry, n_in: int) -> int {
	_ = app
	n := n_in
	if !g_plugin_set.loaded do plugin_settings_refresh()
	for &e, i in g_plugin_set.entries {
		if !e.approved || !e.enabled do continue
		if n >= len(out) do break
		if contains_ci(e.name, query) || contains_ci(e.id, query) || contains_ci("plugin", query) {
			out[n] = Cmd_Entry{kind = .Plugin, agent_idx = -1, label = e.name, search_idx = i}
			n += 1
		}
	}
	return n
}

plugin_cmd_execute :: proc(app: ^App_State, entry: Cmd_Entry) {
	if entry.search_idx >= 0 && entry.search_idx < len(g_plugin_set.entries) {
		id := strings.clone(g_plugin_set.entries[entry.search_idx].id, context.temp_allocator)
		_ = plugin_open_tab(app, id)
	}
}
