package diri

import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:testing"

// Settings > Events: adding a source, one kind at a time.
//
// Picking a kind in "Add source" replaces the list with that kind's form. Each form asks only
// what the source cannot work without, with good defaults for the rest:
//   Slack          app + bot token, checked by prefix, plus "How to set this up"
//   GitHub/Webhook a URL and a secret Diri generates; both copyable
//   Linear/Sentry/Vercel  a URL plus the secret the provider generates
//   Folder         a native folder picker
//   Git            a project picker + what to start on
//   Command        a command + interval
// Everything shares "Starts <agent> in <project>". Filters and reply tokens sit behind
// "More options". Webhook kinds stay open after Add, showing the first-event state, because the
// user still has to paste the URL on the other side.
//
// The same credential fields reappear inline in a source's row when it is missing them.

EVENTS_FLOW_FIELDS :: 3

Events_Flow_Field_Kind :: enum u8 {
	None,
	App_Token,
	Bot_Token,
	Secret,       // provider-issued signing secret
	Reply_Token,  // optional outbound token
	Event_Filter, // route event glob
	File_Pattern,
	Command,
}

Events_Add_Flow :: struct {
	open:          bool,
	kind:          Event_Source_Kind,
	edit_src:      int, // inline fix-it: 1 + index of the source being completed, 0 = none
	edit_id:       [64]u8, // that source's id: the index moves when the list changes
	edit_id_n:     int,
	created:       bool,
	name:          [48]u8,
	name_n:        int,
	fields:        [EVENTS_FLOW_FIELDS]Text_Field,
	field_kinds:   [EVENTS_FLOW_FIELDS]Events_Flow_Field_Kind,
	field_r:       [EVENTS_FLOW_FIELDS]Rect,
	focus:         int, // -1 none
	secret:        [48]u8, // generated secret (GitHub, Webhook)
	secret_n:      int,
	model:         [160]u8,
	model_n:       int,
	group:         int,
	path:          [512]u8,
	path_n:        int,
	git_mode:      int, // 0 commits + branches, 1 commits, 2 branches
	interval:      int, // index into EVENTS_FLOW_INTERVALS
	adv_open:      bool,
	open_unsigned: bool,
	also_changes:  bool,
	copied:        int, // 1 = URL, 2 = secret
	copied_t:      f32,
	// hit rects (drawn this frame)
	back_r, primary_r, cancel_r, adv_r, link_r, model_r, group_r: Rect,
	choose_r, repo_r, mode_r, interval_r, copy_url_r, copy_secret_r, test_r, toggle_r: Rect,
}

EVENTS_FLOW_INTERVALS :: [4]int{30, 60, 300, 900}

events_flow_reset_rects :: proc(f: ^Events_Add_Flow) {
	f.back_r, f.primary_r, f.cancel_r, f.adv_r, f.link_r, f.model_r, f.group_r = {}, {}, {}, {}, {}, {}, {}
	f.choose_r, f.repo_r, f.mode_r, f.interval_r, f.copy_url_r, f.copy_secret_r, f.test_r, f.toggle_r = {}, {}, {}, {}, {}, {}, {}, {}
	for i in 0 ..< EVENTS_FLOW_FIELDS do f.field_r[i] = {}
}

events_flow_name :: proc(f: ^Events_Add_Flow) -> string { return string(f.name[:f.name_n]) }
events_flow_secret :: proc(f: ^Events_Add_Flow) -> string { return string(f.secret[:f.secret_n]) }
events_flow_path :: proc(f: ^Events_Add_Flow) -> string { return string(f.path[:f.path_n]) }
events_flow_model :: proc(f: ^Events_Add_Flow) -> string { return string(f.model[:f.model_n]) }

@(private = "file")
set_buf :: proc(buf: []u8, n: ^int, s: string) {
	k := min(len(s), len(buf))
	copy(buf[:k], s[:k])
	n^ = k
}

// First free "<kind>", "<kind>-2", … among the existing sources.
events_unique_source_name :: proc(snap: ^Events_Client_Snapshot, base: string) -> string {
	for i in 1 ..< 100 {
		cand := i == 1 ? base : fmt.tprintf("%s-%d", base, i)
		taken := false
		for &s in snap.sources do if s.name == cand {taken = true; break}
		if !taken do return cand
	}
	return base
}

// 32 hex chars from the system CSPRNG (temp memory).
events_new_secret :: proc() -> string {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	hex := "0123456789abcdef"
	out := make([]u8, 32, context.temp_allocator)
	for b, i in raw {
		out[i * 2] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 15]
	}
	return string(out)
}

