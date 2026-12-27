package diri

// Advertised MCP JSON Schema sanitizer (modeled on T3 Code's advertisedJsonSchema.ts).
//
// Upstream MCP servers frequently advertise `inputSchema` payloads that trigger 400 validation
// errors in Claude, Codex, or Gemini/ACP (missing top-level `type: "object"` or `properties`,
// `$schema` / `nullable` / `const` quirks, array `type: ["string","null"]`, non-string or empty
// `enum`, empty `required: []`, top-level `anyOf`/`oneOf`/`allOf`, safe-integer bound noise,
// optional `null` union branches, arrays without `items`, or `application/json` string fallbacks).
//
// Sanitizing upstream `tools/list` once on fetch keeps every consumer (Claude, Codex, OpenCode,
// ACP agents, and compact `tool_search`) clean without paying repeated CPU cost.

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

MCPX_SCHEMA_MAX_DEPTH :: 32
MCPX_MAX_SAFE_INT     :: i64(9007199254740991)
MCPX_MIN_SAFE_INT     :: i64(-9007199254740991)

// Sanitizes one MCP tool's `inputSchema` JSON value and returns a new value allocated with
// `allocator`. Guarantees a top-level object with `type: "object"` and a `properties` object,
// with no top-level `anyOf`/`oneOf`/`allOf`.
mcpx_sanitize_input_schema :: proc(schema: json.Value, allocator := context.temp_allocator) -> json.Value {
	compacted := schema_compact(schema, false, 0, context.temp_allocator)
	root, is_obj := compacted.(json.Object)
	if !is_obj {
		root = make(json.Object, 2, context.temp_allocator)
	}

	// Flatten top-level allOf (merge properties + union of required).
	if ao, has_all := root["allOf"].(json.Array); has_all {
		props, has_props := root["properties"].(json.Object)
		if !has_props do props = make(json.Object, 4, context.temp_allocator)
		req_seen := make(map[string]bool, 4, context.temp_allocator)
		req_list := make([dynamic]json.Value, 0, 4, context.temp_allocator)
		if er, has_r := root["required"].(json.Array); has_r {
			for rv in er do if rs, ok := rv.(json.String); ok && len(rs) > 0 && !req_seen[rs] {
				req_seen[rs] = true
				append(&req_list, json.Value(rs))
			}
		}
		for branch in ao {
			bo, ok := branch.(json.Object)
			if !ok do continue
			if bp, okp := bo["properties"].(json.Object); okp {
				for k, v in bp do if !(k in props) do props[k] = v
			}
			if br, okr := bo["required"].(json.Array); okr {
				for rv in br do if rs, oks := rv.(json.String); oks && len(rs) > 0 && !req_seen[rs] {
					req_seen[rs] = true
					append(&req_list, json.Value(rs))
				}
			}
		}
		root["properties"] = props
		if len(req_list) > 0 do root["required"] = json.Array(req_list)
		else do delete_key(&root, "required")
		delete_key(&root, "allOf")
	}

	// Claude and Gemini reject top-level anyOf/oneOf on tool inputSchema: merge object branches.
	for ukey in ([2]string{"anyOf", "oneOf"}) {
		if branches, has_u := root[ukey].(json.Array); has_u {
			props, has_props := root["properties"].(json.Object)
			if !has_props do props = make(json.Object, 4, context.temp_allocator)
			all_obj := len(branches) > 0
			for b in branches {
				bo, ok := b.(json.Object)
				if !ok { all_obj = false; continue }
				if bp, okp := bo["properties"].(json.Object); okp {
					for k, v in bp {
						if prev, seen := props[k]; !seen {
							props[k] = v
						} else if schema_canonical(prev) != schema_canonical(v) {
							props[k] = schema_union_two(prev, v, context.temp_allocator)
						}
					}
				}
			}
			if all_obj && !("required" in root) {
				req := schema_intersect_required(branches[:], "", context.temp_allocator)
				if len(req) > 0 do root["required"] = req
			}
			root["properties"] = props
			delete_key(&root, ukey)
		}
	}
	delete_key(&root, "not")

	// Enforce top-level `type: "object"` and `properties: {...}`.
	root["type"] = json.Value("object")
	if _, ok := root["properties"].(json.Object); !ok {
		root["properties"] = make(json.Object, 0, context.temp_allocator)
	}
	if req, has_req := root["required"]; has_req {
		if cleaned, ok := schema_clean_required(req, context.temp_allocator); ok {
			root["required"] = cleaned
		} else {
			delete_key(&root, "required")
		}
	}

	return schema_clone(root, allocator)
}

