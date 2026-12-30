package diri

// Messaging coding-chat & multiplayer agent guardrails for WhatsApp, iMessage, and Telegram Events.
//
// Defends against every real-world failure mode of coding from personal chats or collaborating with
// a friend's Diri agent in a shared group:
//   1. Unintended senders / display-name spoofing -> strict canonical ID allowlists (JID / phone / numeric ID).
//   2. Casual outgoing chats to friends/family    -> ignored unless self-chat or explicit @wake / /command.
//   3. Duplicate reconnect replays & sleep floods -> 512-entry message ID dedup ring + stale-message cutoff.
//   4. Multi-text human typing bursts             -> coalescing debounce (merges consecutive texts instead of dropping).
//   5. Spam / runaway floods                      -> per-chat sliding-window rate limit (default 6/min).
//   6. Multi-agent ping-pong loops                -> wake-word anchoring + consecutive bot-hop cap (default 3).
//   7. Cross-chat exfiltration                    -> auto-reply strictly locked to originating (provider, server, chat)
//                                                    with automatic secret redaction; all other chats stay gated.
//   8. Instant mobile controls (zero LLM tokens)  -> /stop, /new, /status, /model <name>, and owner-only /pause, /resume.

import "base:runtime"
import "core:fmt"
import "core:strings"

CHAT_GUARD_MAX_TEXT_BYTES    :: 16 * 1024
CHAT_GUARD_MAX_REPLY_BYTES   :: 3500
CHAT_GUARD_DEFAULT_PER_MIN   :: 6
CHAT_GUARD_DEFAULT_MAX_AGE_S :: 120
CHAT_GUARD_DEFAULT_MAX_HOPS  :: 3
CHAT_GUARD_SEEN_RING_MAX     :: 512

event_provider_is_messaging :: proc(k: Event_Source_Kind) -> bool {
	#partial switch k {
	case .WhatsApp, .iMessage, .Telegram:
		return true
	}
	return false
}

event_route_has_chat_guards :: proc(r: ^Event_Route) -> bool {
	if r == nil do return false
	return r.self_chat_only || len(r.allowed_chats) > 0 || len(r.allowed_senders) > 0 ||
		len(r.wake_word) > 0 || r.auto_reply_origin || r.owner_self_trust ||
		r.max_per_min > 0 || r.max_age_secs > 0 || r.max_bot_hops > 0
}

// Strict canonical ID matching (NEVER matches display names).
// For WhatsApp 1:1 JIDs, ignores device suffix (":12") if present.
// For iMessage international phones, requires exact full-digit match when both carry a country code.
chat_guard_id_matches :: proc(provider: Event_Source_Kind, actual, allowed: string) -> bool {
	a := strings.trim_space(actual)
	b := strings.trim_space(allowed)
	if len(a) == 0 || len(b) == 0 do return false
	if strings.equal_fold(a, b) do return true

	#partial switch provider {
	case .WhatsApp:
		// Group JIDs require exact match.
		if strings.has_suffix(a, "@g.us") || strings.has_suffix(b, "@g.us") do return false
		ua := chat_guard_wa_user(a)
		ub := chat_guard_wa_user(b)
		return len(ua) > 0 && ua == ub
	case .iMessage:
		// Exact chat GUIDs or email addresses already matched via equal_fold above.
		if strings.index_byte(a, ';') >= 0 || strings.index_byte(b, ';') >= 0 do return false
		if strings.index_byte(a, '@') >= 0 || strings.index_byte(b, '@') >= 0 do return false
		da, a_cc := chat_guard_phone_digits(a)
		db, b_cc := chat_guard_phone_digits(b)
		if len(da) < 7 || len(db) < 7 do return false
		if da == db do return true
		// Never match across different explicit country codes.
		if a_cc && b_cc do return false
		if len(da) >= 10 && len(db) >= 10 && da[len(da) - 10:] == db[len(db) - 10:] {
			return !a_cc || !b_cc
		}
		return false
	case .Telegram:
		// Numeric IDs only (exact match already checked above).
		return false
	}
	return false
}

