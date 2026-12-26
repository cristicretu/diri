package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ── Reasoning effort ────────────────────────────────────────────────────────
// The levels each model supports come from its CLI (Claude `initialize`, Codex
// models_cache.json, agy effort-suffixed model variants); nothing is assumed. `Default`
// sends no effort, so the CLI uses its own setting. A chat keeps its own (chat_effort.odin). For new
// chats the home composer keeps a choice per model; a model never given one follows its provider's
// (Settings › Agents). A level a model lacks runs at Default.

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

// The same, with a word for Default: where it has to be told from no level at all.
effort_key :: proc(e: Effort_Level) -> string {
	return e == .Default ? "default" : effort_wire(e)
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

// ── What new chats start with (main thread), persisted in ~/.diri-odin/effort.json ────

EFFORT_MODELS_CAP :: 64 // the oldest choice goes first

Effort_Model :: struct {
	id:    [160]u8,
	n:     int,
	level: Effort_Level,
}

when ODIN_TEST { // one app per test thread, like the model (model_catalog.odin)
	@(private = "file", thread_local) g_effort_models: [EFFORT_MODELS_CAP]Effort_Model
	@(private = "file", thread_local) g_effort_models_n: int
	@(private = "file", thread_local) g_effort_sel:    [Agent_Provider]Effort_Level
	@(private = "file", thread_local) g_effort_loaded: bool
	@(private = "file", thread_local) g_speed_sel:     [Agent_Provider]Effort_Speed
} else {
	@(private = "file") g_effort_models: [EFFORT_MODELS_CAP]Effort_Model
	@(private = "file") g_effort_models_n: int
	@(private = "file") g_effort_sel:    [Agent_Provider]Effort_Level
	@(private = "file") g_effort_loaded: bool
	@(private = "file") g_speed_sel:     [Agent_Provider]Effort_Speed
}

// A provider's speed: a tier id its CLI listed (codex_modes.odin); empty = standard.
@(private = "file")
Effort_Speed :: struct {
	id: [CODEX_TIER_ID_MAX]u8,
	n:  int,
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
	effort_decode(string(data))
}

effort_decode :: proc(text: string) {
	val, jerr := json.parse_string(text, allocator = context.temp_allocator)
	if jerr != .None do return
	obj, ok := val.(json.Object)
	if !ok do return
	for p in Agent_Provider {
		if e, ok_e := effort_parse(json_obj_str(obj, provider_name(p), "")); ok_e do g_effort_sel[p] = e
	}
	if models, has := obj["models"].(json.Array); has {
		for v in models {
			m, is_o := v.(json.Object)
			if !is_o do continue
			w := json_obj_str(m, "level", "")
			e, ok_e := effort_parse(w)
			if ok_e || w == "default" do effort_model_put(json_obj_str(m, "id", ""), e)
		}
	}
	if speeds, has := obj["speed"].(json.Object); has {
		for p in Agent_Provider {
			id := json_obj_str(speeds, provider_name(p), "")
			if len(id) <= CODEX_TIER_ID_MAX do g_speed_sel[p].n = copy(g_speed_sel[p].id[:], id)
		}
	}
}

// The file: a level per provider, and, oldest first, the models with one of their own.
effort_encode :: proc() -> string {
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
	if g_effort_models_n > 0 {
		strings.write_string(&sb, first ? `"models":[` : `,"models":[`)
		for &m, i in g_effort_models[:g_effort_models_n] {
			strings.write_string(&sb, i == 0 ? `{"id":` : `,{"id":`)
			json_write_str(&sb, string(m.id[:m.n]))
			strings.write_string(&sb, `,"level":`)
			json_write_str(&sb, effort_key(m.level))
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')
	}
	// Added later: an older Diri leaves it out when it writes the file, and every speed is standard again.
	sp := true
	for prov in Agent_Provider {
		sel := &g_speed_sel[prov]
		if sel.n == 0 do continue
		strings.write_string(&sb, sp ? (first ? `"speed":{` : `,"speed":{`) : ",")
		sp, first = false, false
		json_write_str(&sb, provider_name(prov))
		strings.write_byte(&sb, ':')
		json_write_str(&sb, string(sel.id[:sel.n]))
	}
	if !sp do strings.write_byte(&sb, '}')
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

@(private = "file")
effort_save :: proc() {
	when ODIN_TEST do return
	path := effort_path()
	tmp := fmt.tprintf("%s.tmp", path)
	if os.write_entire_file(tmp, transmute([]u8)effort_encode()) == nil do _ = os.rename(tmp, path)
}

@(private = "file")
effort_model_at :: proc(id: string) -> int {
	for &m, i in g_effort_models[:g_effort_models_n] do if string(m.id[:m.n]) == id do return i
	return -1
}

@(private = "file")
effort_model_drop :: proc(i: int) {
	copy(g_effort_models[i:g_effort_models_n], g_effort_models[i + 1:g_effort_models_n])
	g_effort_models_n -= 1
}

@(private = "file")
effort_model_put :: proc(id: string, e: Effort_Level) {
	if len(id) == 0 || len(id) > len(g_effort_models[0].id) do return
	if i := effort_model_at(id); i >= 0 do effort_model_drop(i)
	else if g_effort_models_n == EFFORT_MODELS_CAP do effort_model_drop(0)
	m := &g_effort_models[g_effort_models_n]
	m.n = copy(m.id[:], id)
	m.level = e
	g_effort_models_n += 1
}

effort_clear :: proc() {
	g_effort_models_n = 0
	g_effort_sel = {}
	g_speed_sel = {}
}

// The daemon outlives the app's choices: read the file again.
effort_reload :: proc() {
	when !ODIN_TEST do effort_clear() // tests have no file: what was chosen stays
	g_effort_loaded = false
	effort_load()
}

effort_selected :: proc(p: Agent_Provider) -> Effort_Level {
	effort_load()
	return g_effort_sel[p]
}

// The tier id new chats with `p` start at, "" = never picked (codex_modes.odin).
speed_selected :: proc(p: Agent_Provider) -> string {
	effort_load()
	return string(g_speed_sel[p].id[:g_speed_sel[p].n])
}

speed_select :: proc(p: Agent_Provider, id: string) {
	effort_load()
	if len(id) > CODEX_TIER_ID_MAX || speed_selected(p) == id do return
	g_speed_sel[p].n = copy(g_speed_sel[p].id[:], id)
	effort_save()
}

// Settings, or an agent changing its defaults: every new chat with a model of `p`
// follows it from now on.
effort_select :: proc(p: Agent_Provider, e: Effort_Level) {
	effort_load()
	changed := g_effort_sel[p] != e
	g_effort_sel[p] = e
	for i := g_effort_models_n - 1; i >= 0; i -= 1 {
		m := &g_effort_models[i]
		if model_spec_by_id(string(m.id[:m.n])).provider != p do continue
		effort_model_drop(i)
		changed = true
	}
	if changed do effort_save()
}

// The level new chats with this model start at (the home composer's picker and shortcuts).
effort_choose :: proc(spec: Model_Spec, e: Effort_Level) {
	effort_load()
	if i := effort_model_at(spec.id); i >= 0 && g_effort_models[i].level == e do return
	effort_model_put(spec.id, e)
	effort_save()
}

// The model's own choice, else its provider's, whether or not the model supports it.
effort_remembered :: proc(spec: Model_Spec) -> Effort_Level {
	e := effort_selected(spec.provider)
	if i := effort_model_at(spec.id); i >= 0 do e = g_effort_models[i].level
	return e
}

// The level a new chat with `spec` runs at.
effort_for_spec :: proc(spec: Model_Spec) -> Effort_Level {
	return effort_clamp(spec, effort_remembered(spec))
}

// Clamps a requested level to what the model supports (daemon side).
effort_clamp :: proc(spec: Model_Spec, e: Effort_Level) -> Effort_Level {
	return e in spec.efforts ? e : .Default
}

// What a level costs, said while it is chosen. Claude's own words for Max: no plan publishes a number.
effort_usage_note :: proc(spec: Model_Spec, e: Effort_Level) -> string {
	return spec.provider == .Claude && e == .Max ? "Uses your limits faster than High" : ""
}

// Composer trigger text: the model name, then its level and its speed when they aren't the standard
// ones, in the order the picker says them.
model_trigger_label :: proc(spec: Model_Spec, th: ^Store_Thread) -> string {
	label := spec.label
	if e := chat_effort(th, spec); e != .Default && e != spec.default_effort do label = fmt.tprintf("%s · %s", label, effort_label(e))
	if t, fast := speed_for_spec(spec, th); fast do label = fmt.tprintf("%s · %s", label, t.name) // codex_modes.odin
	return label
}

// Steps reasoning effort down (dir < 0) or up (dir > 0) through the levels `spec` supports.
// `side`: for the side chat. Returns changed = false when the model supports no effort levels or is already at the end.
effort_step :: proc(app: ^App_State, spec: Model_Spec, dir: int, side := false) -> (next: Effort_Level, changed: bool) {
	opts: [16]Effort_Level
	n := effort_options(spec, &opts)
	if n <= 1 || dir == 0 do return .Default, false
	cur := side ? chat_effort(side_settings(), spec) : effort_current(app, spec)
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
	if side do side_effort_pick(spec, opts[ni]) // side_chat.odin
	else do effort_pick(app, spec, opts[ni])
	return opts[ni], true
}

@(private = "file")
g_effort_toast: struct {
	buf:   [80]u8,
	n:     int,
	timer: f32,
}

effort_toast_show :: proc(e: Effort_Level, spec: Model_Spec = {}) {
	lbl := fmt.bprintf(g_effort_toast.buf[:], "%s effort", effort_label(e))
	if len(effort_usage_note(spec, e)) > 0 do lbl = fmt.bprintf(g_effort_toast.buf[:], "%s effort uses your limits faster", effort_label(e))
	g_effort_toast.n = len(lbl)
	g_effort_toast.timer = 1.15
}

effort_toast_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top_y, dt: f32) -> bool {
	if g_effort_toast.timer <= 0 || g_effort_toast.n <= 0 do return false
	g_effort_toast.timer = max(0, g_effort_toast.timer - dt)
	notice_capsule_draw(dl, th, sheet, top_y, string(g_effort_toast.buf[:g_effort_toast.n]), g_effort_toast.timer)
	return g_effort_toast.timer > 0
}