// Sanitizes a raw JSON `inputSchema` string and returns the sanitized JSON string.
mcpx_sanitize_input_schema_json :: proc(raw_json: string, allocator := context.temp_allocator) -> string {
	val, perr := json.parse(transmute([]u8)raw_json, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None {
		return strings.clone(`{"type":"object","properties":{}}`, allocator)
	}
	clean := mcpx_sanitize_input_schema(val, context.temp_allocator)
	data, merr := json.marshal(clean, allocator = allocator)
	if merr != nil {
		return strings.clone(`{"type":"object","properties":{}}`, allocator)
	}
	return string(data)
}

// Sanitizes a tool entry object from an upstream MCP `tools/list` response in-place (on temp_allocator),
// replacing `inputSchema` with its sanitized form (or adding `{"type":"object","properties":{}}` if missing).
mcpx_sanitize_tool_object :: proc(tool: json.Object, allocator := context.temp_allocator) -> json.Object {
	out := make(json.Object, len(tool) + 1, allocator)
	has_schema := false
	for k, v in tool {
		if k == "inputSchema" {
			out[strings.clone(k, allocator)] = mcpx_sanitize_input_schema(v, allocator)
			has_schema = true
		} else {
			out[strings.clone(k, allocator)] = schema_clone(v, allocator)
		}
	}
	if !has_schema {
		out[strings.clone("inputSchema", allocator)] = mcpx_sanitize_input_schema(nil, allocator)
	}
	return out
}

// ── Compaction & normalization helpers ───────────────────────────────────────

@(private = "file")
schema_is_null :: proc(v: json.Value) -> bool {
	o, ok := v.(json.Object)
	if !ok || len(o) != 1 do return false
	t, has := o["type"].(json.String)
	return has && t == "null"
}

@(private = "file")
schema_is_bare_anyof :: proc(v: json.Value) -> (json.Array, bool) {
	o, ok := v.(json.Object)
	if !ok || len(o) != 1 do return nil, false
	a, has := o["anyOf"].(json.Array)
	return a, has
}

// Matches T3 Code's `Schema.fromJsonString` fallback (`type: "string"`, `contentMediaType: "application/json"`).
@(private = "file")
schema_is_json_string :: proc(v: json.Value) -> bool {
	o, ok := v.(json.Object)
	if !ok do return false
	t, hast := o["type"].(json.String)
	cm, hasc := o["contentMediaType"].(json.String)
	return hast && t == "string" && hasc && cm == "application/json"
}

@(private = "file")
schema_is_safe_int_bound :: proc(key: string, v: json.Value) -> bool {
	want: i64
	if key == "maximum" do want = MCPX_MAX_SAFE_INT
	else if key == "minimum" do want = MCPX_MIN_SAFE_INT
	else do return false
	#partial switch n in v {
	case json.Integer: return i64(n) == want
	case json.Float:   return f64(n) == f64(want)
	}
	return false
}

// Gemini rejects function declarations whose enums are empty or hold non-string items.
@(private = "file")
schema_is_invalid_enum :: proc(v: json.Value) -> bool {
	arr, ok := v.(json.Array)
	if !ok || len(arr) == 0 do return true
	for item in arr {
		if _, is_s := item.(json.String); !is_s do return true
	}
	return false
}

@(private = "file")
schema_clean_required :: proc(v: json.Value, allocator: mem.Allocator) -> (json.Array, bool) {
	arr, ok := v.(json.Array)
	if !ok || len(arr) == 0 do return nil, false
	seen := make(map[string]bool, len(arr), context.temp_allocator)
	out := make([dynamic]json.Value, 0, len(arr), allocator)
	for item in arr {
		s, is_s := item.(json.String)
		if !is_s || len(s) == 0 || seen[s] do continue
		seen[s] = true
		append(&out, json.Value(strings.clone(s, allocator)))
	}
	if len(out) == 0 do return nil, false
	return json.Array(out), true
}

@(private = "file")
schema_tag_of :: proc(branch: json.Object, key: string) -> (string, bool) {
	props, okp := branch["properties"].(json.Object)
	if !okp do return "", false
	prop, okpr := props[key].(json.Object)
	if !okpr do return "", false
	en, oke := prop["enum"].(json.Array)
	if !oke || len(en) != 1 do return "", false
	s, oks := en[0].(json.String)
	return s, oks
}

@(private = "file")
schema_union_two :: proc(a, b: json.Value, allocator: mem.Allocator) -> json.Value {
	opts := make([dynamic]json.Value, 0, 4, allocator)
	if ba, is_bare := schema_is_bare_anyof(a); is_bare {
		for x in ba do append(&opts, x)
	} else {
		append(&opts, a)
	}
	cb := schema_canonical(b)
	dup := false
	for x in opts do if schema_canonical(x) == cb { dup = true; break }
	if !dup do append(&opts, b)
	obj := make(json.Object, 1, allocator)
	obj["anyOf"] = json.Array(opts)
	return obj
}

