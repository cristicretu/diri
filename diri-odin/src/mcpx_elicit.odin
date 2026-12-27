package diri

// Interactive MCP Elicitation (`elicitation/create`, Codex `mcpServer/elicitation/request`,
// ACP `elicitation/create` / `session/elicitation/create`, and Claude `elicitation` control
// requests).
//
// When an MCP server asks the user for structured input (`requestedSchema`), the daemon queues
// the request and broadcasts `{"ev":"mcpx_elicit","items":[...]}` to connected Diri windows.
// Diri renders a Fluid Functionalism form card above the composer (matching `ask_ui.odin` /
// `approvals_ui.odin`) and sends back `{"op":"mcpx_elicit_answer",...}` with one of:
//   {"action":"accept","content":{...}}
//   {"action":"decline"}
//   {"action":"cancel"}
//
// When no Diri window is connected (headless daemon / CLI-only), requests decline cleanly so
// servers never hang waiting for an unseen prompt.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"

MCP_ELICIT_MAX        :: 8
MCP_ELICIT_MAX_FIELDS :: 8
MCP_ELICIT_MAX_OPTS   :: 12
MCP_ELICIT_TIMEOUT_MS :: 5 * 60 * 1000

Mcp_Elicit_Action :: enum u8 {
	Accept,
	Decline,
	Cancel,
}

Mcp_Elicit_Field_Kind :: enum u8 {
	Text,
	Number,
	Integer,
	Boolean,
	Choice,
	Multi_Choice,
}

Mcp_Elicit_Option :: struct {
	value:       string,
	label:       string,
	description: string,
}

Mcp_Elicit_Field :: struct {
	id:           string,
	title:        string,
	description:  string,
	kind:         Mcp_Elicit_Field_Kind,
	required:     bool,
	allows_empty: bool,
	has_default:  bool,
	default_str:  string,
	default_bool: bool,
	min_items:    int,
	max_items:    int, // <= 0 means unbounded
	has_min:      bool,
	min_num:      f64,
	has_max:      bool,
	max_num:      f64,
	options:      [dynamic]Mcp_Elicit_Option,
}

Mcp_Elicit_Schema :: struct {
	fields:    [dynamic]Mcp_Elicit_Field,
	supported: bool,
}

Mcp_Elicit_Answer :: struct {
	has_value: bool,
	text:      string,
	bool_val:  bool,
	choice:    int, // index into field.options, -1 = none
	multi:     u32, // bitmask into field.options
}

mcp_elicit_schema_destroy :: proc(s: ^Mcp_Elicit_Schema, allocator := context.allocator) {
	if s == nil do return
	for &f in s.fields {
		delete(f.id, allocator)
		delete(f.title, allocator)
		delete(f.description, allocator)
		delete(f.default_str, allocator)
		for &o in f.options {
			delete(o.value, allocator)
			delete(o.label, allocator)
			delete(o.description, allocator)
		}
		delete(f.options)
	}
	delete(s.fields)
	s^ = {}
}

// ── Schema parsing ───────────────────────────────────────────────────────────

@(private = "file")
elicit_num :: proc(o: json.Object, key: string) -> (f64, bool) {
	v, ok := o[key]
	if !ok do return 0, false
	#partial switch n in v {
	case json.Float:   return f64(n), !math.is_nan(f64(n)) && !math.is_inf(f64(n), 0)
	case json.Integer: return f64(n), true
	}
	return 0, false
}

// Converts a schema key like "target_env" or "deployRegion" to sentence-case ("Target env", "Deploy region").
mcp_elicit_humanize_key :: proc(key: string, allocator := context.allocator) -> string {
	k := strings.trim_space(key)
	if len(k) == 0 do return strings.clone("", allocator)
	sb := strings.builder_make(context.temp_allocator)
	first := true
	prev_space := false
	for i := 0; i < len(k); i += 1 {
		c := k[i]
		if c == '_' || c == '-' || c == '.' {
			if !first && !prev_space {
				strings.write_byte(&sb, ' ')
				prev_space = true
			}
			continue
		}
		if c >= 'A' && c <= 'Z' {
			if !first && !prev_space && i > 0 && k[i - 1] >= 'a' && k[i - 1] <= 'z' {
				strings.write_byte(&sb, ' ')
			}
			strings.write_byte(&sb, first ? c : c + 32)
		} else if first && c >= 'a' && c <= 'z' {
			strings.write_byte(&sb, c - 32)
		} else {
			strings.write_byte(&sb, c)
		}
		first = false
		prev_space = false
	}
	return strings.clone(strings.trim_space(strings.to_string(sb)), allocator)
}

@(private = "file")
elicit_dedup_labels :: proc(opts: []Mcp_Elicit_Option, allocator := context.allocator) {
	if len(opts) <= 1 do return
	dup := false
	for i in 0 ..< len(opts) {
		for j in i + 1 ..< len(opts) {
			if opts[i].label == opts[j].label {
				dup = true
				break
			}
		}
		if dup do break
	}
	if !dup do return
	for &o in opts {
		delete(o.label, allocator)
		o.label = strings.clone(o.value, allocator)
	}
}

@(private = "file")
elicit_parse_enum_opts :: proc(arr: json.Array, allocator := context.allocator) -> ([dynamic]Mcp_Elicit_Option, bool) {
	if len(arr) == 0 do return nil, false
	out := make([dynamic]Mcp_Elicit_Option, 0, min(len(arr), MCP_ELICIT_MAX_OPTS), allocator)
	for item in arr {
		if len(out) >= MCP_ELICIT_MAX_OPTS do break
		sv, is_s := item.(json.String)
		if !is_s {
			for &o in out { delete(o.value, allocator); delete(o.label, allocator); delete(o.description, allocator) }
			delete(out)
			return nil, false
		}
		val := string(sv)
		lbl := strings.trim_space(val)
		if len(lbl) == 0 do lbl = val
		append(&out, Mcp_Elicit_Option{
			value = strings.clone(val, allocator),
			label = strings.clone(lbl, allocator),
		})
	}
	elicit_dedup_labels(out[:], allocator)
	return out, len(out) > 0
}

@(private = "file")
elicit_parse_titled_opts :: proc(arr: json.Array, allocator := context.allocator) -> ([dynamic]Mcp_Elicit_Option, bool) {
	if len(arr) == 0 do return nil, false
	out := make([dynamic]Mcp_Elicit_Option, 0, min(len(arr), MCP_ELICIT_MAX_OPTS), allocator)
	for item in arr {
		if len(out) >= MCP_ELICIT_MAX_OPTS do break
		o, is_o := item.(json.Object)
		if !is_o {
			for &x in out { delete(x.value, allocator); delete(x.label, allocator); delete(x.description, allocator) }
			delete(out)
			return nil, false
		}
		cv, has_c := o["const"].(json.String)
		if !has_c {
			for &x in out { delete(x.value, allocator); delete(x.label, allocator); delete(x.description, allocator) }
			delete(out)
			return nil, false
		}
		val := string(cv)
		title := strings.trim_space(json_obj_str(o, "title", ""))
		desc := strings.trim_space(json_obj_str(o, "description", ""))
		lbl := len(title) > 0 ? title : (len(strings.trim_space(val)) > 0 ? strings.trim_space(val) : val)
		if desc == lbl do desc = ""
		append(&out, Mcp_Elicit_Option{
			value       = strings.clone(val, allocator),
			label       = strings.clone(lbl, allocator),
			description = strings.clone(desc, allocator),
		})
	}
	elicit_dedup_labels(out[:], allocator)
	return out, len(out) > 0
}

// Extracts top-level property key order from a raw JSON schema string so forms keep the server's
// declared order instead of Odin map iteration order.
@(private = "file")
elicit_extract_prop_order :: proc(raw_json: string, allocator := context.temp_allocator) -> []string {
	if len(raw_json) == 0 do return nil
	idx := strings.index(raw_json, `"properties"`)
	if idx < 0 do return nil
	p := idx + len(`"properties"`)
	for p < len(raw_json) && raw_json[p] != '{' do p += 1
	if p >= len(raw_json) do return nil
	p += 1
	depth := 1
	in_str := false
	esc := false
	keys := make([dynamic]string, 0, 8, allocator)
	for p < len(raw_json) && depth > 0 {
		c := raw_json[p]
		if in_str {
			if esc {
				esc = false
			} else if c == '\\' {
				esc = true
			} else if c == '"' {
				in_str = false
			}
			p += 1
			continue
		}
		switch c {
		case '"':
			if depth == 1 {
				start := p + 1
				q := start
				e := false
				for q < len(raw_json) {
					ch := raw_json[q]
					if e { e = false } else if ch == '\\' { e = true } else if ch == '"' { break }
					q += 1
				}
				if q < len(raw_json) {
					key := raw_json[start:q]
					// Check that ':' follows (so it's a key, not a value)
					r := q + 1
					for r < len(raw_json) && (raw_json[r] == ' ' || raw_json[r] == '\t' || raw_json[r] == '\n' || raw_json[r] == '\r') do r += 1
					if r < len(raw_json) && raw_json[r] == ':' {
						append(&keys, key)
					}
					p = q + 1
					continue
				}
			}
			in_str = true
		case '{', '[': depth += 1
		case '}', ']': depth -= 1
		}
		p += 1
	}
	return keys[:]
}

