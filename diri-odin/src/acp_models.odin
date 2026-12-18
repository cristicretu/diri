package diri

// The models an agent such as OpenCode, Cursor or Devin offers inside itself.
//
// A model ID "acp:<agent>" runs the agent on its own default; "acp:<agent>/<model>" asks it for
// one model, named the way the agent names it ("acp:opencode/opencode/big-pickle").
//
// Nothing here is hardcoded. The list is what the agent last reported:
//   session/new and session/load answer with it, so one chat with an agent fills its list;
//   `opencode models` prints the same list without starting a session, so OpenCode's is there
//   before the first chat (models_refresh_work).
// It is kept per agent in ~/.diri-odin/agent-models/<agent>.json: the daemon writes, the app reads.
// A model that isn't in the list still works: the agent itself accepts or refuses it.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

Acp_Model :: struct {
	id, name: string,
	efforts:  Effort_Set,
}

// How a session takes a model (the two ways agents have shipped).
Acp_Model_Way :: enum u8 {
	None,   // it offers no choice
	Config, // session/set_config_option
	Set,    // session/set_model
}

Acp_Model_Choice :: struct {
	way:     Acp_Model_Way,
	option:  string, // Config: the option's ID
	current: string,
	models:  [dynamic]Acp_Model,
}

// A session's reasoning effort configOption (ACP category "thought_level").
Acp_Effort_Choice :: struct {
	option:  string,     // configId to send in session/set_config_option
	current: string,     // currentValue reported by the agent
	efforts: Effort_Set, // parsed Effort_Level values offered by options[]
}

// "acp:opencode/opencode/big-pickle" -> "acp:opencode", "opencode/big-pickle".
acp_model_split :: proc(model_id: string) -> (base, model: string) {
	if !strings.has_prefix(model_id, ACP_MODEL_PREFIX) do return model_id, ""
	if i := strings.index_byte(model_id, '/'); i >= 0 do return model_id[:i], model_id[i + 1:]
	return model_id, ""
}

// What a session/new or session/load result offers. Strings point into `res`.
acp_model_choice :: proc(res: json.Object, allocator := context.temp_allocator) -> (c: Acp_Model_Choice) {
	c.models = make([dynamic]Acp_Model, 0, 16, allocator)
	add :: proc(c: ^Acp_Model_Choice, v: json.Value, id_key: string) {
		o, ok := v.(json.Object)
		if !ok do return
		if sub, has := o["options"].(json.Array); has { // a named group of options
			for s in sub do add(c, s, id_key)
			return
		}
		id := json_obj_str(o, id_key, "")
		if len(id) > 0 do append(&c.models, Acp_Model{id = id, name = json_obj_str(o, "name", id)})
	}
	if opts, ok := res["configOptions"].(json.Array); ok {
		for v in opts {
			o, is_o := v.(json.Object)
			if !is_o || json_obj_str(o, "type", "select") != "select" do continue
			id := json_obj_str(o, "id", "")
			if json_obj_str(o, "category", "") != "model" && id != "model" do continue
			c.way, c.option, c.current = .Config, id, json_obj_str(o, "currentValue", "")
			if arr, is_a := o["options"].(json.Array); is_a do for s in arr do add(&c, s, "value")
			return
		}
	}
	if m, ok := res["models"].(json.Object); ok {
		c.way, c.current = .Set, json_obj_str(m, "currentModelId", "")
		if arr, is_a := m["availableModels"].(json.Array); is_a do for s in arr do add(&c, s, "modelId")
	}
	return
}

