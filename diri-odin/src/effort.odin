package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ── Reasoning effort ────────────────────────────────────────────────────────
// The levels each model supports come from its CLI (Claude `initialize`, Codex
// models_cache.json, agy effort-suffixed model variants); nothing is assumed. `Default`
// sends no effort, so the CLI uses its own setting. The composer keeps one choice per
// provider; a model that lacks the chosen level runs at Default.

Effort_Level :: enum u8 {
	Default,
	Off, // Codex "none"
	Minimal,
	Low,
	Medium,
	High,
	XHigh,
	Max,
	Ultra,
	Persistent,
}

Effort_Set :: bit_set[Effort_Level; u16]

effort_parse :: proc(s: string) -> (Effort_Level, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "none":    return .Off, true
	case "minimal": return .Minimal, true
	case "low":     return .Low, true
	case "medium":  return .Medium, true
	case "high":    return .High, true
	case "xhigh":   return .XHigh, true
	case "max":        return .Max, true
	case "ultra":      return .Ultra, true
	case "persistent": return .Persistent, true
	}
	return .Default, false
}

// The value the CLIs accept; "" for Default.
effort_wire :: proc(e: Effort_Level) -> string {
	switch e {
	case .Default: return ""
	case .Off:     return "none"
	case .Minimal: return "minimal"
	case .Low:     return "low"
	case .Medium:  return "medium"
	case .High:    return "high"
	case .XHigh:   return "xhigh"
	case .Max:        return "max"
	case .Ultra:      return "ultra"
	case .Persistent: return "persistent"
	}
	return ""
}

effort_label :: proc(e: Effort_Level) -> string {
	switch e {
	case .Default: return "Default"
	case .Off:     return "Off"
	case .Minimal: return "Minimal"
	case .Low:     return "Low"
	case .Medium:  return "Medium"
	case .High:    return "High"
	case .XHigh:   return "Extra high"
	case .Max:        return "Max"
	case .Ultra:      return "Ultra"
	case .Persistent: return "Persistent"
	}
	return ""
}

// Picker rows for a model: Default first, then its levels low to high. Empty when the
// model reports no levels.
effort_options :: proc(spec: Model_Spec, out: ^[16]Effort_Level) -> int {
	if spec.efforts == {} do return 0
	n := 0
	// A model whose plain ID already runs at a level (agy variants) lists only its levels.
	if spec.default_effort == .Default {
		out[n] = .Default
		n += 1
	}
	for e in Effort_Level {
		if e != .Default && e in spec.efforts {
			out[n] = e
			n += 1
		}
	}
	return n
}

// ── Composer choice (main thread), persisted in ~/.diri-odin/effort.json ────

when ODIN_TEST { // one app per test thread, like the model (model_catalog.odin)
	@(private = "file", thread_local) g_effort_sel:    [Agent_Provider]Effort_Level
	@(private = "file", thread_local) g_effort_loaded: bool
} else {
	@(private = "file") g_effort_sel:    [Agent_Provider]Effort_Level
	@(private = "file") g_effort_loaded: bool
}

@(private = "file")
effort_path :: proc() -> string {
	return fmt.tprintf("%s/effort.json", diri_ensure_data_dir())
}

@(private = "file")
effort_load :: proc() {
	if g_effort_loaded do return
	g_effort_loaded = true
	when ODIN_TEST do return
	data, err := os.read_entire_file_from_path(effort_path(), context.temp_allocator)
	if err != nil do return
	val, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return
	obj, ok := val.(json.Object)
	if !ok do return
	for p in Agent_Provider {
		if e, ok_e := effort_parse(json_obj_str(obj, provider_name(p), "")); ok_e do g_effort_sel[p] = e
	}
}

// The daemon outlives the app's choices: read the file again.
effort_reload :: proc() {
	g_effort_loaded = false
	effort_load()
}

effort_selected :: proc(p: Agent_Provider) -> Effort_Level {
	effort_load()
	return g_effort_sel[p]
}

effort_select :: proc(p: Agent_Provider, e: Effort_Level) {
	effort_load()
	if g_effort_sel[p] == e do return
	g_effort_sel[p] = e
	when ODIN_TEST do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_byte(&sb, '{')
	first := true
	for prov in Agent_Provider {
		if g_effort_sel[prov] == .Default do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, provider_name(prov))
		strings.write_byte(&sb, ':')
		json_write_str(&sb, effort_wire(g_effort_sel[prov]))
	}
	strings.write_string(&sb, "}\n")
	path := effort_path()
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(sb)) == nil do _ = os.rename(tmp, path)
}

// The level a send with `spec` uses: the provider's choice when the model supports it.
effort_for_spec :: proc(spec: Model_Spec) -> Effort_Level {
	e := effort_selected(spec.provider)
	return e in spec.efforts ? e : .Default
}

// Clamps a requested level to what the model supports (daemon side).
effort_clamp :: proc(spec: Model_Spec, e: Effort_Level) -> Effort_Level {
	return e in spec.efforts ? e : .Default
}

// Composer trigger text: the model name, plus the level when one is chosen.
model_trigger_label :: proc(spec: Model_Spec) -> string {
	e := effort_for_spec(spec)
	if e == .Default || e == spec.default_effort do return spec.label
	return fmt.tprintf("%s · %s", spec.label, effort_label(e))
}

// Steps reasoning effort down (dir < 0) or up (dir > 0) through the levels `spec` supports.
// Returns changed = false when the model supports no effort levels or is already at the end.
effort_step :: proc(spec: Model_Spec, dir: int) -> (next: Effort_Level, changed: bool) {
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)
	if n <= 1 || dir == 0 do return .Default, false
	cur := effort_for_spec(spec)
	if cur == .Default && spec.default_effort != .Default {
		cur = spec.default_effort
	}
	idx := 0
	for i in 0 ..< n {
		if opts[i] == cur {
			idx = i
			break
		}
	}
	step := dir > 0 ? 1 : -1
	ni := clamp(idx + step, 0, n - 1)
	if ni == idx do return opts[idx], false
	effort_select(spec.provider, opts[ni])
	return opts[ni], true
}

@(private = "file")
g_effort_toast: struct {
	buf:   [64]u8,
	n:     int,
	timer: f32,
}

effort_toast_show :: proc(e: Effort_Level) {
	lbl := fmt.bprintf(g_effort_toast.buf[:], "%s effort", effort_label(e))
	g_effort_toast.n = len(lbl)
	g_effort_toast.timer = 1.15
}

effort_toast_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top_y, dt: f32) -> bool {
	if g_effort_toast.timer <= 0 || g_effort_toast.n <= 0 do return false
	g_effort_toast.timer = max(0, g_effort_toast.timer - dt)
	notice_capsule_draw(dl, th, sheet, top_y, string(g_effort_toast.buf[:g_effort_toast.n]), g_effort_toast.timer)
	return g_effort_toast.timer > 0
}