@(private = "file")
schema_intersect_required :: proc(branches: []json.Value, skip_key: string, allocator: mem.Allocator) -> json.Array {
	if len(branches) == 0 do return nil
	first_o, ok0 := branches[0].(json.Object)
	if !ok0 do return nil
	first_req, okr := first_o["required"].(json.Array)
	if !okr || len(first_req) == 0 do return nil
	out := make([dynamic]json.Value, 0, len(first_req), allocator)
	for rv in first_req {
		name, oks := rv.(json.String)
		if !oks || len(name) == 0 || name == skip_key do continue
		in_all := true
		for bi in 1 ..< len(branches) {
			bo, okb := branches[bi].(json.Object)
			if !okb { in_all = false; break }
			br, okbr := bo["required"].(json.Array)
			if !okbr { in_all = false; break }
			found := false
			for bv in br do if bs, okbs := bv.(json.String); okbs && bs == name { found = true; break }
			if !found { in_all = false; break }
		}
		if in_all do append(&out, json.Value(strings.clone(name, allocator)))
	}
	return json.Array(out)
}

// One object for a tagged union of objects: each property once, the tag listing every value.
// Matches T3 Code's `mergeTaggedObjects`.
@(private = "file")
schema_merge_tagged_objects :: proc(branches: []json.Value, allocator: mem.Allocator) -> (json.Object, bool) {
	if len(branches) < 2 do return nil, false
	objs := make([]json.Object, len(branches), context.temp_allocator)
	for b, i in branches {
		bo, ok := b.(json.Object)
		if !ok do return nil, false
		if t, hast := bo["type"].(json.String); !hast || t != "object" do return nil, false
		if _, hasp := bo["properties"].(json.Object); !hasp do return nil, false
		objs[i] = bo
	}

	// Deterministic tag selection: iterate first branch's properties in sorted key order.
	first_props := objs[0]["properties"].(json.Object)
	keys := make([dynamic]string, 0, len(first_props), context.temp_allocator)
	for k in first_props do append(&keys, k)
	slice.sort(keys[:])

	tag := ""
	tag_vals := make([dynamic]string, 0, len(objs), context.temp_allocator)
	for k in keys {
		clear(&tag_vals)
		seen := make(map[string]bool, len(objs), context.temp_allocator)
		all_unique := true
		for o in objs {
			tv, ok := schema_tag_of(o, k)
			if !ok || seen[tv] { all_unique = false; break }
			seen[tv] = true
			append(&tag_vals, tv)
		}
		if all_unique && len(tag_vals) == len(objs) {
			tag = k
			break
		}
	}
	if len(tag) == 0 do return nil, false

	props := make(json.Object, len(first_props) + 4, allocator)
	tag_enum := make([dynamic]json.Value, 0, len(tag_vals), allocator)
	for tv in tag_vals do append(&tag_enum, json.Value(strings.clone(tv, allocator)))
	tag_prop := make(json.Object, 2, allocator)
	tag_prop["type"] = json.Value("string")
	tag_prop["enum"] = json.Array(tag_enum)
	props[strings.clone(tag, allocator)] = tag_prop

	for o in objs {
		op := o["properties"].(json.Object)
		for name, prop in op {
			if name == tag do continue
			if prev, seen := props[name]; !seen {
				props[strings.clone(name, allocator)] = prop
			} else if schema_canonical(prev) != schema_canonical(prop) {
				props[strings.clone(name, allocator)] = schema_union_two(prev, prop, allocator)
			}
		}
	}

	req := make([dynamic]json.Value, 0, 4, allocator)
	append(&req, json.Value(strings.clone(tag, allocator)))
	shared_req := schema_intersect_required(branches, tag, allocator)
	for rv in shared_req do append(&req, rv)

	merged := make(json.Object, 3, allocator)
	merged["type"] = json.Value("object")
	merged["properties"] = props
	merged["required"] = json.Array(req)
	return merged, true
}

@(private = "file")
schema_is_object_map :: proc(v: json.Value) -> (json.Object, bool) {
	o, ok := v.(json.Object)
	if !ok do return nil, false
	if t, hast := o["type"].(json.String); !hast || t != "object" do return nil, false
	if pv, hasp := o["properties"]; hasp {
		po, okp := pv.(json.Object)
		if !okp || len(po) > 0 do return nil, false
	}
	return o, true
}