mcp_elicit_parse_schema_str :: proc(schema_raw: string, allocator := context.allocator) -> Mcp_Elicit_Schema {
	if len(strings.trim_space(schema_raw)) == 0 {
		return Mcp_Elicit_Schema{supported = true}
	}
	v, err := json.parse(transmute([]u8)schema_raw, parse_integers = true, allocator = context.temp_allocator)
	if err != .None do return Mcp_Elicit_Schema{supported = false}
	o, ok := v.(json.Object)
	if !ok do return Mcp_Elicit_Schema{supported = false}
	return mcp_elicit_parse_schema(o, schema_raw, allocator)
}

mcp_elicit_parse_schema :: proc(schema: json.Object, raw_hint := "", allocator := context.allocator) -> Mcp_Elicit_Schema {
	res := Mcp_Elicit_Schema{supported = true}
	if schema == nil do return res

	// Collect required property names.
	req_set := make(map[string]bool, 8, context.temp_allocator)
	if rv, has_r := schema["required"]; has_r {
		if rarr, is_a := rv.(json.Array); is_a {
			for item in rarr {
				if ks, is_s := item.(json.String); is_s do req_set[string(ks)] = true
			}
		}
	}

	pv, has_p := schema["properties"]
	if !has_p do return res
	if _, is_null := pv.(json.Null); is_null do return res
	props, is_po := pv.(json.Object)
	if !is_po {
		res.supported = false
		return res
	}
	if len(props) == 0 do return res

	// Order keys by raw JSON declaration order, falling back to any remaining keys.
	ordered := make([dynamic]string, 0, len(props), context.temp_allocator)
	seen := make(map[string]bool, len(props), context.temp_allocator)
	for k in elicit_extract_prop_order(raw_hint) {
		if _, ok := props[k]; ok && !seen[k] {
			seen[k] = true
			append(&ordered, k)
		}
	}
	// Deterministic fallback order for keys not found in raw_hint (e.g. programmatically built objects).
	extra := make([dynamic]string, 0, len(props), context.temp_allocator)
	for k in props do if !seen[k] do append(&extra, k)
	for i := 1; i < len(extra); i += 1 {
		key := extra[i]
		j := i - 1
		for j >= 0 && extra[j] > key {
			extra[j + 1] = extra[j]
			j -= 1
		}
		extra[j + 1] = key
	}
	for k in extra do append(&ordered, k)

	res.fields = make([dynamic]Mcp_Elicit_Field, 0, min(len(ordered), MCP_ELICIT_MAX_FIELDS), allocator)
	for key in ordered {
		if len(res.fields) >= MCP_ELICIT_MAX_FIELDS do break
		if strings.trim_space(key) != key || len(key) == 0 {
			mcp_elicit_schema_destroy(&res, allocator)
			return Mcp_Elicit_Schema{supported = false}
		}
		prop, is_o := props[key].(json.Object)
		if !is_o {
			mcp_elicit_schema_destroy(&res, allocator)
			return Mcp_Elicit_Schema{supported = false}
		}
		typ := json_obj_str(prop, "type", "")
		title := strings.trim_space(json_obj_str(prop, "title", ""))
		desc := strings.trim_space(json_obj_str(prop, "description", ""))
		if len(title) == 0 do title = mcp_elicit_humanize_key(key, context.temp_allocator)
		if desc == title do desc = ""

		f := Mcp_Elicit_Field{
			id          = strings.clone(key, allocator),
			title       = strings.clone(title, allocator),
			description = strings.clone(desc, allocator),
			required    = req_set[key],
		}

		switch typ {
		case "string":
			ev, has_e := prop["enum"]
			_, e_null := ev.(json.Null)
			ov, has_o := prop["oneOf"]
			_, o_null := ov.(json.Null)
			if (has_e && !e_null) || (has_o && !o_null) {
				f.kind = .Choice
				opts: [dynamic]Mcp_Elicit_Option
				ok_opts := false
				if has_o && !o_null {
					if arr, is_a := ov.(json.Array); is_a do opts, ok_opts = elicit_parse_titled_opts(arr, allocator)
				} else if arr, is_a := ev.(json.Array); is_a {
					opts, ok_opts = elicit_parse_enum_opts(arr, allocator)
				}
				if !ok_opts {
					delete(f.id, allocator); delete(f.title, allocator); delete(f.description, allocator)
					mcp_elicit_schema_destroy(&res, allocator)
					return Mcp_Elicit_Schema{supported = false}
				}
				f.options = opts
			} else {
				f.kind = .Text
				min_len, has_ml := elicit_num(prop, "minLength")
				f.allows_empty = !(has_ml && min_len > 0)
			}
			if dv, has_d := prop["default"].(json.String); has_d {
				f.has_default = true
				f.default_str = strings.clone(string(dv), allocator)
			}

		case "boolean":
			f.kind = .Boolean
			if dv, has_d := prop["default"].(json.Boolean); has_d {
				f.has_default = true
				f.default_bool = bool(dv)
			}

		case "number", "integer":
			f.kind = typ == "integer" ? .Integer : .Number
			if mn, has_mn := elicit_num(prop, "minimum"); has_mn {
				f.has_min = true
				f.min_num = mn
			}
			if mx, has_mx := elicit_num(prop, "maximum"); has_mx {
				f.has_max = true
				f.max_num = mx
			}
			if dn, has_d := elicit_num(prop, "default"); has_d {
				f.has_default = true
				if f.kind == .Integer {
					f.default_str = fmt.aprintf("%d", i64(dn), allocator = allocator)
				} else {
					f.default_str = fmt.aprintf("%g", dn, allocator = allocator)
				}
			}

		case "array":
			f.kind = .Multi_Choice
			items, is_io := prop["items"].(json.Object)
			if !is_io {
				delete(f.id, allocator); delete(f.title, allocator); delete(f.description, allocator)
				mcp_elicit_schema_destroy(&res, allocator)
				return Mcp_Elicit_Schema{supported = false}
			}
			opts: [dynamic]Mcp_Elicit_Option
			ok_opts := false
			it_type := json_obj_str(items, "type", "")
			if it_type == "string" {
				if arr, is_a := items["enum"].(json.Array); is_a do opts, ok_opts = elicit_parse_enum_opts(arr, allocator)
			} else if len(it_type) == 0 {
				if arr, is_a := items["anyOf"].(json.Array); is_a do opts, ok_opts = elicit_parse_titled_opts(arr, allocator)
			}
			min_it := 0
			if mi, has_mi := elicit_num(prop, "minItems"); has_mi && mi > 0 do min_it = int(mi)
			max_it := 0
			if mx, has_mx := elicit_num(prop, "maxItems"); has_mx do max_it = int(mx)
			if !ok_opts || (max_it > 0 && min_it > max_it) || min_it > len(opts) || (prop["maxItems"] != nil && max_it == 0) {
				for &o in opts { delete(o.value, allocator); delete(o.label, allocator); delete(o.description, allocator) }
				delete(opts)
				delete(f.id, allocator); delete(f.title, allocator); delete(f.description, allocator)
				mcp_elicit_schema_destroy(&res, allocator)
				return Mcp_Elicit_Schema{supported = false}
			}
			f.options = opts
			f.min_items = min_it
			f.max_items = max_it

		case:
			delete(f.id, allocator); delete(f.title, allocator); delete(f.description, allocator)
			mcp_elicit_schema_destroy(&res, allocator)
			return Mcp_Elicit_Schema{supported = false}
		}

		append(&res.fields, f)
	}
	return res
}

// ── Validation & response serialization ──────────────────────────────────────