@(private = "file")
chat_guard_wa_user :: proc(raw: string) -> string {
	s := strings.trim_space(raw)
	if at := strings.index_byte(s, '@'); at >= 0 do s = s[:at]
	if colon := strings.index_byte(s, ':'); colon >= 0 do s = s[:colon]
	// If user passed "+1 555-123-4567" in allowlist, normalize digits.
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c >= '0' && c <= '9' do strings.write_byte(&sb, c)
	}
	d := strings.to_string(sb)
	return len(d) >= 7 ? d : s
}

@(private = "file")
chat_guard_phone_digits :: proc(raw: string) -> (digits: string, has_cc: bool) {
	s := strings.trim_space(raw)
	has_plus := strings.has_prefix(s, "+")
	has_00 := strings.has_prefix(s, "00")
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c >= '0' && c <= '9' do strings.write_byte(&sb, c)
	}
	d := strings.to_string(sb)
	if has_00 && len(d) > 2 {
		d = d[2:]
		has_plus = true
	}
	return d, has_plus || len(d) > 10
}

chat_guard_in_list :: proc(provider: Event_Source_Kind, actual: string, list: []string) -> bool {
	for item in list {
		if chat_guard_id_matches(provider, actual, item) do return true
	}
	return false
}

// Parses optional leading Diri multiplayer header like "[Diri · Alex · hop 1/3] @giga fix build"
// or "[Diri] @giga fix build". Returns whether the message originated from another Diri agent,
// its hop count (0 if human), and the body after the header.
chat_guard_parse_agent_header :: proc(raw: string) -> (from_agent: bool, hop: int, body: string) {
	t := strings.trim_space(raw)
	body = t
	if !strings.has_prefix(t, "[Diri") do return false, 0, t
	close := strings.index_byte(t, ']')
	if close <= 0 || close > 96 do return false, 0, t
	hdr := t[1:close]
	from_agent = true
	hop = 1 // Any Diri-tagged message is at least hop 1.
	if hi := strings.index(hdr, "hop "); hi >= 0 {
		rest := hdr[hi + 4:]
		n := 0
		for i := 0; i < len(rest); i += 1 {
			c := rest[i]
			if c >= '0' && c <= '9' {
				n = n * 10 + int(c - '0')
			} else {
				break
			}
		}
		if n > 0 do hop = n
	}
	body = strings.trim_space(t[close + 1:])
	return
}

// Matches a wake word strictly at the beginning of `text` (case-insensitive), followed by
// whitespace, ':', ',', or end-of-string. Prevents mid-sentence casual mentions from triggering.
chat_guard_match_wake_word :: proc(wake_word, text: string, mentioned_me: bool) -> (matched: bool, stripped: string) {
	w := strings.trim_space(wake_word)
	t := strings.trim_space(text)
	if len(w) == 0 do return true, t
	if strings.equal_fold(w, "@mention") {
		return mentioned_me, t
	}
	if len(t) < len(w) do return false, t
	if !strings.equal_fold(t[:len(w)], w) do return false, t
	if len(t) == len(w) do return true, ""
	next := t[len(w)]
	if next != ' ' && next != '\t' && next != '\n' && next != '\r' && next != ':' && next != ',' {
		return false, t
	}
	rest := strings.trim_left(t[len(w):], " \t\n\r:,")
	return true, rest
}

// Deduplicate reconnect/WAL replays by <provider>:<server_id>:<channel>:<message_id>.
// Channel is included because Telegram message IDs are per-chat rather than globally unique.
events_seen_message_check_and_mark :: proc(eng: ^Event_Engine, ev: ^Normalized_Event) -> bool {
	if eng == nil || ev == nil || len(ev.identifier) == 0 do return false
	if !event_provider_is_messaging(ev.provider) do return false
	chat_scope := len(ev.channel) > 0 ? ev.channel : ev.thread_key
	key := fmt.tprintf("%s:%s:%s:%s", event_source_kind_str(ev.provider), ev.server_id, chat_scope, ev.identifier)
	for existing in eng.seen_msg_ids {
		if existing == key do return true
	}
	h := runtime.heap_allocator()
	if eng.seen_msg_ids == nil do eng.seen_msg_ids = make([dynamic]string, 0, 64, h)
	if len(eng.seen_msg_ids) >= CHAT_GUARD_SEEN_RING_MAX {
		delete(eng.seen_msg_ids[0], h)
		ordered_remove(&eng.seen_msg_ids, 0)
	}
	append(&eng.seen_msg_ids, strings.clone(key, h))
	return false
}