events_kind_generates_secret :: proc(k: Event_Source_Kind) -> bool {
	return k == .GitHub || k == .Webhook
}

// Which field the provider's own secret goes into, labelled the way that provider names it.
events_secret_label :: proc(k: Event_Source_Kind, loc: Locale) -> string {
	#partial switch k {
	case .Linear: return tr(loc, .Ev_Signing_Secret)
	case .Sentry: return tr(loc, .Ev_Client_Secret)
	}
	return tr(loc, .Ev_Secret)
}

events_kind_help_url :: proc(k: Event_Source_Kind) -> string {
	#partial switch k {
	case .Slack:  return "https://api.slack.com/apps"
	case .GitHub: return "https://docs.github.com/en/webhooks/using-webhooks/creating-webhooks"
	case .Linear: return "https://linear.app/developers/webhooks"
	case .Sentry: return "https://docs.sentry.io/organization/integrations/integration-platform/webhooks/"
	case .Vercel: return "https://vercel.com/docs/webhooks"
	}
	return ""
}

@(private = "file")
setup_fields :: proc(f: ^Events_Add_Flow, glob: string) {
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		field_clear(&f.fields[i])
		f.field_kinds[i] = .None
	}
	switch f.kind {
	case .Slack:
		f.field_kinds[0] = .App_Token
		f.field_kinds[1] = .Bot_Token
	case .GitHub:
		f.field_kinds[0] = .Event_Filter
		f.field_kinds[1] = .Reply_Token
	case .Linear:
		f.field_kinds[0] = .Secret
		f.field_kinds[1] = .Event_Filter
		f.field_kinds[2] = .Reply_Token
	case .Sentry, .Vercel:
		f.field_kinds[0] = .Secret
		f.field_kinds[1] = .Event_Filter
	case .Webhook:
		f.field_kinds[0] = .Event_Filter
	case .Folder:
		f.field_kinds[0] = .File_Pattern
		field_append_text(&f.fields[0], "*")
	case .Git:
	case .Command:
		f.field_kinds[0] = .Command
	case .WhatsApp, .iMessage, .Telegram, .Obsidian:
		f.field_kinds[0] = .Event_Filter
	}
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		if f.field_kinds[i] == .Event_Filter do field_append_text(&f.fields[i], glob)
	}
}

// Fields shown before "More options".
events_field_is_advanced :: proc(k: Events_Flow_Field_Kind) -> bool {
	#partial switch k {
	case .Reply_Token, .Event_Filter, .File_Pattern:
		return true
	}
	return false
}

events_flow_open :: proc(f: ^Events_Add_Flow, kind: Event_Source_Kind, daemon: ^Daemon_Client) {
	f^ = {}
	f.open = true
	f.kind = kind
	f.focus = -1
	f.group = -1
	set_buf(f.name[:], &f.name_n, events_unique_source_name(&daemon.events, event_source_kind_str(kind)))
	if events_kind_generates_secret(kind) {
		set_buf(f.secret[:], &f.secret_n, events_new_secret())
	}
	if daemon.has_state {
		set_buf(f.model[:], &f.model_n, daemon.state.prefs.default_model)
		if len(daemon.state.groups) > 0 do f.group = clamp(g_app.new_chat_group, 0, len(daemon.state.groups) - 1)
	}
	f.interval = 1
	src, rt := events_preset_build(int(kind), daemon)
	setup_fields(f, rt.event_glob)
	event_source_destroy(&src)
	event_route_destroy(&rt)
	// Put the cursor where the first required answer goes.
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		if f.field_kinds[i] != .None && !events_field_is_advanced(f.field_kinds[i]) {
			f.focus = i
			break
		}
	}
}

// Inline fix-it for a source that is missing its credentials.
events_flow_open_fix :: proc(f: ^Events_Add_Flow, si: int, snap: ^Events_Client_Snapshot) {
	s := &snap.sources[si]
	f^ = {}
	f.kind = s.kind
	f.edit_src = si + 1
	set_buf(f.edit_id[:], &f.edit_id_n, s.id)
	f.focus = 0
	f.group = -1
	set_buf(f.name[:], &f.name_n, s.name)
	if s.kind == .Slack {
		f.field_kinds[0] = .App_Token
		f.field_kinds[1] = .Bot_Token
		if !strings.contains(s.app_token, "${") do field_append_text(&f.fields[0], s.app_token)
		if !strings.contains(s.bot_token, "${") do field_append_text(&f.fields[1], s.bot_token)
	} else {
		f.field_kinds[0] = .Secret
		if events_kind_generates_secret(s.kind) {
			field_append_text(&f.fields[0], events_new_secret())
		}
	}
}

