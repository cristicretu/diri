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
	case "max":     return .Max, true
	case "ultra":   return .Ultra, true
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
	case .Max:     return "max"
	case .Ultra:   return "ultra"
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
	case .XHigh:   return "Extra High"
	case .Max:     return "Max"
	case .Ultra:   return "Ultra"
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

@(private = "file") g_effort_sel:    [Agent_Provider]Effort_Level
@(private = "file") g_effort_loaded: bool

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

// ── Model picker: reasoning column ──────────────────────────────────────────
// The picker lists models on the left; when any listed model has levels, a column on the
// right lists the levels of the highlighted model (as T3 Code's picker does).

MODEL_PICKER_COL_W  :: 248.0
EFFORT_PICKER_COL_W :: 156.0
EFFORT_HEADER_H     :: 26.0

model_picker_has_efforts :: proc(cat: []Model_Spec) -> bool {
	for m in cat do if m.efforts != {} do return true
	return false
}

model_picker_width :: proc(cat: []Model_Spec) -> f32 {
	return model_picker_has_efforts(cat) ? MODEL_PICKER_COL_W + EFFORT_PICKER_COL_W : MODEL_PICKER_COL_W
}

// Height the reasoning column needs (0 when no model has levels).
effort_column_height :: proc(cat: []Model_Spec) -> f32 {
	most := 0
	for m in cat {
		opts: [16]Effort_Level
		most = max(most, effort_options(m, &opts))
	}
	return most > 0 ? 6 + EFFORT_HEADER_H + f32(most) * 32 + 6 : 0
}

model_picker_row_rect :: proc(popup: Rect, i: int) -> Rect {
	return Rect{popup.x + 6, popup.y + 6 + f32(i) * 32, MODEL_PICKER_COL_W - 12, 30}
}

// Which model the column describes: the highlighted row, else the selected one.
model_picker_column_model :: proc(cat: []Model_Spec, roving, selected: int) -> int {
	if roving >= 0 && roving < len(cat) do return roving
	if selected >= 0 && selected < len(cat) do return selected
	return -1
}

@(private = "file")
effort_row_rect :: proc(popup: Rect, k: int) -> Rect {
	x := popup.x + MODEL_PICKER_COL_W
	return Rect{x + 6, popup.y + 6 + EFFORT_HEADER_H + f32(k) * 32, popup.w - MODEL_PICKER_COL_W - 12, 30}
}

effort_column_hit :: proc(popup: Rect, spec: Model_Spec, x, y: f32) -> (Effort_Level, bool) {
	if popup.w <= MODEL_PICKER_COL_W do return .Default, false
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)
	for k in 0 ..< n {
		if rect_contains(effort_row_rect(popup, k), x, y) do return opts[k], true
	}
	return .Default, false
}

draw_effort_column :: proc(dl: ^Draw_List, popup: Rect, spec: Model_Spec, mx, my: f32, th: ^Theme, pt: f32) {
	if popup.w <= MODEL_PICKER_COL_W do return
	cx := popup.x + MODEL_PICKER_COL_W
	draw_rect(dl, Rect{cx, popup.y + 8, 1, popup.h - 16}, th.border)
	hdr := Rect{cx + 16, popup.y + 6, popup.w - MODEL_PICKER_COL_W - 24, EFFORT_HEADER_H}
	draw_text_ellipsized(dl, "Reasoning", hdr.x, hdr, hdr.w, pt - 1.5, th.text_muted, .Regular)
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)
	if n == 0 {
		r := Rect{cx + 16, popup.y + 6 + EFFORT_HEADER_H, hdr.w, 30}
		draw_text_ellipsized(dl, "Not adjustable", r.x, r, r.w, pt - 0.5, th.text_muted, .Regular)
		return
	}
	cur := effort_clamp(spec, effort_selected(spec.provider))
	if cur == .Default do cur = spec.default_effort
	for k in 0 ..< n {
		ir := effort_row_rect(popup, k)
		hov := rect_contains(ir, mx, my)
		if hov do draw_rect(dl, ir, th.hover_fill, 15.0)
		label := effort_label(opts[k])
		draw_text_ellipsized(dl, label, ir.x + 10, ir, max(0, ir.w - 34), pt, (hov || opts[k] == cur) ? th.text : th.text_secondary, .Regular)
		if opts[k] == cur do draw_check_icon(dl, ir.x + ir.w - 14.0, ir.y + 15.0, th.text_secondary)
	}
}

// Composer trigger text: the model name, plus the level when one is chosen.
model_trigger_label :: proc(spec: Model_Spec) -> string {
	e := effort_for_spec(spec)
	if e == .Default || e == spec.default_effort do return spec.label
	return fmt.tprintf("%s · %s", spec.label, effort_label(e))
}