// Per-chat sliding-window rate limiter (60-second window).
events_chat_rate_allow :: proc(eng: ^Event_Engine, key: string, max_per_min: int, now_ms: i64) -> bool {
	if eng == nil || max_per_min <= 0 do return true
	h := runtime.heap_allocator()
	if eng.chat_rate_log == nil do eng.chat_rate_log = make(map[string][dynamic]i64, 16, h)
	cutoff := now_ms - 60_000
	list, has := eng.chat_rate_log[key]
	if !has {
		list = make([dynamic]i64, 0, max_per_min, h)
		append(&list, now_ms)
		eng.chat_rate_log[strings.clone(key, h)] = list
		return true
	}
	keep := 0
	for ts in list {
		if ts > cutoff {
			list[keep] = ts
			keep += 1
		}
	}
	resize(&list, keep)
	if len(list) >= max_per_min {
		eng.chat_rate_log[key] = list
		return false
	}
	append(&list, now_ms)
	eng.chat_rate_log[key] = list
	return true
}

// Outbound action kind for a messaging provider.
events_outbound_action_for_provider :: proc(k: Event_Source_Kind) -> (Outbound_Action, bool) {
	#partial switch k {
	case .WhatsApp: return .Whatsapp_Reply, true
	case .iMessage: return .Imessage_Reply, true
	case .Telegram: return .Telegram_Reply, true
	}
	return .Webhook_Post, false
}

events_outbound_action_for_name :: proc(name: string) -> (Outbound_Action, bool) {
	switch name {
	case "whatsapp": return .Whatsapp_Reply, true
	case "imessage": return .Imessage_Reply, true
	case "telegram": return .Telegram_Reply, true
	}
	return .Webhook_Post, false
}

// Sends a concise reply strictly back to the originating chat (used for control commands,
// hop-cap notices, and turn-completion auto-replies).
events_send_origin_reply :: proc(d: ^Daemon, provider_name, server_id, chat_target, reply_ref, text: string) {
	if d == nil || len(chat_target) == 0 || len(text) == 0 do return
	act, ok := events_outbound_action_for_name(provider_name)
	if !ok do return
	safe := events_redact_outbound_secrets(text, context.temp_allocator)
	if len(safe) > CHAT_GUARD_MAX_REPLY_BYTES {
		safe = fmt.tprintf("%s\n… (truncated — open Diri for full output)", clip_utf8(safe, CHAT_GUARD_MAX_REPLY_BYTES))
	}
	if d.events.test_origin_reply_sink != nil {
		d.events.test_origin_reply_sink(provider_name, server_id, chat_target, reply_ref, safe)
		return
	}
	if d.events.disable_spawn_in_tests {
		_, _, _ = events_execute_outbound_reply(d, server_id, act, chat_target, reply_ref, safe)
		return
	}
	events_outbound_start(d, -1, "", server_id, act, chat_target, reply_ref, safe)
}