// The list is rebuilt on every update from the daemon: finds the source being completed again by
// its id. False, with the form closed, when it is gone.
events_flow_follow_source :: proc(f: ^Events_Add_Flow, sources: []Event_Source) -> bool {
	if f.edit_src <= 0 do return false
	for &s, i in sources {
		if s.id != string(f.edit_id[:f.edit_id_n]) do continue
		f.edit_src = i + 1
		return true
	}
	f^ = {}
	f.focus = -1
	return false
}

@(private = "file")
field_of :: proc(f: ^Events_Add_Flow, k: Events_Flow_Field_Kind) -> string {
	for i in 0 ..< EVENTS_FLOW_FIELDS do if f.field_kinds[i] == k do return strings.trim_space(field_str(&f.fields[i]))
	return ""
}

// Hint under a field whose value cannot be right, "" when it is fine (or still empty).
events_field_hint :: proc(k: Events_Flow_Field_Kind, v: string, loc: Locale) -> string {
	if len(v) == 0 || strings.has_prefix(v, "${") do return ""
	#partial switch k {
	case .App_Token: if !strings.has_prefix(v, "xapp-") do return tr(loc, .Ev_Hint_Xapp)
	case .Bot_Token: if !strings.has_prefix(v, "xoxb-") do return tr(loc, .Ev_Hint_Xoxb)
	}
	return ""
}

events_flow_valid :: proc(f: ^Events_Add_Flow) -> bool {
	for i in 0 ..< EVENTS_FLOW_FIELDS {
		k := f.field_kinds[i]
		if k == .None || events_field_is_advanced(k) do continue
		v := strings.trim_space(field_str(&f.fields[i]))
		if len(v) == 0 do return false
		if len(events_field_hint(k, v, .EN)) > 0 do return false
	}
	if f.edit_src > 0 do return true
	#partial switch f.kind {
	case .Folder: return f.path_n > 0
	case .Git:    return f.group >= 0
	}
	return true
}

// Source + route for the form's answers (heap-owned; the caller destroys both).
events_flow_build :: proc(f: ^Events_Add_Flow, daemon: ^Daemon_Client) -> (src: Event_Source, rt: Event_Route) {
	src, rt = events_preset_build(int(f.kind), daemon)
	name := events_flow_name(f)
	delete(src.name)
	src.name = strings.clone(name)
	delete(rt.source_name)
	rt.source_name = strings.clone(name)
	delete(rt.name)
	rt.name = strings.clone(fmt.tprintf("%s (%s)", event_source_kind_label(f.kind), name))
	replace :: proc(dst: ^string, v: string) {
		delete(dst^)
		dst^ = strings.clone(v)
	}
	switch f.kind {
	case .Slack:
		replace(&src.app_token, field_of(f, .App_Token))
		replace(&src.bot_token, field_of(f, .Bot_Token))
	case .GitHub, .Webhook:
		replace(&src.secret, events_flow_secret(f))
		if tok := field_of(f, .Reply_Token); len(tok) > 0 do replace(&src.api_token, tok)
		src.open = f.kind == .Webhook && f.open_unsigned
	case .Linear, .Sentry, .Vercel:
		replace(&src.secret, field_of(f, .Secret))
		if tok := field_of(f, .Reply_Token); len(tok) > 0 do replace(&src.api_token, tok)
	case .Folder:
		replace(&src.path, events_flow_path(f))
		pat := field_of(f, .File_Pattern)
		replace(&src.glob, len(pat) > 0 ? pat : "*")
	case .Git:
		if f.group >= 0 && f.group < len(daemon.state.groups) do replace(&src.path, daemon.state.groups[f.group].path)
		replace(&rt.event_glob, f.git_mode == 1 ? "git.commit" : (f.git_mode == 2 ? "git.branch" : "git.*"))
	case .Command:
		for a in src.command_argv do delete(a)
		clear(&src.command_argv)
		// The user's own command line, run by the shell as typed (pipes, quotes, &&).
		append(&src.command_argv, strings.clone("/bin/sh"), strings.clone("-c"), strings.clone(field_of(f, .Command)))
		ints := EVENTS_FLOW_INTERVALS
		src.interval_secs = ints[clamp(f.interval, 0, len(ints) - 1)]
		replace(&rt.event_glob, f.also_changes ? "command.*" : "command.failed")
	case .WhatsApp, .iMessage, .Telegram, .Obsidian:
	}
	if g := field_of(f, .Event_Filter); len(g) > 0 do replace(&rt.event_glob, g)
	replace(&rt.model_id, events_flow_model(f))
	rt.group_idx = f.group
	if f.kind == .Folder || f.kind == .Git do rt.routing_mode = .Shared_Thread
	return
}

