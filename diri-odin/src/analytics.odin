package diri

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import si "core:sys/info"
import "core:testing"
import "core:time"
import "../sysport/posix"

// ── Usage analytics ─────────────────────────────────────────────────────────
// The usage half of Diri 1.0's telemetry (diri/TELEMETRY.md, "Upload" and "Activation"),
// sent to the same Worker in the same wire format so its install, session and funnel
// tables count Odin too. What leaves the Mac: an install id (1.0's where 1.0 was used, else
// random), an optional name only when explicitly opted in via DIRI_NAME or Diri 1.0's
// Settings (never the OS login name), active days, sessions started per kind and agent, how
// each day went in counts (analytics_usage.odin), the 1.0 activation milestones, app/OS version
// and CPU architecture, and marks: one-time facts about the first launch and feature tips
// ("tip.tag_agent.clicked", analytics_mark), each sent once per install. Never prompts, output,
// file paths, project or host names.
//
// One batch a day at most (retries every few hours while the Worker is unreachable),
// built on the main thread from a fixed-size store and POSTed off it. Release builds
// only (`./build.sh --release` defines DIRI_RELEASE); a dev build sends when
// DIRI_TELEMETRY=1. DO_NOT_TRACK=1 or DIRI_TELEMETRY=0 turns it off, and so does the
// Settings › General switch. Tests never touch disk or network.
//
// The store is ~/.diri-odin/analytics.json, separate from state.json so the daemon is
// not involved.

ANALYTICS_RELEASE          :: #config(DIRI_RELEASE, false)
ANALYTICS_ENDPOINT         :: "https://telemetry.diri.sh" // diri-telemetry Worker (1.0's DEFAULT_ENDPOINT)
ANALYTICS_SEND_EVERY_MS    :: i64(24 * 60 * 60 * 1000)
ANALYTICS_RETRY_MS         :: i64(3 * 60 * 60 * 1000)
ANALYTICS_FIRST_CHECK_S    :: 30
ANALYTICS_CHECK_EVERY_S    :: 60
ANALYTICS_MAX_DAYS         :: 31
ANALYTICS_MAX_SESSION_RECS :: 200 // the Worker indexes at most 200 sessions per batch
ANALYTICS_MAX_MARKS        :: 64
ANALYTICS_MARK_LEN         :: 48

// A one-time fact, sent once per install as a `mark.<name>` record; the Worker keeps the first.
Analytics_Mark :: struct {
	name:    [ANALYTICS_MARK_LEN]u8,
	len:     u8,
	t:       i64,
	pending: bool,
}

Analytics_Step :: enum {
	First_Launch,
	First_Session,
	Second_Session,
	Returned,
}

ANALYTICS_STEP_NAMES := [Analytics_Step]string{
	.First_Launch   = "first_launch",
	.First_Session  = "first_session",
	.Second_Session = "second_session",
	.Returned       = "returned",
}

// 1.0 manifest ids (diri-engine/manifests), so both apps report the same agent names.
ANALYTICS_AGENT_IDS := [Tui_Agent_Kind]string{
	.Shell       = "shell",
	.Claude      = "claude-code",
	.Codex       = "codex",
	.Pi          = "pi",
	.Gemini      = "gemini",
	.OpenCode    = "opencode",
	.Cursor      = "cursor",
	.Amp         = "amp",
	.Antigravity = "antigravity",
	.Aider       = "aider",
	.Cline       = "cline",
	.Copilot     = "copilot",
	.Devin       = "devin",
	.Droid       = "droid",
	.Grok        = "grok",
	.Hermes      = "hermes",
	.Kilo        = "kilo",
	.Kimi        = "kimi",
	.Kiro        = "kiro",
	.Maki        = "maki",
	.Qoder       = "qoder",
	.Generic     = "generic",
}

Analytics_Session_Kind :: enum {
	Chat,
	Terminal,
}

ANALYTICS_KIND_NAMES := [Analytics_Session_Kind]string{
	.Chat     = "chat",
	.Terminal = "terminal",
}

Analytics_Day :: struct {
	day:      i64, // UTC days since 1970-01-01
	launches: int,
}

// Everything persisted. Fixed size, so a send can snapshot it by value.
Analytics_Store :: struct {
	install:         [36]u8,
	created_ms:      i64,
	share:           bool, // the Settings switch (on unless turned off, as in 1.0)
	preexisting:     bool, // Odin was used here before analytics existed: kept out of the new-user funnel
	first_launch_ms: i64,
	last_sent_ms:    i64,
	sessions_total:  int, // agent sessions ever started, for first/second_session
	done:            bit_set[Analytics_Step],
	pending:         bit_set[Analytics_Step],
	step_t:          [Analytics_Step]i64,
	step_agent:      [Analytics_Step]Tui_Agent_Kind,
	returned_days:   int,
	counts:          [Analytics_Session_Kind][Tui_Agent_Kind]int,
	days:            [ANALYTICS_MAX_DAYS]Analytics_Day,
	day_count:       int,
	share_chosen:    bool, // the switch was used in Odin; until then Diri 1.0's choice counts (diri1_telemetry.odin)
	marks:           [ANALYTICS_MAX_MARKS]Analytics_Mark,
	mark_count:      int,
	usage:           [ANALYTICS_MAX_DAYS]Usage_Day, // analytics_usage.odin
	usage_n:         int,
}

Analytics_Meta :: struct {
	app_version: string,
	build:       string,
	os_version:  string,
	arch:        string,
	name:        string, // "" = none (explicit opt-in only via DIRI_NAME or Diri 1.0 Settings)
	name_cleared: bool, // explicitly cleared in 1.0's Settings: send null so the Worker forgets it
}

Analytics_State :: struct {
	loaded:          bool, // store read (or created) from disk
	live:            bool, // allowed to record and send in this process
	writable:        bool, // false when the file existed but did not parse: never overwrite a choice
	store:           Analytics_Store,
	path:            string,
	endpoint:        string,
	app_version:     string,
	build:           string,
	next_check:      f64,
	last_attempt_ms: i64,
	in_flight:       bool,
	dirty:           bool, // counted since the last save (analytics_usage)
	sent:            Analytics_Store, // snapshot of what the in-flight batch carries
	send_status:     i32,
	send_url:        cstring,
	send_headers:    cstring,
	send_body:       string,
}

g_analytics: Analytics_State

// ── Policy (pure) ────────────────────────────────────────────────────────────