// Scrubs common API keys, tokens, and PEM private keys before an automatic reply is sent
// to a messaging chat so an agent can never accidentally leak credentials into a group.
events_redact_outbound_secrets :: proc(text: string, allocator := context.temp_allocator) -> string {
	if len(text) == 0 do return strings.clone("", allocator)
	out := text
	// 1. Scrub PEM private key blocks completely.
	for {
		b := strings.index(out, "-----BEGIN ")
		if b < 0 do break
		pk := strings.index(out[b:], "PRIVATE KEY-----")
		if pk < 0 || pk > 64 do break
		end_marker := "-----END "
		e := strings.index(out[b + pk:], end_marker)
		if e >= 0 {
			tail := b + pk + e + len(end_marker)
			if nl := strings.index(out[tail:], "-----"); nl >= 0 {
				out = strings.concatenate({out[:b], "[REDACTED PRIVATE KEY]", out[tail + nl + 5:]}, context.temp_allocator)
				continue
			}
		}
		out = strings.concatenate({out[:b], "[REDACTED PRIVATE KEY]"}, context.temp_allocator)
		break
	}

	// 2. Scrub token prefixes followed by >=12 token characters.
	prefixes := [?]string{
		"sk-ant-", "sk-proj-", "sk-",
		"ghp_", "gho_", "ghu_", "ghs_", "github_pat_",
		"xoxb-", "xoxp-", "xapp-",
		"AKIA", "glpat-", "AIzaSy",
	}
	for p in prefixes {
		search_from := 0
		for search_from < len(out) {
			idx := strings.index(out[search_from:], p)
			if idx < 0 do break
			start := search_from + idx
			// Require token boundary before prefix.
			if start > 0 {
				prev := out[start - 1]
				if (prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z') || (prev >= '0' && prev <= '9') || prev == '_' {
					search_from = start + len(p)
					continue
				}
			}
			end := start + len(p)
			for end < len(out) && chat_guard_is_token_char(out[end]) do end += 1
			if end - (start + len(p)) >= 12 {
				out = strings.concatenate({out[:start], "[REDACTED]", out[end:]}, context.temp_allocator)
				search_from = start + len("[REDACTED]")
			} else {
				search_from = end
			}
		}
	}
	return strings.clone(out, allocator)
}

@(private = "file")
chat_guard_is_token_char :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// Drops any pending debounced events for `route_id` (and optionally a specific `thread_key`).
events_cancel_pending_debounces :: proc(eng: ^Event_Engine, route_id: string, thread_key := "") {
	if eng == nil || len(route_id) == 0 do return
	i := 0
	for i < len(eng.pending_debounces) {
		pd := &eng.pending_debounces[i]
		match := pd.route_id == route_id && (len(thread_key) == 0 || pd.event.thread_key == thread_key)
		if match {
			delete(pd.key)
			delete(pd.route_id)
			normalized_event_destroy(&pd.event)
			ordered_remove(&eng.pending_debounces, i)
		} else {
			i += 1
		}
	}
}

// Applies per-turn messaging reply origin onto a thread when a turn launches, or disarms
// auto-reply when a desktop / non-event turn starts so manual follow-ups never leak to chat.
events_apply_turn_reply :: proc(th: ^Store_Thread, tr: ^Event_Turn_Reply) {
	if th == nil do return
	if tr == nil || !tr.armed {
		th.event_turn_armed = false
		return
	}
	delete(th.event_reply_provider)
	th.event_reply_provider = strings.clone(tr.provider)
	delete(th.event_reply_server)
	th.event_reply_server = strings.clone(tr.server)
	delete(th.event_reply_target)
	th.event_reply_target = strings.clone(tr.target)
	delete(th.event_reply_ref)
	th.event_reply_ref = strings.clone(tr.ref)
	th.event_auto_reply = tr.auto_reply
	th.event_turn_armed = tr.auto_reply
	th.event_reply_is_group = tr.is_group
	delete(th.event_reply_prefix)
	th.event_reply_prefix = strings.clone(tr.prefix)
	th.event_reply_hop = tr.hop
}

@(private = "file")
chat_guard_is_owner_kill_switch :: proc(cmd_body: string) -> bool {
	t := strings.trim_space(cmd_body)
	if !strings.has_prefix(t, "/") do return false
	word := t
	if sp := strings.index_any(t, " \t\n\r"); sp > 0 do word = t[:sp]
	return strings.equal_fold(word, "/pause") || strings.equal_fold(word, "/stop")
}

