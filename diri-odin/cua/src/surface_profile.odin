package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"

// =============================================================================
// Surface Capability Profile Cache (Layer 3 — Try-#1 Fast Execution)
// =============================================================================
// Stores per-surface UI interaction capabilities (both pre-warmed defaults for
// major design/spreadsheet/presentation/editor apps AND runtime auto-learned
// profiles discovered whenever Action-#1 escalation succeeds on an unseen app).
// Persisted as compact JSON at `~/.diri-odin/cua_surface_profiles.json`.

Surface_Profile :: struct {
	trusted_canvas_drag:     bool,
	min_drag_ms:             u16,
	canvas_focus_click:      bool,
	wake_paint_on_open:      bool,
	text_enter_double_click: bool,
	atomic_table_paste:      bool,
	switch_settle_ms:        u16,
	escalation_count:        int,
}

@(private = "file")
g_profile_mu: sync.Mutex
@(private = "file")
g_profile_loaded: bool
@(private = "file")
g_profiles: map[string]Surface_Profile
@(private = "file")
g_profile_path_override: string

// Canonical key for a surface: `"web:<host>"` for URLs or `"mac:<app_lower>"` for desktop apps.
surface_profile_key :: proc(app_or_url: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(app_or_url)
	if len(s) == 0 do return ""
	low := strings.to_lower(s, context.temp_allocator)
	if strings.has_prefix(low, "http://") || strings.has_prefix(low, "https://") {
		rest := low[strings.index(low, "://") + 3:]
		if slash := strings.index_byte(rest, '/'); slash >= 0 {
			rest = rest[:slash]
		}
		if colon := strings.index_byte(rest, ':'); colon >= 0 {
			rest = rest[:colon]
		}
		if strings.has_prefix(rest, "www.") {
			rest = rest[4:]
		}
		if len(rest) == 0 do return ""
		return fmt.aprintf("web:%s", rest, allocator = allocator)
	}
	return fmt.aprintf("mac:%s", low, allocator = allocator)
}

// Pre-warmed capability defaults for major UI archetypes (canvas/WebGL, spreadsheets,
// presentation decks, GPU editors) so Try #1 hits max speed from millisecond 0.
surface_profile_builtin :: proc(key: string) -> (p: Surface_Profile, found: bool) {
	switch key {
	case "web:excalidraw.com":
		return Surface_Profile{
			trusted_canvas_drag = true,
			min_drag_ms         = 180,
			canvas_focus_click  = true,
		}, true
	case "web:figma.com":
		return Surface_Profile{
			trusted_canvas_drag     = true,
			min_drag_ms             = 160,
			canvas_focus_click      = true,
			wake_paint_on_open      = true,
			text_enter_double_click = true,
		}, true
	case "web:tldraw.com", "web:miro.com":
		return Surface_Profile{
			trusted_canvas_drag = true,
			min_drag_ms         = 160,
			canvas_focus_click  = true,
		}, true
	case "mac:numbers", "mac:microsoft excel":
		return Surface_Profile{
			atomic_table_paste = true,
			switch_settle_ms   = 160,
		}, true
	case "mac:keynote", "mac:microsoft powerpoint":
		return Surface_Profile{
			text_enter_double_click = true,
			switch_settle_ms        = 120,
		}, true
	case "mac:zed":
		return Surface_Profile{
			switch_settle_ms = 120,
		}, true
	}
	return {}, false
}

@(private = "file")
surface_profile_store_path :: proc(allocator := context.temp_allocator) -> string {
	if len(g_profile_path_override) > 0 {
		return strings.clone(g_profile_path_override, allocator)
	}
	home := os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do home = os.get_env("USERPROFILE", context.temp_allocator)
	if len(home) == 0 do return ""
	p, _ := filepath.join({home, ".diri-odin", "cua_surface_profiles.json"}, allocator)
	return p
}