// DO_NOT_TRACK=1 or DIRI_TELEMETRY=0/off/false disables everything.
analytics_env_allows :: proc(do_not_track, diri_telemetry: string) -> bool {
	dnt := strings.trim_space(do_not_track)
	if len(dnt) > 0 && dnt != "0" && strings.to_lower(dnt, context.temp_allocator) != "false" do return false
	switch strings.to_lower(strings.trim_space(diri_telemetry), context.temp_allocator) {
	case "0", "off", "false", "no":
		return false
	}
	return true
}

// Release builds send; dev builds only with DIRI_TELEMETRY=1/on.
analytics_build_allows :: proc(release: bool, diri_telemetry: string) -> bool {
	if release do return true
	switch strings.to_lower(strings.trim_space(diri_telemetry), context.temp_allocator) {
	case "1", "on", "true", "yes":
		return true
	}
	return false
}

analytics_has_content :: proc(s: ^Analytics_Store) -> bool {
	if s.pending != {} || s.day_count > 0 || s.usage_n > 0 do return true
	for m in s.marks[:s.mark_count] do if m.pending do return true
	for k in Analytics_Session_Kind {
		for n in s.counts[k] do if n > 0 do return true
	}
	return false
}

// One batch a day; the first one goes out on the first launch so the install is counted.
analytics_due :: proc(s: ^Analytics_Store, now_ms, last_attempt_ms: i64) -> bool {
	if !s.share do return false
	if last_attempt_ms > 0 && now_ms - last_attempt_ms < ANALYTICS_RETRY_MS do return false
	if !analytics_has_content(s) do return false
	if s.last_sent_ms == 0 do return true
	return now_ms - s.last_sent_ms >= ANALYTICS_SEND_EVERY_MS
}

analytics_day_of :: proc(ms: i64) -> i64 {
	return ms / (24 * 60 * 60 * 1000)
}

// A launch: counts the active day and the first_launch / returned milestones.
analytics_note_launch :: proc(s: ^Analytics_Store, now_ms: i64) {
	if !s.share do return
	today := analytics_day_of(now_ms)
	if s.first_launch_ms == 0 do s.first_launch_ms = now_ms
	if .First_Launch not_in s.done {
		s.done += {.First_Launch}
		s.pending += {.First_Launch}
		s.step_t[.First_Launch] = now_ms
	} else if .Returned not_in s.done && today > analytics_day_of(s.first_launch_ms) {
		s.done += {.Returned}
		s.pending += {.Returned}
		s.step_t[.Returned] = now_ms
		s.returned_days = int(today - analytics_day_of(s.first_launch_ms))
	}
	for i in 0 ..< s.day_count {
		if s.days[i].day == today {
			s.days[i].launches += 1
			return
		}
	}
	if s.day_count == ANALYTICS_MAX_DAYS {
		copy(s.days[:ANALYTICS_MAX_DAYS - 1], s.days[1:]) // offline for a month: drop the oldest
		s.day_count -= 1
	}
	s.days[s.day_count] = {today, 1}
	s.day_count += 1
}

// A session the user started. Plain shells count, but only agents reach the funnel steps.
analytics_note_session :: proc(s: ^Analytics_Store, kind: Analytics_Session_Kind, agent: Tui_Agent_Kind, now_ms: i64) {
	if !s.share do return
	s.counts[kind][agent] += 1
	if agent == .Shell do return
	s.sessions_total += 1
	step: Analytics_Step
	switch s.sessions_total {
	case 1: step = .First_Session
	case 2: step = .Second_Session
	case:   return
	}
	if step in s.done do return
	s.done += {step}
	s.pending += {step}
	s.step_t[step] = now_ms
	s.step_agent[step] = agent
}

// A one-time fact: recorded the first time only, and only with sharing on. Names are fixed
// words joined by dots (`[a-z0-9_.]`), never anything the person typed.
analytics_note_mark :: proc(s: ^Analytics_Store, name: string, now_ms: i64) -> bool {
	if !s.share || len(name) == 0 || len(name) > ANALYTICS_MARK_LEN do return false
	for c in transmute([]u8)name do if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.') do return false
	for &m in s.marks[:s.mark_count] do if string(m.name[:m.len]) == name do return false
	if s.mark_count >= ANALYTICS_MAX_MARKS do return false
	m := &s.marks[s.mark_count]
	copy(m.name[:], name)
	m.len = u8(len(name))
	m.t = now_ms
	m.pending = true
	s.mark_count += 1
	return true
}

// Turning sharing off also drops whatever was waiting to be sent.
analytics_set_share :: proc(s: ^Analytics_Store, on: bool) {
	s.share = on
	if on do return
	s.pending = {}
	s.counts = {}
	s.day_count = 0
	s.usage = {}
	s.usage_n = 0
	for &m in s.marks[:s.mark_count] do m.pending = false
}

// After a batch was accepted (or permanently rejected): remove what it carried, keep what
// arrived while it was in flight.
analytics_forget_sent :: proc(s: ^Analytics_Store, sent: ^Analytics_Store, now_ms: i64) {
	s.last_sent_ms = now_ms
	s.pending -= sent.pending
	for &m in s.marks[:s.mark_count] {
		for o in sent.marks[:sent.mark_count] do if o.pending && o.len == m.len && o.name == m.name do m.pending = false
	}
	for k in Analytics_Session_Kind {
		for a in Tui_Agent_Kind do s.counts[k][a] = max(0, s.counts[k][a] - sent.counts[k][a])
	}
	n := 0
	for i in 0 ..< s.day_count {
		d := s.days[i]
		for j in 0 ..< sent.day_count {
			if sent.days[j].day == d.day {
				d.launches -= sent.days[j].launches
				break
			}
		}
		if d.launches > 0 {
			s.days[n] = d
			n += 1
		}
	}
	s.day_count = n
	usage_forget_sent(s, sent)
}

analytics_agent_from_provider :: proc(p: Agent_Provider) -> Tui_Agent_Kind {
	switch p {
	case .Claude: return .Claude
	case .Codex:  return .Codex
	case .Gemini: return .Gemini
	case .Grok:   return .Grok
	case .Acp:    return .Generic
	}
	return .Generic
}