// Reasoning effort configOption in a session/new, session/load or session/set_config_option result.
// Strings point into `res`.
acp_effort_choice :: proc(res: json.Object) -> (c: Acp_Effort_Choice) {
	add :: proc(c: ^Acp_Effort_Choice, v: json.Value) {
		o, ok := v.(json.Object)
		if !ok do return
		if sub, has := o["options"].(json.Array); has {
			for s in sub do add(c, s)
			return
		}
		val := json_obj_str(o, "value", "")
		if e, ok_e := effort_parse(val); ok_e do c.efforts += {e}
	}
	opts, ok := res["configOptions"].(json.Array)
	if !ok do return
	for v in opts {
		o, is_o := v.(json.Object)
		if !is_o || json_obj_str(o, "type", "select") != "select" do continue
		id := json_obj_str(o, "id", "")
		cat := json_obj_str(o, "category", "")
		if cat != "thought_level" && id != "effort" && id != "thought_level" && id != "reasoning_effort" do continue
		c.option = id
		c.current = json_obj_str(o, "currentValue", "")
		if arr, is_a := o["options"].(json.Array); is_a do for s in arr do add(&c, s)
		return
	}
	return
}

// ── The kept lists ───────────────────────────────────────────────────────────

@(private = "file") ACP_MODELS_FILE_VERSION :: 2

@(private = "file")
Acp_Model_List :: struct {
	agent:           string,
	at:              time.Time, // the file's
	looked:          time.Tick,
	version:         int,
	default_model:   string,
	default_efforts: Effort_Set,
	models:          []Acp_Model,
}
@(private = "file") g_acp_lists:    [dynamic]^Acp_Model_List
@(private = "file") g_acp_lists_mu: sync.Mutex
@(private = "file") ACP_MODELS_LOOK_MS :: 1000

// Lists are never freed: rows and specs point into them. They change a few times a day at most.
@(private = "file")
acp_list_for :: proc(agent: string) -> ^Acp_Model_List {
	for l in g_acp_lists do if l.agent == agent do return l
	al := runtime.heap_allocator()
	if g_acp_lists == nil do g_acp_lists = make([dynamic]^Acp_Model_List, al)
	l := new(Acp_Model_List, al)
	l.agent = strings.clone(agent, al)
	append(&g_acp_lists, l)
	return l
}

@(private = "file")
acp_models_path :: proc(agent: string) -> string {
	return fmt.tprintf("%s/agent-models/%s.json", diri_ensure_data_dir(), agent)
}

@(private = "file")
acp_models_set :: proc(l: ^Acp_Model_List, models: []Acp_Model) {
	al := runtime.heap_allocator()
	out := make([]Acp_Model, len(models), al)
	for m, i in models do out[i] = {id = strings.clone(m.id, al), name = strings.clone(m.name, al), efforts = m.efforts}
	l.models = out
}

@(private = "file")
acp_parse_efforts_arr :: proc(o: json.Object, key: string) -> (efforts: Effort_Set) {
	if lv, has := o[key]; has {
		if arr, is_a := lv.(json.Array); is_a {
			for item in arr {
				if s, is_s := item.(json.String); is_s {
					if e, ok_e := effort_parse(string(s)); ok_e do efforts += {e}
				}
			}
		}
	}
	return
}

