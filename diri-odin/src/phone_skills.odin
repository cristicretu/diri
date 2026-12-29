package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// Slash commands ("/") and local inline skills (":skill") for the iPhone app.
//
//   GET  /api/session/<id>/skills            commands & local skills for a session (optional ?model=&agent=)
//   POST /api/session/<id>/skills/expand     expand a local :skill body for a session ({"name":"..."})
//   GET  /api/skills                         commands & local skills for New Chat (?cwd=&agent=&model=&host=)
//   POST /api/skills/expand                  expand a local :skill body for New Chat ({"name":"...","cwd":"..."})
//
// Discovery reuses agent_commands.odin (daemon cache + disk scan + plugin skills) and
// skill_expand.odin (project + user SKILL.md discovery and frontmatter stripping) so mobile
// matches desktop behavior exactly. Skill expansion only reads files discovered by
// skill_discover_in for the validated cwd; raw filesystem paths are never accepted from the phone.

@(private = "file")
skills_has_dotdot :: proc(p: string) -> bool {
	start := 0
	for i := 0; i <= len(p); i += 1 {
		if i == len(p) || p[i] == '/' || p[i] == '\\' {
			if p[start:i] == ".." do return true
			start = i + 1
		}
	}
	return false
}

// Validates an optional cwd supplied by the phone. Empty cwd is allowed (user-level skills only).
// Non-empty cwd must be an existing absolute local directory with no control chars or `..` segments.
phone_skills_validate_cwd :: proc(raw: string) -> (clean: string, ok: bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 do return "", true
	if len(s) > 4096 do return "", false
	for c in transmute([]u8)s {
		if c < 0x20 || c == 0x7f do return "", false
	}
	when ODIN_OS != .Windows {
		if strings.index_byte(s, '\\') >= 0 do return "", false
	}
	if skills_has_dotdot(s) do return "", false
	full := phone_expand_home(s)
	if len(full) == 0 || !path_abs(full) || skills_has_dotdot(full) do return "", false
	full = cmd_clean_cwd(full)
	if !os.is_dir(full) do return "", false
	return full, true
}

@(private = "file")
skills_tui_agent_key :: proc(k: Tui_Agent_Kind) -> string {
	#partial switch k {
	case .Claude: return "claude"
	case .Codex:  return "codex"
	case .Gemini: return "gemini"
	case .Grok:   return "grok"
	case .Pi:     return PI_MODEL_BASE
	}
	return ""
}

@(private = "file")
skills_safe_acp_key :: proc(s: string) -> (string, bool) {
	if !strings.has_prefix(s, "acp:") || len(s) <= 4 || len(s) > 64 do return "", false
	for b in transmute([]u8)s[4:] do if !cmd_name_byte(b) do return "", false
	return s, true
}

// Resolves a model ID without interning untrusted strings into the global model table.
@(private = "file")
skills_agent_from_model :: proc(raw: string) -> (string, bool) {
	m := strings.trim_space(raw)
	if len(m) == 0 do return "", false
	if spec, ok := mention_resolve_model(m); ok do return agent_commands_key(spec), true
	if p, is_def := model_cli_default_provider(m); is_def {
		return agent_commands_key(model_cli_default_spec(p)), true
	}
	for &spec in model_catalog_slice() {
		if spec.id == m do return agent_commands_key(spec), true
	}
	low := strings.to_lower(m, context.temp_allocator)
	if strings.has_prefix(low, "acp:") {
		base, _ := acp_model_split(low)
		if key, ok := skills_safe_acp_key(base); ok do return key, true
		return "", false
	}
	if strings.has_prefix(low, "claude-") || low == "claude" do return "claude", true
	if strings.has_prefix(low, "gpt-") || strings.has_prefix(low, "codex") || strings.has_prefix(low, "o1") || strings.has_prefix(low, "o3") || strings.has_prefix(low, "o4") {
		return "codex", true
	}
	if strings.has_prefix(low, "gemini-") || low == "gemini" do return "gemini", true
	if strings.has_prefix(low, "grok-") || low == "grok" do return "grok", true
	return "", false
}