// `D-` + the first 40 bits of the install id in Crockford base32 (1.0's Support ID).
analytics_support_id :: proc(install: string, buf: []u8) -> string {
	ALPHABET := "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
	bits: u64
	n := 0
	for c in transmute([]u8)install {
		v: u64
		switch c {
		case '0' ..= '9': v = u64(c - '0')
		case 'a' ..= 'f': v = u64(c - 'a' + 10)
		case 'A' ..= 'F': v = u64(c - 'A' + 10)
		case: continue
		}
		bits = bits << 4 | v
		n += 1
		if n == 10 do break
	}
	out := buf[:10]
	out[0] = 'D'
	out[1] = '-'
	for i in 0 ..< 8 do out[2 + i] = ALPHABET[(bits >> uint((7 - i) * 5)) & 31]
	return string(out)
}

analytics_new_install :: proc(out: ^[36]u8) {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	raw[6] = (raw[6] & 0x0f) | 0x40 // RFC 4122 v4
	raw[8] = (raw[8] & 0x3f) | 0x80
	HEX := "0123456789abcdef"
	o := 0
	for b, i in raw {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[o] = '-'
			o += 1
		}
		out[o] = HEX[b >> 4]
		out[o + 1] = HEX[b & 15]
		o += 2
	}
}

analytics_random_session_id :: proc(buf: []u8, _: int) -> string {
	raw: [6]u8
	crypto.rand_bytes(raw[:])
	return fmt.bprintf(buf, "s_%x", raw[:])
}

analytics_day_string :: proc(day: i64, buf: []u8) -> string {
	y, m, d := time.date(time.unix(day * 24 * 60 * 60, 0))
	return fmt.bprintf(buf, "%04d-%02d-%02d", y, int(m), d)
}

// ── Wire format (pure) ───────────────────────────────────────────────────────
// gzip-less NDJSON to POST /v1/ingest: the Worker gzips a body that starts with '{'
// itself. The first line is 1.0's batch header plus `app`; records keep the recorder's
// key order (t, seq, p, pid, k, s, f) so they take the Worker's fast path.

Analytics_Id_Fn :: #type proc(buf: []u8, n: int) -> string // n: the record's index in the batch

analytics_build_batch :: proc(
	s: ^Analytics_Store,
	meta: Analytics_Meta,
	now_ms: i64,
	session_id: Analytics_Id_Fn,
	allocator := context.allocator,
) -> string {
	recs := strings.builder_make(allocator)
	defer strings.builder_destroy(&recs)
	lines := 0
	seq := 0
	rec_open :: proc(sb: ^strings.Builder, t: i64, seq: ^int, kind: string) {
		seq^ += 1
		fmt.sbprintf(sb, "{{\"t\":%d,\"seq\":%d,\"p\":\"app\",\"pid\":0,\"k\":", t, seq^)
		json_write_str(sb, kind)
		strings.write_string(sb, ",\"s\":\"info\",\"f\":{")
	}

	// Daily active: one record per UTC day with the app open.
	dbuf: [16]u8
	for i in 0 ..< s.day_count {
		rec_open(&recs, now_ms, &seq, "app.active")
		strings.write_string(&recs, "\"day\":")
		json_write_str(&recs, analytics_day_string(s.days[i].day, dbuf[:]))
		fmt.sbprintf(&recs, ",\"launches\":%d}}}}\n", s.days[i].launches)
		lines += 1
	}

	// How each day went, in counts (analytics_usage.odin).
	for &d in s.usage[:s.usage_n] {
		rec_open(&recs, now_ms, &seq, "app.usage")
		strings.write_string(&recs, "\"day\":")
		json_write_str(&recs, analytics_day_string(d.day, dbuf[:]))
		strings.write_string(&recs, ",\"counts\":")
		usage_write_counts(&recs, &d)
		strings.write_string(&recs, "}}\n")
		lines += 1
	}

	// Sessions started since the last batch, totalled per kind and agent (1.0's `metrics` shape).
	total := 0
	for k in Analytics_Session_Kind do for n in s.counts[k] do total += n
	if total > 0 {
		window := s.last_sent_ms > 0 ? (now_ms - s.last_sent_ms) / 1000 : (s.first_launch_ms > 0 ? (now_ms - s.first_launch_ms) / 1000 : 0)
		rec_open(&recs, now_ms, &seq, "metrics")
		fmt.sbprintf(&recs, "\"window_s\":%d,\"counters\":{{", max(window, 0))
		first := true
		for k in Analytics_Session_Kind {
			for a in Tui_Agent_Kind {
				n := s.counts[k][a]
				if n <= 0 do continue
				if !first do strings.write_byte(&recs, ',')
				first = false
				fmt.sbprintf(&recs, "\"session.%s.%s\":%d", ANALYTICS_KIND_NAMES[k], ANALYTICS_AGENT_IDS[a], n)
			}
		}
		strings.write_string(&recs, "}}}\n")
		lines += 1

		// One `session.spawn` per session (fresh random id, linked to nothing) so the
		// Worker's per-install session count includes Odin. Capped like the Worker's index.
		emitted := 0
		ibuf: [24]u8
		emit: for k in Analytics_Session_Kind {
			for a in Tui_Agent_Kind {
				for _ in 0 ..< s.counts[k][a] {
					if emitted >= ANALYTICS_MAX_SESSION_RECS do break emit
					rec_open(&recs, now_ms, &seq, "session.spawn")
					strings.write_string(&recs, "\"session\":")
					json_write_str(&recs, session_id(ibuf[:], emitted + 1))
					fmt.sbprintf(&recs, ",\"agent\":\"%s\",\"kind\":\"%s\",\"mode\":\"fresh\"}}}}\n", ANALYTICS_AGENT_IDS[a], ANALYTICS_KIND_NAMES[k])
					emitted += 1
					lines += 1
				}
			}
		}
	}

	// Activation milestones (1.0's funnel steps that exist in Odin).
	for step in Analytics_Step {
		if step not_in s.pending do continue
		t := s.step_t[step]
		rec_open(&recs, t, &seq, fmt.tprintf("activation.%s", ANALYTICS_STEP_NAMES[step]))
		since := s.first_launch_ms > 0 ? max(0, (t - s.first_launch_ms) / 1000) : 0
		fmt.sbprintf(&recs, "\"preexisting\":%v,\"since_first_launch_s\":%d", s.preexisting, since)
		#partial switch step {
		case .First_Session, .Second_Session:
			fmt.sbprintf(&recs, ",\"agent\":\"%s\",\"mode\":\"fresh\",\"helper\":false", ANALYTICS_AGENT_IDS[s.step_agent[step]])
		case .Returned:
			fmt.sbprintf(&recs, ",\"days\":%d", s.returned_days)
		}
		strings.write_string(&recs, "}}\n")
		lines += 1
	}

	// Marks: one-time facts, each once per install (the Worker's `milestones`).
	for &m in s.marks[:s.mark_count] {
		if !m.pending do continue
		rec_open(&recs, m.t, &seq, fmt.tprintf("mark.%s", string(m.name[:m.len])))
		since := s.first_launch_ms > 0 ? max(0, (m.t - s.first_launch_ms) / 1000) : 0
		fmt.sbprintf(&recs, "\"preexisting\":%v,\"since_first_launch_s\":%d}}}}\n", s.preexisting, since)
		lines += 1
	}

	out := strings.builder_make(allocator)
	install := string(s.install[:])
	sbuf: [10]u8
	strings.write_string(&out, "{\"v\":1,\"type\":\"batch\",\"install\":")
	json_write_str(&out, install)
	strings.write_string(&out, ",\"support_id\":")
	json_write_str(&out, analytics_support_id(install, sbuf[:]))
	if len(meta.name) > 0 {
		strings.write_string(&out, ",\"name\":")
		json_write_str(&out, meta.name)
	} else if meta.name_cleared {
		strings.write_string(&out, ",\"name\":null")
	}
	strings.write_string(&out, ",\"app\":\"odin\",\"app_version\":")
	json_write_str(&out, meta.app_version)
	strings.write_string(&out, ",\"build\":")
	json_write_str(&out, meta.build)
	strings.write_string(&out, ",\"channel\":\"odin\",\"os\":\"macos\",\"os_version\":")
	json_write_str(&out, meta.os_version)
	strings.write_string(&out, ",\"arch\":")
	json_write_str(&out, meta.arch)
	fmt.sbprintf(&out, ",\"sent_at\":%d,\"lines\":%d}}\n", now_ms, lines)
	strings.write_string(&out, strings.to_string(recs))
	return strings.to_string(out)
}