surface_profile_set_store_path_for_test :: proc(path: string) {
	sync.mutex_lock(&g_profile_mu)
	defer sync.mutex_unlock(&g_profile_mu)
	if len(g_profile_path_override) > 0 {
		delete(g_profile_path_override)
		g_profile_path_override = ""
	}
	if len(path) > 0 {
		g_profile_path_override = strings.clone(path)
	}
	for k in g_profiles {
		delete(k)
	}
	delete(g_profiles)
	g_profiles = {}
	g_profile_loaded = false
}

@(private = "file")
surface_profile_load_locked :: proc() {
	if g_profile_loaded do return
	g_profile_loaded = true
	path := surface_profile_store_path(context.temp_allocator)
	if len(path) == 0 do return
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_obj := val.(json.Object)
	if !is_obj do return
	for k, v in root {
		po, ok_o := v.(json.Object)
		if !ok_o do continue
		p := Surface_Profile{
			trusted_canvas_drag     = jbool(po, "trusted_canvas_drag", false),
			min_drag_ms             = u16(clamp(jint(po, "min_drag_ms", 0), 0, 2000)),
			canvas_focus_click      = jbool(po, "canvas_focus_click", false),
			wake_paint_on_open      = jbool(po, "wake_paint_on_open", false),
			text_enter_double_click = jbool(po, "text_enter_double_click", false),
			atomic_table_paste      = jbool(po, "atomic_table_paste", false),
			switch_settle_ms        = u16(clamp(jint(po, "switch_settle_ms", 0), 0, 2000)),
			escalation_count        = jint(po, "escalation_count", 0),
		}
		g_profiles[strings.clone(k)] = p
	}
}

@(private = "file")
surface_profile_save_locked :: proc() {
	path := surface_profile_store_path(context.temp_allocator)
	if len(path) == 0 do return
	dir := filepath.dir(path)
	if len(dir) > 0 {
		_ = os.make_directory(dir)
	}
	sb := strings.builder_make(0, 1024, context.temp_allocator)
	strings.write_string(&sb, "{\n")
	first := true
	for k, p in g_profiles {
		if !first do strings.write_string(&sb, ",\n")
		first = false
		fmt.sbprintf(
			&sb,
			`  %q: {{"trusted_canvas_drag":%s,"min_drag_ms":%d,"canvas_focus_click":%s,"wake_paint_on_open":%s,"text_enter_double_click":%s,"atomic_table_paste":%s,"switch_settle_ms":%d,"escalation_count":%d}}`,
			k,
			p.trusted_canvas_drag ? "true" : "false",
			p.min_drag_ms,
			p.canvas_focus_click ? "true" : "false",
			p.wake_paint_on_open ? "true" : "false",
			p.text_enter_double_click ? "true" : "false",
			p.atomic_table_paste ? "true" : "false",
			p.switch_settle_ms,
			p.escalation_count,
		)
	}
	strings.write_string(&sb, "\n}\n")
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(sb))
}

// Looks up effective profile for `app_or_url` (learned override merged with builtin defaults).
surface_profile_lookup :: proc(app_or_url: string) -> (p: Surface_Profile, found: bool) {
	key := surface_profile_key(app_or_url, context.temp_allocator)
	if len(key) == 0 do return {}, false
	sync.mutex_lock(&g_profile_mu)
	defer sync.mutex_unlock(&g_profile_mu)
	surface_profile_load_locked()
	if learned, ok := g_profiles[key]; ok {
		return learned, true
	}
	return surface_profile_builtin(key)
}

// Records a newly learned capability escalation for `app_or_url` (merging with any prior
// profile) and persists it atomically so subsequent calls hit max speed on Try #1.
surface_profile_record_escalation :: proc(app_or_url: string, delta: Surface_Profile) -> Surface_Profile {
	key := surface_profile_key(app_or_url, context.temp_allocator)
	if len(key) == 0 do return delta
	sync.mutex_lock(&g_profile_mu)
	defer sync.mutex_unlock(&g_profile_mu)
	surface_profile_load_locked()
	cur, has := g_profiles[key]
	if !has {
		if b, ok_b := surface_profile_builtin(key); ok_b {
			cur = b
		}
	}
	if delta.trusted_canvas_drag do cur.trusted_canvas_drag = true
	if delta.min_drag_ms > cur.min_drag_ms do cur.min_drag_ms = delta.min_drag_ms
	if delta.canvas_focus_click do cur.canvas_focus_click = true
	if delta.wake_paint_on_open do cur.wake_paint_on_open = true
	if delta.text_enter_double_click do cur.text_enter_double_click = true
	if delta.atomic_table_paste do cur.atomic_table_paste = true
	if delta.switch_settle_ms > cur.switch_settle_ms do cur.switch_settle_ms = delta.switch_settle_ms
	cur.escalation_count += 1
	if !has {
		g_profiles[strings.clone(key)] = cur
	} else {
		g_profiles[key] = cur
	}
	surface_profile_save_locked()
	return cur
}