// Maps explicit `model` or `agent` parameters (or the daemon's default model) to an agent_commands key.
@(private = "file")
skills_resolve_agent :: proc(d: ^Daemon, agent_raw, model_raw: string) -> string {
	if key, ok := skills_agent_from_model(model_raw); ok do return key
	a := strings.trim_space(agent_raw)
	if len(a) > 0 {
		low := strings.to_lower(a, context.temp_allocator)
		switch low {
		case "claude", "claude-code": return "claude"
		case "codex":                 return "codex"
		case "gemini":                return "gemini"
		case "grok":                  return "grok"
		case "pi":                    return PI_MODEL_BASE
		}
		if strings.has_prefix(low, "acp:") {
			base, _ := acp_model_split(low)
			if key, ok := skills_safe_acp_key(base); ok do return key
			return ""
		}
		if key, ok := skills_agent_from_model(a); ok do return key
		return ""
	}
	if d != nil {
		def := len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id()
		return agent_commands_key(model_spec_by_id(def))
	}
	return ""
}

@(private = "file")
skills_thread_agent :: proc(d: ^Daemon, th: ^Store_Thread) -> string {
	mid := len(th.model_id) > 0 ? th.model_id : (len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : model_default_id())
	spec := model_spec_by_id(mid)
	key := agent_commands_key(spec)
	if len(key) == 0 && len(th.acp_agent) > 0 do return th.acp_agent
	return key
}

@(private = "file")
skills_term_info :: proc(id: string) -> (cwd, host, agent: string) {
	if strings.has_prefix(id, REMOTE_ID_PREFIX) {
		rec, _ := phone_remote_record(id[len(REMOTE_ID_PREFIX):])
		return rec.cwd, rec.host, skills_tui_agent_key(rec.agent)
	}
	for t in phone_term_rows() do if t.id == id {
		k := t.agent != .Shell && t.agent != .Generic ? t.agent : t.launch
		return t.cwd, "", skills_tui_agent_key(k)
	}
	e, _ := phone_d1_entry(id)
	return e.cwd, "", skills_tui_agent_key(e.agent)
}

@(private = "file")
skills_write_command :: proc(sb: ^strings.Builder, it: ^Agent_Command, n: ^int, force_skill := false) {
	if n^ > 0 do strings.write_byte(sb, ',')
	n^ += 1
	strings.write_string(sb, `{"name":`)
	phone_json_str(sb, it.name)
	strings.write_string(sb, `,"description":`)
	phone_json_str(sb, it.desc)
	if len(it.hint) > 0 {
		strings.write_string(sb, `,"argumentHint":`)
		phone_json_str(sb, it.hint)
	}
	fmt.sbprintf(sb, `,"builtin":%v,"skill":%v,"userInvocationOnly":%v}`, it.builtin, force_skill || it.skill, it.user_invocation_only)
}