// ── Persistence ──────────────────────────────────────────────────────────────

analytics_encode_store :: proc(s: ^Analytics_Store, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, "{\"v\":1,\"install\":")
	json_write_str(&sb, string(s.install[:]))
	fmt.sbprintf(&sb, ",\"created_ms\":%d,\"share\":%v,\"share_chosen\":%v,\"preexisting\":%v,\"first_launch_ms\":%d,\"last_sent_ms\":%d,\"sessions_total\":%d,\"returned_days\":%d",
		s.created_ms, s.share, s.share_chosen, s.preexisting, s.first_launch_ms, s.last_sent_ms, s.sessions_total, s.returned_days)
	strings.write_string(&sb, ",\"steps\":{")
	first := true
	for step in Analytics_Step {
		if step not_in s.done do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		fmt.sbprintf(&sb, "\"%s\":{{\"t\":%d,\"pending\":%v,\"agent\":\"%s\"}}", ANALYTICS_STEP_NAMES[step], s.step_t[step], step in s.pending, ANALYTICS_AGENT_IDS[s.step_agent[step]])
	}
	strings.write_string(&sb, "},\"counts\":{")
	first = true
	for k in Analytics_Session_Kind {
		for a in Tui_Agent_Kind {
			if s.counts[k][a] <= 0 do continue
			if !first do strings.write_byte(&sb, ',')
			first = false
			fmt.sbprintf(&sb, "\"%s.%s\":%d", ANALYTICS_KIND_NAMES[k], ANALYTICS_AGENT_IDS[a], s.counts[k][a])
		}
	}
	strings.write_string(&sb, "},\"marks\":[")
	for &m, i in s.marks[:s.mark_count] {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_byte(&sb, '[')
		json_write_str(&sb, string(m.name[:m.len]))
		fmt.sbprintf(&sb, ",%d,%v]", m.t, m.pending)
	}
	strings.write_string(&sb, "],\"days\":[")
	for i in 0 ..< s.day_count {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, "[%d,%d]", s.days[i].day, s.days[i].launches)
	}
	strings.write_string(&sb, "],\"usage\":")
	usage_encode(&sb, s)
	strings.write_string(&sb, "}\n")
	return strings.to_string(sb)
}

analytics_decode_store :: proc(data: []u8, s: ^Analytics_Store) -> bool {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return false
	obj, ok := val.(json.Object)
	if !ok do return false
	install := json_obj_str(obj, "install", "")
	if len(install) != 36 do return false
	s^ = {}
	copy(s.install[:], install)
	num :: proc(obj: json.Object, key: string) -> i64 {
		#partial switch v in obj[key] {
		case json.Integer: return v
		case json.Float:   return i64(v)
		}
		return 0
	}
	s.created_ms = num(obj, "created_ms")
	s.share = json_obj_bool(obj, "share", false)
	s.share_chosen = json_obj_bool(obj, "share_chosen", !s.share)
	s.preexisting = json_obj_bool(obj, "preexisting", false)
	s.first_launch_ms = num(obj, "first_launch_ms")
	s.last_sent_ms = num(obj, "last_sent_ms")
	s.sessions_total = int(num(obj, "sessions_total"))
	s.returned_days = int(num(obj, "returned_days"))
	if steps, sok := obj["steps"].(json.Object); sok {
		for step in Analytics_Step {
			so, has := steps[ANALYTICS_STEP_NAMES[step]].(json.Object)
			if !has do continue
			s.done += {step}
			s.step_t[step] = num(so, "t")
			if json_obj_bool(so, "pending", false) do s.pending += {step}
			agent := json_obj_str(so, "agent", "")
			for a in Tui_Agent_Kind do if ANALYTICS_AGENT_IDS[a] == agent do s.step_agent[step] = a
		}
	}
	if counts, cok := obj["counts"].(json.Object); cok {
		for k in Analytics_Session_Kind {
			for a in Tui_Agent_Kind {
				s.counts[k][a] = int(max(0, num(counts, fmt.tprintf("%s.%s", ANALYTICS_KIND_NAMES[k], ANALYTICS_AGENT_IDS[a]))))
			}
		}
	}
	if marks, mok := obj["marks"].(json.Array); mok {
		for v in marks {
			arr, aok := v.(json.Array)
			if !aok || len(arr) != 3 || s.mark_count >= ANALYTICS_MAX_MARKS do continue
			name, nok := arr[0].(json.String)
			if !nok || len(name) == 0 || len(name) > ANALYTICS_MARK_LEN do continue
			m := &s.marks[s.mark_count]
			copy(m.name[:], name)
			m.len = u8(len(name))
			#partial switch x in arr[1] {
			case json.Integer: m.t = x
			case json.Float:   m.t = i64(x)
			}
			pb, _ := arr[2].(json.Boolean)
			m.pending = bool(pb)
			s.mark_count += 1
		}
	}
	usage_decode(s, obj["usage"])
	if days, dok := obj["days"].(json.Array); dok {
		for d in days {
			pair, pok := d.(json.Array)
			if !pok || len(pair) != 2 || s.day_count >= ANALYTICS_MAX_DAYS do continue
			as_int :: proc(v: json.Value) -> i64 {
				#partial switch x in v {
				case json.Integer: return x
				case json.Float:   return i64(x)
				}
				return 0
			}
			day, n := as_int(pair[0]), as_int(pair[1])
			if day <= 0 || n <= 0 do continue
			s.days[s.day_count] = {day, int(n)}
			s.day_count += 1
		}
	}
	return true
}

