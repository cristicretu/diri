package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// What the 1.0 scan needs besides state.json: agents.json (executable and launch arguments per
// agent), custom agent manifests, hosts.json, the split panes of its tabs, and what can still be
// read from a state.json that was cut short. Read-only, temp memory unless it goes into the scan.

D1_Config :: struct {
	dir:       string,
	targets:   json.Object, // agents.json: "local" or a host id -> agent id -> preference
	hosts:     map[string]string, // host id -> ssh destination
	host_dirs: map[string]string, // host id -> default folder
}

D1_Split_Node :: struct {
	dir:   Split_Dir,
	pane:  int, // Leaf: index into panes
	a, b:  int,
	ratio: f32,
}

// One 1.0 tab with more than one pane.
D1_Split :: struct {
	tab:     string,
	panes:   [dynamic]string, // 1.0 session ids, in visual order
	focused: int,
	nodes:   [dynamic]D1_Split_Node,
}

d1_split_destroy :: proc(s: ^D1_Split) {
	delete(s.tab)
	for p in s.panes do delete(p)
	delete(s.panes)
	delete(s.nodes)
	s^ = {}
}

@(private = "file")
d1_read_json :: proc(path: string, max: i64 = 4 << 20) -> (json.Object, bool) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > max do return nil, false
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return nil, false
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return nil, false
	o, ok := v.(json.Object)
	return o, ok
}

d1_config_read :: proc(dir: string) -> (c: D1_Config) {
	c.dir = dir
	c.hosts = make(map[string]string, 8, context.temp_allocator)
	c.host_dirs = make(map[string]string, 8, context.temp_allocator)
	if o, ok := d1_read_json(fmt.tprintf("%s/agents.json", dir)); ok do c.targets, _ = o["targets"].(json.Object)
	if o, ok := d1_read_json(fmt.tprintf("%s/hosts.json", dir)); ok {
		arr, _ := o["hosts"].(json.Array)
		for v in arr {
			h := v.(json.Object) or_continue
			id, ssh := json_obj_str(h, "id", ""), strings.trim_space(json_obj_str(h, "ssh", ""))
			if len(id) == 0 || len(ssh) == 0 do continue
			c.hosts[id] = ssh
			c.host_dirs[id] = json_obj_str(h, "defaultCwd", "")
		}
	}
	return
}

@(private = "file")
d1_str_list :: proc(v: json.Value) -> []string {
	a, ok := v.(json.Array)
	if !ok do return nil
	out := make([dynamic]string, 0, len(a), context.temp_allocator)
	for e in a do if s, is_s := e.(json.String); is_s && len(s) > 0 && len(s) < 4096 && !strings.contains_rune(string(s), 0) do append(&out, string(s))
	return out[:]
}

// 1.0's agent id ("claude-code", "droid", a custom one), "" for a plain string command.
d1_kind_id :: proc(v: json.Value) -> (id: string, command: string) {
	if s, is_s := v.(json.String); is_s do return string(s), ""
	o, ok := v.(json.Object)
	if !ok do return
	for k, pv in o {
		po, _ := pv.(json.Object)
		switch k {
		case "agent":      return json_obj_str(po, "id", ""), ""
		case "generic":    return "generic", strings.trim_space(json_obj_str(po, "command", ""))
		case "claudeCode": return "claude-code", ""
		}
		return k, ""
	}
	return
}

// A manifest the user added or changed in <1.0 folder>/manifests/overrides.
@(private = "file")
d1_override :: proc(c: ^D1_Config, id: string) -> (json.Object, bool) {
	if len(id) == 0 || len(id) > 64 do return nil, false
	for b in transmute([]u8)id do if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.') do return nil, false
	m, ok := d1_read_json(fmt.tprintf("%s/manifests/overrides/%s.json", c.dir, id))
	if !ok do return nil, false
	a, has := m["agent"].(json.Object)
	return a, has
}

// How 1.0 launches this agent on `host` ("" = this Mac). `conv` is the conversation id, if any.
// custom: no Odin kind, so the manifest says what to run.
d1_launch_for :: proc(c: ^D1_Config, id: string, custom: bool, host, conv: string) -> (l: D1_Launch) {
	if len(id) == 0 do return
	if t, ok := c.targets[len(host) > 0 ? host : "local"].(json.Object); ok {
		if p, pok := t[id].(json.Object); pok {
			l.bin = json_obj_str(p, "executablePath", "")
			l.args = d1_str_list(p["launchArgs"])
		}
	}
	m, has := d1_override(c, id)
	if has {
		if len(l.bin) == 0 do l.bin = json_obj_str(m, "binary", "")
		if sa := d1_str_list(m["spawnArgs"]); len(sa) > 0 {
			all := make([dynamic]string, 0, len(sa) + len(l.args), context.temp_allocator)
			append(&all, ..sa)
			append(&all, ..l.args)
			l.args = all[:]
		}
	}
	if !custom do return
	l.name = has ? json_obj_str(m, "displayName", id) : (id == "whipcode" ? "WhipCode" : id)
	if len(l.bin) == 0 do l.bin = id
	if !has || !diri1_is_safe_resume_id(conv) do return
	conv_o, _ := m["conversation"].(json.Object)
	res_o, _ := conv_o["resume"].(json.Object)
	exact := d1_str_list(res_o["exactArgs"])
	if len(exact) == 0 do return // nothing but "the latest one": start fresh instead
	out := make([]string, len(exact), context.temp_allocator)
	for a, i in exact do out[i], _ = strings.replace_all(a, "{id}", conv, context.temp_allocator)
	l.rargs = out
	return
}

// ── Split panes ──────────────────────────────────────────────────────────────

