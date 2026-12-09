package diri

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// MCP tools for Settings › Events, so an agent can set up "when X happens, start an agent" the way
// it schedules runs (schedules_mcp.odin). The daemon owns sources and routes (events.odin); these
// tools send it evr_* ops, answered by events_mcp_handle_op below, and get plain JSON back.
//
// Secrets never pass through here: no tool takes a token or secret (they are refused unread), and
// no reply carries one. Connecting Slack or a webhook app needs one, so connect_source only adds a
// watched folder or git repo and sends everything else to Settings › Events.

EVENTS_MCP_TOOLS_JSON :: `{"name":"diri_list_event_sources","description":"List the sources connected in Settings › Events (Slack, GitHub, Linear, Sentry, Vercel, a webhook link, a watched folder or git repo, a command) with their status in words: connected, connecting, needs setup, paused, or the error. Never returns tokens.","inputSchema":{"type":"object","properties":{}}},` +
	`{"name":"diri_list_routes","description":"List event routes. A route picks events from a source and starts an agent with each one, in a project, with a prompt. Each has a summary in words, e.g. \"When someone @mentions the app in Slack → Claude Opus 4.5 in anara\".","inputSchema":{"type":"object","properties":{}}},` +
	`{"name":"diri_create_route","description":"Start an agent when something happens in a connected source, e.g. a Slack @mention or a new GitHub pull request. Each matching event opens a NEW session (or continues the one for the same Slack thread / PR) in project with the event and prompt. The route lives in Diri, not in this session, and runs while Diri runs. The source must already be connected (diri_list_event_sources); if it isn't, tell the user to add it in Settings › Events. Replies the agent posts back (Slack, GitHub, Linear) wait for the user's OK. Confirm to the user with the returned summary.","inputSchema":{"type":"object","properties":{"source":{"type":"string","description":"Source name from diri_list_event_sources, or its kind (slack, github…) when only one is connected."},"event":{"type":"string","description":"Event type, * allowed: app_mention, message.im (Slack); pull_request.opened, issue_comment.*, push (GitHub); issue.*, comment.* (Linear); deployment.error (Vercel); git.commit, git.branch; command.failed; *."},"filter":{"type":"array","description":"Only events matching every condition.","items":{"type":"object","properties":{"field":{"type":"string","description":"text, sender, channel, title, url, repo, action, or a payload path like user.id."},"op":{"type":"string","enum":["eq","neq","contains","prefix","exists"]},"value":{"type":"string"}},"required":["field","op"]}},"project":{"type":"string","description":"Project name from the sidebar, or a folder path (default: this session's)."},"agent":{"type":"string","description":"Model ID or name, e.g. claude, codex, opus (default: this session's)."},"prompt":{"type":"string","description":"Instructions sent with each event. {{text}}, {{sender}}, {{channel}}, {{title}}, {{url}} insert the event's fields. Default: the event as it arrived."},"sessions":{"type":"string","enum":["per_conversation","one_session"],"description":"per_conversation (default): one session per Slack thread, PR or issue. one_session: every event goes to the same session."},"name":{"type":"string","description":"Short name shown in Settings (default: from the trigger)."},"on":{"type":"boolean","description":"Create it turned off with false."}},"required":["source","event"]}},` +
	`{"name":"diri_update_route","description":"Change a route: only the fields you pass change. on:false turns it off, on:true back on. Pass filter:[] to remove the filter.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string","description":"ID from diri_list_routes."},"source":{"type":"string"},"event":{"type":"string"},"filter":{"type":"array","items":{"type":"object"}},"project":{"type":"string"},"agent":{"type":"string"},"prompt":{"type":"string"},"sessions":{"type":"string","enum":["per_conversation","one_session"]},"name":{"type":"string"},"on":{"type":"boolean"}},"required":["route_id"]}},` +
	`{"name":"diri_delete_route","description":"Delete a route. Sessions it started stay.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string","description":"ID from diri_list_routes."}},"required":["route_id"]}},` +
	`{"name":"diri_list_route_runs","description":"Recent events a route took, newest first: when, what arrived, what happened (started an agent, merged, skipped by the filter, slowed down) and the session_id it started.","inputSchema":{"type":"object","properties":{"route_id":{"type":"string","description":"One route (default: all routes)."},"limit":{"type":"integer","description":"Default 10, at most 50."}}}},` +
	`{"name":"diri_connect_source","description":"Watch a folder or a git repo as an event source. Sources that need a token or secret (Slack, GitHub, Linear, Sentry, Vercel, webhook) and commands are connected by the user in Settings › Events; this tool says so instead. Never pass tokens.","inputSchema":{"type":"object","properties":{"kind":{"type":"string","enum":["folder","git","slack","github","linear","sentry","vercel","webhook","command"]},"path":{"type":"string","description":"Folder or repo path (folder, git)."},"pattern":{"type":"string","description":"Only files matching, e.g. *.md (folder)."},"name":{"type":"string","description":"Source name (default: from the path)."}},"required":["kind"]}}`