@(private = "file")
analytics_save :: proc() {
	when ODIN_TEST do return
	a := &g_analytics
	if !a.loaded || !a.writable || len(a.path) == 0 do return
	a.dirty = false
	tmp := fmt.tprintf("%s.tmp", a.path)
	if os.write_entire_file(tmp, transmute([]u8)analytics_encode_store(&a.store)) == nil {
		_ = os.rename(tmp, a.path)
	}
}

// ── App hooks ────────────────────────────────────────────────────────────────

now_unix_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// Called once from main after the updater knows the version. Loads (or creates) the store
// and counts this launch. A no-op in tests.
analytics_start :: proc(app_version, build: string) {
	when ODIN_TEST do return
	a := &g_analytics
	tel := os.get_env("DIRI_TELEMETRY", context.temp_allocator)
	a.live = analytics_env_allows(os.get_env("DO_NOT_TRACK", context.temp_allocator), tel) && analytics_build_allows(ANALYTICS_RELEASE, tel)
	ep := os.get_env("DIRI_TELEMETRY_ENDPOINT", context.temp_allocator)
	a.endpoint = strings.clone(len(ep) > 0 ? ep : ANALYTICS_ENDPOINT)
	a.app_version = strings.clone(app_version)
	a.build = strings.clone(build)
	a.next_check = ANALYTICS_FIRST_CHECK_S
	dir := diri_ensure_data_dir()
	a.path = fmt.aprintf("%s/analytics.json", dir)
	data, rerr := os.read_entire_file(a.path, context.temp_allocator)
	now := now_unix_ms()
	if rerr == nil {
		a.writable = analytics_decode_store(data, &a.store)
		a.loaded = a.writable
		if !a.writable {
			a.live = false // unreadable settings: send nothing, and leave the file alone
			return
		}
	} else {
		analytics_new_install(&a.store.install)
		a.store.created_ms = now
		a.store.share = true
		a.store.preexisting = os.exists(fmt.tprintf("%s/state.json", dir))
		a.loaded = true
		a.writable = true
	}
	d1 := diri1_support_dir_default()
	if id := diri1_install_read(d1); len(id) == 36 && id != string(a.store.install[:]) {
		copy(a.store.install[:], id) // keep 1.0's row, Support ID and name in the Worker
	}
	_ = diri1_share_apply(&a.store, diri1_share_read(d1)) // diri1_telemetry.odin: off in Diri 1.0 stays off
	if a.live do analytics_note_launch(&a.store, now)
	analytics_save()
}

analytics_record_session :: proc(kind: Analytics_Session_Kind, agent: Tui_Agent_Kind) {
	when ODIN_TEST do return
	a := &g_analytics
	if !a.live || !a.loaded || !a.store.share do return
	analytics_note_session(&a.store, kind, agent, now_unix_ms())
	analytics_save()
}

// A one-time fact about this install (first launch, feature tips). A no-op in tests.
analytics_mark :: proc(name: string) {
	when ODIN_TEST do return
	a := &g_analytics
	if !a.live || !a.loaded || !a.store.share do return
	if analytics_note_mark(&a.store, name, now_unix_ms()) do analytics_save()
}

@(thread_local)
g_analytics_test_chats: int // tests only: how many chats this test would have counted

// One call per new chat. The places a chat starts: send_instant_begin (the composer), and
// daemon_client_send_prompt / daemon_client_tag_agent when they are given no thread id.
analytics_record_chat :: proc(model_id: string) {
	when ODIN_TEST {
		g_analytics_test_chats += 1
		return
	}
	if !g_analytics.live do return
	analytics_record_session(.Chat, analytics_agent_from_provider(model_spec_by_id(model_id).provider))
}

// The one answer to "may anything leave this Mac": the switch, the environment and the kind of
// build. Crash reports ask it too (crash_reports.odin).
analytics_may_send :: proc() -> bool {
	a := &g_analytics
	if !a.live || !a.loaded do return false
	if diri1_share_apply(&a.store, diri1_share_read(diri1_support_dir_default())) do analytics_save() // turned off in Diri 1.0 meanwhile
	return a.store.share
}

analytics_sharing_on :: proc() -> bool {
	if !g_analytics.loaded do return true // not read yet (tests): show the default
	return g_analytics.store.share
}

analytics_set_sharing :: proc(on: bool) {
	analytics_set_share(&g_analytics.store, on)
	g_analytics.store.share_chosen = true
	analytics_save()
}

// At quit: what the last minute counted.
analytics_flush :: proc() {
	if g_analytics.dirty do analytics_save()
}

// Cheap enough for every frame: one float compare until a check is due (once a minute).
analytics_tick :: proc(elapsed_sec: f64) {
	when ODIN_TEST do return
	a := &g_analytics
	if elapsed_sec < a.next_check do return
	a.next_check = elapsed_sec + ANALYTICS_CHECK_EVERY_S
	analytics_flush()
	if !a.live || !a.loaded || a.in_flight do return
	now := now_unix_ms()
	if !analytics_due(&a.store, now, a.last_attempt_ms) do return
	if diri1_share_apply(&a.store, diri1_share_read(diri1_support_dir_default())) { // turned off in Diri 1.0 meanwhile
		analytics_save()
		if !a.store.share do return
	}
	a.last_attempt_ms = now
	a.sent = a.store
	meta := Analytics_Meta{app_version = a.app_version, build = a.build, os_version = analytics_os_version(), arch = analytics_arch()}
	meta.name, meta.name_cleared = analytics_name()
	a.send_body = analytics_build_batch(&a.store, meta, now, analytics_random_session_id)
	a.send_url = strings.clone_to_cstring(fmt.tprintf("%s/v1/ingest", strings.trim_right(a.endpoint, "/")))
	a.send_headers = strings.clone_to_cstring(fmt.tprintf("Content-Type: application/x-ndjson\nX-Diri-Install: %s", string(a.store.install[:])))
	a.in_flight = true
	diri_os_dispatch_async_bg(analytics_send_work, analytics_send_done, nil)
}

