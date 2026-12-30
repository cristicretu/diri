package diri

import "core:fmt"
import "core:strings"

// Plain words for sources and routes, shared by Settings › Events and the MCP tools, so the page
// and an agent describe a route the same way:
//
//   When someone @mentions the app in Slack → Claude Opus 4.5 in anara
//
// A source is a connection (Slack, a GitHub webhook, a watched folder…). A route picks events from
// a source and starts an agent with each one, in a project, with a prompt.

// The kind a route listens to: its source's kind, or the source name read as a kind ("slack") when
// that source isn't configured.
events_route_source :: proc(sources: []Event_Source, source_name: string) -> (src: ^Event_Source, kind: Event_Source_Kind, has_kind: bool) {
	for &s in sources do if s.name == source_name do return &s, s.kind, true
	if k, ok := event_source_kind_from_str(source_name); ok do return nil, k, true
	return nil, .Webhook, false
}

@(private = "file")
words_base :: proc(p: string) -> string {
	q := strings.trim_right(p, "/")
	if i := strings.last_index_byte(q, '/'); i >= 0 && i + 1 < len(q) do return q[i + 1:]
	return q
}

@(private = "file")
words_command :: proc(src: ^Event_Source) -> string {
	if src == nil || len(src.command_argv) == 0 do return "the command"
	c := src.command_argv[len(src.command_argv) - 1]
	if len(c) > 32 do c = fmt.tprintf("%s…", c[:32])
	return fmt.tprintf("“%s”", c)
}

// "someone @mentions the app in Slack": the trigger as a clause (after "When").
events_trigger_words :: proc(sources: []Event_Source, source_name, glob_in: string) -> string {
	glob := len(glob_in) > 0 ? glob_in : "*"
	if source_name == "*" || len(source_name) == 0 {
		return glob == "*" ? "anything arrives from any source" : fmt.tprintf("any source sends “%s”", glob)
	}
	src, kind, has := events_route_source(sources, source_name)
	if !has do return glob == "*" ? fmt.tprintf("anything arrives from “%s”", source_name) : fmt.tprintf("“%s” sends “%s”", source_name, glob)
	prov := event_source_kind_label(kind)
	switch kind {
	case .Slack:
		switch glob {
		case "app_mention":                return "someone @mentions the app in Slack"
		case "message.im":                 return "someone messages the app directly in Slack"
		case "message.channels", "message": return "a message is posted in a Slack channel the app is in"
		case "message.*":                  return "a message reaches the app in Slack"
		case "reaction_added":             return "someone adds a reaction in Slack"
		}
	case .GitHub:
		switch glob {
		case "pull_request.*":       return "a pull request changes on GitHub"
		case "pull_request.opened":  return "a pull request is opened on GitHub"
		case "pull_request.closed":  return "a pull request is closed or merged on GitHub"
		case "issues.*":             return "an issue changes on GitHub"
		case "issues.opened":        return "an issue is opened on GitHub"
		case "issue_comment.*", "issue_comment.created": return "someone comments on an issue or pull request on GitHub"
		case "pull_request_review.*", "pull_request_review.submitted": return "someone reviews a pull request on GitHub"
		case "push":                 return "someone pushes to GitHub"
		case "check_run.*", "check_suite.*", "workflow_run.*": return "a check or workflow run changes on GitHub"
		}
	case .Linear:
		switch glob {
		case "issue.*":       return "a Linear issue changes"
		case "issue.create":  return "a Linear issue is created"
		case "comment.*", "comment.create": return "someone comments in Linear"
		}
	case .Sentry:
		switch glob {
		case "issue.*", "issue.created": return "Sentry reports an issue"
		case "error.*", "error.created": return "Sentry reports an error"
		}
	case .Vercel:
		switch glob {
		case "deployment.error":     return "a Vercel deployment fails"
		case "deployment.succeeded": return "a Vercel deployment succeeds"
		case "deployment.*":         return "a Vercel deployment changes"
		}
	case .Folder:
		folder := src != nil && len(src.path) > 0 ? words_base(src.path) : "the folder"
		pat := src != nil && len(src.glob) > 0 && src.glob != "*" ? fmt.tprintf(" (%s)", src.glob) : ""
		return fmt.tprintf("a file changes in %s%s", folder, pat)
	case .Git:
		repo := src != nil && len(src.path) > 0 ? words_base(src.path) : "the repo"
		switch glob {
		case "git.commit": return fmt.tprintf("a new commit lands in %s", repo)
		case "git.branch": return fmt.tprintf("the branch changes in %s", repo)
		case "git.*", "*": return fmt.tprintf("a commit or branch change happens in %s", repo)
		}
	case .Command:
		cmd := words_command(src)
		switch glob {
		case "command.failed":  return fmt.tprintf("%s fails", cmd)
		case "command.changed": return fmt.tprintf("the output of %s changes", cmd)
		case "command.*", "*":  return fmt.tprintf("%s fails or its output changes", cmd)
		}
	case .Webhook:
		if glob == "*" do return fmt.tprintf("a request arrives at the %s link", source_name)
		return fmt.tprintf("a request of type “%s” arrives at the %s link", glob, source_name)
	case .WhatsApp:
		switch glob {
		case "message.dm":      return "someone messages you directly on WhatsApp"
		case "message.group":   return "a message arrives in a WhatsApp group"
		case "message.mention": return "someone tags you on WhatsApp"
		case "message.self":    return "you message yourself on WhatsApp"
		case "message.*", "*":  return "a WhatsApp message arrives"
		}
	case .iMessage:
		switch glob {
		case "message.dm":     return "someone messages you directly on iMessage"
		case "message.group":  return "a message arrives in an iMessage group"
		case "message.self":   return "you message yourself on iMessage"
		case "message.*", "*": return "an iMessage arrives"
		}
	case .Telegram:
		switch glob {
		case "message.dm":      return "someone messages you directly on Telegram"
		case "message.group":   return "a message arrives in a Telegram group"
		case "message.channel": return "a post arrives in a Telegram channel"
		case "message.mention": return "someone tags you on Telegram"
		case "message.self":    return "you message Saved Messages on Telegram"
		case "message.*", "*":  return "a Telegram message arrives"
		}
	case .Obsidian:
		switch glob {
		case "note.created":   return "an Obsidian note is created"
		case "note.modified":  return "an Obsidian note changes"
		case "note.deleted":   return "an Obsidian note is deleted"
		case "note.*", "*":    return "an Obsidian note changes"
		}
	}
	if glob == "*" do return fmt.tprintf("anything arrives from %s", prov)
	return fmt.tprintf("%s sends “%s”", prov, glob)
}