EVENTS_MCP_INSTRUCTIONS :: " When the user wants an agent to react to something in another app (\"when someone mentions me in Slack, have Claude answer from the anara repo\", \"when a PR opens, review it\"), check diri_list_event_sources, then diri_create_route; to run something at a time instead, use diri_schedule_agent."

// Keys that would carry a secret. Refused without reading or echoing the value.
@(private = "file")
EVR_SECRET_KEYS :: [?]string{"token", "secret", "app_token", "bot_token", "api_token", "signing_secret", "client_secret", "password", "api_key", "key"}

@(private = "file")
evr_has_secret_key :: proc(o: json.Object) -> bool {
	for k in EVR_SECRET_KEYS do if k in o do return true
	for k, _ in o {
		low := strings.to_lower(k, context.temp_allocator)
		if strings.contains(low, "token") || strings.contains(low, "secret") || strings.contains(low, "password") do return true
	}
	return false
}

@(private = "file")
evr_err :: proc(code, message: string, field := "") -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":false,"error":{"code":`)
	json_write_str(&sb, code)
	strings.write_string(&sb, `,"message":`)
	json_write_str(&sb, message)
	if len(field) > 0 {
		strings.write_string(&sb, `,"field":`)
		json_write_str(&sb, field)
	}
	strings.write_string(&sb, "}}")
	return strings.to_string(sb)
}

@(private = "file")
evr_default_model :: proc(d: ^Daemon) -> string {
	return len(d.state.prefs.default_model) > 0 ? d.state.prefs.default_model : DEFAULT_MODEL_ID
}

// Live status text per source, as the GUI gets it.
@(private = "file")
evr_refresh_status :: proc(d: ^Daemon) {
	sb := strings.builder_make(context.temp_allocator)
	events_build_state_payload_json(&d.events, &sb)
}

// "Today 14:05", "Yesterday 9:00", "Dec 3 18:20".
events_time_words :: proc(t, now: i64) -> string {
	if t <= 0 do return ""
	l := sched_local(SCHED_LOCAL_ZONE, t)
	n := sched_local(SCHED_LOCAL_ZONE, now)
	MONTHS := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	if l.day == n.day do return fmt.tprintf("Today %d:%02d", l.hour, l.minute)
	if l.day == n.day - 1 do return fmt.tprintf("Yesterday %d:%02d", l.hour, l.minute)
	return fmt.tprintf("%s %d %d:%02d", MONTHS[clamp(l.month - 1, 0, 11)], l.mday, l.hour, l.minute)
}

// What happened to an event, for agents ("started", …) and people ("Started an agent", …).
events_outcome_words :: proc(outcome: string) -> (code, words: string) {
	switch outcome {
	case "dispatched":    return "started", "Started an agent"
	case "debounced":     return "merged", "Waiting to merge with the next event"
	case "throttled":     return "slowed", "Skipped: too soon after the last one"
	case "filtered_when": return "filtered", "Skipped by the filter"
	case "bad_signature": return "rejected", "Rejected: the signature didn't match"
	case "rate_limited":  return "rate_limited", "Rejected: too many events"
	case "failed":        return "failed", "Failed"
	}
	return "no_route", "No route took it"
}

// The log entries a route took, newest first (route_id, or the name for entries written before
// entries carried the id).
events_log_is_route :: proc(e: ^Event_Log_Entry, r: ^Event_Route) -> bool {
	if len(e.route_id) > 0 do return e.route_id == r.id
	return len(e.route_name) > 0 && e.route_name == r.name
}