// Optional name for telemetry batches: explicit opt-in only (DIRI_NAME in the environment,
// or an explicit name saved in Diri 1.0's Settings). Never falls back to OS login username.
analytics_name :: proc() -> (name: string, cleared: bool) {
	env_name := os.get_env("DIRI_NAME", context.temp_allocator)
	set_name, set, ok := diri1_name_read(diri1_support_dir_default())
	return analytics_resolve_name(env_name, set_name, set, ok)
}

analytics_arch :: proc() -> string {
	when ODIN_ARCH == .arm64 do return "aarch64"
	else when ODIN_ARCH == .amd64 do return "x86_64"
	else do return "other"
}

@(private = "file")
g_analytics_os_buf: [32]u8
@(private = "file")
g_analytics_os_len: int

analytics_os_version :: proc() -> string {
	if g_analytics_os_len == 0 {
		v, ok := si.os_version(context.temp_allocator)
		if ok {
			s := fmt.bprintf(g_analytics_os_buf[:], "%d.%d", v.os.major, v.os.minor)
			g_analytics_os_len = len(s)
		}
	}
	return string(g_analytics_os_buf[:g_analytics_os_len])
}

@(private = "file")
analytics_send_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	a := &g_analytics
	body := transmute([]u8)a.send_body
	resp: [256]u8
	a.send_status = diri_http_post_json(a.send_url, nil, a.send_headers, raw_data(body), i32(len(body)), raw_data(resp[:]), i32(len(resp)))
}

@(private = "file")
analytics_send_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	a := &g_analytics
	st := a.send_status
	// 1.0's contract: 2xx accepted; 400/413/422 never will be, so drop the batch; the rest retry.
	if (st >= 200 && st < 300) || st == 400 || st == 413 || st == 422 {
		analytics_forget_sent(&a.store, &a.sent, now_unix_ms())
		analytics_save()
	}
	delete(a.send_body)
	delete(a.send_url)
	delete(a.send_headers)
	a.send_body = ""
	a.send_url = nil
	a.send_headers = nil
	a.in_flight = false
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(private = "file")
test_session_id :: proc(buf: []u8, n: int) -> string {
	return fmt.bprintf(buf, "s_%012d", n)
}

@(private = "file")
test_store :: proc() -> Analytics_Store {
	s: Analytics_Store
	copy(s.install[:], "0a40e747-fa0c-4e9a-b755-c195ab079cda")
	s.share = true
	return s
}

DAY_MS :: i64(24 * 60 * 60 * 1000)

@(test)
test_analytics_batch_golden :: proc(t: ^testing.T) {
	s := test_store()
	t0 := i64(1_796_000_000_000) // 2026-11-30
	analytics_note_launch(&s, t0)
	analytics_note_session(&s, .Chat, .Claude, t0 + 60_000)
	analytics_note_session(&s, .Terminal, .Shell, t0 + 120_000)
	analytics_note_session(&s, .Terminal, .Codex, t0 + 180_000)
	meta := Analytics_Meta{app_version = "2.0.0", build = "42", os_version = "15.4", arch = "aarch64"}
	body := analytics_build_batch(&s, meta, t0 + 600_000, test_session_id, context.temp_allocator)
	want := `{"v":1,"type":"batch","install":"0a40e747-fa0c-4e9a-b755-c195ab079cda","support_id":"D-190EEHZT","app":"odin","app_version":"2.0.0","build":"42","channel":"odin","os":"macos","os_version":"15.4","arch":"aarch64","sent_at":1796000600000,"lines":8}
{"t":1796000600000,"seq":1,"p":"app","pid":0,"k":"app.active","s":"info","f":{"day":"2026-11-30","launches":1}}
{"t":1796000600000,"seq":2,"p":"app","pid":0,"k":"metrics","s":"info","f":{"window_s":600,"counters":{"session.chat.claude-code":1,"session.terminal.shell":1,"session.terminal.codex":1}}}
{"t":1796000600000,"seq":3,"p":"app","pid":0,"k":"session.spawn","s":"info","f":{"session":"s_000000000001","agent":"claude-code","kind":"chat","mode":"fresh"}}
{"t":1796000600000,"seq":4,"p":"app","pid":0,"k":"session.spawn","s":"info","f":{"session":"s_000000000002","agent":"shell","kind":"terminal","mode":"fresh"}}
{"t":1796000600000,"seq":5,"p":"app","pid":0,"k":"session.spawn","s":"info","f":{"session":"s_000000000003","agent":"codex","kind":"terminal","mode":"fresh"}}
{"t":1796000000000,"seq":6,"p":"app","pid":0,"k":"activation.first_launch","s":"info","f":{"preexisting":false,"since_first_launch_s":0}}
{"t":1796000060000,"seq":7,"p":"app","pid":0,"k":"activation.first_session","s":"info","f":{"preexisting":false,"since_first_launch_s":60,"agent":"claude-code","mode":"fresh","helper":false}}
{"t":1796000180000,"seq":8,"p":"app","pid":0,"k":"activation.second_session","s":"info","f":{"preexisting":false,"since_first_launch_s":180,"agent":"codex","mode":"fresh","helper":false}}
`
	testing.expect_value(t, body, want)
	// Every line is valid JSON, and nothing carries a path, a prompt or a host.
	for line in strings.split_lines(strings.trim_space(body), context.temp_allocator) {
		_, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		testing.expect(t, err == .None, line)
		testing.expect(t, !strings.contains(line, "/"), line)
	}
	// With a name (1.0's rule), the header carries it as 1.0's did.
	meta.name = "alex"
	named := analytics_build_batch(&s, meta, t0 + 600_000, test_session_id, context.temp_allocator)
	testing.expect(t, strings.has_prefix(named, `{"v":1,"type":"batch","install":"0a40e747-fa0c-4e9a-b755-c195ab079cda","support_id":"D-190EEHZT","name":"alex","app":"odin",`), named)
	meta.name, meta.name_cleared = "", true
	cleared := analytics_build_batch(&s, meta, t0 + 600_000, test_session_id, context.temp_allocator)
	testing.expect(t, strings.contains(cleared, `"support_id":"D-190EEHZT","name":null,"app":"odin",`), cleared)
}