events_when_op_words :: proc(op: Event_When_Op) -> string {
	switch op {
	case .Eq:       return "is"
	case .Neq:      return "is not"
	case .Contains: return "contains"
	case .Prefix:   return "starts with"
	case .Exists:   return "is set"
	}
	return "is"
}

// The filter's field the way the tools take it: "payload.user.id" reads "user.id", "text" stays.
events_filter_field :: proc(path: string) -> string {
	return strings.trim_prefix(path, "payload.")
}

// "only if text contains “deploy” and channel is “C042”"; "" with no filter.
events_filter_words :: proc(conds: []Event_When_Cond) -> string {
	if len(conds) == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "only if ")
	for &c, i in conds {
		if i > 0 do strings.write_string(&sb, " and ")
		f := events_filter_field(c.path)
		if f == "state.mode" {
			strings.write_string(&sb, c.op == .Neq ? "Diri is not " : "Diri is ")
			strings.write_string(&sb, c.value == "busy" ? "busy" : "idle")
			continue
		}
		if c.op == .Exists {
			fmt.sbprintf(&sb, "%s is set", f)
		} else {
			fmt.sbprintf(&sb, "%s %s “%s”", f, events_when_op_words(c.op), c.value)
		}
	}
	return strings.to_string(sb)
}

// "Claude Opus 4.5", from a route's model (or the default when it has none).
events_agent_words :: proc(model_id, default_model: string) -> string {
	id := len(model_id) > 0 ? model_id : default_model
	return model_spec_by_id(id).label
}

// The project a route starts in: its group's name, else its folder's name; "" when neither.
events_project_words :: proc(groups: []Store_Group, group_idx: int, cwd: string) -> string {
	if group_idx >= 0 && group_idx < len(groups) {
		g := &groups[group_idx]
		if len(cwd) == 0 || cwd == g.path || strings.has_prefix(cwd, fmt.tprintf("%s/", g.path)) {
			if len(g.name) > 0 do return g.name
		}
	}
	if len(cwd) > 0 do return words_base(cwd)
	return ""
}

// "Claude Opus 4.5 in anara".
events_action_words :: proc(r: ^Event_Route, groups: []Store_Group, default_model: string) -> string {
	agent := events_agent_words(r.model_id, default_model)
	proj := events_project_words(groups, r.group_idx, r.cwd)
	if len(proj) == 0 do return agent
	return fmt.tprintf("%s in %s", agent, proj)
}