// Builds the MCP elicitation result JSON:
//   {"action":"accept","content":{...}} | {"action":"decline"} | {"action":"cancel"}
mcp_elicit_build_response :: proc(
	action: Mcp_Elicit_Action,
	schema: ^Mcp_Elicit_Schema,
	answers: []Mcp_Elicit_Answer,
	allocator := context.temp_allocator,
) -> (result_json: string, err_field: int, err_msg: string, ok: bool) {
	err_field = -1
	switch action {
	case .Decline:
		return strings.clone(`{"action":"decline"}`, allocator), -1, "", true
	case .Cancel:
		return strings.clone(`{"action":"cancel"}`, allocator), -1, "", true
	case .Accept:
	}

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"action":"accept","content":{`)
	wrote := 0

	if schema != nil {
		for &f, fi in schema.fields {
			ans := fi < len(answers) ? answers[fi] : Mcp_Elicit_Answer{choice = -1}
			switch f.kind {
			case .Text:
				val := ans.text
				if len(val) == 0 && !ans.has_value {
					if f.required {
						return "", fi, fmt.tprintf("%s is required.", f.title), false
					}
					continue
				}
				if len(val) == 0 && !f.allows_empty {
					if f.required {
						return "", fi, fmt.tprintf("%s cannot be empty.", f.title), false
					}
					continue
				}
				if wrote > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, f.id)
				strings.write_byte(&sb, ':')
				json_write_str(&sb, val)
				wrote += 1

			case .Number, .Integer:
				raw := strings.trim_space(ans.text)
				if len(raw) == 0 {
					if f.required {
						return "", fi, fmt.tprintf("%s is required.", f.title), false
					}
					continue
				}
				if f.kind == .Integer {
					iv, iok := strconv.parse_i64(raw)
					if !iok {
						return "", fi, fmt.tprintf("%s must be a whole number.", f.title), false
					}
					if f.has_min && f64(iv) < f.min_num {
						return "", fi, fmt.tprintf("%s must be at least %g.", f.title, f.min_num), false
					}
					if f.has_max && f64(iv) > f.max_num {
						return "", fi, fmt.tprintf("%s must be at most %g.", f.title, f.max_num), false
					}
					if wrote > 0 do strings.write_byte(&sb, ',')
					json_write_str(&sb, f.id)
					fmt.sbprintf(&sb, ":%d", iv)
					wrote += 1
				} else {
					fv, fok := strconv.parse_f64(raw)
					if !fok || math.is_nan(fv) || math.is_inf(fv, 0) {
						return "", fi, fmt.tprintf("%s must be a number.", f.title), false
					}
					if f.has_min && fv < f.min_num {
						return "", fi, fmt.tprintf("%s must be at least %g.", f.title, f.min_num), false
					}
					if f.has_max && fv > f.max_num {
						return "", fi, fmt.tprintf("%s must be at most %g.", f.title, f.max_num), false
					}
					if wrote > 0 do strings.write_byte(&sb, ',')
					json_write_str(&sb, f.id)
					fmt.sbprintf(&sb, ":%g", fv)
					wrote += 1
				}

			case .Boolean:
				if !ans.has_value {
					if f.required {
						return "", fi, fmt.tprintf("Choose Yes or No for %s.", f.title), false
					}
					continue
				}
				if wrote > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, f.id)
				strings.write_string(&sb, ans.bool_val ? ":true" : ":false")
				wrote += 1

			case .Choice:
				if ans.choice < 0 || ans.choice >= len(f.options) {
					if f.required {
						return "", fi, fmt.tprintf("Select an option for %s.", f.title), false
					}
					continue
				}
				if wrote > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, f.id)
				strings.write_byte(&sb, ':')
				json_write_str(&sb, f.options[ans.choice].value)
				wrote += 1

			case .Multi_Choice:
				cnt := 0
				for oi in 0 ..< min(len(f.options), 32) {
					if (ans.multi & (1 << u32(oi))) != 0 do cnt += 1
				}
				if cnt == 0 && !ans.has_value && !f.required && f.min_items == 0 do continue
				if cnt < f.min_items || (f.required && cnt == 0 && f.min_items > 0) {
					return "", fi, fmt.tprintf("Select at least %d option%s for %s.", f.min_items, f.min_items == 1 ? "" : "s", f.title), false
				}
				if f.max_items > 0 && cnt > f.max_items {
					return "", fi, fmt.tprintf("Select at most %d option%s for %s.", f.max_items, f.max_items == 1 ? "" : "s", f.title), false
				}
				if wrote > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, f.id)
				strings.write_string(&sb, ":[")
				w_opt := 0
				for oi in 0 ..< min(len(f.options), 32) {
					if (ans.multi & (1 << u32(oi))) == 0 do continue
					if w_opt > 0 do strings.write_byte(&sb, ',')
					json_write_str(&sb, f.options[oi].value)
					w_opt += 1
				}
				strings.write_byte(&sb, ']')
				wrote += 1
			}
		}
	}

	strings.write_string(&sb, "}}")
	return strings.clone(strings.to_string(sb), allocator), -1, "", true
}

mcp_elicit_jsonrpc_reply :: proc(raw_id, result_json: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(`{{"jsonrpc":"2.0","id":%s,"result":%s}}`, raw_id, result_json, allocator = allocator)
}

// ── Daemon-side queue & multi-driver routing ─────────────────────────────────

Mcp_Elicit_Source :: enum u8 {
	Upstream,
	Codex,
	Acp,
	Claude,
}

Mcp_Elicit_Pending :: struct {
	id:         string, // heap
	source:     Mcp_Elicit_Source,
	server:     string, // heap: display name
	session:    string, // heap: thread id when known
	message:    string, // heap
	schema_raw: string, // heap: JSON string of requestedSchema
	raw_id:     string, // heap: JSON-RPC id or Claude request_id
	up:         ^Mcpx_Up,
	up_gen:     u64,
	reply_fn:   proc(up: ^Mcpx_Up, line: string),
	created_ms: i64,
}

Mcp_Elicit_Hub :: struct {
	mu:            sync.Mutex,
	seq:           int,
	items:         [dynamic]Mcp_Elicit_Pending,
	dirty:         bool, // atomic: broadcast needed on daemon loop
	app_connected: bool, // atomic: true while at least one GUI app client is connected
	test_app:      bool, // tests: act as if an app is connected
	sync_reply:    bool, // tests: invoke upstream reply_fn synchronously instead of spawning a thread
}

g_mcpx_elicit: Mcp_Elicit_Hub

@(private = "file")
elicit_pending_destroy :: proc(p: ^Mcp_Elicit_Pending) {
	h := runtime.heap_allocator()
	delete(p.id, h)
	delete(p.server, h)
	delete(p.session, h)
	delete(p.message, h)
	delete(p.schema_raw, h)
	delete(p.raw_id, h)
	p^ = {}
}

mcpx_elicit_can_prompt :: proc() -> bool {
	return sync.atomic_load(&g_mcpx_elicit.app_connected) || g_mcpx_elicit.test_app
}

// Called from the daemon loop when app clients connect/disconnect.
mcpx_elicit_daemon_sync_apps :: proc(d: ^Daemon) {
	has := false
	if d != nil {
		for c in d.clients do if c.is_app && !c.out_dead {
			has = true
			break
		}
	}
	sync.atomic_store(&g_mcpx_elicit.app_connected, has)
}

@(private = "file")
elicit_mark_dirty :: proc() {
	sync.atomic_store(&g_mcpx_elicit.dirty, true)
	mcpx_changed()
}

mcpx_elicit_event :: proc(allocator := context.temp_allocator) -> string {
	h := &g_mcpx_elicit
	sync.mutex_guard(&h.mu)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ev":"mcpx_elicit","items":[`)
	for &p, i in h.items {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, p.id)
		strings.write_string(&sb, `,"server":`)
		json_write_str(&sb, p.server)
		strings.write_string(&sb, `,"session":`)
		json_write_str(&sb, p.session)
		strings.write_string(&sb, `,"message":`)
		json_write_str(&sb, p.message)
		strings.write_string(&sb, `,"schema":`)
		strings.write_string(&sb, len(p.schema_raw) > 0 ? p.schema_raw : "{}")
		if order := elicit_extract_prop_order(p.schema_raw); len(order) > 0 {
			strings.write_string(&sb, `,"field_order":[`)
			for k, ki in order {
				if ki > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, k)
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

mcpx_elicit_send :: proc(fd: i32) {
	sync.mutex_lock(&g_mcpx_elicit.mu)
	has := len(g_mcpx_elicit.items) > 0
	sync.mutex_unlock(&g_mcpx_elicit.mu)
	if has do _ = daemon_send_line(fd, mcpx_elicit_event())
}

// Daemon tick: broadcasts pending elicitations when dirty, and expires timed-out items.
mcpx_elicit_daemon_tick :: proc(d: ^Daemon) {
	mcpx_elicit_daemon_sync_apps(d)
	now_ms := dterm_now_ms()
	expired := make([dynamic]Mcp_Elicit_Pending, 0, 2, context.temp_allocator)
	sync.mutex_lock(&g_mcpx_elicit.mu)
	for i := len(g_mcpx_elicit.items) - 1; i >= 0; i -= 1 {
		if now_ms - g_mcpx_elicit.items[i].created_ms > MCP_ELICIT_TIMEOUT_MS {
			append(&expired, g_mcpx_elicit.items[i])
			ordered_remove(&g_mcpx_elicit.items, i)
			sync.atomic_store(&g_mcpx_elicit.dirty, true)
		}
	}
	sync.mutex_unlock(&g_mcpx_elicit.mu)
	for &p in expired {
		elicit_dispatch_reply(d, &p, `{"action":"cancel"}`)
		elicit_pending_destroy(&p)
	}
	if sync.atomic_exchange(&g_mcpx_elicit.dirty, false) && d != nil {
		daemon_broadcast_line(d, mcpx_elicit_event())
	}
}

@(private = "file")
elicit_enqueue :: proc(
	source: Mcp_Elicit_Source,
	server, session, message, schema_raw, raw_id: string,
	up: ^Mcpx_Up = nil,
	up_gen: u64 = 0,
	reply_fn: proc(up: ^Mcpx_Up, line: string) = nil,
) -> bool {
	if !mcpx_elicit_can_prompt() do return false
	// Verify schema is supported before queueing so unsupported forms decline immediately.
	parsed := mcp_elicit_parse_schema_str(schema_raw, context.temp_allocator)
	if !parsed.supported do return false

	ha := runtime.heap_allocator()
	h := &g_mcpx_elicit
	sync.mutex_lock(&h.mu)
	if len(h.items) >= MCP_ELICIT_MAX {
		sync.mutex_unlock(&h.mu)
		return false
	}
	h.seq += 1
	id := fmt.aprintf("elicit-%d", h.seq, allocator = ha)
	if h.items == nil do h.items = make([dynamic]Mcp_Elicit_Pending, 0, 4, ha)
	append(&h.items, Mcp_Elicit_Pending{
		id         = id,
		source     = source,
		server     = strings.clone(len(server) > 0 ? server : "MCP server", ha),
		session    = strings.clone(session, ha),
		message    = strings.clone(message, ha),
		schema_raw = strings.clone(len(schema_raw) > 0 ? schema_raw : "{}", ha),
		raw_id     = strings.clone(raw_id, ha),
		up         = up,
		up_gen     = up_gen,
		reply_fn   = reply_fn,
		created_ms = dterm_now_ms(),
	})
	sync.mutex_unlock(&h.mu)
	elicit_mark_dirty()
	return true
}

// Entry point from `mcpx_upstream.odin` when a shared MCP server sends `elicitation/create`.
// Returns true when queued for the user; false means caller should send the auto-decline reply.
mcpx_elicit_from_upstream :: proc(up: ^Mcpx_Up, obj: json.Object, reply_fn: proc(up: ^Mcpx_Up, line: string)) -> bool {
	if up == nil || reply_fn == nil || !mcpx_elicit_can_prompt() do return false
	params, _ := obj["params"].(json.Object)
	if params != nil && json_obj_str(params, "mode", "") == "url" do return false
	raw_id := mcpx_raw(obj, "id")
	if len(raw_id) == 0 do return false
	msg := params != nil ? strings.trim_space(json_obj_str(params, "message", "")) : ""
	schema_raw := params != nil ? mcpx_raw(params, "requestedSchema") : "{}"
	if len(schema_raw) == 0 do schema_raw = "{}"

	server_name := up.id
	if srv, ok := mcpx_server_snapshot(up.id); ok && len(srv.name) > 0 {
		server_name = srv.name
	}
	sync.mutex_lock(&up.mu)
	gen := up.gen
	sess := strings.clone(up.last_session, context.temp_allocator)
	sync.mutex_unlock(&up.mu)

	return elicit_enqueue(.Upstream, server_name, sess, msg, schema_raw, raw_id, up, gen, reply_fn)
}

// Entry point from `codex_server.odin` for interactive `mcpServer/elicitation/request`.
mcpx_elicit_from_codex :: proc(d: ^Daemon, job: ^Daemon_Job, raw_id, server, message, schema_raw: string) -> bool {
	if job == nil || !mcpx_elicit_can_prompt() do return false
	if !elicit_enqueue(.Codex, server, job.thread_id, message, schema_raw, raw_id) do return false
	if d != nil {
		sync.atomic_store(&g_mcpx_elicit.dirty, false)
		daemon_broadcast_line(d, mcpx_elicit_event())
	}
	return true
}

// Entry point from `acp_driver.odin` for `elicitation/create` / `session/elicitation/create`.
mcpx_elicit_from_acp :: proc(d: ^Daemon, job: ^Daemon_Job, raw_id, server, message, schema_raw: string) -> bool {
	if job == nil || !mcpx_elicit_can_prompt() do return false
	if !elicit_enqueue(.Acp, server, job.thread_id, message, schema_raw, raw_id) do return false
	if d != nil {
		sync.atomic_store(&g_mcpx_elicit.dirty, false)
		daemon_broadcast_line(d, mcpx_elicit_event())
	}
	return true
}

// Entry point from `ask_user.odin` for Claude `control_request` with `subtype == "elicitation"`.
mcpx_elicit_from_claude :: proc(d: ^Daemon, job: ^Daemon_Job, req_id, server, message, schema_raw: string) -> bool {
	if job == nil || !mcpx_elicit_can_prompt() do return false
	if !elicit_enqueue(.Claude, server, job.thread_id, message, schema_raw, req_id) do return false
	if d != nil {
		sync.atomic_store(&g_mcpx_elicit.dirty, false)
		daemon_broadcast_line(d, mcpx_elicit_event())
	}
	return true
}

mcpx_elicit_withdraw_upstream :: proc(up: ^Mcpx_Up) {
	if up == nil do return
	h := &g_mcpx_elicit
	removed := false
	sync.mutex_lock(&h.mu)
	for i := len(h.items) - 1; i >= 0; i -= 1 {
		if h.items[i].source == .Upstream && h.items[i].up == up {
			elicit_pending_destroy(&h.items[i])
			ordered_remove(&h.items, i)
			removed = true
		}
	}
	sync.mutex_unlock(&h.mu)
	if removed do elicit_mark_dirty()
}

mcpx_elicit_withdraw_session :: proc(d: ^Daemon, thread_id: string) {
	if len(thread_id) == 0 do return
	h := &g_mcpx_elicit
	removed := false
	sync.mutex_lock(&h.mu)
	for i := len(h.items) - 1; i >= 0; i -= 1 {
		if h.items[i].source != .Upstream && h.items[i].session == thread_id {
			elicit_pending_destroy(&h.items[i])
			ordered_remove(&h.items, i)
			removed = true
		}
	}
	sync.mutex_unlock(&h.mu)
	if removed && d != nil do daemon_broadcast_line(d, mcpx_elicit_event())
}

mcpx_elicit_shutdown :: proc() {
	h := &g_mcpx_elicit
	sync.mutex_lock(&h.mu)
	for &p in h.items do elicit_pending_destroy(&p)
	delete(h.items)
	h.items = nil
	sync.mutex_unlock(&h.mu)
}

@(private = "file")
Elicit_Up_Reply :: struct {
	up:       ^Mcpx_Up,
	gen:      u64,
	line:     string, // heap
	reply_fn: proc(up: ^Mcpx_Up, line: string),
}

@(private = "file")
elicit_up_reply_thread :: proc(arg: ^Elicit_Up_Reply) {
	context = runtime.default_context()
	defer {
		delete(arg.line, runtime.heap_allocator())
		free(arg, runtime.heap_allocator())
		free_all(context.temp_allocator)
	}
	sync.mutex_lock(&arg.up.mu)
	alive := arg.up.gen == arg.gen
	sync.mutex_unlock(&arg.up.mu)
	if alive && arg.reply_fn != nil {
		arg.reply_fn(arg.up, arg.line)
	}
}

@(private = "file")
elicit_dispatch_reply :: proc(d: ^Daemon, p: ^Mcp_Elicit_Pending, result_json: string) {
	switch p.source {
	case .Upstream:
		if p.up == nil || p.reply_fn == nil do return
		line := mcp_elicit_jsonrpc_reply(p.raw_id, result_json, context.temp_allocator)
		if g_mcpx_elicit.sync_reply {
			sync.mutex_lock(&p.up.mu)
			alive := p.up.gen == p.up_gen
			sync.mutex_unlock(&p.up.mu)
			if alive do p.reply_fn(p.up, line)
			return
		}
		ha := runtime.heap_allocator()
		arg := new(Elicit_Up_Reply, ha)
		arg^ = {
			up       = p.up,
			gen      = p.up_gen,
			line     = strings.clone(line, ha),
			reply_fn = p.reply_fn,
		}
		if thread.create_and_start_with_poly_data(arg, elicit_up_reply_thread, self_cleanup = true) == nil {
			delete(arg.line, ha)
			free(arg, ha)
		}

	case .Codex:
		if d == nil do return
		if ji := daemon_find_job(d, p.session); ji >= 0 && d.jobs[ji].codex != nil {
			cx_reply(&d.jobs[ji], p.raw_id, result_json)
		}

	case .Acp:
		if d == nil do return
		if ji := daemon_find_job(d, p.session); ji >= 0 && d.jobs[ji].acp != nil {
			acp_reply(&d.jobs[ji], p.raw_id, result_json)
		}

	case .Claude:
		if d == nil do return
		if ji := daemon_find_job(d, p.session); ji >= 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"type":"control_response","response":{"subtype":"success","request_id":`)
			json_write_str(&sb, p.raw_id)
			strings.write_string(&sb, `,"response":`)
			strings.write_string(&sb, result_json)
			strings.write_string(&sb, `}}`)
			_ = ask_job_write(&d.jobs[ji], strings.to_string(sb))
		}
	}
}

// {"op":"mcpx_elicit_answer","id":...,"action":"accept"|"decline"|"cancel","content":{...}}
mcpx_elicit_answer_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	if d != nil && !mcpx_client_is_app(d, client_fd) do return
	id := json_obj_str(obj, "id", "")
	if len(id) == 0 do return

	action_s := json_obj_str(obj, "action", "cancel")
	result_json: string
	switch action_s {
	case "accept":
		content := mcpx_raw(obj, "content")
		if len(content) == 0 || content == "null" do content = "{}"
		result_json = fmt.tprintf(`{{"action":"accept","content":%s}}`, content)
	case "decline":
		result_json = `{"action":"decline"}`
	case:
		result_json = `{"action":"cancel"}`
	}

	h := &g_mcpx_elicit
	found: Mcp_Elicit_Pending
	has := false
	sync.mutex_lock(&h.mu)
	for &p, i in h.items {
		if p.id == id {
			found = p
			ordered_remove(&h.items, i)
			has = true
			break
		}
	}
	sync.mutex_unlock(&h.mu)
	if !has do return
	defer elicit_pending_destroy(&found)

	if d != nil do daemon_broadcast_line(d, mcpx_elicit_event())
	elicit_dispatch_reply(d, &found, result_json)
}

// ── App-side state & Fluid Functionalism elicitation card ────────────────────

Mcp_Elicit_Item :: struct {
	id:         string,
	server:     string,
	session:    string,
	message:    string,
	schema_raw: string,
	schema:     Mcp_Elicit_Schema,
}

Mcp_Elicit_UI :: struct {
	arena:        virtual.Arena,
	items:        [dynamic]Mcp_Elicit_Item,
	bound_buf:    [64]u8,
	bound_len:    int,
	answered:     [8]Ask_Id,
	focus_field:  int, // focused field index, -1 = none
	bool_set:     [MCP_ELICIT_MAX_FIELDS]bool,
	bool_val:     [MCP_ELICIT_MAX_FIELDS]bool,
	choice_idx:   [MCP_ELICIT_MAX_FIELDS]int,
	multi_mask:   [MCP_ELICIT_MAX_FIELDS]u32,
	multi_touched: [MCP_ELICIT_MAX_FIELDS]bool,
	err_field:    int,
	err_buf:      [160]u8,
	err_len:      int,
	// Last frame hit rects
	card_r:       Rect,
	dismiss_r:    Rect,
	submit_r:     Rect,
	decline_r:    Rect,
	field_r:      [MCP_ELICIT_MAX_FIELDS]Rect,
	bool_r:       [MCP_ELICIT_MAX_FIELDS][2]Rect,
	opt_r:        [MCP_ELICIT_MAX_FIELDS][MCP_ELICIT_MAX_OPTS]Rect,
	opt_n:        [MCP_ELICIT_MAX_FIELDS]int,
}

g_mcpx_elicit_ui: Mcp_Elicit_UI
// Stored separately to avoid large struct copies (scripts/big_copies.py).
g_mcpx_elicit_fields: [MCP_ELICIT_MAX_FIELDS]Text_Field

@(private = "file")
elicit_id_set :: proc(x: ^Ask_Id, s: string) { x.n = copy(x.b[:], s) }
@(private = "file")
elicit_id_is :: proc(x: ^Ask_Id, s: string) -> bool { return x.n > 0 && string(x.b[:x.n]) == s }

mcpx_elicit_client_apply :: proc(obj: json.Object) {
	u := &g_mcpx_elicit_ui
	virtual.arena_free_all(&u.arena)
	a := virtual.arena_allocator(&u.arena)
	u.items = make([dynamic]Mcp_Elicit_Item, 0, 4, a)
	arr, _ := obj["items"].(json.Array)
	for v in arr {
		o, ok := v.(json.Object)
		if !ok do continue
		schema_raw := mcpx_raw(o, "schema")
		if len(schema_raw) == 0 do schema_raw = "{}"
		order_hint := schema_raw
		if oa, has_oa := o["field_order"].(json.Array); has_oa && len(oa) > 0 {
			osb := strings.builder_make(context.temp_allocator)
			strings.write_string(&osb, `{"properties":{`)
			wn := 0
			for kv in oa {
				if ks, is_s := kv.(json.String); is_s {
					if wn > 0 do strings.write_byte(&osb, ',')
					json_write_str(&osb, string(ks))
					strings.write_string(&osb, `:0`)
					wn += 1
				}
			}
			strings.write_string(&osb, `}}`)
			order_hint = strings.to_string(osb)
		}
		sv, serr := json.parse(transmute([]u8)schema_raw, parse_integers = true, allocator = context.temp_allocator)
		schema := Mcp_Elicit_Schema{supported = true}
		if serr == .None {
			if so, is_so := sv.(json.Object); is_so {
				schema = mcp_elicit_parse_schema(so, order_hint, a)
			} else {
				schema.supported = false
			}
		} else {
			schema.supported = false
		}
		if !schema.supported do continue
		append(&u.items, Mcp_Elicit_Item{
			id         = strings.clone(json_obj_str(o, "id"), a),
			server     = strings.clone(json_obj_str(o, "server"), a),
			session    = strings.clone(json_obj_str(o, "session"), a),
			message    = strings.clone(json_obj_str(o, "message"), a),
			schema_raw = strings.clone(schema_raw, a),
			schema     = schema,
		})
	}
}

mcpx_elicit_ui_clear :: proc() {
	u := &g_mcpx_elicit_ui
	virtual.arena_free_all(&u.arena)
	u.items = nil
	u.bound_len = 0
	u.answered = {}
	u.focus_field = -1
	u.err_field = -1
	u.err_len = 0
	u.card_r = {}
	for &f in g_mcpx_elicit_fields do field_clear(&f)
}

@(private = "file")
elicit_ui_bind :: proc(u: ^Mcp_Elicit_UI, item: ^Mcp_Elicit_Item) {
	if item == nil do return
	if u.bound_len == len(item.id) && string(u.bound_buf[:u.bound_len]) == item.id do return
	u.bound_len = copy(u.bound_buf[:], item.id)
	u.err_field = -1
	u.err_len = 0
	u.focus_field = -1
	for fi in 0 ..< MCP_ELICIT_MAX_FIELDS {
		field_clear(&g_mcpx_elicit_fields[fi])
		u.bool_set[fi] = false
		u.bool_val[fi] = false
		u.choice_idx[fi] = -1
		u.multi_mask[fi] = 0
		u.multi_touched[fi] = false
	}
	for &f, fi in item.schema.fields {
		if fi >= MCP_ELICIT_MAX_FIELDS do break
		switch f.kind {
		case .Text, .Number, .Integer:
			if u.focus_field < 0 do u.focus_field = fi
			if f.has_default && len(f.default_str) > 0 {
				_ = field_append_text(&g_mcpx_elicit_fields[fi], f.default_str, true)
			}
		case .Boolean:
			if f.has_default {
				u.bool_set[fi] = true
				u.bool_val[fi] = f.default_bool
			}
		case .Choice:
			if f.has_default {
				for &o, oi in f.options {
					if o.value == f.default_str {
						u.choice_idx[fi] = oi
						break
					}
				}
			}
		case .Multi_Choice:
		}
	}
}

mcpx_elicit_pending :: proc(app: ^App_State) -> (item: ^Mcp_Elicit_Item, idx, total: int) {
	u := &g_mcpx_elicit_ui
	live := app != nil ? app_active_store_thread(app) : nil
	tid := live != nil ? live.id : ""

	// Prefer an elicitation belonging to the active thread; fall back to any waiting elicitation.
	first_any: ^Mcp_Elicit_Item = nil
	first_any_idx := 0
	match: ^Mcp_Elicit_Item = nil
	match_idx := 0
	live_n := 0

	outer: for &it in u.items {
		for &x in u.answered do if elicit_id_is(&x, it.id) do continue outer
		live_n += 1
		if first_any == nil {
			first_any = &it
			first_any_idx = live_n
		}
		if len(tid) > 0 && it.session == tid && match == nil {
			match = &it
			match_idx = live_n
		}
	}
	if match != nil {
		elicit_ui_bind(u, match)
		return match, match_idx, live_n
	}
	if first_any != nil {
		elicit_ui_bind(u, first_any)
		return first_any, first_any_idx, live_n
	}
	return nil, 0, 0
}

@(private = "file")
elicit_ui_collect_answers :: proc(u: ^Mcp_Elicit_UI, item: ^Mcp_Elicit_Item, out: ^[MCP_ELICIT_MAX_FIELDS]Mcp_Elicit_Answer) -> []Mcp_Elicit_Answer {
	n := min(len(item.schema.fields), MCP_ELICIT_MAX_FIELDS)
	for fi in 0 ..< n {
		f := &item.schema.fields[fi]
		switch f.kind {
		case .Text, .Number, .Integer:
			s := field_str(&g_mcpx_elicit_fields[fi])
			out[fi] = Mcp_Elicit_Answer{has_value = len(s) > 0, text = s}
		case .Boolean:
			out[fi] = Mcp_Elicit_Answer{has_value = u.bool_set[fi], bool_val = u.bool_val[fi]}
		case .Choice:
			out[fi] = Mcp_Elicit_Answer{has_value = u.choice_idx[fi] >= 0, choice = u.choice_idx[fi]}
		case .Multi_Choice:
			out[fi] = Mcp_Elicit_Answer{has_value = u.multi_touched[fi] || u.multi_mask[fi] != 0, multi = u.multi_mask[fi]}
		}
	}
	return out[:n]
}

@(private = "file")
elicit_ui_send :: proc(app: ^App_State, item: ^Mcp_Elicit_Item, action: Mcp_Elicit_Action) -> bool {
	u := &g_mcpx_elicit_ui
	ans_buf: [MCP_ELICIT_MAX_FIELDS]Mcp_Elicit_Answer
	answers := elicit_ui_collect_answers(u, item, &ans_buf)
	res_json, ef, emsg, ok := mcp_elicit_build_response(action, &item.schema, answers, context.temp_allocator)
	if !ok {
		u.err_field = ef
		u.err_len = copy(u.err_buf[:], emsg)
		if ef >= 0 && ef < len(item.schema.fields) {
			k := item.schema.fields[ef].kind
			if k == .Text || k == .Number || k == .Integer do u.focus_field = ef
		}
		return false
	}
	u.err_field = -1
	u.err_len = 0

	// Build {"op":"mcpx_elicit_answer","id":...,"action":...,"content":...}
	v, perr := json.parse(transmute([]u8)res_json, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return false
	ro, is_o := v.(json.Object)
	if !is_o do return false
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_elicit_answer","id":`)
	json_write_str(&sb, item.id)
	strings.write_string(&sb, `,"action":`)
	json_write_str(&sb, json_obj_str(ro, "action", "cancel"))
	if action == .Accept {
		strings.write_string(&sb, `,"content":`)
		c := mcpx_raw(ro, "content")
		strings.write_string(&sb, len(c) > 0 ? c : "{}")
	}
	strings.write_byte(&sb, '}')
	if app != nil && daemon_client_connected(&app.client) {
		if !daemon_client_write_line(&app.client, strings.to_string(sb)) do return false
	}
	copy(u.answered[1:], u.answered[:len(u.answered) - 1])
	elicit_id_set(&u.answered[0], item.id)
	u.bound_len = 0
	return true
}

@(private = "file")
elicit_ui_can_submit :: proc(u: ^Mcp_Elicit_UI, item: ^Mcp_Elicit_Item) -> bool {
	if item == nil do return false
	ans_buf: [MCP_ELICIT_MAX_FIELDS]Mcp_Elicit_Answer
	answers := elicit_ui_collect_answers(u, item, &ans_buf)
	_, _, _, ok := mcp_elicit_build_response(.Accept, &item.schema, answers, context.temp_allocator)
	return ok
}

// ── Layout & rendering (Fluid Functionalism card matching ask_ui / approvals_ui) ─

@(private = "file")
ELICIT_FIELD_H :: f32(34.0)
@(private = "file")
ELICIT_OPT_H   :: f32(34.0)
@(private = "file")
ELICIT_BTN_H   :: f32(30.0)

@(private = "file")
elicit_field_height :: proc(f: ^Mcp_Elicit_Field, iw: f32, compact: bool) -> f32 {
	h: f32 = 18.0 // label row
	if len(f.description) > 0 {
		n, _ := measure_text_wrapped(f.description, iw, 11.5, 16.0, .Regular)
		h += f32(clamp(n, 1, 2)) * 16.0 + 3.0
	}
	h += 4.0
	switch f.kind {
	case .Text, .Number, .Integer, .Boolean:
		h += compact ? 32.0 : ELICIT_FIELD_H
	case .Choice, .Multi_Choice:
		opt_h := compact ? f32(30.0) : ELICIT_OPT_H
		n := min(len(f.options), MCP_ELICIT_MAX_OPTS)
		for oi in 0 ..< n {
			has_desc := len(f.options[oi].description) > 0
			h += has_desc ? (opt_h + 14.0) : opt_h
			if oi > 0 do h += 2.0
		}
	}
	return h
}

mcpx_elicit_card_height :: proc(item: ^Mcp_Elicit_Item, w: f32, compact: bool, has_err: bool) -> f32 {
	if item == nil do return 0
	px: f32 = compact ? 16.0 : 20.0
	iw := max(80.0, w - px * 2.0)
	h: f32 = compact ? 12.0 : 14.0 // top pad
	h += 18.0 + 6.0 // header row (server name + optional counter + ×)
	if len(item.message) > 0 {
		tpt: f32 = compact ? 14.5 : 15.5
		tlh: f32 = compact ? 20.0 : 22.0
		_, mh := measure_text_wrapped(item.message, iw, tpt, tlh, .Medium)
		h += mh
	}
	n := min(len(item.schema.fields), MCP_ELICIT_MAX_FIELDS)
	if n > 0 {
		h += 12.0
		for fi in 0 ..< n {
			if fi > 0 do h += 12.0
			h += elicit_field_height(&item.schema.fields[fi], iw, compact)
		}
	}
	if has_err do h += 8.0 + 17.0
	h += 14.0 + ELICIT_BTN_H + (compact ? 12.0 : 14.0)
	return h
}

mcpx_elicit_dock_pad :: proc(app: ^App_State, comp_w: f32) -> f32 {
	item, _, _ := mcpx_elicit_pending(app)
	if item == nil do return 0
	return mcpx_elicit_card_height(item, max(200.0, comp_w), app.size_tier == .Compact, g_mcpx_elicit_ui.err_len > 0) + 8.0
}

// True while an MCP elicitation card owns text focus (so the composer below does not show a second caret).
mcpx_elicit_holds_focus :: proc(app: ^App_State) -> bool {
	item, _, _ := mcpx_elicit_pending(app)
	return item != nil && g_mcpx_elicit_ui.focus_field >= 0
}

draw_mcpx_elicit_card :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	comp_r: Rect,
	below_h: f32,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	dt: f32 = 0.016,
) -> (used_h: f32, anim: bool) {
	_ = dt
	u := &g_mcpx_elicit_ui
	u.card_r, u.dismiss_r, u.submit_r, u.decline_r = {}, {}, {}, {}
	u.field_r = {}
	u.bool_r = {}
	u.opt_r = {}
	u.opt_n = {}

	item, pos, total := mcpx_elicit_pending(app)
	if item == nil do return 0, false

	compact := app.size_tier == .Compact
	px: f32 = compact ? 16.0 : 20.0
	w := max(200.0, comp_r.w)
	iw := max(80.0, w - px * 2.0)
	h := mcpx_elicit_card_height(item, w, compact, u.err_len > 0)
	r := Rect{comp_r.x, comp_r.y - below_h - 8.0 - h, w, h}
	u.card_r = r

	// Elevated card matching draw_ff_ask_card (Default needs an opaque under-fill for translucent glass).
	if theme_skin(th).id == .Default {
		under := th.surfaces[0]
		under.a = 1
		draw_rect(dl, r, under, FF_ASK_CARD_RADIUS)
	}
	draw_surface(dl, r, 5, FF_ASK_CARD_RADIUS, th, 3)

	old_clip := clip_push(dl, rect_intersect(r, dl.clip))
	defer dl.clip = old_clip

	x := r.x + px
	y := r.y + (compact ? 12.0 : 14.0)

	// 1. Quiet header: server name (sentence case) + optional "1 of N" + quiet × cancel button.
	hdr_r := Rect{x, y, iw, 18.0}
	dismiss_sz: f32 = 22.0
	dr := Rect{r.x + r.w - px + 4.0 - dismiss_sz, y - 2.0, dismiss_sz, dismiss_sz}
	u.dismiss_r = dr
	dhov := !blocked && rect_contains(dr, mx, my)
	if dhov do draw_rect(dl, dr, th.hover_fill, 6.0)
	draw_ui_icon(dl, .X_Close, dr.x + dr.w * 0.5, dr.y + dr.h * 0.5, 11.5, dhov ? th.text : th.text_muted)
	tip_hov(dhov, dr, "Cancel", "Esc", 76)

	right_limit := dr.x - 8.0
	if total > 1 {
		cnt_s := fmt.tprintf("%d of %d", pos, total)
		cw := measure_text(cnt_s, 11.5, .Regular)
		draw_text_ellipsized(dl, cnt_s, right_limit - cw, hdr_r, cw + 2.0, 11.5, th.text_muted, .Regular)
		right_limit -= cw + 10.0
	}
	draw_text_ellipsized(dl, item.server, x, hdr_r, max(40.0, right_limit - x), compact ? 11.5 : 12.0, th.text_muted, .Regular)
	y += 18.0 + 6.0

	// 2. Prompt message.
	if len(item.message) > 0 {
		tpt: f32 = compact ? 14.5 : 15.5
		tlh: f32 = compact ? 20.0 : 22.0
		y += draw_text_wrapped(dl, item.message, x, y, iw, tpt, tlh, th.text, .Medium)
	}

	// 3. Schema fields.
	n := min(len(item.schema.fields), MCP_ELICIT_MAX_FIELDS)
	if n > 0 {
		y += 12.0
		for fi in 0 ..< n {
			if fi > 0 do y += 12.0
			f := &item.schema.fields[fi]
			lbl_r := Rect{x, y, iw, 18.0}
			draw_text_ellipsized(dl, f.title, x, lbl_r, f.required ? iw : max(40.0, iw - 64.0), 12.5, th.text, .Medium)
			if !f.required {
				draw_text_right(dl, "Optional", lbl_r, 0.0, 11.0, th.text_muted, .Regular)
			}
			y += 18.0
			if len(f.description) > 0 {
				y += draw_text_wrapped(dl, f.description, x, y, iw, 11.5, 16.0, th.text_muted, .Regular) + 3.0
			}
			y += 4.0

			switch f.kind {
			case .Text, .Number, .Integer:
				fh := compact ? f32(32.0) : ELICIT_FIELD_H
				fr := Rect{x, y, iw, fh}
				u.field_r[fi] = fr
				ime: [4]f32
				ph := ""
				if f.kind == .Integer do ph = "0"
				else if f.kind == .Number do ph = "0.0"
				draw_ff_text_input(dl, fr, &g_mcpx_elicit_fields[fi], ph, u.focus_field == fi, th, &ime, 9.0)
				if u.err_field == fi {
					draw_rect(dl, fr, Color{}, 9.0, th.status_waiting, 1.25)
				}
				y += fh

			case .Boolean:
				fh := compact ? f32(32.0) : ELICIT_FIELD_H
				gap: f32 = 8.0
				bw := min(116.0, (iw - gap) * 0.5)
				labels := [2]string{"Yes", "No"}
				for bi in 0 ..< 2 {
					br := Rect{x + f32(bi) * (bw + gap), y, bw, fh}
					u.bool_r[fi][bi] = br
					sel := u.bool_set[fi] && (u.bool_val[fi] == (bi == 0))
					hov := !blocked && rect_contains(br, mx, my)
					if !skin_draw_button(dl, br, 9.0, th, sel ? .Primary : .Secondary, hov, false, -1.0) {
						bg := sel ? th.active_fill : (hov ? th.hover_fill : surface_color(th, th.dark ? 1 : 2))
						bdr := sel ? th.border_strong : th.border
						draw_rect(dl, br, bg, 9.0, bdr, 1.0)
					}
					btn_fg := sel ? skin_primary_btn_fg(th) : (hov ? th.text : th.text_secondary)
					if sel && theme_skin(th).button_style == .Flat do btn_fg = th.text
					draw_text_center(dl, labels[bi], br, 12.5, btn_fg, sel ? .Medium : .Regular)
				}
				y += fh

			case .Choice, .Multi_Choice:
				opt_h := compact ? f32(30.0) : ELICIT_OPT_H
				on := min(len(f.options), MCP_ELICIT_MAX_OPTS)
				u.opt_n[fi] = on
				for oi in 0 ..< on {
					if oi > 0 do y += 2.0
					o := &f.options[oi]
					has_desc := len(o.description) > 0
					rh := has_desc ? (opt_h + 14.0) : opt_h
					orr := Rect{x - 6.0, y, iw + 12.0, rh}
					u.opt_r[fi][oi] = orr
					sel := f.kind == .Choice ? (u.choice_idx[fi] == oi) : (oi < 32 && (u.multi_mask[fi] & (1 << u32(oi))) != 0)
					hov := !blocked && rect_contains(orr, mx, my)
					if sel {
						if !skin_draw_selection_row(dl, orr, 12.0, th) do draw_rect(dl, orr, th.active_fill, 12.0)
					} else if hov {
						if !skin_draw_hover_row(dl, orr, 12.0, th) do draw_rect(dl, orr, th.hover_fill, 12.0)
					}

					// Indicator: radio circle for single choice, rounded square for multi-choice.
					ind_sz: f32 = 14.0
					ind_x := x + 2.0
					ind_y := y + (has_desc ? 10.0 : (rh - ind_sz) * 0.5)
					ind_r := Rect{ind_x, ind_y, ind_sz, ind_sz}
					sel_fg := skin_selection_fg(th, sel, th.text)
					sel_sub := skin_selection_sub_fg(th, sel, th.text_muted)
					if f.kind == .Choice {
						draw_rect(dl, ind_r, Color{}, ind_sz * 0.5, sel ? sel_fg : th.border_strong, 1.25)
						if sel {
							draw_rect(dl, Rect{ind_x + 3.5, ind_y + 3.5, ind_sz - 7.0, ind_sz - 7.0}, sel_fg, (ind_sz - 7.0) * 0.5)
						}
					} else {
						draw_rect(dl, ind_r, sel ? sel_fg : Color{}, 4.0, sel ? sel_fg : th.border_strong, 1.25)
						if sel {
							chk_col := (sel_fg[0] + sel_fg[1] + sel_fg[2] > 1.5) ? th.surfaces[3] : Color{1, 1, 1, 1}
							draw_ui_icon(dl, .Check, ind_x + ind_sz * 0.5, ind_y + ind_sz * 0.5, 9.5, chk_col)
						}
					}

					tx := ind_x + ind_sz + 10.0
					tw := max(40.0, iw - (tx - x))
					if has_desc {
						draw_text_ellipsized(dl, o.label, tx, Rect{tx, y + 6.0, tw, 18.0}, tw, 13.0, sel ? sel_fg : th.text, sel ? .Medium : .Regular)
						draw_text_ellipsized(dl, o.description, tx, Rect{tx, y + 24.0, tw, 16.0}, tw, 11.5, sel ? sel_sub : th.text_muted, .Regular)
					} else {
						draw_text_ellipsized(dl, o.label, tx, Rect{tx, y, tw, rh}, tw, 13.0, sel ? sel_fg : th.text_secondary, sel ? .Medium : .Regular)
					}
					y += rh
				}
			}
		}
	}

	// 4. Optional validation error line (only after a failed submit attempt).
	if u.err_len > 0 {
		y += 8.0
		draw_text_ellipsized(dl, string(u.err_buf[:u.err_len]), x, Rect{x, y, iw, 17.0}, iw, 11.5, th.status_waiting, .Regular)
		y += 17.0
	}

	// 5. Footer: Decline + Submit / Continue.
	y += 14.0
	ready := elicit_ui_can_submit(u, item)
	sub_lbl := n == 0 ? "Continue" : "Submit"
	dec_lbl := "Decline"
	sub_w := max(76.0, measure_text(sub_lbl, 12.5, .Regular) + 28.0)
	dec_w := max(72.0, measure_text(dec_lbl, 12.5, .Regular) + 28.0)
	sr := Rect{r.x + r.w - px - sub_w, y, sub_w, ELICIT_BTN_H}
	dcr := Rect{sr.x - 8.0 - dec_w, y, dec_w, ELICIT_BTN_H}
	u.submit_r = sr
	u.decline_r = dcr
	draw_ff_button(dl, dcr, dec_lbl, .Outline, th, .Compact, !blocked && rect_contains(dcr, mx, my), false, false)
	draw_ff_button(dl, sr, sub_lbl, ready ? .Primary : .Outline, th, .Compact, !blocked && rect_contains(sr, mx, my), false, !ready)

	return h + 8.0, false
}