// Handles deterministic zero-LLM chat control commands (/stop, /new, /status, /model, /pause, /resume).
// Returns (handled=true, reply_text) when the message was a control command.
events_handle_chat_command :: proc(d: ^Daemon, r: ^Event_Route, ev: ^Normalized_Event, cmd_body: string) -> (handled: bool, reply: string) {
	t := strings.trim_space(cmd_body)
	if !strings.has_prefix(t, "/") do return false, ""
	word := t
	arg := ""
	if sp := strings.index_any(t, " \t\n\r"); sp > 0 {
		word = t[:sp]
		arg = strings.trim_space(t[sp + 1:])
	}
	low := strings.to_lower(word, context.temp_allocator)
	switch low {
	case "/pause":
		if !ev.is_from_me do return true, "Only the owner can pause this route."
		r.paused_by_chat = true
		events_cancel_pending_debounces(&d.events, r.id)
		daemon_save_events_config(d)
		daemon_broadcast_events_state(d)
		return true, "Paused this chat route. Send /resume to re-enable."
	case "/resume":
		if !ev.is_from_me do return true, "Only the owner can resume this route."
		r.paused_by_chat = false
		daemon_save_events_config(d)
		daemon_broadcast_events_state(d)
		return true, "Resumed this chat route."
	case "/stop":
		if !ev.is_from_me do return true, "Only the owner can stop this session."
		events_cancel_pending_debounces(&d.events, r.id, r.routing_mode == .Shared_Thread ? "" : ev.thread_key)
		tidx := events_find_route_thread(d, r, ev)
		if tidx >= 0 {
			th := &d.state.threads[tidx]
			for &q in th.queued do queued_message_destroy(&q)
			clear(&th.queued)
			if th.running && !d.events.disable_spawn_in_tests {
				daemon_stop_thread(d, th.id)
			} else {
				th.running = false
			}
		}
		return true, "Stopped."
	case "/new":
		if !ev.is_from_me do return true, "Only the owner can start a new session."
		events_cancel_pending_debounces(&d.events, r.id, r.routing_mode == .Shared_Thread ? "" : ev.thread_key)
		tidx := events_find_route_thread(d, r, ev)
		if tidx >= 0 {
			th := &d.state.threads[tidx]
			// Detach thread_key so the next message starts a brand new coding session.
			old := th.event_thread_key
			th.event_thread_key = fmt.aprintf("%s#archived-%d", old, diri_now_unix())
			delete(old)
			daemon_save_state(d)
		}
		return true, "Started a new session."
	case "/status":
		tidx := events_find_route_thread(d, r, ev)
		state_str := "Idle"
		model_str := len(r.model_id) > 0 ? model_spec_by_id(r.model_id).label : model_spec_by_id(model_default_id()).label
		cwd_str := r.cwd
		if len(cwd_str) == 0 && r.group_idx >= 0 && r.group_idx < len(d.state.groups) {
			cwd_str = d.state.groups[r.group_idx].path
		}
		if tidx >= 0 {
			th := &d.state.threads[tidx]
			if th.running do state_str = "Running"
			if len(th.model_id) > 0 do model_str = model_spec_by_id(th.model_id).label
			if len(th.cwd) > 0 do cwd_str = th.cwd
		}
		if r.paused_by_chat do state_str = "Paused"
		if len(cwd_str) > 0 {
			return true, fmt.tprintf("%s · %s · %s", state_str, model_str, cwd_str)
		}
		return true, fmt.tprintf("%s · %s", state_str, model_str)
	case "/model":
		if !ev.is_from_me do return true, "Only the owner can switch the model."
		if len(arg) == 0 do return true, "Usage: /model <claude|codex|gemini|model-id>"
		spec, ok := mention_resolve_model(arg)
		if !ok do return true, fmt.tprintf("Unknown model %q. Try claude, codex, or gemini.", arg)
		delete(r.model_id)
		r.model_id = strings.clone(spec.id)
		if tidx := events_find_route_thread(d, r, ev); tidx >= 0 {
			delete(d.state.threads[tidx].model_id)
			d.state.threads[tidx].model_id = strings.clone(spec.id)
		}
		daemon_save_events_config(d)
		return true, fmt.tprintf("Switched model to %s.", spec.label)
	}
	return false, ""
}