// A route in plain fields. No secrets live on routes; sources are never written here.
@(private = "file")
evr_write_route :: proc(sb: ^strings.Builder, d: ^Daemon, r: ^Event_Route) {
	cfg := &d.events.config
	strings.write_string(sb, `{"route_id":`)
	json_write_str(sb, r.id)
	strings.write_string(sb, `,"name":`)
	json_write_str(sb, r.name)
	fmt.sbprintf(sb, `,"on":%v,"summary":`, r.enabled)
	json_write_str(sb, events_route_sentence(r, cfg.sources[:], d.state.groups[:], evr_default_model(d)))
	strings.write_string(sb, `,"source":`)
	json_write_str(sb, r.source_name)
	src, _, _ := events_route_source(cfg.sources[:], r.source_name)
	if src == nil && r.source_name != "*" do strings.write_string(sb, `,"source_connected":false`)
	strings.write_string(sb, `,"event":`)
	json_write_str(sb, len(r.event_glob) > 0 ? r.event_glob : "*")
	strings.write_string(sb, `,"filter":[`)
	for &c, i in r.when_conds {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"field":`)
		json_write_str(sb, events_filter_field(c.path))
		strings.write_string(sb, `,"op":`)
		json_write_str(sb, event_when_op_str(c.op))
		if c.op != .Exists {
			strings.write_string(sb, `,"value":`)
			json_write_str(sb, c.value)
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, `],"project":`)
	json_write_str(sb, events_project_words(d.state.groups[:], r.group_idx, r.cwd))
	cwd := r.cwd
	if len(cwd) == 0 && r.group_idx >= 0 && r.group_idx < len(d.state.groups) do cwd = d.state.groups[r.group_idx].path
	strings.write_string(sb, `,"cwd":`)
	json_write_str(sb, cwd)
	strings.write_string(sb, `,"agent":`)
	json_write_str(sb, model_spec_by_id(len(r.model_id) > 0 ? r.model_id : evr_default_model(d)).id)
	strings.write_string(sb, `,"prompt":`)
	json_write_str(sb, r.prompt_tpl)
	strings.write_string(sb, `,"sessions":`)
	json_write_str(sb, r.routing_mode == .Shared_Thread ? "one_session" : "per_conversation")
	strings.write_string(sb, `,"replies":`)
	json_write_str(sb, r.approval_policy == .Auto_Send ? "posted_without_asking" : "wait_for_ok")
	strings.write_byte(sb, '}')
}

@(private = "file")
evr_op_sources :: proc(d: ^Daemon) -> string {
	evr_refresh_status(d)
	cfg := &d.events.config
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"sources":[`)
	for &s, i in cfg.sources {
		if i > 0 do strings.write_byte(&sb, ',')
		words, code, _ := events_source_status(cfg.routes[:], &s, .EN)
		strings.write_string(&sb, `{"source":`)
		json_write_str(&sb, s.name)
		strings.write_string(&sb, `,"kind":`)
		json_write_str(&sb, event_source_kind_str(s.kind))
		fmt.sbprintf(&sb, `,"on":%v,"status":`, s.enabled)
		json_write_str(&sb, code)
		strings.write_string(&sb, `,"status_words":`)
		json_write_str(&sb, words)
		n := 0
		for &r in cfg.routes do if r.source_name == s.name do n += 1
		fmt.sbprintf(&sb, `,"routes":%d`, n)
		if len(s.path) > 0 && event_source_is_local_kind(s.kind) {
			strings.write_string(&sb, `,"path":`)
			json_write_str(&sb, s.path)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"connect_with_tool":["folder","git"],"connect_in_settings":["slack","github","linear","sentry","vercel","webhook","command"]}`)
	return strings.to_string(sb)
}

@(private = "file")
evr_op_routes :: proc(d: ^Daemon) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"routes":[`)
	for &r, i in d.events.config.routes {
		if i > 0 do strings.write_byte(&sb, ',')
		evr_write_route(&sb, d, &r)
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
evr_kind_list :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	for k, i in Event_Source_Kind {
		if int(k) > 0 do strings.write_string(&sb, ", ")
		strings.write_string(&sb, event_source_kind_str(k))
		_ = i
	}
	return strings.to_string(sb)
}

// A source name from an agent: the exact name, "*", or a kind with exactly one source of it.
@(private = "file")
evr_resolve_source :: proc(d: ^Daemon, raw: string) -> (name: string, err: string) {
	q := strings.trim_space(raw)
	if len(q) == 0 do return "", evr_err("missing_argument", "Pass source: a name from diri_list_event_sources, or its kind.", "source")
	if q == "*" do return q, ""
	cfg := &d.events.config
	for &s in cfg.sources do if s.name == q do return s.name, ""
	for &s in cfg.sources do if strings.equal_fold(s.name, q) do return s.name, ""
	if k, is_kind := event_source_kind_from_str(q); is_kind {
		found := -1
		count := 0
		for &s, i in cfg.sources do if s.kind == k {found = i; count += 1}
		if count == 1 do return cfg.sources[found].name, ""
		label := event_source_kind_label(k)
		if count == 0 {
			if k == .Folder || k == .Git {
				return "", evr_err("source_not_connected", fmt.tprintf("No %s source yet. Add one with diri_connect_source first.", strings.to_lower(label, context.temp_allocator)), "source")
			}
			return "", evr_err("source_not_connected", fmt.tprintf("%s isn't connected. Ask the user to add it in Settings › Events › Add source (it needs a token only they should enter), then create the route.", label), "source")
		}
		return "", evr_err("ambiguous_source", fmt.tprintf("More than one %s source is connected; pass its name from diri_list_event_sources.", label), "source")
	}
	names := strings.builder_make(context.temp_allocator)
	for &s, i in cfg.sources {
		if i > 0 do strings.write_string(&names, ", ")
		strings.write_string(&names, s.name)
	}
	known := strings.to_string(names)
	if len(known) == 0 do known = "none"
	return "", evr_err("source_not_found", fmt.tprintf("No source named “%s”. Connected: %s. Kinds: %s.", q, known, evr_kind_list()), "source")
}