// ── App-side interaction (click, keys, text) ─────────────────────────────────

mcpx_elicit_ui_click :: proc(app: ^App_State, mx, my: f32) -> bool {
	u := &g_mcpx_elicit_ui
	if u.card_r.w <= 0 || !rect_contains(u.card_r, mx, my) do return false
	item, _, _ := mcpx_elicit_pending(app)
	if item == nil do return true
	if u.dismiss_r.w > 0 && rect_contains(u.dismiss_r, mx, my) {
		_ = elicit_ui_send(app, item, .Cancel)
		return true
	}
	if u.decline_r.w > 0 && rect_contains(u.decline_r, mx, my) {
		_ = elicit_ui_send(app, item, .Decline)
		return true
	}
	if u.submit_r.w > 0 && rect_contains(u.submit_r, mx, my) {
		_ = elicit_ui_send(app, item, .Accept)
		return true
	}
	n := min(len(item.schema.fields), MCP_ELICIT_MAX_FIELDS)
	for fi in 0 ..< n {
		f := &item.schema.fields[fi]
		switch f.kind {
		case .Text, .Number, .Integer:
			if u.field_r[fi].w > 0 && rect_contains(u.field_r[fi], mx, my) {
				u.focus_field = fi
				return true
			}
		case .Boolean:
			for bi in 0 ..< 2 {
				if u.bool_r[fi][bi].w > 0 && rect_contains(u.bool_r[fi][bi], mx, my) {
					u.bool_set[fi] = true
					u.bool_val[fi] = (bi == 0)
					u.err_field = -1
					u.err_len = 0
					return true
				}
			}
		case .Choice:
			for oi in 0 ..< u.opt_n[fi] {
				if u.opt_r[fi][oi].w > 0 && rect_contains(u.opt_r[fi][oi], mx, my) {
					u.choice_idx[fi] = oi
					u.err_field = -1
					u.err_len = 0
					return true
				}
			}
		case .Multi_Choice:
			for oi in 0 ..< u.opt_n[fi] {
				if oi < 32 && u.opt_r[fi][oi].w > 0 && rect_contains(u.opt_r[fi][oi], mx, my) {
					u.multi_mask[fi] ~= 1 << u32(oi)
					u.multi_touched[fi] = true
					u.err_field = -1
					u.err_len = 0
					return true
				}
			}
		}
	}
	return true
}