// Formats a single-line `[surface_hint: ...]` footer describing actionable Try-#1 affordances
// for the planner (canvas trusted drag, spreadsheet TSV paste, slide placeholder double-click,
// Zed Vim/paste mode, mirrored iOS Device Hub loops). Returns "" for plain surfaces (0 token tax).
surface_profile_format_hint :: proc(
	kind: Surface_Kind,
	app_or_url: string,
	snapshot_text: string,
	allocator := context.temp_allocator,
) -> string {
	prof, has_prof := surface_profile_lookup(app_or_url)
	key := surface_profile_key(app_or_url, context.temp_allocator)
	is_mirror := kind == .Iphone_Mirror || key == "mac:device hub" || key == "mac:iphone mirroring"

	parts := make([dynamic]string, 0, 6, context.temp_allocator)
	if is_mirror {
		append(&parts, `iphone_mirror(physical_keys_only, harvest_list for multi-page lists, click "<" to exit video/chat, use cua_repl for N-item loops)`)
	}
	if has_prof {
		if prof.trusted_canvas_drag {
			ms := prof.min_drag_ms > 0 ? prof.min_drag_ms : 160
			if prof.canvas_focus_click {
				append(&parts, fmt.tprintf("canvas=auto_trusted_drag(min_drag_ms=%d,focus_click=auto)", ms))
			} else {
				append(&parts, fmt.tprintf("canvas=auto_trusted_drag(min_drag_ms=%d)", ms))
			}
		}
		if prof.atomic_table_paste {
			append(&parts, "table=auto_tsv_paste(pass multi-row TSV/formulas in one fill/type call)")
		}
		if prof.text_enter_double_click {
			append(&parts, "slides=auto_double_click_placeholder")
		}
	}
	if key == "mac:zed" {
		low_snap := strings.to_lower(snapshot_text, context.temp_allocator)
		// Zed's GPUI status bar renders `-- NORMAL --` (OCR occasionally reads `norf` / `normai`).
		if strings.contains(low_snap, "normal") || strings.contains(low_snap, "norf") || strings.contains(low_snap, "normai") {
			append(&parts, "vim=NORMAL(press 'i' before typing/pasting, Esc+Cmd+S to save)")
		}
		append(&parts, "gpu_editor(use paste:true for multi-line code)")
	}

	if len(parts) == 0 do return ""
	sb := strings.builder_make(0, 192, context.temp_allocator)
	strings.write_string(&sb, "[surface_hint: ")
	for p, i in parts {
		if i > 0 do strings.write_string(&sb, "; ")
		strings.write_string(&sb, p)
	}
	strings.write_byte(&sb, ']')
	return strings.clone(strings.to_string(sb), allocator)
}

// Appends `[surface_hint: ...]` to `text` when actionable hints apply and none are already present.
surface_profile_append_hint :: proc(
	text: string,
	kind: Surface_Kind,
	app_or_url: string,
	allocator := context.allocator,
) -> string {
	if strings.contains(text, "[surface_hint:") do return strings.clone(text, allocator)
	hint := surface_profile_format_hint(kind, app_or_url, text, context.temp_allocator)
	if len(hint) == 0 do return strings.clone(text, allocator)
	if len(text) == 0 do return strings.clone(hint, allocator)
	if strings.has_suffix(text, "\n") {
		return fmt.aprintf("%s%s\n", text, hint, allocator = allocator)
	}
	return fmt.aprintf("%s\n%s", text, hint, allocator = allocator)
}