events_flow_submit :: proc(f: ^Events_Add_Flow, daemon: ^Daemon_Client) {
	if !events_flow_valid(f) do return
	snap := &daemon.events
	if f.edit_src > 0 {
		if !events_flow_follow_source(f, snap.sources[:]) do return
		cl := event_source_clone(&snap.sources[f.edit_src - 1])
		defer event_source_destroy(&cl)
		if cl.kind == .Slack {
			delete(cl.app_token)
			cl.app_token = strings.clone(field_of(f, .App_Token))
			delete(cl.bot_token)
			cl.bot_token = strings.clone(field_of(f, .Bot_Token))
		} else {
			delete(cl.secret)
			cl.secret = strings.clone(field_of(f, .Secret))
		}
		_ = daemon_client_events_upsert_source(daemon, &cl)
		f^ = {}
		f.focus = -1
		return
	}
	src, rt := events_flow_build(f, daemon)
	defer {
		event_source_destroy(&src)
		event_route_destroy(&rt)
	}
	events_upsert_source_with_route(daemon, &src, &rt)
	// Webhook kinds and Slack stay open on their connection state; local kinds are done.
	if event_source_is_webhook_kind(f.kind) || f.kind == .Slack {
		f.created = true
		f.focus = -1
	} else {
		f.open = false
	}
}

events_flow_close :: proc(f: ^Events_Add_Flow) {
	f^ = {}
	f.focus = -1
}

// First log entry for the new source, for the "Waiting… / Received" line.
events_flow_first_event :: proc(snap: ^Events_Client_Snapshot, name: string) -> (string, bool) {
	for &e in snap.log do if e.source == name do return e.event_type, true
	return "", false
}

// Whether a source is missing what it needs to run, and the human line saying so.
events_source_fixit :: proc(s: ^Event_Source, loc: Locale) -> (line: string, needs: bool) {
	if s.kind == .Slack {
		has_socket := len(events_expand_env(s.app_token)) > 0 && len(events_expand_env(s.bot_token)) > 0
		has_webhook := len(events_expand_env(s.app_token)) == 0 && len(events_expand_env(s.secret)) > 0
		if !has_socket && !has_webhook {
			return tr(loc, .Ev_Fix_Slack), true
		}
		if s.status == "error" && len(s.last_error) > 0 {
			return fmt.tprintf(tr(loc, .Ev_Fix_Slack_Rejected), s.last_error), true
		}
		return "", false
	}
	if event_source_is_webhook_kind(s.kind) && !s.open && len(events_expand_env(s.secret)) == 0 {
		if events_kind_generates_secret(s.kind) do return tr(loc, .Ev_Fix_Secret_Own), true
		return fmt.tprintf(tr(loc, .Ev_Fix_Secret), event_source_kind_label(s.kind)), true
	}
	return "", false
}

events_flow_field_label :: proc(f: ^Events_Add_Flow, k: Events_Flow_Field_Kind, loc: Locale) -> (label, placeholder: string) {
	switch k {
	case .None:
	case .App_Token:    return tr(loc, .Ev_App_Token), "xapp-…"
	case .Bot_Token:    return tr(loc, .Ev_Bot_Token), "xoxb-…"
	case .Secret:       return events_secret_label(f.kind, loc), ""
	case .Reply_Token:  return tr(loc, .Ev_Reply_Token), ""
	case .Event_Filter: return tr(loc, .Ev_Event_Filter), "*"
	case .File_Pattern: return tr(loc, .Ev_File_Pattern), "*.md"
	case .Command:      return tr(loc, .Ev_Command), "npm test"
	}
	return "", ""
}

// ── Keyboard (routed from main.odin while Settings › Events has a focused field) ──

events_flow_active :: proc(ev: ^Events_View_State) -> ^Events_Add_Flow {
	f := &ev.flow
	if (f.open || f.edit_src > 0) && f.focus >= 0 && f.focus < EVENTS_FLOW_FIELDS && f.field_kinds[f.focus] != .None do return f
	return nil
}