@(private = "file")
acp_write_efforts_arr :: proc(sb: ^strings.Builder, efforts: Effort_Set) {
	strings.write_byte(sb, '[')
	first := true
	for e in Effort_Level {
		if e == .Default || e not_in efforts do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, effort_wire(e))
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
acp_models_save_unlocked :: proc(l: ^Acp_Model_List) {
	l.version = ACP_MODELS_FILE_VERSION
	when !ODIN_TEST {
		sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&sb, `{{"version":%d`, ACP_MODELS_FILE_VERSION)
		if len(l.default_model) > 0 {
			strings.write_string(&sb, `,"default_model":`)
			json_write_str(&sb, l.default_model)
		}
		if l.default_efforts != {} {
			strings.write_string(&sb, `,"default_efforts":`)
			acp_write_efforts_arr(&sb, l.default_efforts)
		}
		strings.write_string(&sb, `,"models":[`)
		for m, i in l.models {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"id":`)
			json_write_str(&sb, m.id)
			strings.write_string(&sb, `,"name":`)
			json_write_str(&sb, m.name)
			if m.efforts != {} {
				strings.write_string(&sb, `,"efforts":`)
				acp_write_efforts_arr(&sb, m.efforts)
			}
			strings.write_byte(&sb, '}')
		}
		strings.write_string(&sb, "]}")
		path := acp_models_path(l.agent)
		_ = os.make_directory(fmt.tprintf("%s/agent-models", diri_ensure_data_dir()))
		tmp := fmt.tprintf("%s.%d.tmp", path, os.get_pid())
		if os.write_entire_file(tmp, strings.to_string(sb)) == nil && os.rename(tmp, path) == nil {
			if fi, err := os.stat(path, context.temp_allocator); err == nil do l.at = fi.modification_time
		}
	}
}

@(private = "file")
acp_models_load_unlocked :: proc(l: ^Acp_Model_List) {
	when !ODIN_TEST {
		if l.looked != {} && time.duration_milliseconds(time.tick_since(l.looked)) < ACP_MODELS_LOOK_MS do return
		l.looked = time.tick_now()
		path := acp_models_path(l.agent)
		fi, err := os.stat(path, context.temp_allocator)
		if err != nil || fi.modification_time == l.at do return
		l.at = fi.modification_time
		data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
		if rerr != nil do return
		val, jerr := json.parse(data, allocator = context.temp_allocator)
		root, ok := val.(json.Object)
		if jerr != .None || !ok do return
		l.version = json_obj_int(root, "version", 1)
		if dm := json_obj_str(root, "default_model", ""); len(dm) > 0 {
			l.default_model = strings.clone(dm, runtime.heap_allocator())
		}
		l.default_efforts = acp_parse_efforts_arr(root, "default_efforts")
		c: Acp_Model_Choice
		c.models = make([dynamic]Acp_Model, context.temp_allocator)
		if arr, is_a := root["models"].(json.Array); is_a {
			for v in arr do if o, is_o := v.(json.Object); is_o {
				if id := json_obj_str(o, "id", ""); len(id) > 0 {
					append(&c.models, Acp_Model{
						id      = id,
						name    = json_obj_str(o, "name", id),
						efforts = acp_parse_efforts_arr(o, "efforts"),
					})
				}
			}
		}
		acp_models_set(l, c.models[:])
	}
}

// The models `agent_id` ("opencode") offers. Empty until it has told. Any thread.
acp_models :: proc(agent_id: string) -> []Acp_Model {
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	acp_models_load_unlocked(l)
	return l.models
}

// True when `agent_id`'s cached model list is missing or predates effort metadata.
acp_models_needs_refresh :: proc(agent_id: string) -> bool {
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	acp_models_load_unlocked(l)
	return len(l.models) == 0 || l.version < ACP_MODELS_FILE_VERSION
}

acp_models_for :: proc(model_id: string) -> []Acp_Model {
	base, _ := acp_model_split(model_id)
	if !strings.has_prefix(base, ACP_MODEL_PREFIX) do return nil
	return acp_models(base[len(ACP_MODEL_PREFIX):])
}

// Reasoning effort levels offered by `model_id` ("acp:opencode/..." or bare "acp:opencode").
acp_model_efforts :: proc(model_id: string) -> Effort_Set {
	base, want := acp_model_split(model_id)
	if !strings.has_prefix(base, ACP_MODEL_PREFIX) do return {}
	agent := base[len(ACP_MODEL_PREFIX):]
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent)
	acp_models_load_unlocked(l)
	if len(want) > 0 {
		for m in l.models do if m.id == want do return m.efforts
		if hit := acp_model_match(l.models, want); len(hit) > 0 {
			for m in l.models do if m.id == hit do return m.efforts
		}
		return {}
	}
	if l.default_efforts != {} do return l.default_efforts
	if len(l.default_model) > 0 {
		for m in l.models do if m.id == l.default_model do return m.efforts
	}
	return {}
}

// Keeps what an agent reported. An empty list is no news. When `preserve_efforts` is true
// (e.g. a session's model list that omits per-model variants), earlier efforts stay.
acp_models_keep :: proc(agent_id: string, models: []Acp_Model, preserve_efforts := true) {
	if len(models) == 0 do return
	old := acp_models(agent_id)
	merged := make([]Acp_Model, len(models), context.temp_allocator)
	for m, i in models {
		mm := m
		if preserve_efforts && mm.efforts == {} {
			for o in old do if o.id == mm.id {
				mm.efforts = o.efforts
				break
			}
		}
		merged[i] = mm
	}
	same := len(old) == len(merged)
	if same do for m, i in merged do if old[i] != m do same = false
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	if same && l.version >= ACP_MODELS_FILE_VERSION do return
	acp_models_set(l, merged)
	acp_models_save_unlocked(l)
}

// Records effort levels an active session reported for `model_id` (and optionally as the agent's default).
acp_models_update_efforts :: proc(agent_id, model_id: string, efforts: Effort_Set, is_default := false) {
	if len(agent_id) == 0 || (len(model_id) == 0 && !is_default) do return
	sync.mutex_lock(&g_acp_lists_mu)
	defer sync.mutex_unlock(&g_acp_lists_mu)
	l := acp_list_for(agent_id)
	acp_models_load_unlocked(l)
	changed := false
	if is_default {
		if len(model_id) > 0 && l.default_model != model_id {
			l.default_model = strings.clone(model_id, runtime.heap_allocator())
			l.default_efforts = efforts
			changed = true
		} else if efforts != {} && l.default_efforts != efforts {
			l.default_efforts = efforts
			changed = true
		}
	}
	if len(model_id) > 0 && efforts != {} {
		for m, i in l.models {
			if m.id == model_id {
				if m.efforts != efforts {
					al := runtime.heap_allocator()
					out := make([]Acp_Model, len(l.models), al)
					copy(out, l.models)
					out[i].efforts = efforts
					l.models = out
					changed = true
				}
				break
			}
		}
	}
	if changed do acp_models_save_unlocked(l)
}

// `opencode models`: one ID per line. Names and efforts an earlier session gave stay.
acp_models_keep_lines :: proc(agent_id, text: string) {
	out := make([dynamic]Acp_Model, 0, 64, context.temp_allocator)
	old := acp_models(agent_id)
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		id := strings.trim_space(raw)
		if len(id) == 0 || strings.index_byte(id, '/') <= 0 || strings.contains_any(id, " \t\x1b") do continue
		m := Acp_Model{id = id, name = id}
		for o in old do if o.id == id {
			m.name = o.name
			m.efforts = o.efforts
			break
		}
		append(&out, m)
	}
	acp_models_keep(agent_id, out[:])
}

// `opencode models --verbose`: alternating `provider/model-id` header lines and JSON objects with
// `name`, `providerID` and `variants`. Falls back to `acp_models_keep_lines` on plain output.
acp_models_parse_opencode_verbose :: proc(text: string, old: []Acp_Model, allocator := context.temp_allocator) -> (out: [dynamic]Acp_Model, verbose: bool) {
	out = make([dynamic]Acp_Model, 0, 64, allocator)
	n := len(text)
	pos := 0
	for pos < n {
		// Next header line: provider/model-id
		nl := strings.index_byte(text[pos:], '\n')
		line_end := nl >= 0 ? pos + nl : n
		id := strings.trim_space(text[pos:line_end])
		pos = nl >= 0 ? line_end + 1 : n
		if len(id) == 0 || id[0] == '{' || strings.index_byte(id, '/') <= 0 || strings.contains_any(id, " \t\x1b") do continue
		// Skip whitespace before the JSON block
		jstart := pos
		for jstart < n && (text[jstart] == ' ' || text[jstart] == '\t' || text[jstart] == '\r' || text[jstart] == '\n') do jstart += 1
		if jstart >= n || text[jstart] != '{' do continue
		// Find matching closing '}' respecting JSON strings
		depth := 0
		in_str := false
		esc := false
		jend := -1
		for k in jstart ..< n {
			ch := text[k]
			if in_str {
				if esc {
					esc = false
				} else if ch == '\\' {
					esc = true
				} else if ch == '"' {
					in_str = false
				}
				continue
			}
			if ch == '"' {
				in_str = true
			} else if ch == '{' {
				depth += 1
			} else if ch == '}' {
				depth -= 1
				if depth == 0 {
					jend = k + 1
					break
				}
			}
		}
		if jend < 0 do break
		pos = jend
		verbose = true
		val, jerr := json.parse_string(text[jstart:jend], allocator = context.temp_allocator)
		obj, is_o := val.(json.Object)
		if jerr != .None || !is_o do continue
		name := json_obj_str(obj, "name", "")
		prov := json_obj_str(obj, "providerID", "")
		disp := id
		if len(name) > 0 {
			disp = len(prov) > 0 ? fmt.aprintf("%s/%s", prov, name, allocator = allocator) : strings.clone(name, allocator)
		} else {
			for o in old do if o.id == id && o.name != o.id {
				disp = o.name
				break
			}
		}
		efforts: Effort_Set
		if vv, has := obj["variants"]; has {
			if vo, is_vo := vv.(json.Object); is_vo {
				for vk in vo {
					if e, ok_e := effort_parse(vk); ok_e do efforts += {e}
				}
			}
		}
		append(&out, Acp_Model{id = strings.clone(id, allocator), name = disp, efforts = efforts})
	}
	return
}

// Reads OpenCode's configured default model (`"model": "provider/id"`) from opencode.json, if set.
opencode_config_default_model :: proc(home: string, allocator := context.temp_allocator) -> string {
	if len(home) == 0 do return ""
	cands: [2]string
	nc := 0
	if xdg, ok := os.lookup_env("XDG_CONFIG_HOME", context.temp_allocator); ok && len(xdg) > 1 && strings.has_prefix(xdg, home) {
		cands[nc] = fmt.tprintf("%s/opencode/opencode.json", strings.trim_right(xdg, "/"))
		nc += 1
	}
	cands[nc] = fmt.tprintf("%s/.config/opencode/opencode.json", strings.trim_right(home, "/"))
	nc += 1
	for c in cands[:nc] {
		data, err := os.read_entire_file_from_path(c, context.temp_allocator)
		if err != nil || len(data) == 0 || len(data) > 2 << 20 do continue
		val, jerr := json.parse(data, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, ok := val.(json.Object)
		if !ok do continue
		if m := strings.trim_space(json_obj_str(root, "model", "")); len(m) > 0 && strings.index_byte(m, '/') > 0 {
			return strings.clone(m, allocator)
		}
	}
	return ""
}

acp_models_keep_opencode_verbose :: proc(agent_id, text: string, default_model := "") {
	old := acp_models(agent_id)
	out, verbose := acp_models_parse_opencode_verbose(text, old, context.temp_allocator)
	if !verbose || len(out) == 0 {
		acp_models_keep_lines(agent_id, text)
		return
	}
	acp_models_keep(agent_id, out[:], preserve_efforts = false)
	if len(default_model) > 0 {
		eff: Effort_Set
		for m in out do if m.id == default_model {
			eff = m.efforts
			break
		}
		acp_models_update_efforts(agent_id, default_model, eff, is_default = true)
	}
}

// ── Names ────────────────────────────────────────────────────────────────────

// "OpenCode/Big Pickle" -> "Big Pickle", and who serves it: "OpenCode".
acp_model_name :: proc(m: Acp_Model) -> (name, from: string) {
	if i := strings.last_index_byte(m.name, '/'); i > 0 && i + 1 < len(m.name) do return m.name[i + 1:], m.name[:i]
	return m.name, ""
}

// The short name of the model in `model_id`, or "" when it names none.
acp_model_label :: proc(model_id: string) -> string {
	_, want := acp_model_split(model_id)
	if len(want) == 0 do return ""
	for m in acp_models_for(model_id) do if m.id == want {
		name, _ := acp_model_name(m)
		return name
	}
	name, _ := acp_model_name({id = want, name = want})
	return name
}

// The listed model `want` means: its ID, or its last part when only one model has it ("big-pickle"
// for "opencode/big-pickle"). "" when none does.
acp_model_match :: proc(models: []Acp_Model, want: string) -> string {
	for m in models do if strings.equal_fold(m.id, want) do return m.id
	hit := ""
	for m in models {
		name, _ := acp_model_name({id = m.id, name = m.id})
		if !strings.equal_fold(name, want) do continue
		if len(hit) > 0 do return ""
		hit = m.id
	}
	return hit
}

// Reads a model the way people and other agents write it: "opencode/big-pickle",
// "opencode-go/some-model", "devin/swe-2-flash", "acp:cursor/gpt-6", "google/gemini-4-hydrogen".
// `id` is the model ID to run. known=false: the words aren't of this form.
acp_model_resolve :: proc(query: string, allocator := context.temp_allocator) -> (id: string, known: bool) {
	q := strings.trim_space(query)
	slash := strings.index_byte(q, '/')
	if slash <= 0 || slash + 1 >= len(q) || strings.contains_any(q, " \n\t") do return "", false
	if strings.has_prefix(q, ACP_MODEL_PREFIX) {
		_, ok := acp_manifest_for_model(q)
		return ok ? strings.clone(q, allocator) : "", ok
	}
	// A model some agent lists, under exactly that name.
	for &m in acp_agents() {
		for l in acp_models(m.id) do if strings.equal_fold(l.id, q) do return fmt.aprintf("%s%s/%s", ACP_MODEL_PREFIX, m.id, l.id, allocator = allocator), true
	}
	head, tail := q[:slash], q[slash + 1:]
	for &m in acp_agents() {
		if !strings.equal_fold(head, m.id) && !strings.equal_fold(head, m.name) && !strings.equal_fold(head, m.bins[0]) do continue
		if hit := acp_model_match(acp_models(m.id), tail); len(hit) > 0 do return fmt.aprintf("%s%s/%s", ACP_MODEL_PREFIX, m.id, hit, allocator = allocator), true
		// OpenCode names every model provider/model, and is a provider itself.
		if m.id == "opencode" && strings.index_byte(tail, '/') < 0 do return fmt.aprintf("%sopencode/%s", ACP_MODEL_PREFIX, q, allocator = allocator), true
		return fmt.aprintf("%s%s/%s", ACP_MODEL_PREFIX, m.id, tail, allocator = allocator), true
	}
	// OpenCode's own services ("opencode-go/…") that this Mac hasn't listed.
	if strings.has_prefix(strings.to_lower(head, context.temp_allocator), "opencode") do return fmt.aprintf("%sopencode/%s", ACP_MODEL_PREFIX, q, allocator = allocator), true
	// The maker's name in front of a model Diri knows by itself.
	prov: Agent_Provider
	switch strings.to_lower(head, context.temp_allocator) {
	case "google", "gemini", "antigravity", "agy": prov = .Gemini
	case "anthropic", "claude":                    prov = .Claude
	case "openai", "codex":                        prov = .Codex
	case "xai", "grok", "grok-build", "cursor":    prov = .Grok
	case: return "", false
	}
	for s in model_catalog_slice() {
		if s.provider != prov do continue
		if strings.equal_fold(s.id, tail) || strings.equal_fold(s.label, tail) || strings.equal_fold(s.short, tail) do return strings.clone(s.id, allocator), true
	}
	for s in model_catalog_slice() { // agy lists each reasoning level: "gemini-4-hydrogen-high"
		if s.provider == prov && strings.has_prefix(strings.to_lower(s.id, context.temp_allocator), strings.to_lower(tail, context.temp_allocator)) do return strings.clone(s.id, allocator), true
	}
	return "", false
}

// "opencode, cursor": the installed ones, for an agent that named one Diri doesn't know.
acp_installed_names :: proc() -> string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	dirs := acp_search_dirs()
	for &m in acp_agents() do if len(acp_find_agent_bin(&m, dirs)) > 0 do append(&out, m.id)
	return len(out) > 0 ? strings.join(out[:], ", ", context.temp_allocator) : "none installed"
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_acp_model_choice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	get :: proc(s: string) -> Acp_Model_Choice {
		v, _ := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
		return acp_model_choice(v.(json.Object))
	}
	// OpenCode 1.19.5.
	a := get(`{"sessionId":"s","configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"build"}]},{"id":"model","name":"Model","category":"model","type":"select","currentValue":"opencode/big-pickle","options":[{"value":"opencode/big-pickle","name":"OpenCode/Big Pickle"},{"value":"x/y","name":"X/Y"}]}]}`)
	testing.expect(t, a.way == .Config && a.option == "model" && a.current == "opencode/big-pickle" && len(a.models) == 2)
	name, from := acp_model_name(a.models[0])
	testing.expect(t, name == "Big Pickle" && from == "OpenCode")
	g := get(`{"configOptions":[{"id":"m","category":"model","options":[{"group":"a","name":"A","options":[{"value":"1","name":"One"}]},{"group":"b","name":"B","options":[{"value":"2","name":"Two"}]}]}]}`)
	testing.expect(t, g.option == "m" && len(g.models) == 2 && g.models[1].id == "2")
	b := get(`{"models":{"currentModelId":"a","availableModels":[{"modelId":"a","name":"A"},{"modelId":"b"}]}}`)
	testing.expect(t, b.way == .Set && len(b.models) == 2 && b.models[1].name == "b")
	testing.expect_value(t, get(`{"sessionId":"s"}`).way, Acp_Model_Way.None)
}

@(test)
test_acp_model_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	base, sub := acp_model_split("acp:opencode/opencode/big-pickle")
	testing.expect(t, base == "acp:opencode" && sub == "opencode/big-pickle")
	base, sub = acp_model_split("acp:cursor")
	testing.expect(t, base == "acp:cursor" && sub == "")
	// Kilo: no other test gives it a list.
	acp_models_keep_lines("kilo", "kilo/fast-one\n\x1b[2mnoise\x1b[0m\nkilo/Slow-One\n")
	testing.expect_value(t, len(acp_models("kilo")), 2)
	R :: proc(t: ^testing.T, q, want: string, loc := #caller_location) {
		id, _ := acp_model_resolve(q)
		testing.expect_value(t, id, want, loc)
	}
	R(t, "kilo/slow-one", "acp:kilo/kilo/Slow-One")
	R(t, "devin/swe-2-flash", "acp:devin/swe-2-flash")
	R(t, "opencode-go/beam-contributor", "acp:opencode/opencode-go/beam-contributor")
	R(t, "acp:cursor/gpt-6", "acp:cursor/gpt-6")
	R(t, "opencode/no-list-yet", "acp:opencode/opencode/no-list-yet")
	R(t, "acp:nobody/x", "")
	testing.expect_value(t, acp_model_match({{id = "a/x"}, {id = "b/x"}, {id = "b/y"}}, "x"), "") // which one?
	testing.expect_value(t, acp_model_match({{id = "a/x"}, {id = "b/y"}}, "Y"), "b/y")
	R(t, "src/main.odin", "")
	R(t, "opus", "")
	testing.expect_value(t, acp_model_label("acp:opencode/opencode-go/beam-contributor"), "beam-contributor")
	spec := model_spec_by_id("acp:opencode/opencode-go/beam-contributor")
	testing.expect(t, spec.provider == .Acp && spec.id == "acp:opencode/opencode-go/beam-contributor" && spec.logo_id == .OpenCode)
}