// Writes the full JSON payload for `GET /api/skills` and `GET /api/session/<id>/skills`.
// Must run on the daemon main loop so plugins_daemon_sync and plugin_skills_each are thread-safe.
@(private = "file")
skills_write_list_json :: proc(d: ^Daemon, sb: ^strings.Builder, agent, cwd: string, remote: bool) {
	clean_cwd := cmd_clean_cwd(cwd)
	strings.write_string(sb, `{"agent":`)
	phone_json_str(sb, agent)
	strings.write_string(sb, `,"cwd":`)
	phone_json_str(sb, clean_cwd)
	fmt.sbprintf(sb, `,"remote":%v,"commands":[`, remote)
	if remote {
		strings.write_string(sb, `],"skills":[]}`)
		return
	}

	if len(agent) > 0 {
		plugins_daemon_sync(d)
		sync.mutex_lock(&g_cmd_daemon.mu)
		e := cmd_daemon_list(agent, clean_cwd)
		n := 0
		seen := make(map[string]bool, e != nil ? len(e.items) : 8, context.temp_allocator)
		if e != nil {
			for &it in e.items {
				if !cmd_visible(agent, &it) do continue
				seen[it.name] = true
				skills_write_command(sb, &it, &n)
			}
		}
		if agent != PI_MODEL_BASE {
			for &ps in plugin_skills_each() {
				for &it in ps.list {
					if it.name in seen do continue
					seen[it.name] = true
					skills_write_command(sb, &it, &n, force_skill = true)
				}
			}
		}
		sync.mutex_unlock(&g_cmd_daemon.mu)
	}

	strings.write_string(sb, `],"skills":[`)
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	local := skill_discover_in(
		clean_cwd,
		home,
		os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator),
		os.get_env("CODEX_HOME", context.temp_allocator),
		context.temp_allocator,
	)
	for &sk, i in local {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"name":`)
		phone_json_str(sb, sk.name)
		strings.write_string(sb, `,"description":`)
		phone_json_str(sb, sk.desc)
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]}")
}

@(private = "file")
Skills_List_Query :: struct {
	id:           string,
	surface:      Phone_Surface,
	agent_in:     string,
	model_in:     string,
	cwd_in:       string,
	host_in:      string,
	found:        bool,
	sb:           strings.Builder, // heap
}

phone_skills :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	cwd_raw, _ := phone_query(r, "cwd")
	host_raw, _ := phone_query(r, "host")
	agent_raw, _ := phone_query(r, "agent")
	model_raw, _ := phone_query(r, "model")

	host := strings.trim_space(host_raw)
	cwd := ""
	if len(host) == 0 {
		ok: bool
		cwd, ok = phone_skills_validate_cwd(cwd_raw)
		if !ok {
			phone_error(res, 400, "that isn't a valid folder")
			return
		}
	} else {
		cwd = strings.trim_space(cwd_raw)
	}

	q := Skills_List_Query{
		agent_in = agent_raw,
		model_in = model_raw,
		cwd_in   = cwd,
		host_in  = host,
		sb       = strings.builder_make(0, 4096),
	}
	defer strings.builder_destroy(&q.sb)
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Skills_List_Query) {
		agent := skills_resolve_agent(d, q.agent_in, q.model_in)
		skills_write_list_json(d, &q.sb, agent, q.cwd_in, len(q.host_in) > 0)
		q.found = true
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	phone_ok(res, strings.to_string(q.sb))
}

phone_session_skills :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	if surface == .Note {
		phone_error(res, 400, "a note has no skills")
		return
	}
	agent_raw, _ := phone_query(r, "agent")
	model_raw, _ := phone_query(r, "model")

	q := Skills_List_Query{
		id       = id,
		surface  = surface,
		agent_in = agent_raw,
		model_in = model_raw,
		sb       = strings.builder_make(0, 4096),
	}
	defer strings.builder_destroy(&q.sb)

	if surface == .Term {
		term_agent := ""
		q.cwd_in, q.host_in, term_agent = skills_term_info(id)
		if len(q.agent_in) == 0 && len(q.model_in) == 0 do q.agent_in = term_agent
	}

	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Skills_List_Query) {
		if q.surface == .Chat {
			ti := store_find_thread(&d.state, q.id)
			if ti < 0 || d.state.threads[ti].closed_bg do return
			th := &d.state.threads[ti]
			cwd := len(th.host) > 0 ? th.remote_cwd : daemon_thread_cwd(d, th, "")
			agent := (len(q.agent_in) > 0 || len(q.model_in) > 0) ? skills_resolve_agent(d, q.agent_in, q.model_in) : skills_thread_agent(d, th)
			skills_write_list_json(d, &q.sb, agent, cwd, len(th.host) > 0)
			q.found = true
			return
		}
		agent := (len(q.agent_in) > 0 || len(q.model_in) > 0) ? skills_resolve_agent(d, q.agent_in, q.model_in) : ""
		skills_write_list_json(d, &q.sb, agent, q.cwd_in, len(q.host_in) > 0)
		q.found = true
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	if !q.found {
		phone_error(res, 404, "no such session")
		return
	}
	phone_ok(res, strings.to_string(q.sb))
}

@(private = "file")
skills_expand_for_cwd :: proc(cwd, name_raw: string, res: ^Phone_Response) {
	name := strings.trim_space(name_raw)
	if strings.has_prefix(name, ":") do name = name[1:]
	if len(name) == 0 || len(name) > 128 {
		phone_error(res, 400, "invalid skill name")
		return
	}
	for b in transmute([]u8)name {
		if !skill_name_byte(b) {
			phone_error(res, 400, "invalid skill name")
			return
		}
	}

	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	items := skill_discover_in(
		cmd_clean_cwd(cwd),
		home,
		os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator),
		os.get_env("CODEX_HOME", context.temp_allocator),
		context.temp_allocator,
	)
	matched: ^Local_Skill
	for &it in items {
		if it.name == name {
			matched = &it
			break
		}
	}
	if matched == nil || len(matched.path) == 0 {
		phone_error(res, 404, "no such skill")
		return
	}
	data, err := os.read_entire_file(matched.path, context.temp_allocator)
	if err != nil {
		phone_error(res, 404, "no such skill")
		return
	}
	raw := string(data)
	truncated := len(raw) > SKILL_BODY_MAX_BYTES
	if truncated {
		raw = raw[:utf8_prefix_len(raw, SKILL_BODY_MAX_BYTES)]
	}
	body := skill_strip_frontmatter(raw)

	sb := strings.builder_make(0, len(body) + 128, context.temp_allocator)
	strings.write_string(&sb, `{"name":`)
	phone_json_str(&sb, matched.name)
	strings.write_string(&sb, `,"description":`)
	phone_json_str(&sb, matched.desc)
	strings.write_string(&sb, `,"body":`)
	phone_json_str(&sb, body)
	fmt.sbprintf(&sb, `,"truncated":%v}`, truncated)
	phone_ok(res, strings.to_string(sb))
}

phone_skill_expand :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	if len(strings.trim_space(json_obj_str(o, "host", ""))) > 0 {
		phone_error(res, 404, "skills on a host aren't available on the phone yet")
		return
	}
	cwd, cwd_ok := phone_skills_validate_cwd(json_obj_str(o, "cwd", ""))
	if !cwd_ok {
		phone_error(res, 400, "that isn't a valid folder")
		return
	}
	skills_expand_for_cwd(cwd, json_obj_str(o, "name", ""), res)
}

@(private = "file")
Skill_Session_Dir :: struct {
	id:    string,
	found: bool,
	cwd:   string, // heap
	host:  string, // heap
}

phone_session_skill_expand :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	if surface == .Note {
		phone_error(res, 400, "a note has no skills")
		return
	}
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	cwd, host := "", ""
	if surface == .Chat {
		q := Skill_Session_Dir{id = id}
		reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Skill_Session_Dir) {
			ti := store_find_thread(&d.state, q.id)
			if ti < 0 || d.state.threads[ti].closed_bg do return
			th := &d.state.threads[ti]
			q.found = true
			q.host = strings.clone(th.host)
			q.cwd = strings.clone(daemon_thread_cwd(d, th, ""))
		})
		defer {
			delete(q.cwd)
			delete(q.host)
		}
		if !reached {
			phone_unavailable(res)
			return
		}
		if !q.found {
			phone_error(res, 404, "no such session")
			return
		}
		cwd = strings.clone(q.cwd, context.temp_allocator)
		host = strings.clone(q.host, context.temp_allocator)
	} else {
		cwd, host, _ = skills_term_info(id)
	}
	if len(host) > 0 {
		phone_error(res, 404, "skills on a host aren't available on the phone yet")
		return
	}
	skills_expand_for_cwd(cwd, json_obj_str(o, "name", ""), res)
}