@(private = "file")
evr_valid_event :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 do return false
	for c in s {
		if c == ' ' || c == '\t' || c == '\n' || c == '"' || c < 0x20 do return false
	}
	return true
}

@(private = "file")
EVR_NORMALIZED_FIELDS :: [?]string{"text", "sender", "channel", "title", "url", "repo", "action", "level", "event_type", "source", "thread_key", "identifier"}

// The filter from its tool shape into `when` conditions.
@(private = "file")
evr_parse_filter :: proc(v: json.Value, out: ^[dynamic]Event_When_Cond) -> string {
	if _, is_null := v.(json.Null); is_null do return ""
	arr, is_a := v.(json.Array)
	if !is_a do return evr_err("invalid_filter", "filter is a list of {field, op, value}.", "filter")
	if len(arr) > 16 do return evr_err("invalid_filter", "At most 16 filter conditions.", "filter")
	for item, i in arr {
		o, is_o := item.(json.Object)
		if !is_o do return evr_err("invalid_filter", fmt.tprintf("filter[%d] is not an object {field, op, value}.", i), "filter")
		field := strings.trim_space(json_obj_str(o, "field", json_obj_str(o, "path", "")))
		if len(field) == 0 || strings.contains_any(field, " \t\"") do return evr_err("invalid_filter", fmt.tprintf("filter[%d] needs a field, e.g. text or user.id.", i), "filter")
		op_s := strings.to_lower(strings.trim_space(json_obj_str(o, "op", "")), context.temp_allocator)
		op: Event_When_Op
		switch op_s {
		case "eq", "is", "equals":       op = .Eq
		case "neq", "is_not", "not":     op = .Neq
		case "contains":                 op = .Contains
		case "prefix", "starts_with":    op = .Prefix
		case "exists", "set":            op = .Exists
		case: return evr_err("invalid_filter", fmt.tprintf("filter[%d].op must be eq, neq, contains, prefix or exists.", i), "filter")
		}
		value := json_obj_str(o, "value", "")
		if op != .Exists && !("value" in o) do return evr_err("invalid_filter", fmt.tprintf("filter[%d] needs a value.", i), "filter")
		path := field
		normalized := false
		for f in EVR_NORMALIZED_FIELDS do if f == field {normalized = true; break}
		if !normalized && !strings.has_prefix(field, "payload.") && !strings.has_prefix(field, "state.") do path = fmt.tprintf("payload.%s", field)
		append(out, Event_When_Cond{path = strings.clone(path), op = op, value = strings.clone(value)})
	}
	return ""
}

// A project from an agent: a sidebar project name, its path, or a folder path.
@(private = "file")
evr_resolve_project :: proc(d: ^Daemon, raw: string) -> (group: int, cwd: string, err: string) {
	q := strings.trim_space(raw)
	for &g, gi in d.state.groups do if strings.equal_fold(g.name, q) || g.path == q do return gi, "", ""
	expanded := q
	if strings.has_prefix(q, "~/") do expanded = fmt.tprintf("%s/%s", os.get_env("HOME", context.temp_allocator), q[2:])
	if strings.has_prefix(expanded, "/") && os.is_dir(expanded) {
		clean := strings.trim_right(expanded, "/")
		for &g, gi in d.state.groups do if clean == g.path || strings.has_prefix(clean, fmt.tprintf("%s/", g.path)) do return gi, clean, ""
		return -1, clean, ""
	}
	// "anaralabs/anara": a project whose path ends that way.
	for &g, gi in d.state.groups do if strings.has_suffix(g.path, fmt.tprintf("/%s", strings.trim(q, "/"))) do return gi, "", ""
	names := strings.builder_make(context.temp_allocator)
	for &g, i in d.state.groups {
		if i > 0 do strings.write_string(&names, ", ")
		strings.write_string(&names, len(g.name) > 0 ? g.name : g.path)
	}
	known := strings.to_string(names)
	if len(known) == 0 do known = "none"
	return -1, "", evr_err("project_not_found", fmt.tprintf("No project “%s”. Projects: %s. A full folder path also works.", q, known), "project")
}

@(private = "file")
evr_str_arg :: proc(o: json.Object, key: string) -> (string, bool) {
	v, has := o[key]
	if !has do return "", false
	s, is_s := v.(json.String)
	if !is_s do return "", true
	return s, true
}