@(private = "file")
elicit_next_text_field :: proc(item: ^Mcp_Elicit_Item, cur: int, back: bool) -> int {
	n := min(len(item.schema.fields), MCP_ELICIT_MAX_FIELDS)
	if n == 0 do return -1
	step := back ? -1 : 1
	start := cur < 0 ? (back ? n - 1 : 0) : (cur + step + n) % n
	for i in 0 ..< n {
		idx := (start + i * step + n * 2) % n
		k := item.schema.fields[idx].kind
		if k == .Text || k == .Number || k == .Integer do return idx
	}
	return -1
}

mcpx_elicit_ui_handle_key :: proc(app: ^App_State, ev: Event) -> bool {
	if app.beh.overlay_count > 0 do return false
	item, _, _ := mcpx_elicit_pending(app)
	if item == nil do return false
	u := &g_mcpx_elicit_ui

	if ev.key == .Escape && (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) == 0 {
		_ = elicit_ui_send(app, item, .Cancel)
		return true
	}
	if ev.key == .Enter && (ev.mods & (MOD_CMD | MOD_CTRL)) != 0 && (ev.mods & MOD_ALT) == 0 {
		_ = elicit_ui_send(app, item, .Accept)
		return true
	}
	if ev.key == .Tab && (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) == 0 {
		if nf := elicit_next_text_field(item, u.focus_field, (ev.mods & MOD_SHIFT) != 0); nf >= 0 {
			u.focus_field = nf
			return true
		}
	}
	if u.focus_field >= 0 && u.focus_field < len(item.schema.fields) {
		k := item.schema.fields[u.focus_field].kind
		if k == .Text || k == .Number || k == .Integer {
			if ev.key == .Enter && (ev.mods & MOD_SHIFT) == 0 {
				if nf := elicit_next_text_field(item, u.focus_field, false); nf > u.focus_field {
					u.focus_field = nf
				} else {
					_ = elicit_ui_send(app, item, .Accept)
				}
				return true
			}
			fld := &g_mcpx_elicit_fields[u.focus_field]
			h := field_history_for(fld, i64(9000 + u.focus_field))
			field_history_sync(h, app.elapsed_sec)
			if cmd := edit_cmd_from_key(ev.key, ev.mods); cmd != .None {
				if cmd == .Paste || cmd == .Paste_Inline {
					buf: [4096]u8
					n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
					if n > 0 && field_append_text(fld, strings.trim_space(string(buf[:n]))) {
						field_history_sync(h, app.elapsed_sec)
						u.err_field = -1
						u.err_len = 0
					}
				} else if _, changed := edit_field_apply(fld, cmd, false, h, app.elapsed_sec); changed {
					field_history_sync(h, app.elapsed_sec)
					u.err_field = -1
					u.err_len = 0
				}
				return true
			}
			if (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) == 0 {
				field_handle_event(fld, ev)
				u.err_field = -1
				u.err_len = 0
				return true
			}
		}
	} else if ev.key == .Enter && (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT | MOD_SHIFT)) == 0 && app.composer_field.len == 0 {
		_ = elicit_ui_send(app, item, .Accept)
		return true
	}
	return false
}

mcpx_elicit_ui_handle_text :: proc(app: ^App_State, ev: Event) -> bool {
	if app.beh.overlay_count > 0 || ev.kind != .Text || (ev.mods & (MOD_CMD | MOD_CTRL | MOD_ALT)) != 0 do return false
	item, _, _ := mcpx_elicit_pending(app)
	if item == nil do return false
	u := &g_mcpx_elicit_ui
	if u.focus_field < 0 || u.focus_field >= len(item.schema.fields) do return false
	k := item.schema.fields[u.focus_field].kind
	if k != .Text && k != .Number && k != .Integer do return false
	fld := &g_mcpx_elicit_fields[u.focus_field]
	field_history_sync(field_history_for(fld, i64(9000 + u.focus_field)), app.elapsed_sec)
	field_handle_event(fld, ev)
	u.err_field = -1
	u.err_len = 0
	return true
}