@(test)
test_analytics_support_id_matches_diri1 :: proc(t: ^testing.T) {
	buf: [10]u8
	// Same algorithm as diri-telemetry identity.rs: first 40 bits, Crockford base32.
	testing.expect_value(t, analytics_support_id("00000000-0000-4000-8000-000000000000", buf[:]), "D-00000000")
	testing.expect_value(t, analytics_support_id("ffffffff-ff00-4000-8000-000000000000", buf[:]), "D-ZZZZZZZZ")
	id: [36]u8
	analytics_new_install(&id)
	testing.expect_value(t, len(string(id[:])), 36)
	testing.expect_value(t, id[14], u8('4'))
}

@(test)
test_analytics_opt_out_records_and_sends_nothing :: proc(t: ^testing.T) {
	s := test_store()
	analytics_note_launch(&s, 1_796_000_000_000)
	analytics_note_session(&s, .Chat, .Codex, 1_796_000_000_000)
	analytics_set_share(&s, false)
	testing.expect(t, !analytics_has_content(&s))
	analytics_note_launch(&s, 1_796_000_000_000 + 2 * DAY_MS)
	analytics_note_session(&s, .Chat, .Codex, 1_796_000_000_000 + 2 * DAY_MS)
	testing.expect(t, !analytics_has_content(&s))
	testing.expect(t, !analytics_due(&s, 1_796_000_000_000 + 9 * DAY_MS, 0))
	// The choice survives a reload.
	r: Analytics_Store
	testing.expect(t, analytics_decode_store(transmute([]u8)analytics_encode_store(&s), &r))
	testing.expect(t, !r.share)
}

@(test)
test_analytics_env_and_build_gates :: proc(t: ^testing.T) {
	testing.expect(t, analytics_env_allows("", ""))
	testing.expect(t, !analytics_env_allows("1", ""))
	testing.expect(t, analytics_env_allows("0", ""))
	testing.expect(t, !analytics_env_allows("", "0"))
	testing.expect(t, !analytics_env_allows("", "off"))
	testing.expect(t, analytics_build_allows(true, ""))
	testing.expect(t, !analytics_build_allows(false, ""))
	testing.expect(t, analytics_build_allows(false, "1"))
}

@(test)
test_analytics_no_send_in_tests :: proc(t: ^testing.T) {
	// Every hook is a no-op under ODIN_TEST, so the global is only read here, never written.
	analytics_start("2.0.0", "1")
	testing.expect(t, !g_analytics.loaded && !g_analytics.live, "tests never read ~/.diri-odin or arm sending")
	analytics_record_session(.Chat, .Claude)
	analytics_tick(1e9)
	testing.expect(t, !g_analytics.in_flight)
	testing.expect(t, analytics_sharing_on(), "the switch shows the default when nothing is loaded")
}

// New chats get their id in the app before they are sent, so counting only sends without an id
// reported zero chats for everyone from 2.0.0 on.
@(test)
test_analytics_counts_each_new_chat_once :: proc(t: ^testing.T) {
	c: Daemon_Client
	daemon_client_init(&c, "", "", "")
	c.expected = true // the daemon is still starting: sends are held, then go out
	defer daemon_client_destroy(&c)
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])

	n0 := g_analytics_test_chats
	id := strings.clone(send_instant_begin(&c, 0, "claude-haiku-4-5", "hello", "", nil, .Default, false))
	defer delete(id)
	testing.expect_value(t, g_analytics_test_chats - n0, 1)
	testing.expect(t, send_instant_hold_followup(&c, id, "and this"))
	c.fd = i32(fds[1])
	send_instant_tick(&c) // the first prompt and the follow-up go out with the id
	testing.expect(t, send_instant_find(&c, id).phase == .Sent)
	send_instant_retry(&c, send_instant_find(&c, id))
	_ = daemon_client_send_prompt(&c, id, 0, "claude-haiku-4-5", "later", "")
	_ = daemon_client_tag_agent(&c, id, 0, "claude-haiku-4-5", "user", "look at this", "")
	testing.expect_value(t, g_analytics_test_chats - n0, 1)

	_ = daemon_client_tag_agent(&c, "", 0, "claude-haiku-4-5", "user", "a new chat", "")
	testing.expect_value(t, g_analytics_test_chats - n0, 2)
	_ = daemon_client_send_prompt(&c, "", 0, "claude-haiku-4-5", "a new chat", "")
	testing.expect_value(t, g_analytics_test_chats - n0, 3)
}

@(test)
test_analytics_cadence :: proc(t: ^testing.T) {
	s := test_store()
	t0 := i64(1_796_000_000_000)
	testing.expect(t, !analytics_due(&s, t0, 0), "nothing to send")
	analytics_note_launch(&s, t0)
	testing.expect(t, analytics_due(&s, t0, 0), "first batch goes out on the first launch")
	testing.expect(t, !analytics_due(&s, t0 + 60_000, t0), "no retry within the backoff")
	testing.expect(t, analytics_due(&s, t0 + ANALYTICS_RETRY_MS, t0), "retries after the backoff")

	sent := s
	analytics_note_session(&s, .Terminal, .Claude, t0 + 1000) // lands while in flight
	analytics_forget_sent(&s, &sent, t0 + 2000)
	testing.expect(t, .First_Launch not_in s.pending)
	testing.expect_value(t, s.day_count, 0)
	testing.expect_value(t, s.counts[.Terminal][.Claude], 1)
	testing.expect(t, .First_Session in s.pending, "milestone reached mid-flight is kept")
	testing.expect(t, !analytics_due(&s, t0 + DAY_MS - 1, 0), "at most one batch a day")
	testing.expect(t, analytics_due(&s, t0 + DAY_MS + 2000, 0))

	// A later day's launch is a return, recorded once.
	analytics_note_launch(&s, t0 + 3 * DAY_MS)
	analytics_note_launch(&s, t0 + 4 * DAY_MS)
	testing.expect(t, .Returned in s.pending)
	testing.expect_value(t, s.returned_days, 3)
	testing.expect_value(t, s.day_count, 2)

	// Round-trips through the file format.
	r: Analytics_Store
	testing.expect(t, analytics_decode_store(transmute([]u8)analytics_encode_store(&s), &r))
	testing.expect_value(t, r, s)
}