@(private = "file")
d1_layout_node :: proc(v: json.Value, s: ^D1_Split, pane_ids: ^[dynamic]string, depth: int) -> int {
	o, ok := v.(json.Object)
	if !ok || depth > 16 do return -1
	me := len(s.nodes)
	append(&s.nodes, D1_Split_Node{})
	if json_obj_str(o, "type", "") == "pane" {
		sid := json_obj_str(o, "sessionId", "")
		if len(sid) == 0 do return -1
		s.nodes[me] = {dir = .Leaf, pane = len(s.panes)}
		append(&s.panes, strings.clone(sid))
		append(pane_ids, json_obj_str(o, "id", ""))
		return me
	}
	// horizontal = side by side
	dir: Split_Dir = json_obj_str(o, "axis", "horizontal") == "vertical" ? .Column : .Row
	a := d1_layout_node(o["first"], s, pane_ids, depth + 1)
	if a < 0 do return -1
	b := d1_layout_node(o["second"], s, pane_ids, depth + 1)
	if b < 0 do return -1
	s.nodes[me] = {dir = dir, a = a, b = b, ratio = clamp(json_obj_f32(o, "fraction", 0.5), 0.05, 0.95)}
	return me
}

d1_splits_read :: proc(root: json.Object, out: ^[dynamic]D1_Split) {
	ws, _ := root["workspaceState"].(json.Object)
	arr, _ := ws["workspaces"].(json.Array)
	for wv in arr {
		w := wv.(json.Object) or_continue
		tabs, _ := w["tabs"].(json.Array)
		for tv in tabs {
			t := tv.(json.Object) or_continue
			s := D1_Split{tab = strings.clone(json_obj_str(t, "id", ""))}
			ids := make([dynamic]string, 0, 8, context.temp_allocator)
			if d1_layout_node(t["layout"], &s, &ids, 0) < 0 || len(s.panes) < 2 || len(s.tab) == 0 {
				d1_split_destroy(&s)
				continue
			}
			want := json_obj_str(t, "focusedPane", "")
			for id, i in ids do if id == want do s.focused = i
			append(out, s)
		}
	}
}

// ── A state.json cut short ───────────────────────────────────────────────────

// Every complete object of the top-level array `key`, from a file that doesn't parse as a whole.
d1_salvage_array :: proc(data: string, key: string) -> json.Array {
	out := make([dynamic]json.Value, 0, 32, context.temp_allocator)
	at := strings.index(data, fmt.tprintf(`"%s":`, key))
	if at < 0 do return json.Array(out)
	i := at + len(key) + 3
	for i < len(data) && data[i] != '[' do i += 1
	i += 1
	for i < len(data) {
		for i < len(data) && (data[i] == ',' || data[i] == ' ' || data[i] == '\n' || data[i] == '\r' || data[i] == '\t') do i += 1
		if i >= len(data) || data[i] != '{' do break
		start := i
		depth, in_str, esc := 0, false, false
		for i < len(data) {
			b := data[i]
			i += 1
			if in_str {
				if esc do esc = false
				else if b == '\\' do esc = true
				else if b == '"' do in_str = false
				continue
			}
			if b == '"' do in_str = true
			if b == '{' do depth += 1
			if b == '}' {
				depth -= 1
				if depth == 0 do break
			}
		}
		if depth != 0 do break // the one it was cut in
		if v, err := json.parse(transmute([]u8)data[start:i], allocator = context.temp_allocator); err == .None do append(&out, v)
	}
	return json.Array(out)
}

// state.json's object (temp). broken: it didn't parse and this is what could be read. When the
// file is missing or holds nothing, the copy 1.0 set aside (state.json.corrupt) is tried the same way.
d1_state_read :: proc(dir: string) -> (root: json.Object, found, broken: bool) {
	for name in ([2]string{"state.json", "state.json.corrupt"}) {
		path := fmt.tprintf("%s/%s", dir, name)
		fi, err := os.stat(path, context.temp_allocator)
		if err != nil || fi.type != .Regular || fi.size > DIRI1_MAX_STATE_FILE_BYTES do continue
		data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
		if rerr != nil do continue
		if v, jerr := json.parse(data, allocator = context.temp_allocator); jerr == .None {
			if o, ok := v.(json.Object); ok do return o, true, name != "state.json"
		}
		ss, ps := d1_salvage_array(string(data), "sessions"), d1_salvage_array(string(data), "projects")
		if len(ss) == 0 && len(ps) == 0 do continue
		o := make(json.Object, allocator = context.temp_allocator)
		o["sessions"], o["projects"] = ss, ps
		return o, true, true
	}
	return nil, false, true
}

// One line of at most 96 bytes, cut between characters, without control characters.
d1_one_line :: proc(raw: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 100, context.temp_allocator)
	space := true
	for r in strings.trim_space(raw) {
		c := r
		if c == '\n' || c == '\r' || c == '\t' do c = ' '
		if c < 0x20 || (c >= 0x7f && c < 0xa0) || c == 0x2028 || c == 0x2029 || (c >= 0x202a && c <= 0x202e) || (c >= 0x2066 && c <= 0x2069) do continue
		if c == ' ' && space do continue
		space = c == ' '
		if len(sb.buf) + 4 > 96 do break
		strings.write_rune(&sb, c)
	}
	return strings.clone(strings.trim_space(strings.to_string(sb)), allocator)
}

// 1.0 keeps what was pinned from the sidebar in its app settings, not with the session.
d1_scan_pins :: proc(scan: ^Diri1_Migration_Scan, p: ^Diri1_Prefs) {
	for &s in scan.sessions do if slice.contains(p.pinned_sessions[:], s.source_id) do s.pinned = true
	for &pr in scan.projects do if slice.contains(p.pinned_projects[:], pr.source_id) do pr.pinned = true
}