@(private = "file")
schema_is_array_of_objects :: proc(v: json.Value) -> bool {
	o, ok := v.(json.Object)
	if !ok do return false
	if t, hast := o["type"].(json.String); !hast || t != "array" do return false
	items, oki := o["items"].(json.Object)
	if !oki do return false
	it, hasit := items["type"].(json.String)
	return hasit && it == "object"
}

// Matches T3 Code's `preferObjectMapOverItemArray`: when a 2-branch union is object-map vs array-of-objects,
// advertise the object map.
@(private = "file")
schema_prefer_object_map :: proc(branches: []json.Value) -> (json.Object, bool) {
	if len(branches) != 2 do return nil, false
	if om, ok := schema_is_object_map(branches[0]); ok && schema_is_array_of_objects(branches[1]) do return om, true
	if om, ok := schema_is_object_map(branches[1]); ok && schema_is_array_of_objects(branches[0]) do return om, true
	return nil, false
}

@(private = "file")
schema_compact :: proc(schema: json.Value, optional: bool, depth: int, allocator: mem.Allocator) -> json.Value {
	if depth >= MCPX_SCHEMA_MAX_DEPTH do return schema_clone(schema, allocator)
	if arr, is_arr := schema.(json.Array); is_arr {
		out := make([dynamic]json.Value, 0, len(arr), allocator)
		for item in arr do append(&out, schema_compact(item, false, depth + 1, allocator))
		return json.Array(out)
	}
	obj, is_obj := schema.(json.Object)
	if !is_obj do return schema_clone(schema, allocator)

	// Build required set for child properties.
	req_set := make(map[string]bool, 4, context.temp_allocator)
	if req_v, has_r := obj["required"].(json.Array); has_r {
		for rv in req_v do if rs, oks := rv.(json.String); oks && len(rs) > 0 do req_set[rs] = true
	}

	result := make(json.Object, len(obj) + 1, allocator)
	has_type_from_const := false
	type_union_branches: [dynamic]json.Value

	for key, val in obj {
		switch key {
		case "$schema", "$id", "$comment", "nullable":
			continue
		case "additionalProperties":
			if b, is_b := val.(json.Boolean); is_b && b do continue
		case "minimum", "maximum":
			if schema_is_safe_int_bound(key, val) do continue
		case "enum":
			if schema_is_invalid_enum(val) do continue
		case "const":
			// Gemini rejects `const`; rewrite string `const` to single-value `enum`.
			if cs, is_s := val.(json.String); is_s {
				en := make([dynamic]json.Value, 1, allocator)
				en[0] = json.Value(strings.clone(cs, allocator))
				result["enum"] = json.Array(en)
				has_type_from_const = true
			}
			continue
		case "required":
			if cleaned, ok := schema_clean_required(val, allocator); ok {
				result["required"] = cleaned
			}
			continue
		case "type":
			// Normalize Draft-7/2020-12 array types like `["string", "null"]`.
			if tarr, is_ta := val.(json.Array); is_ta {
				types := make([dynamic]string, 0, len(tarr), context.temp_allocator)
				seen_t := make(map[string]bool, len(tarr), context.temp_allocator)
				for tv in tarr {
					ts, oks := tv.(json.String)
					if !oks || len(ts) == 0 || seen_t[ts] do continue
					if optional && ts == "null" do continue
					seen_t[ts] = true
					append(&types, ts)
				}
				if len(types) == 1 {
					result["type"] = json.Value(strings.clone(types[0], allocator))
				} else if len(types) >= 2 {
					type_union_branches = make([dynamic]json.Value, 0, len(types), allocator)
					for ts in types {
						bo := make(json.Object, 1, allocator)
						bo["type"] = json.Value(strings.clone(ts, allocator))
						append(&type_union_branches, json.Value(bo))
					}
				}
				continue
			}
		case "properties":
			po, okp := val.(json.Object)
			if !okp do continue
			out_props := make(json.Object, len(po), allocator)
			for pname, pval in po {
				out_props[strings.clone(pname, allocator)] = schema_compact(pval, !req_set[pname], depth + 1, allocator)
			}
			result["properties"] = out_props
			continue
		}
		result[strings.clone(key, allocator)] = schema_compact(val, false, depth + 1, allocator)
	}

	if has_type_from_const && !("type" in result) && len(type_union_branches) == 0 {
		result["type"] = json.Value("string")
	}

	// Merge any array-type union into `anyOf`, and normalize `oneOf` into `anyOf` for Gemini/Claude parity.
	if len(type_union_branches) > 0 && !("anyOf" in result) && !("oneOf" in result) {
		result["anyOf"] = json.Array(type_union_branches)
	}
	if oo, has_one := result["oneOf"].(json.Array); has_one && !("anyOf" in result) {
		result["anyOf"] = oo
		delete_key(&result, "oneOf")
	}

	if raw_any, has_any := result["anyOf"].(json.Array); has_any {
		flat := make([dynamic]json.Value, 0, len(raw_any), allocator)
		for b in raw_any {
			if inner, is_bare := schema_is_bare_anyof(b); is_bare {
				for x in inner do append(&flat, x)
			} else {
				append(&flat, b)
			}
		}
		branches := make([dynamic]json.Value, 0, len(flat), allocator)
		seen_b := make(map[string]bool, len(flat), context.temp_allocator)
		for b in flat {
			if optional && schema_is_null(b) do continue
			if schema_is_json_string(b) do continue
			canon := schema_canonical(b)
			if seen_b[canon] do continue
			seen_b[canon] = true
			append(&branches, b)
		}
		delete_key(&result, "anyOf")

		only_obj: json.Object
		has_only := false
		if len(branches) == 1 {
			if bo, ok := branches[0].(json.Object); ok {
				only_obj = bo
				has_only = true
			}
		} else if len(branches) >= 2 {
			if merged, ok := schema_merge_tagged_objects(branches[:], allocator); ok {
				only_obj = merged
				has_only = true
			} else if pref, ok2 := schema_prefer_object_map(branches[:]); ok2 {
				only_obj = pref
				has_only = true
			}
		}

		if has_only {
			merged := make(json.Object, len(only_obj) + len(result), allocator)
			for k, v in only_obj do merged[strings.clone(k, allocator)] = v
			for k, v in result do merged[strings.clone(k, allocator)] = v
			result = merged
		} else if len(branches) > 0 {
			result["anyOf"] = json.Array(branches)
		}
	}

	schema_array_items(&result, allocator)
	if branches, has_any := result["anyOf"].(json.Array); has_any { // `type: ["array", "null"]` split above
		for &b in branches do if bo, ok := b.(json.Object); ok {
			schema_array_items(&bo, allocator)
			b = bo
		}
	}
	return result
}