@(private = "file")
events_find_route_thread :: proc(d: ^Daemon, route: ^Event_Route, ev: ^Normalized_Event) -> int {
	tkey := (route.routing_mode == .Thread_Keyed) ? ev.thread_key : "__shared__"
	if route.routing_mode == .Shared_Thread && len(route.shared_thread_id) > 0 {
		if ti := store_find_thread(&d.state, route.shared_thread_id); ti >= 0 do return ti
	}
	for &th, i in d.state.threads {
		if th.event_route_id == route.id && th.event_thread_key == tkey do return i
	}
	return -1
}

Chat_Guard_Result :: enum {
	Allow,
	Drop,
	Command_Handled,
}

// Runs all messaging coding-chat & multiplayer guardrails for (route, ev).
// On Allow, returns cleaned prompt body text and the next hop counter (0 for human messages).
events_chat_guard_eval :: proc(
	d: ^Daemon,
	r: ^Event_Route,
	ev: ^Normalized_Event,
	now_ms: i64,
	daemon_busy := false,
) -> (res: Chat_Guard_Result, outcome: string, clean_text: string, next_hop: int) {
	if !event_provider_is_messaging(ev.provider) {
		return .Allow, "", ev.text, 0
	}

	guarded := event_route_has_chat_guards(r)
	prov_name := event_source_kind_str(ev.provider)

	// 1. Stale reconnect backlog protection.
	eff_max_age := r.max_age_secs
	if eff_max_age == 0 && guarded do eff_max_age = CHAT_GUARD_DEFAULT_MAX_AGE_S
	if eff_max_age > 0 && ev.timestamp_ms > 0 && now_ms - ev.timestamp_ms > i64(eff_max_age) * 1000 {
		return .Drop, "stale", "", 0
	}

	// 2. Self-chat / casual outgoing protection.
	if r.self_chat_only {
		if !ev.is_from_me || !ev.is_self_chat {
			return .Drop, "blocked_not_self_chat", "", 0
		}
	} else if ev.is_from_me && !ev.is_self_chat && len(r.wake_word) == 0 && len(r.allowed_chats) == 0 {
		return .Drop, "ignored_outgoing_other_chat", "", 0
	}

	// 3. Canonical chat allowlist.
	if len(r.allowed_chats) > 0 && !chat_guard_in_list(ev.provider, ev.channel, r.allowed_chats[:]) {
		return .Drop, "blocked_chat", "", 0
	}

	// 4. Canonical sender allowlist (owner's own verified is_from_me messages always pass).
	if len(r.allowed_senders) > 0 && !ev.is_from_me {
		if len(ev.sender_id) == 0 || !chat_guard_in_list(ev.provider, ev.sender_id, r.allowed_senders[:]) {
			return .Drop, "blocked_sender", "", 0
		}
	}

	// 5. Parse optional multiplayer Diri header ("[Diri · Friend · hop 1/3] ...").
	from_agent, incoming_hop, body := chat_guard_parse_agent_header(ev.text)

	// 6. Check wake word (or allow direct /commands in self-chat).
	cmd_candidate := body
	if len(r.wake_word) > 0 {
		w_ok, w_rest := chat_guard_match_wake_word(r.wake_word, body, ev.mentioned_me)
		if !w_ok {
			// In owner's self-chat, allow direct /pause, /resume, /stop, /new, /status, /model without repeating wake word.
			if !(ev.is_from_me && ev.is_self_chat && strings.has_prefix(strings.trim_space(body), "/")) {
				return .Drop, "no_wake_word", "", 0
			}
		} else {
			cmd_candidate = w_rest
		}
	}

	// 7. Route `when` filters MUST pass before any side-effecting commands or rate-limit replies run.
	if len(r.when_conds) > 0 {
		cond_ev := ev^
		cond_ev.text = cmd_candidate
		if !events_eval_when_conds(r.when_conds[:], &cond_ev, daemon_busy) {
			return .Drop, "filtered_when", "", 0
		}
	}

	// 8. Handle route pause state: only owner /resume can bypass.
	if r.paused_by_chat {
		if ev.is_from_me && strings.equal_fold(strings.trim_space(cmd_candidate), "/resume") {
			_, reply := events_handle_chat_command(d, r, ev, cmd_candidate)
			if r.auto_reply_origin && len(reply) > 0 {
				events_send_origin_reply(d, prov_name, ev.server_id, ev.reply_target, ev.reply_ref, reply)
			}
			return .Command_Handled, "command", "", 0
		}
		return .Drop, "paused", "", 0
	}

	// 9. Owner emergency kill-switches (/pause, /stop) always bypass spam rate caps so the owner
	// can shut down a noisy or flooded group immediately.
	if !from_agent && ev.is_from_me && chat_guard_is_owner_kill_switch(cmd_candidate) {
		if handled, reply := events_handle_chat_command(d, r, ev, cmd_candidate); handled {
			if r.auto_reply_origin && len(reply) > 0 {
				events_send_origin_reply(d, prov_name, ev.server_id, ev.reply_target, ev.reply_ref, reply)
			}
			return .Command_Handled, "command", "", 0
		}
	}

	// 10. Multi-agent ping-pong hop circuit breaker (checked before rate cap so the outcome is
	// accurately reported as max_bot_hops; pause notice itself still respects the rate cap).
	eff_per_min := r.max_per_min
	if eff_per_min == 0 && guarded do eff_per_min = CHAT_GUARD_DEFAULT_PER_MIN
	rate_key := fmt.tprintf("%s:%s", r.id, ev.thread_key)

	eff_max_hops := r.max_bot_hops > 0 ? r.max_bot_hops : CHAT_GUARD_DEFAULT_MAX_HOPS
	if from_agent {
		if incoming_hop >= eff_max_hops {
			if r.auto_reply_origin && (eff_per_min <= 0 || events_chat_rate_allow(&d.events, rate_key, eff_per_min, now_ms)) {
				notice := fmt.tprintf("Paused after %d agent-to-agent turns — send a message to continue.", eff_max_hops)
				events_send_origin_reply(d, prov_name, ev.server_id, ev.reply_target, ev.reply_ref, notice)
			}
			return .Drop, "max_bot_hops", "", 0
		}
		next_hop = incoming_hop + 1
	} else {
		next_hop = 0
	}

	// 11. Per-chat sliding-window spam rate limiter (covers both normal messages and /status etc.).
	if eff_per_min > 0 {
		if !events_chat_rate_allow(&d.events, rate_key, eff_per_min, now_ms) {
			return .Drop, "rate_limited", "", 0
		}
	}

	// 12. Zero-LLM control commands (/status, /new, /model, non-owner command denials).
	if !from_agent {
		if handled, reply := events_handle_chat_command(d, r, ev, cmd_candidate); handled {
			if r.auto_reply_origin && len(reply) > 0 {
				events_send_origin_reply(d, prov_name, ev.server_id, ev.reply_target, ev.reply_ref, reply)
			}
			return .Command_Handled, "command", "", 0
		}
	}

	// 13. Size cap on prompt payload.
	if len(cmd_candidate) > CHAT_GUARD_MAX_TEXT_BYTES {
		cmd_candidate = clip_utf8(cmd_candidate, CHAT_GUARD_MAX_TEXT_BYTES)
	}
	return .Allow, "", cmd_candidate, next_hop
}