// "When someone @mentions the app in Slack → Claude Opus 4.5 in anara".
events_route_sentence :: proc(r: ^Event_Route, sources: []Event_Source, groups: []Store_Group, default_model: string) -> string {
	return fmt.tprintf("When %s → %s", events_trigger_words(sources, r.source_name, r.event_glob), events_action_words(r, groups, default_model))
}

// Which events share a session.
events_sessions_words :: proc(r: ^Event_Route, sources: []Event_Source) -> string {
	if r.routing_mode == .Shared_Thread do return "All events go to one session"
	_, kind, has := events_route_source(sources, r.source_name)
	if has {
		#partial switch kind {
		case .Slack:    return "One session per Slack thread; replies in a thread join it"
		case .WhatsApp: return "One session per WhatsApp chat"
		case .iMessage: return "One session per iMessage chat"
		case .Telegram: return "One session per Telegram chat"
		case .Obsidian: return "One session per Obsidian note"
		case .GitHub: return "One session per pull request or issue"
		case .Linear: return "One session per issue"
		case .Sentry: return "One session per Sentry issue"
		case .Vercel: return "One session per project and branch"
		}
	}
	return "A new session for each event"
}

// Whether the agent's replies (Slack message, GitHub or Linear comment) post on their own.
events_replies_words :: proc(r: ^Event_Route) -> string {
	if r.auto_reply_origin do return "Auto-reply to originating chat"
	return r.approval_policy == .Auto_Send ? "Posted without asking" : "Wait for your OK before posting"
}

// Concise plain-English summary of messaging coding-chat guardrails, or "" when none are set.
events_chat_guards_words :: proc(r: ^Event_Route) -> string {
	if !event_route_has_chat_guards(r) do return ""
	sb := strings.builder_make(context.temp_allocator)
	add := proc(sb: ^strings.Builder, part: string) {
		if strings.builder_len(sb^) > 0 do strings.write_string(sb, " · ")
		strings.write_string(sb, part)
	}
	if r.self_chat_only do add(&sb, "Self-chat only")
	if len(r.wake_word) > 0 do add(&sb, fmt.tprintf("Wake “%s”", r.wake_word))
	if len(r.allowed_chats) == 1 {
		add(&sb, "1 chat")
	} else if len(r.allowed_chats) > 1 {
		add(&sb, fmt.tprintf("%d chats", len(r.allowed_chats)))
	}
	if len(r.allowed_senders) == 1 {
		add(&sb, "1 sender")
	} else if len(r.allowed_senders) > 1 {
		add(&sb, fmt.tprintf("%d senders", len(r.allowed_senders)))
	}
	if len(r.reply_prefix) > 0 do add(&sb, fmt.tprintf("Tag “%s”", r.reply_prefix))
	if r.owner_self_trust && !r.self_chat_only do add(&sb, "Owner trust")
	if r.paused_by_chat do add(&sb, "Paused from chat")
	return strings.to_string(sb)
}

events_cap_first :: proc(s: string) -> string {
	if len(s) == 0 || s[0] < 'a' || s[0] > 'z' do return s
	return fmt.tprintf("%c%s", s[0] - 32, s[1:])
}

Events_Status_Tone :: enum u8 {
	Quiet,
	Warn,
	Error,
}

// A source's connection in words: "Connected", "Connecting…", the error, or what it needs.
// `code` is the same state for agents.
events_source_status :: proc(sources_routes: []Event_Route, s: ^Event_Source, loc: Locale) -> (words: string, code: string, tone: Events_Status_Tone) {
	if !s.enabled do return "Paused", "paused", .Quiet
	if fix, needs := events_source_fixit(s, loc); needs do return fix, "needs_setup", .Warn
	switch s.status {
	case "error":
		return len(s.last_error) > 0 ? s.last_error : "Couldn't connect", "error", .Error
	case "connecting":
		return "Connecting…", "connecting", .Quiet
	case "live":
		if event_source_is_local_kind(s.kind) do return "Watching", "watching", .Quiet
		if event_source_uses_webhook_url(s) do return "Listening for its link", "listening", .Quiet
		return "Connected", "connected", .Quiet
	}
	used := false
	for &r in sources_routes do if r.enabled && (r.source_name == s.name || r.source_name == "*") {used = true; break}
	if !used do return "Starts when a route uses it", "unused", .Quiet
	return "Not connected", "not_connected", .Warn
}