@(test)
test_analytics_session_records_capped :: proc(t: ^testing.T) {
	s := test_store()
	for _ in 0 ..< 250 do analytics_note_session(&s, .Chat, .Claude, 1_796_000_000_000)
	body := analytics_build_batch(&s, {}, 1_796_000_000_000, test_session_id, context.temp_allocator)
	testing.expect_value(t, strings.count(body, "\"session.spawn\""), ANALYTICS_MAX_SESSION_RECS)
	testing.expect(t, strings.contains(body, "\"session.chat.claude-code\":250"), "the counter stays exact")
}

// Marks: once each, only with sharing on, only plain names; a batch carries them as
// `mark.<name>` and forgetting the sent batch keeps what came after it.
@(test)
test_analytics_marks_once_each :: proc(t: ^testing.T) {
	s := test_store()
	t0 := i64(1_796_000_000_000)
	analytics_note_launch(&s, t0)
	testing.expect(t, analytics_note_mark(&s, "tip.tag_agent.shown", t0 + 1000))
	testing.expect(t, !analytics_note_mark(&s, "tip.tag_agent.shown", t0 + 2000), "once per install")
	testing.expect(t, !analytics_note_mark(&s, "tip.Tag Agent", t0), "plain names only")
	meta := Analytics_Meta{app_version = "2.0.0", build = "42", os_version = "15.4", arch = "aarch64"}
	body := analytics_build_batch(&s, meta, t0 + 5000, test_session_id, context.temp_allocator)
	testing.expect(t, strings.contains(body, `"k":"mark.tip.tag_agent.shown","s":"info","f":{"preexisting":false,"since_first_launch_s":1}}`), body)

	// Round trip, then the batch is accepted while a new mark arrives.
	r: Analytics_Store
	testing.expect(t, analytics_decode_store(transmute([]u8)analytics_encode_store(&s), &r))
	testing.expect_value(t, r.mark_count, 1)
	testing.expect(t, r.marks[0].pending && r.marks[0].t == t0 + 1000)
	sent := s
	analytics_note_mark(&s, "tip.tag_agent.clicked", t0 + 6000)
	analytics_forget_sent(&s, &sent, t0 + 7000)
	testing.expect(t, !s.marks[0].pending && s.marks[1].pending, "only what the batch carried is forgotten")
	testing.expect(t, !analytics_note_mark(&s, "tip.tag_agent.shown", t0 + 8000), "sent marks are not sent again")

	// Sharing off: nothing recorded, nothing waiting.
	analytics_set_share(&s, false)
	testing.expect(t, !analytics_has_content(&s))
	testing.expect(t, !analytics_note_mark(&s, "welcome.theme_picked", t0))
}

@(test)
test_analytics_name_never_sends_os_username :: proc(t: ^testing.T) {
	restore_env :: proc(key: string, prev: string, had: bool) {
		if had do _ = os.set_env(key, prev)
		else do _ = os.unset_env(key)
	}
	prev_name, had_name := os.lookup_env("DIRI_NAME", context.temp_allocator)
	prev_d1, had_d1 := os.lookup_env("DIRIJOR_APP_SUPPORT", context.temp_allocator)
	prev_home, had_home := os.lookup_env("HOME", context.temp_allocator)
	defer {
		restore_env("DIRI_NAME", prev_name, had_name)
		restore_env("DIRIJOR_APP_SUPPORT", prev_d1, had_d1)
		restore_env("HOME", prev_home, had_home)
	}

	root := fmt.tprintf("%s/aname-%d-%d", TEST_TMP, os.get_pid(), now_unix_ms())
	_ = os.make_directory_all(root)
	defer os.remove_all(root)
	_ = os.set_env("HOME", root)
	_ = os.unset_env("DIRIJOR_APP_SUPPORT")
	_ = os.unset_env("DIRI_NAME")

	// Fresh install with no opt-in: empty name, not cleared, and `"name"` omitted from batch.
	name, cleared := analytics_name()
	testing.expect_value(t, name, "")
	testing.expect(t, !cleared)

	s := test_store()
	t0 := i64(1_796_000_000_000)
	analytics_note_launch(&s, t0)
	meta := Analytics_Meta{
		app_version  = "2.0.0",
		build        = "42",
		os_version   = "15.4",
		arch         = "aarch64",
		name         = name,
		name_cleared = cleared,
	}
	body := analytics_build_batch(&s, meta, t0 + 1000, test_session_id, context.temp_allocator)
	testing.expect(t, !strings.contains(body, `"name"`), body)
	if pw := posix.getpwuid(posix.getuid()); pw != nil && pw.pw_name != nil {
		login := string(pw.pw_name)
		if len(login) > 0 do testing.expect(t, name != login, "analytics_name must not fall back to pw_name")
	}

	// Diri 1.0 default config (`"name": null`) also never falls back to OS login name.
	d1_dir := fmt.tprintf("%s/d1", root)
	_ = os.make_directory_all(fmt.tprintf("%s/telemetry", d1_dir))
	_ = os.set_env("DIRIJOR_APP_SUPPORT", d1_dir)
	_ = os.write_entire_file(fmt.tprintf("%s/telemetry/config.json", d1_dir), transmute([]u8)string(`{"upload":true,"name":null}`))
	name, cleared = analytics_name()
	testing.expect(t, name == "" && !cleared)

	// Explicit DIRI_NAME opt-in is sanitized and included in the batch header.
	_ = os.set_env("DIRI_NAME", "  alex\n ")
	name, cleared = analytics_name()
	testing.expect_value(t, name, "alex")
	testing.expect(t, !cleared)
	meta.name, meta.name_cleared = name, cleared
	named := analytics_build_batch(&s, meta, t0 + 1000, test_session_id, context.temp_allocator)
	testing.expect(t, strings.contains(named, `"name":"alex"`), named)

	// Whitespace-only DIRI_NAME falls back to an explicit Diri 1.0 name (or empty if unset).
	_ = os.set_env("DIRI_NAME", "   ")
	name, cleared = analytics_name()
	testing.expect(t, name == "" && !cleared)
	_ = os.write_entire_file(fmt.tprintf("%s/telemetry/config.json", d1_dir), transmute([]u8)string(`{"upload":true,"name":"friend"}`))
	name, cleared = analytics_name()
	testing.expect(t, name == "friend" && !cleared)

	// Explicitly cleared in Diri 1.0 (`"name": ""`) sends `"name": null`.
	_ = os.unset_env("DIRI_NAME")
	_ = os.write_entire_file(fmt.tprintf("%s/telemetry/config.json", d1_dir), transmute([]u8)string(`{"upload":true,"name":""}`))
	name, cleared = analytics_name()
	testing.expect(t, name == "" && cleared)
}