events_flow_handle_key :: proc(ev: ^Events_View_State, daemon: ^Daemon_Client, e: Event) -> bool {
	f := events_flow_active(ev)
	if f == nil do return false
	fld := &f.fields[f.focus]
	h := field_history_for(fld, i64(f.focus) + i64(f.kind) * 16)
	field_history_sync(h, g_app.elapsed_sec)
	#partial switch e.key {
	case .Escape:
		f.focus = -1
		return true
	case .Tab:
		dir := (e.mods & MOD_SHIFT) != 0 ? -1 : 1
		for step in 1 ..= EVENTS_FLOW_FIELDS {
			j := (f.focus + dir * step + EVENTS_FLOW_FIELDS * 2) % EVENTS_FLOW_FIELDS
			if f.field_kinds[j] != .None && (f.adv_open || f.edit_src > 0 || !events_field_is_advanced(f.field_kinds[j])) {
				f.focus = j
				break
			}
		}
		return true
	case .Enter:
		events_flow_submit(f, daemon)
		return true
	}
	if cmd := edit_cmd_from_key(e.key, e.mods); cmd != .None {
		if cmd == .Paste || cmd == .Paste_Inline {
			buf: [4096]u8
			n := diri_os_clipboard_get(raw_data(buf[:]), i32(len(buf)))
			if n > 0 && field_append_text(fld, strings.trim_space(string(buf[:n]))) do field_history_sync(h, g_app.elapsed_sec)
		} else if _, changed := edit_field_apply(fld, cmd, false, h, g_app.elapsed_sec); changed {
			field_history_sync(h, g_app.elapsed_sec)
		}
		return true
	}
	field_handle_event(fld, e)
	return true
}

events_flow_handle_text :: proc(ev: ^Events_View_State, e: Event) -> bool {
	f := events_flow_active(ev)
	if f == nil do return false
	fld := &f.fields[f.focus]
	if e.kind == .Text do field_history_sync(field_history_for(fld, i64(f.focus) + i64(f.kind) * 16), g_app.elapsed_sec)
	field_handle_event(fld, e)
	return true
}

@(test)
test_events_flow_slack_validation :: proc(t: ^testing.T) {
	f: Events_Add_Flow
	f.open = true
	f.kind = .Slack
	f.field_kinds[0] = .App_Token
	f.field_kinds[1] = .Bot_Token
	testing.expect(t, !events_flow_valid(&f))
	field_append_text(&f.fields[0], "xoxb-wrong")
	field_append_text(&f.fields[1], "xoxb-1")
	testing.expect(t, !events_flow_valid(&f))
	testing.expect_value(t, events_field_hint(.App_Token, "xoxb-wrong", .EN), "App tokens start with xapp-")
	field_clear(&f.fields[0])
	field_append_text(&f.fields[0], "xapp-1")
	testing.expect(t, events_flow_valid(&f))
	// Env references are accepted as typed.
	testing.expect_value(t, events_field_hint(.Bot_Token, "${SLACK_BOT_TOKEN}", .EN), "")
}

@(test)
test_events_flow_local_kinds_need_their_answer :: proc(t: ^testing.T) {
	f: Events_Add_Flow
	f.open = true
	f.group = -1
	f.kind = .Folder
	f.field_kinds[0] = .File_Pattern // advanced: never blocks
	testing.expect(t, !events_flow_valid(&f))
	f.path_n = 4
	testing.expect(t, events_flow_valid(&f))
	f.kind = .Git
	testing.expect(t, !events_flow_valid(&f))
	f.group = 0
	testing.expect(t, events_flow_valid(&f))
}

@(test)
test_events_source_fixit :: proc(t: ^testing.T) {
	s := Event_Source{kind = .Slack, app_token = "${DIRI_TEST_UNSET_TOKEN_X}", bot_token = "xoxb-1"}
	line, needs := events_source_fixit(&s, .EN)
	testing.expect(t, needs)
	testing.expect_value(t, line, "Add your Slack tokens to connect")
	s2 := Event_Source{kind = .Linear, secret = ""}
	line, needs = events_source_fixit(&s2, .EN)
	testing.expect_value(t, line, "Add the secret from Linear to accept events")
	s3 := Event_Source{kind = .Webhook, open = true}
	_, needs = events_source_fixit(&s3, .EN)
	testing.expect(t, !needs)
}

@(test)
test_events_new_secret :: proc(t: ^testing.T) {
	a := events_new_secret()
	b := events_new_secret()
	testing.expect_value(t, len(a), 32)
	testing.expect(t, a != b)
	for c in a do testing.expect(t, (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))
}

@(test)
test_events_unique_source_name :: proc(t: ^testing.T) {
	snap: Events_Client_Snapshot
	defer delete(snap.sources)
	testing.expect_value(t, events_unique_source_name(&snap, "github"), "github")
	append(&snap.sources, Event_Source{name = "github"})
	testing.expect_value(t, events_unique_source_name(&snap, "github"), "github-2")
}