// Formats an automatic reply back to the originating chat, adding the optional prefix and
// multiplayer hop tag when replying in a group or multi-agent chain.
events_format_auto_reply :: proc(prefix: string, hop, max_hops: int, raw_text: string, allocator := context.temp_allocator) -> string {
	clean := strings.trim_space(raw_text)
	if len(clean) == 0 do return strings.clone("", allocator)
	eff_max := max_hops > 0 ? max_hops : CHAT_GUARD_DEFAULT_MAX_HOPS
	p := strings.trim_space(prefix)
	// Strip outer brackets if caller passed "[Diri · Giga]" so we can embed hop cleanly.
	if strings.has_prefix(p, "[") && strings.has_suffix(p, "]") && len(p) > 2 {
		p = strings.trim_space(p[1:len(p) - 1])
	}
	if len(p) == 0 && hop <= 0 {
		return strings.clone(clean, allocator)
	}
	if len(p) == 0 {
		p = "Diri"
	} else if !strings.has_prefix(p, "Diri") {
		p = fmt.tprintf("Diri · %s", p)
	}
	if hop > 0 {
		return fmt.aprintf("[%s · hop %d/%d]\n%s", p, hop, eff_max, clean, allocator = allocator)
	}
	return fmt.aprintf("[%s]\n%s", p, clean, allocator = allocator)
}