// Gemini refuses the whole request when any array leaves out `items`; an empty one means "anything".
@(private = "file")
schema_array_items :: proc(o: ^json.Object, allocator: mem.Allocator) {
	if t, ok := o["type"].(json.String); ok && t == "array" && !("items" in o^) {
		o[strings.clone("items", allocator)] = make(json.Object, 0, allocator)
	}
}

@(private = "file")
schema_clone :: proc(v: json.Value, allocator: mem.Allocator) -> json.Value {
	switch x in v {
	case json.Null:
		return nil
	case json.Integer:
		return x
	case json.Float:
		return x
	case json.Boolean:
		return x
	case json.String:
		return strings.clone(x, allocator)
	case json.Array:
		out := make([dynamic]json.Value, len(x), allocator)
		for item, i in x do out[i] = schema_clone(item, allocator)
		return json.Array(out)
	case json.Object:
		out := make(json.Object, len(x), allocator)
		for k, val in x do out[strings.clone(k, allocator)] = schema_clone(val, allocator)
		return out
	}
	return nil
}

// Deterministic canonical JSON string (sorted object keys) on context.temp_allocator for branch dedup.
@(private = "file")
schema_canonical :: proc(v: json.Value) -> string {
	sb := strings.builder_make(context.temp_allocator)
	schema_write_canonical(&sb, v)
	return strings.to_string(sb)
}

@(private = "file")
schema_write_canonical :: proc(sb: ^strings.Builder, v: json.Value) {
	switch x in v {
	case json.Null:
		strings.write_string(sb, "null")
	case json.Boolean:
		strings.write_string(sb, x ? "true" : "false")
	case json.Integer:
		fmt.sbprintf(sb, "%d", x)
	case json.Float:
		fmt.sbprintf(sb, "%v", x)
	case json.String:
		json_write_str(sb, x)
	case json.Array:
		strings.write_byte(sb, '[')
		for item, i in x {
			if i > 0 do strings.write_byte(sb, ',')
			schema_write_canonical(sb, item)
		}
		strings.write_byte(sb, ']')
	case json.Object:
		keys := make([dynamic]string, 0, len(x), context.temp_allocator)
		for k in x do append(&keys, k)
		slice.sort(keys[:])
		strings.write_byte(sb, '{')
		for k, i in keys {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, k)
			strings.write_byte(sb, ':')
			schema_write_canonical(sb, x[k])
		}
		strings.write_byte(sb, '}')
	}
}