@(private = "file")
evr_op_upsert :: proc(d: ^Daemon, o: json.Object) -> string {
	if evr_has_secret_key(o) do return evr_err("tokens_not_accepted", "Routes don't take tokens or secrets, and this tool never handles them. Sources are connected by the user in Settings › Events.")
	cfg := &d.events.config
	rid := strings.trim_space(json_obj_str(o, "route_id", ""))
	creating := len(rid) == 0
	idx := -1
	if !creating {
		idx = events_find_route_by_id(cfg, rid)
		if idx < 0 do return evr_err("route_not_found", fmt.tprintf("No route with id “%s”; see diri_list_routes.", rid), "route_id")
	}
	for k, v in o {
		switch k {
		case "source", "event", "project", "agent", "prompt", "sessions", "name", "route_id", "caller_session_id":
			if _, is_s := v.(json.String); !is_s do return evr_err("invalid_argument", fmt.tprintf("%s must be a string.", k), k)
		case "on":
			if _, is_b := v.(json.Boolean); !is_b do return evr_err("invalid_argument", "on must be true or false.", "on")
		}
	}

	caller: ^Store_Thread
	if cid := json_obj_str(o, "caller_session_id", ""); len(cid) > 0 {
		if ti := store_find_thread(&d.state, cid); ti >= 0 do caller = &d.state.threads[ti]
	}

	r: Event_Route
	if creating {
		r = Event_Route{enabled = true, routing_mode = .Thread_Keyed, approval_policy = .Review_Before_Send, group_idx = -1}
		if caller != nil {
			r.group_idx = caller.group_idx
			r.cwd = strings.clone(caller.cwd)
			r.model_id = strings.clone(caller.model_id)
		} else {
			r.model_id = strings.clone(evr_default_model(d))
		}
	} else {
		r = event_route_clone(&cfg.routes[idx])
	}
	ok := false
	defer if !ok do event_route_destroy(&r)
	set :: proc(dst: ^string, v: string) {
		delete(dst^)
		dst^ = strings.clone(v)
	}

	if s, has := evr_str_arg(o, "source"); has || creating {
		name, err := evr_resolve_source(d, s)
		if len(err) > 0 do return err
		set(&r.source_name, name)
	}
	if s, has := evr_str_arg(o, "event"); has || creating {
		ev := strings.trim_space(s)
		if len(ev) == 0 do return evr_err("missing_argument", "Pass event: e.g. app_mention, pull_request.opened, or *.", "event")
		if !evr_valid_event(ev) do return evr_err("invalid_event", "event is one event type without spaces, e.g. app_mention or pull_request.*.", "event")
		set(&r.event_glob, ev)
	}
	if fv, has := o["filter"]; has {
		conds: [dynamic]Event_When_Cond
		if err := evr_parse_filter(fv, &conds); len(err) > 0 {
			for &c in conds do event_when_cond_destroy(&c)
			delete(conds)
			return err
		}
		for &c in r.when_conds do event_when_cond_destroy(&c)
		delete(r.when_conds)
		r.when_conds = conds
	}
	if s, has := evr_str_arg(o, "project"); has && len(strings.trim_space(s)) > 0 {
		g, cwd, err := evr_resolve_project(d, s)
		if len(err) > 0 do return err
		r.group_idx = g
		set(&r.cwd, cwd)
	}
	if s, has := evr_str_arg(o, "agent"); has && len(strings.trim_space(s)) > 0 {
		spec, matched := mention_resolve_model(s)
		if !matched do return evr_err("unknown_agent", fmt.tprintf("No agent or model “%s”. Try claude, codex, gemini, or a model ID.", strings.trim_space(s)), "agent")
		set(&r.model_id, spec.id)
	}
	if s, has := evr_str_arg(o, "prompt"); has {
		if len(s) > 8000 do return evr_err("invalid_argument", "prompt is at most 8000 characters.", "prompt")
		set(&r.prompt_tpl, strings.trim_space(s))
	}
	if s, has := evr_str_arg(o, "sessions"); has {
		switch strings.trim_space(s) {
		case "per_conversation", "": r.routing_mode = .Thread_Keyed
		case "one_session":         r.routing_mode = .Shared_Thread
		case: return evr_err("invalid_argument", "sessions is per_conversation or one_session.", "sessions")
		}
	}
	if "on" in o do r.enabled = json_obj_bool(o, "on", true)
	if s, has := evr_str_arg(o, "name"); has && len(strings.trim_space(s)) > 0 {
		n := strings.trim_space(s)
		if len(n) > 80 do return evr_err("invalid_argument", "name is at most 80 characters.", "name")
		set(&r.name, n)
	} else if creating {
		t := events_cap_first(events_trigger_words(cfg.sources[:], r.source_name, r.event_glob))
		if len(t) > 60 {
			k := 60
			for k > 0 && (t[k] & 0xC0) == 0x80 do k -= 1
			t = fmt.tprintf("%s…", t[:k])
		}
		set(&r.name, t)
	}

	if creating {
		d.events.next_seq += 1
		r.id = fmt.aprintf("rt-%d-%d", diri_now_unix(), d.events.next_seq)
		append(&cfg.routes, r)
		idx = len(cfg.routes) - 1
	} else {
		event_route_destroy(&cfg.routes[idx])
		cfg.routes[idx] = r
	}
	ok = true
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)

	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"route":`)
	evr_write_route(&sb, d, &cfg.routes[idx])
	// Say when the route can't fire yet, so the agent tells the user.
	if src, _, _ := events_route_source(cfg.sources[:], cfg.routes[idx].source_name); src != nil {
		evr_refresh_status(d)
		words, code, _ := events_source_status(cfg.routes[:], src, .EN)
		if code == "needs_setup" || code == "error" || code == "paused" {
			strings.write_string(&sb, `,"note":`)
			json_write_str(&sb, fmt.tprintf("The %s source can't receive events yet: %s. The user fixes it in Settings › Events.", src.name, words))
		}
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

event_route_clone :: proc(r: ^Event_Route) -> Event_Route {
	c := r^
	c.id = strings.clone(r.id)
	c.name = strings.clone(r.name)
	c.source_name = strings.clone(r.source_name)
	c.event_glob = strings.clone(r.event_glob)
	c.dedupe_key_tpl = strings.clone(r.dedupe_key_tpl)
	c.shared_thread_id = strings.clone(r.shared_thread_id)
	c.cwd = strings.clone(r.cwd)
	c.model_id = strings.clone(r.model_id)
	c.prompt_tpl = strings.clone(r.prompt_tpl)
	c.when_conds = make([dynamic]Event_When_Cond, 0, len(r.when_conds))
	for &w in r.when_conds do append(&c.when_conds, Event_When_Cond{path = strings.clone(w.path), op = w.op, value = strings.clone(w.value)})
	return c
}

@(private = "file")
evr_op_delete :: proc(d: ^Daemon, o: json.Object) -> string {
	rid := strings.trim_space(json_obj_str(o, "route_id", ""))
	if len(rid) == 0 do return evr_err("missing_argument", "Pass route_id from diri_list_routes.", "route_id")
	idx := events_find_route_by_id(&d.events.config, rid)
	if idx < 0 do return evr_err("route_not_found", fmt.tprintf("No route with id “%s”; see diri_list_routes.", rid), "route_id")
	event_route_destroy(&d.events.config.routes[idx])
	ordered_remove(&d.events.config.routes, idx)
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)
	return `{"ev":"mcp_result","ok":true}`
}

@(private = "file")
evr_op_runs :: proc(d: ^Daemon, o: json.Object) -> string {
	cfg := &d.events.config
	rid := strings.trim_space(json_obj_str(o, "route_id", ""))
	limit := clamp(json_obj_int(o, "limit", 10), 1, 50)
	only: ^Event_Route
	if len(rid) > 0 {
		idx := events_find_route_by_id(cfg, rid)
		if idx < 0 do return evr_err("route_not_found", fmt.tprintf("No route with id “%s”; see diri_list_routes.", rid), "route_id")
		only = &cfg.routes[idx]
	}
	now := diri_now_unix()
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"runs":[`)
	n := 0
	log := d.events.log_entries[:]
	for i := len(log) - 1; i >= 0 && n < limit; i -= 1 {
		e := &log[i]
		owner: ^Event_Route
		if only != nil {
			if !events_log_is_route(e, only) do continue
			owner = only
		} else {
			for &r in cfg.routes do if events_log_is_route(e, &r) {owner = &r; break}
			if owner == nil do continue
		}
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		code, words := events_outcome_words(e.outcome)
		strings.write_string(&sb, `{"route_id":`)
		json_write_str(&sb, owner.id)
		fmt.sbprintf(&sb, `,"at_ms":%d,"when":`, e.timestamp_ms)
		json_write_str(&sb, events_time_words(e.timestamp_ms / 1000, now))
		strings.write_string(&sb, `,"event":`)
		json_write_str(&sb, e.event_type)
		strings.write_string(&sb, `,"what":`)
		json_write_str(&sb, e.summary)
		strings.write_string(&sb, `,"outcome":`)
		json_write_str(&sb, code)
		strings.write_string(&sb, `,"outcome_words":`)
		json_write_str(&sb, words)
		if len(e.thread_id) > 0 {
			strings.write_string(&sb, `,"session_id":`)
			json_write_str(&sb, e.thread_id)
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

@(private = "file")
evr_op_connect :: proc(d: ^Daemon, o: json.Object) -> string {
	if evr_has_secret_key(o) do return evr_err("tokens_not_accepted", "This tool never takes tokens or secrets. Ask the user to connect the source in Settings › Events › Add source.")
	kind_s := strings.trim_space(json_obj_str(o, "kind", ""))
	kind, known := event_source_kind_from_str(kind_s)
	if !known do return evr_err("invalid_argument", fmt.tprintf("kind is one of: %s.", evr_kind_list()), "kind")
	if kind != .Folder && kind != .Git {
		label := event_source_kind_label(kind)
		why := kind == .Command ? "it runs a command on a timer, which the user sets up themselves" : "it needs a token or secret that only the user should enter"
		return evr_err("connect_in_settings", fmt.tprintf("Ask the user to connect %s in Settings › Events › Add source (%s). Then diri_create_route can use it.", label, why), "kind")
	}
	path := strings.trim_space(json_obj_str(o, "path", ""))
	if strings.has_prefix(path, "~/") do path = fmt.tprintf("%s/%s", os.get_env("HOME", context.temp_allocator), path[2:])
	path = strings.trim_right(path, "/")
	if len(path) == 0 || !strings.has_prefix(path, "/") do return evr_err("missing_argument", "Pass path: the full path of the folder or repo.", "path")
	if !os.is_dir(path) do return evr_err("path_not_found", fmt.tprintf("“%s” isn't a folder.", path), "path")
	if kind == .Git && !os.exists(fmt.tprintf("%s/.git", path)) do return evr_err("not_a_repo", fmt.tprintf("“%s” isn't a git repo.", path), "path")
	cfg := &d.events.config
	for &s in cfg.sources do if s.kind == kind && s.path == path {
		return fmt.tprintf(`{{"ev":"mcp_result","ok":true,"source":%q,"already_connected":true}}`, s.name)
	}
	base := path
	if k := strings.last_index_byte(path, '/'); k >= 0 do base = path[k + 1:]
	name := strings.trim_space(json_obj_str(o, "name", ""))
	if len(name) == 0 do name = fmt.tprintf("%s-%s", event_source_kind_str(kind), base)
	if len(name) > 64 || strings.contains_any(name, "/ \t\"") do return evr_err("invalid_argument", "name is a short word without spaces or slashes.", "name")
	if events_find_source_by_name(cfg, name) >= 0 do return evr_err("name_taken", fmt.tprintf("A source named “%s” exists; pass another name.", name), "name")
	pat := strings.trim_space(json_obj_str(o, "pattern", ""))
	d.events.next_seq += 1
	src := Event_Source{
		id      = fmt.aprintf("src-%d-%d", diri_now_unix(), d.events.next_seq),
		name    = strings.clone(name),
		kind    = kind,
		enabled = true,
		path    = strings.clone(path),
		glob    = strings.clone(kind == .Folder ? (len(pat) > 0 ? pat : "*") : ""),
		status  = strings.clone("idle"),
	}
	append(&cfg.sources, src)
	events_sync_lazy_transports(&d.events)
	daemon_save_events_config(d)
	daemon_broadcast_events_state(d)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"ev":"mcp_result","ok":true,"source":`)
	json_write_str(&sb, name)
	strings.write_string(&sb, `,"next":"Create a route with diri_create_route; the source starts watching once a route uses it."}`)
	return strings.to_string(sb)
}

// The daemon's evr_* ops (daemon.odin routes them here). Returns the reply line.
events_mcp_handle_op :: proc(d: ^Daemon, op: string, o: json.Object) -> string {
	switch op {
	case "evr_sources": return evr_op_sources(d)
	case "evr_routes":  return evr_op_routes(d)
	case "evr_upsert":  return evr_op_upsert(d, o)
	case "evr_delete":  return evr_op_delete(d, o)
	case "evr_runs":    return evr_op_runs(d, o)
	case "evr_connect": return evr_op_connect(d, o)
	}
	return evr_err("unknown_op", "Unknown events op")
}

// ── MCP side ────────────────────────────────────────────────────────────────

// One evr_* op to the daemon (or the in-process one in tests).
@(private = "file")
evr_mcp_call :: proc(srv: ^Mcp_Server, op_json: string, allocator: mem.Allocator) -> (string, bool) {
	if srv.direct_daemon != nil {
		v, err := json.parse_string(op_json, allocator = context.temp_allocator)
		if err != .None do return strings.clone(`{"code":"invalid_argument","message":"Invalid arguments"}`, allocator), true
		o, _ := v.(json.Object)
		return strings.clone(events_mcp_handle_op(srv.direct_daemon, json_obj_str(o, "op", ""), o), allocator), false
	}
	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 do return fmt.aprintf(`{{"code":"diri_unreachable","message":"Diri isn't running"}}`, allocator = allocator), true
	defer diri_fd_close(fd)
	if !daemon_send_line(fd, op_json) do return strings.clone(`{"code":"diri_unreachable","message":"Couldn't reach Diri"}`, allocator), true
	rx := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	tmp: [16384]u8
	for _ in 0 ..< 60 { // up to 3 s
		fds := [1]i32{fd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, 50, raw_data(ready[:])) > 0 {
			k := diri_fd_read_nonblock(fd, raw_data(tmp[:]), i32(len(tmp)))
			if k < 0 do break
			append(&rx, ..tmp[:k])
		}
		for {
			nl := -1
			for b, bi in rx do if b == '\n' {nl = bi; break}
			if nl < 0 do break
			line := string(rx[:nl])
			if strings.contains(line[:min(len(line), 40)], `"ev":"mcp_result"`) do return strings.clone(line, allocator), false
			remove_range(&rx, 0, nl + 1)
		}
	}
	return strings.clone(`{"code":"diri_unreachable","message":"Diri didn't answer"}`, allocator), true
}

// The reply as the tool's result: the error object on failure, else the reply without its "ev".
@(private = "file")
evr_mcp_result :: proc(reply: string, failed: bool, allocator: mem.Allocator) -> (string, bool) {
	if failed do return reply, true
	v, err := json.parse_string(reply, allocator = context.temp_allocator)
	if err != .None do return reply, false
	o, is_o := v.(json.Object)
	if !is_o do return reply, false
	if !json_obj_bool(o, "ok", true) {
		delete(reply, allocator)
		if eo, has := o["error"]; has {
			if s, is_s := eo.(json.String); is_s {
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, `{"code":"failed","message":`)
				json_write_str(&sb, s)
				strings.write_byte(&sb, '}')
				return strings.clone(strings.to_string(sb), allocator), true
			}
			out, _ := json.marshal(eo, allocator = context.temp_allocator)
			return strings.clone(string(out), allocator), true
		}
		return strings.clone(`{"code":"failed","message":"Failed"}`, allocator), true
	}
	// Drop the wire's "ev" key; keep the rest as sent.
	if strings.has_prefix(reply, `{"ev":"mcp_result",`) {
		out := fmt.aprintf("{{%s", reply[len(`{"ev":"mcp_result",`):], allocator = allocator)
		delete(reply, allocator)
		return out, false
	}
	return reply, false
}

@(private = "file")
evr_tool :: proc(srv: ^Mcp_Server, op: string, args: json.Object, allocator: mem.Allocator, with_caller := false) -> (string, bool) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":`)
	json_write_str(&sb, op)
	if with_caller {
		strings.write_string(&sb, `,"caller_session_id":`)
		json_write_str(&sb, srv.caller_session_id)
	}
	for k, v in args {
		if k == "op" || k == "caller_session_id" do continue
		strings.write_byte(&sb, ',')
		json_write_str(&sb, k)
		strings.write_byte(&sb, ':')
		// Secret-looking keys go through only as a marker, never their value.
		low := strings.to_lower(k, context.temp_allocator)
		if strings.contains(low, "token") || strings.contains(low, "secret") || strings.contains(low, "password") || low == "key" || low == "api_key" {
			strings.write_string(&sb, "null")
			continue
		}
		out, merr := json.marshal(v, allocator = context.temp_allocator)
		if merr != nil {
			strings.write_string(&sb, "null")
		} else {
			strings.write_string(&sb, string(out))
		}
	}
	strings.write_byte(&sb, '}')
	reply, failed := evr_mcp_call(srv, strings.to_string(sb), allocator)
	return evr_mcp_result(reply, failed, allocator)
}

// Tool names → evr_* ops (mcp_diri.odin dispatches here).
events_mcp_dispatch :: proc(srv: ^Mcp_Server, tool: string, args: json.Object, allocator: mem.Allocator) -> (result: string, is_error: bool, handled: bool) {
	switch tool {
	case "diri_list_event_sources", "list_event_sources":
		r, e := evr_tool(srv, "evr_sources", args, allocator)
		return r, e, true
	case "diri_list_routes", "list_routes":
		r, e := evr_tool(srv, "evr_routes", args, allocator)
		return r, e, true
	case "diri_create_route", "create_route":
		if "route_id" in args {
			return strings.clone(`{"code":"invalid_argument","message":"To change a route, use diri_update_route.","field":"route_id"}`, allocator), true, true
		}
		r, e := evr_tool(srv, "evr_upsert", args, allocator, true)
		return r, e, true
	case "diri_update_route", "update_route":
		if len(strings.trim_space(json_obj_str(args, "route_id", ""))) == 0 {
			return strings.clone(`{"code":"missing_argument","message":"Pass route_id from diri_list_routes.","field":"route_id"}`, allocator), true, true
		}
		r, e := evr_tool(srv, "evr_upsert", args, allocator)
		return r, e, true
	case "diri_delete_route", "delete_route":
		r, e := evr_tool(srv, "evr_delete", args, allocator)
		return r, e, true
	case "diri_list_route_runs", "list_route_runs":
		r, e := evr_tool(srv, "evr_runs", args, allocator)
		return r, e, true
	case "diri_connect_source", "connect_source":
		r, e := evr_tool(srv, "evr_connect", args, allocator)
		return r, e, true
	}
	return "", false, false
}