// Called from daemon_finish_job (daemon.odin) and live_settle (live_turns.odin) when a turn ends.
// If the thread was woken by a messaging route with `auto_reply_origin`, automatically posts the
// assistant's final message strictly back to the originating chat (with secret redaction).
events_on_turn_finish :: proc(d: ^Daemon, th: ^Store_Thread, msg_idx: int, stopped_by_user: bool) {
	if d == nil || th == nil || stopped_by_user || !th.event_auto_reply || !th.event_turn_armed do return
	if len(th.event_reply_provider) == 0 || len(th.event_reply_target) == 0 do return
	if msg_idx < 0 || msg_idx >= len(th.messages) do return
	msg := &th.messages[msg_idx]
	if msg.from_user do return
	txt := strings.trim_space(msg.text)
	if len(txt) == 0 || txt == "(Stopped)" do return

	max_hops := CHAT_GUARD_DEFAULT_MAX_HOPS
	prefix := th.event_reply_prefix
	if len(th.event_route_id) > 0 {
		ridx := events_find_route_by_id(&d.events.config, th.event_route_id)
		if ridx < 0 {
			th.event_turn_armed = false
			return
		}
		rt := &d.events.config.routes[ridx]
		if !rt.enabled || rt.paused_by_chat || !rt.auto_reply_origin {
			th.event_turn_armed = false
			return
		}
		if rt.max_bot_hops > 0 do max_hops = rt.max_bot_hops
		// On shared/group routes, tag replies with [Diri] even without a wake word or custom prefix
		// so humans see it came from the agent and multiplayer hop counting always engages.
		if len(prefix) == 0 && !rt.self_chat_only && (th.event_reply_is_group || len(rt.wake_word) > 0 || len(rt.allowed_senders) > 0) {
			prefix = "Diri"
		}
	} else if len(prefix) == 0 && th.event_reply_is_group {
		prefix = "Diri"
	}
	// Consume the one-shot per-turn latch so later desktop follow-ups never auto-reply to chat.
	th.event_turn_armed = false
	formatted := events_format_auto_reply(prefix, th.event_reply_hop, max_hops, txt, context.temp_allocator)
	events_send_origin_reply(d, th.event_reply_provider, th.event_reply_server, th.event_reply_target, th.event_reply_ref, formatted)
}

// True when an outbound reply target is strictly the originating chat of an auto-reply-enabled thread.
events_reply_matches_thread_origin :: proc(
	th: ^Store_Thread,
	action_kind: Outbound_Action,
	eff_source, channel_or_url: string,
) -> bool {
	if th == nil || !th.event_auto_reply || len(th.event_reply_target) == 0 do return false
	want_act, ok := events_outbound_action_for_name(th.event_reply_provider)
	if !ok || want_act != action_kind do return false
	if len(th.event_reply_server) > 0 && eff_source != th.event_reply_server do return false
	prov, pok := event_source_kind_from_str(th.event_reply_provider)
	if !pok do return false
	return chat_guard_id_matches(prov, channel_or_url, th.event_reply_target)
}
