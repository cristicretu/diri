package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

// ── Usage limits: pause, resume at the reset, or continue on another account ─
//
// A chat turn that runs into the agent's plan limit is not an error. The daemon reads the limit
// (and its reset time when the agent gives one) from the turn's own output:
// - Claude: `rate_limit_event` with status "rejected" (exact `resetsAt`), and the turn's result
//   "You've hit your limit · resets 3pm (Europe/Bucharest)" / legacy "...limit reached|<unix>".
// - Codex: the `error` / `turn.failed` event "You’ve hit your usage limit ... try again at 3:05 PM."
// - Gemini (agy): quota errors ("You have exhausted your daily quota", "Please retry in 45s", 429).
// It then pauses the session: the error line is cleared, the session reads
// "Usage limit · resumes at 15:00", and the daemon itself resumes the same conversation with
// "continue" one minute after the reset. The time lives in state.json, so it survives the app
// closing, a daemon restart or upgrade handoff, and sleep (a wake past the time resumes at once).
// With "Switch accounts when one runs out" on and another account of that agent free
// (accounts.odin), the session switches to it and continues right away instead.

LIMIT_RESUME_GRACE  :: i64(60)      // resume a minute after the reset
LIMIT_UNKNOWN_RETRY :: i64(15 * 60) // no reset given: look again after this
LIMIT_RESUME_PROMPT :: "continue"
LIMIT_NAME_CAP      :: 48

// Per session, persisted in state.json and sent to the apps.
Thread_Limit :: struct {
	resume_at:   i64,  // unix seconds the daemon resumes at; 0 = not paused
	reset_known: bool, // the agent said when the limit resets
	switching:   bool, // moving to another account: resumes at once, never shown as paused
	resumed_at:  i64,  // last time the daemon resumed it
	rotated_at:  i64,  // last time it continued on another account
	rotated_buf: [LIMIT_NAME_CAP]u8,
	rotated_len: int,
}

// What one turn saw (Daemon_Job.limit).
Job_Limit :: struct {
	hit:         bool,
	resets_at:   i64,
	known:       bool,
	account_buf: [LIMIT_NAME_CAP]u8, // the account the turn ran on ("" = the agent's own login)
	account_len: int,
	swaps:       int,  // Accounts_Store.swaps then: the same account can have moved between its folder and the shared one
	shared:      bool, // it was in the shared one
}

Limit_Hit :: struct {
	hit:       bool,
	resets_at: i64, // unix seconds; 0 when unknown
	known:     bool,
}

limit_paused :: proc(l: ^Thread_Limit) -> bool {
	return l.resume_at > 0 && !l.switching
}

limit_rotated_name :: proc(l: ^Thread_Limit) -> string {
	return string(l.rotated_buf[:l.rotated_len])
}

limit_job_account :: proc(j: ^Job_Limit) -> string {
	return string(j.account_buf[:j.account_len])
}

limit_job_set_account :: proc(j: ^Job_Limit, id: string, p := Agent_Provider.Claude) {
	j.account_len = copy(j.account_buf[:], id)
	a := accounts_find(&g_accounts, id)
	p := a != nil ? a.provider : p
	j.swaps, j.shared = g_accounts.swaps[p], len(id) == 0 || g_accounts.active[p] == id
}

// Its login is in another place since. Accounts that only changed beside it don't count.
limit_job_moved :: proc(j: ^Job_Limit, p: Agent_Provider) -> bool {
	return j.swaps != g_accounts.swaps[p] && (j.shared || g_accounts.active[p] == limit_job_account(j))
}

// ── Text detection ───────────────────────────────────────────────────────────

@(private = "file")
lim_lower :: proc(s: string) -> string {
	b := make([]u8, len(s), context.temp_allocator)
	for c, i in transmute([]u8)s do b[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
	return string(b)
}

// Does this message say a usage or quota limit was hit? `low` is the ASCII-lowercased text.
limit_text_is_limit :: proc(low: string) -> bool {
	strong := [?]string{
		"hit your limit", "hit your usage limit", "usage limit reached", "usage_limit_reached",
		"exhausted your daily quota", "exhausted your capacity", "resource_exhausted", "quota_exhausted",
		"reached your gemini quota", "quota exceeded", "exceeded your current quota", "rate_limit_error",
	}
	for p in strong do if strings.contains(low, p) do return true
	// "5-hour limit reached · resets 3pm", "Weekly limit reached, resets Nov 5": only with a reset,
	// so "Context limit reached" and friends never count.
	if strings.contains(low, "limit reached") && strings.contains(low, "reset") do return true
	if strings.contains(low, "429") && (strings.contains(low, "quota") || strings.contains(low, "rate limit") || strings.contains(low, "too many requests")) do return true
	return false
}

// Reads a limit and its reset from one message. `tz` overrides the local time zone ("" = this Mac's).
limit_text_detect :: proc(text: string, now: i64, tz := "") -> (h: Limit_Hit) {
	if len(text) == 0 do return
	low := lim_lower(text)
	if !limit_text_is_limit(low) do return
	h.hit = true
	if at, ok := limit_parse_reset(text, low, now, tz); ok {
		h.resets_at = at
		h.known = true
	}
	return
}

// Messages a provider stream line carries that may report a limit, and whether the line is only
// that report (so it is not shown as reply text or as an error).
@(private = "file")
lim_line_texts :: proc(provider: Agent_Provider, obj: json.Object, out: ^[dynamic]string) -> (report_only: bool) {
	typ := json_obj_str(obj, "type", "")
	#partial switch provider { // ACP agents report limits through their own updates
	case .Claude:
		switch typ {
		case "result":
			if json_obj_bool(obj, "is_error", false) {
				append(out, json_obj_str(obj, "result", ""))
				return true
			}
		case "assistant":
			// The limit notice arrives as a synthetic assistant message.
			synthetic := json_obj_str(obj, "error", "") == "rate_limit"
			if mv, ok := obj["message"]; ok {
				if mo, is_o := mv.(json.Object); is_o {
					if json_obj_str(mo, "model", "") == "<synthetic>" do synthetic = true
					if synthetic {
						if cv, has_c := mo["content"]; has_c {
							if arr, is_a := cv.(json.Array); is_a {
								for item in arr {
									if io, is_io := item.(json.Object); is_io do append(out, json_obj_str(io, "text", ""))
								}
							}
						}
					}
				}
			}
			return synthetic
		}
	case .Codex:
		switch typ {
		case "error", "turn.failed":
			if m := json_obj_str(obj, "message", ""); len(m) > 0 do append(out, m)
			if ev, ok := obj["error"]; ok {
				if eo, is_o := ev.(json.Object); is_o do append(out, json_obj_str(eo, "message", ""))
			}
			return true
		}
	case .Gemini:
		switch json_obj_str(obj, "event", "") {
		case "error":
			append(out, json_obj_str(obj, "message", ""))
			return true
		case "result":
			if rv, ok := obj["result"]; ok {
				if ro, is_o := rv.(json.Object); is_o {
					st := json_obj_str(ro, "status", "")
					if st != "" && st != "SUCCESS" {
						append(out, json_obj_str(ro, "error", ""))
						append(out, st)
						return true
					}
				}
			}
		}
		switch typ {
		case "error":
			append(out, json_obj_str(obj, "message", ""))
			return true
		case "result":
			if json_obj_str(obj, "status", "") == "error" {
				if ev, ok := obj["error"]; ok {
					#partial switch e in ev {
					case json.String: append(out, e)
					case json.Object: append(out, json_obj_str(e, "message", ""))
					}
				}
				return true
			}
		}
	case .Grok:
		switch typ {
		case "error":
			if m := json_obj_str(obj, "message", ""); len(m) > 0 do append(out, m)
			if ev, ok := obj["error"]; ok {
				if eo, is_o := ev.(json.Object); is_o do append(out, json_obj_str(eo, "message", ""))
			}
			return true
		case "result":
			if json_obj_bool(obj, "is_error", false) || json_obj_str(obj, "subtype", "") == "error" {
				if m := json_obj_str(obj, "error", json_obj_str(obj, "result", "")); len(m) > 0 do append(out, m)
				return true
			}
		}
	}
	return false
}

// One line of a chat turn's output. `swallow` = the line only reported the limit.
limit_scan_line :: proc(provider: Agent_Provider, line: string, now: i64, tz := "") -> (h: Limit_Hit, swallow: bool) {
	if !strings.contains(line, "limit") && !strings.contains(line, "quota") && !strings.contains(line, "429") && !strings.contains(line, "EXHAUSTED") {
		return
	}
	t := strings.trim_space(line)
	if !strings.has_prefix(t, "{") {
		return limit_text_detect(t, now, tz), false // stderr / plain text
	}
	val, err := json.parse(transmute([]u8)t, allocator = context.temp_allocator)
	if err != .None do return
	obj, is_o := val.(json.Object)
	if !is_o do return
	if provider == .Claude && json_obj_str(obj, "type", "") == "rate_limit_event" {
		iv, ok := obj["rate_limit_info"]
		if !ok do return
		info, is_io := iv.(json.Object)
		if !is_io || json_obj_str(info, "status", "") != "rejected" do return
		overage := json_obj_bool(info, "isUsingOverage", false) || json_obj_bool(info, "overageInUse", false)
		ov := json_obj_str(info, "overageStatus", "")
		if overage || ov == "allowed" || ov == "allowed_warning" do return
		h.hit = true
		if r := json_obj_i64(info, "resetsAt", 0); r > 0 {
			h.resets_at = r
			h.known = true
		}
		return h, false // also feeds the limits display
	}
	texts := make([dynamic]string, 0, 4, context.temp_allocator)
	report_only := lim_line_texts(provider, obj, &texts)
	for s in texts {
		x := limit_text_detect(s, now, tz)
		if x.hit {
			limit_hit_merge(&h, x)
		}
	}
	return h, h.hit && report_only
}

limit_hit_merge :: proc(dst: ^Limit_Hit, src: Limit_Hit) {
	if !src.hit do return
	dst.hit = true
	if src.known && (!dst.known || src.resets_at > dst.resets_at) {
		dst.resets_at = src.resets_at
		dst.known = true
	}
}

// ── Reset time parsing ───────────────────────────────────────────────────────

@(private = "file")
lim_is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}
@(private = "file")
lim_is_alpha :: proc(c: u8) -> bool {return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')}

// "UTC", "GMT", "UTC+02:00", "GMT-5", "UTC+0530" at the start of `z`: the offset east of UTC in
// seconds. Anything else after the letters (a longer word, a malformed offset) is not a zone.
@(private = "file")
lim_utc_zone :: proc(z: string) -> (off: i64, ok: bool) {
	if !strings.has_prefix(z, "UTC") && !strings.has_prefix(z, "GMT") do return
	r := z[3:]
	if len(r) == 0 || (r[0] != '+' && r[0] != '-') {
		if len(r) > 0 && (lim_is_alpha(r[0]) || lim_is_digit(r[0])) do return
		return 0, true
	}
	sign := r[0] == '-' ? i64(-1) : 1
	i := 1
	hh, mm := 0, 0
	nd := 0
	for i < len(r) && lim_is_digit(r[i]) && nd < 4 {i += 1; nd += 1}
	if i < len(r) && lim_is_digit(r[i]) do return // more digits than an offset has
	digits := r[1:i]
	switch len(digits) {
	case 1, 2: hh = lim_atoi(digits)
	case 4: hh, mm = lim_atoi(digits[:2]), lim_atoi(digits[2:])
	case: return
	}
	if len(digits) <= 2 && i < len(r) && r[i] == ':' {
		if i + 3 > len(r) || !lim_is_digit(r[i + 1]) || !lim_is_digit(r[i + 2]) do return
		if i + 3 < len(r) && lim_is_digit(r[i + 3]) do return
		mm = lim_atoi(r[i + 1:i + 3])
		i += 3
	}
	if i < len(r) && lim_is_alpha(r[i]) do return
	if hh > 14 || mm > 59 do return
	return sign * i64(hh * 3600 + mm * 60), true
}

@(private = "file")
lim_atoi :: proc(s: string) -> int {
	n := 0
	for c in transmute([]u8)s do n = n * 10 + int(c - '0')
	return n
}

@(private = "file")
lim_skip_space :: proc(s: string, p: int) -> int {
	i := p
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == ',') do i += 1
	return i
}

@(private = "file")
lim_read_int :: proc(s: string, p: int, max_digits := 10) -> (v: int, end: int, ok: bool) {
	i := p
	for i < len(s) && lim_is_digit(s[i]) && i - p < max_digits {
		v = v * 10 + int(s[i] - '0')
		i += 1
	}
	return v, i, i > p
}

// "2 days 3 hours 5 minutes", "1h2m3s", "45.2s", "34 minutes": seconds, rounded up.
limit_parse_duration :: proc(low: string) -> (secs: i64, ok: bool) {
	p := 0
	total: f64 = 0
	any := false
	for {
		p = lim_skip_space(low, p)
		if strings.has_prefix(low[p:], "and ") do p = lim_skip_space(low, p + 4)
		if p >= len(low) || !lim_is_digit(low[p]) do break
		q := p
		for q < len(low) && (lim_is_digit(low[q]) || low[q] == '.') do q += 1
		n, nok := strconv.parse_f64(low[p:q])
		if !nok do break
		r := q
		for r < len(low) && low[r] == ' ' do r += 1
		u := r
		for u < len(low) && lim_is_alpha(low[u]) do u += 1
		unit := low[r:u]
		mult: f64 = 0
		switch unit {
		case "ms":                                          mult = 0.001
		case "s", "sec", "secs", "second", "seconds":       mult = 1
		case "m", "min", "mins", "minute", "minutes":       mult = 60
		case "h", "hr", "hrs", "hour", "hours":             mult = 3600
		case "d", "day", "days":                            mult = 86400
		case:
			// "1h2m3s": units glued together
			if len(unit) > 0 {
				switch unit[0] {
				case 'h': mult = 3600; u = r + 1
				case 'm': mult = 60; u = r + 1
				case 's': mult = 1; u = r + 1
				case 'd': mult = 86400; u = r + 1
				}
			}
		}
		if mult == 0 do break
		total += n * mult
		any = true
		p = u
	}
	if !any || total <= 0 do return 0, false
	s := i64(total)
	if f64(s) < total do s += 1
	return s, true
}

MONTH_NAMES :: [12]string{"jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"}

@(private = "file")
lim_month_at :: proc(low: string, p: int) -> (month: int, end: int) {
	names := MONTH_NAMES
	for m, i in names {
		if !strings.has_prefix(low[p:], m) do continue
		e := p + 3
		for e < len(low) && lim_is_alpha(low[e]) do e += 1 // "december"
		if e > p + 3 && e - p > 9 do continue
		return i + 1, e
	}
	return 0, p
}

Lim_Clock :: struct {
	year, month, day: int, // 0 = not given
	hour, minute:     int,
	tz:               string, // IANA name, "" = local
	fixed_off:        i64,
	has_fixed:        bool,
}

// "3pm", "3:30 pm", "15:00", "Dec 9, 3pm", "Dec 9th, 2026 3:05 PM", "Nov 5 at 2am", each optionally
// followed by "(Europe/London)" or a zone abbreviation.
limit_parse_clock :: proc(orig, low: string, start: int) -> (c: Lim_Clock, ok: bool) {
	p := lim_skip_space(low, start)
	if strings.has_prefix(low[p:], "at ") do p = lim_skip_space(low, p + 3)
	have_date := false
	if m, e := lim_month_at(low, p); m > 0 {
		q := lim_skip_space(low, e)
		if strings.has_prefix(low[q:], ".") do q = lim_skip_space(low, q + 1)
		d, de, dok := lim_read_int(low, q, 2)
		if !dok || d < 1 || d > 31 do return
		for suf in ([4]string{"st", "nd", "rd", "th"}) {
			if strings.has_prefix(low[de:], suf) {de += 2; break}
		}
		c.month, c.day = m, d
		have_date = true
		p = lim_skip_space(low, de)
		if y, ye, yok := lim_read_int(low, p, 4); yok && ye - p == 4 && (ye >= len(low) || !lim_is_digit(low[ye])) && (ye >= len(low) || low[ye] != ':') {
			c.year = y
			p = lim_skip_space(low, ye)
		}
		if strings.has_prefix(low[p:], "at ") do p = lim_skip_space(low, p + 3)
	}
	h, he, hok := lim_read_int(low, p, 2)
	if !hok {
		if !have_date do return
		// Date only ("resets Nov 5"): midnight.
		p2 := lim_clock_zone(orig, low, p, &c)
		_ = p2
		return c, true
	}
	mi := 0
	q := he
	has_min := false
	if q < len(low) && low[q] == ':' {
		m2, me, mok := lim_read_int(low, q + 1, 2)
		if !mok do return
		mi = m2
		q = me
		has_min = true
	}
	r := q
	for r < len(low) && low[r] == ' ' do r += 1
	ampm := 0
	if strings.has_prefix(low[r:], "am") || strings.has_prefix(low[r:], "a.m") {ampm = 1}
	if strings.has_prefix(low[r:], "pm") || strings.has_prefix(low[r:], "p.m") {ampm = 2}
	if ampm != 0 {
		if h < 1 || h > 12 do return
		if ampm == 1 && h == 12 do h = 0
		if ampm == 2 && h != 12 do h += 12
		r += 2
		if r < len(low) && low[r] == '.' do r += 1
		if r < len(low) && low[r] == 'm' do r += 1
		if r < len(low) && low[r] == '.' do r += 1
	} else {
		if !has_min do return // a bare number is not a time
		r = q
	}
	if h > 23 || mi > 59 do return
	c.hour, c.minute = h, mi
	_ = lim_clock_zone(orig, low, r, &c)
	return c, true
}

// Zone after the time: "(Europe/Bucharest)", "UTC", "PST". Returns the end.
@(private = "file")
lim_clock_zone :: proc(orig, low: string, p: int, c: ^Lim_Clock) -> int {
	q := p
	for q < len(low) && low[q] == ' ' do q += 1
	if q < len(low) && low[q] == '(' {
		e := strings.index_byte(low[q:], ')')
		if e > 1 {
			name := orig[q + 1:q + e]
			if strings.contains(name, "/") {
				c.tz = name
				return q + e + 1
			}
			if off, ok := lim_zone_abbrev(low[q + 1:q + e]); ok {
				c.fixed_off, c.has_fixed = off, true
				return q + e + 1
			}
		}
		return q
	}
	e := q
	for e < len(low) && lim_is_alpha(low[e]) do e += 1
	if e > q {
		if off, ok := lim_zone_abbrev(low[q:e]); ok {
			c.fixed_off, c.has_fixed = off, true
			return e
		}
	}
	return q
}

@(private = "file")
lim_zone_abbrev :: proc(z: string) -> (off: i64, ok: bool) {
	switch z {
	case "utc", "gmt", "z": return 0, true
	case "pst":             return -8 * 3600, true
	case "pdt":             return -7 * 3600, true
	case "mst":             return -7 * 3600, true
	case "mdt":             return -6 * 3600, true
	case "cst":             return -6 * 3600, true
	case "cdt":             return -5 * 3600, true
	case "est":             return -5 * 3600, true
	case "edt":             return -4 * 3600, true
	case "cet":             return 1 * 3600, true
	case "cest":            return 2 * 3600, true
	case "eet":             return 2 * 3600, true
	case "eest":            return 3 * 3600, true
	case "bst":             return 1 * 3600, true
	case "jst":             return 9 * 3600, true
	}
	return 0, false
}

// Zones loaded once per process; a handful at most.
@(private = "file")
Lim_Zone :: struct {
	name: string,
	reg:  ^datetime.TZ_Region,
}
@(private = "file")
g_lim_zones: [dynamic]Lim_Zone

// Test seam: the zone "local" means ("" = this Mac's).
g_limit_local_zone: string

@(private = "file")
lim_zone :: proc(name: string) -> ^datetime.TZ_Region {
	key := len(name) > 0 ? name : (len(g_limit_local_zone) > 0 ? g_limit_local_zone : "local")
	for z in g_lim_zones do if z.name == key do return z.reg
	reg, ok := timezone.region_load(key, runtime.heap_allocator())
	if !ok do reg = nil
	context.allocator = runtime.heap_allocator()
	append(&g_lim_zones, Lim_Zone{strings.clone(key), reg})
	return reg
}

// UTC offset (seconds) of a zone at `unix`.
limit_zone_offset :: proc(name: string, unix: i64) -> i64 {
	reg := lim_zone(name)
	if reg == nil do return 0
	utc, ok1 := time.time_to_datetime(time.unix(unix, 0))
	if !ok1 do return 0
	loc, ok2 := timezone.datetime_to_tz(utc, reg)
	if !ok2 do return 0
	wall, ok3 := time.components_to_time(loc.year, loc.month, loc.day, loc.hour, loc.minute, loc.second)
	if !ok3 do return 0
	return time.to_unix_seconds(wall) - unix
}

@(private = "file")
lim_civil_to_unix :: proc(y, mo, d, h, mi: int) -> (i64, bool) {
	t, ok := time.components_to_time(y, mo, d, h, mi, 0)
	if !ok do return 0, false
	return time.to_unix_seconds(t), true
}

// Wall-clock fields in `c`'s zone → unix, choosing the next occurrence after `now` when the
// message left out the date (or the year).
limit_clock_to_unix :: proc(c: Lim_Clock, now: i64, tz_default: string) -> (i64, bool) {
	zone := len(c.tz) > 0 ? c.tz : tz_default
	off_at :: proc(c: Lim_Clock, zone: string, u: i64) -> i64 {
		if c.has_fixed do return c.fixed_off
		return limit_zone_offset(zone, u)
	}
	// Today's date in that zone.
	ln := now + off_at(c, zone, now)
	ty, tm, td := time.date(time.unix(ln, 0))
	y, mo, d := c.year, c.month, c.day
	if mo == 0 {
		y, mo, d = ty, int(tm), td
	} else if y == 0 {
		y = ty
	}
	to_unix :: proc(c: Lim_Clock, zone: string, y, mo, d: int) -> (i64, bool) {
		wall, ok := lim_civil_to_unix(y, mo, d, c.hour, c.minute)
		if !ok do return 0, false
		u := wall - off_at(c, zone, wall)
		if o2 := off_at(c, zone, u); wall - o2 != u do u = wall - o2 // across a DST change
		return u, true
	}
	u, ok := to_unix(c, zone, y, mo, d)
	if !ok do return 0, false
	if c.month == 0 {
		// Time only: the next one ("resets 3pm" read at 4pm means tomorrow).
		if u <= now - 120 do u += 86400
	} else if c.year == 0 && u < now - 86400 {
		u2, ok2 := to_unix(c, zone, y + 1, mo, d)
		if ok2 do u = u2
	}
	return u, true
}

// Reset time from a limit message. `low` is `text` ASCII-lowercased (same byte offsets).
limit_parse_reset :: proc(text, low: string, now: i64, tz := "") -> (i64, bool) {
	// Legacy Claude: "Claude AI usage limit reached|1765206000"
	if i := strings.last_index_byte(text, '|'); i >= 0 {
		if v, e, ok := lim_read_int(text, i + 1, 12); ok && e - i - 1 >= 9 && v > 1_000_000_000 do return i64(v), true
	}
	// Relative: "try again in 2 days 3 hours", "Please retry in 45.2s", "resets in 3h".
	for key in ([?]string{"try again in ", "retry in ", "retry after ", "resets in ", "reset in ", "reset after ", "resets after "}) {
		if i := strings.index(low, key); i >= 0 {
			if secs, ok := limit_parse_duration(low[i + len(key):]); ok do return now + secs, true
		}
	}
	if i := strings.index(low, "\"retrydelay\""); i >= 0 {
		rest := low[i + len("\"retrydelay\""):]
		q := strings.index_byte(rest, '"')
		if q >= 0 {
			if secs, ok := limit_parse_duration(rest[q + 1:]); ok do return now + secs, true
		}
	}
	if i := strings.index(low, "quotaresettimestamp"); i >= 0 {
		if at, ok := gemini_reset_at_from(text[i:], now); ok do return at, true
	}
	if i := strings.index(low, "quotaresetdelay"); i >= 0 {
		if at, ok := gemini_reset_at_from(text[i:], now); ok do return at, true
	}
	// Absolute: "resets 3pm (Europe/Bucharest)", "try again at Dec 9th, 2026 3:05 PM", or RFC3339 "resets at 2026-12-27T21:00:00Z".
	for key in ([?]string{"try again at ", "resets at ", "reset at ", "resets ", "reset: ", "available again at "}) {
		i := strings.index(low, key)
		if i < 0 do continue
		rest := strings.trim_space(text[i + len(key):])
		if len(rest) >= 19 && rest[4] == '-' && rest[7] == '-' && (rest[10] == 'T' || rest[10] == 't') {
			end := 19
			for end < len(rest) && rest[end] != ' ' && rest[end] != ',' && rest[end] != ')' && rest[end] != '"' {
				if rest[end] == '.' && (end + 1 >= len(rest) || !lim_is_digit(rest[end + 1])) do break
				end += 1
			}
			// A time already past is a stale message: resuming "now" would only hit the limit again.
			if u, uok := usage_parse_rfc3339_unix(rest[:end]); uok && u > now do return u, true
		}
		// Codex after repeated 429s: "Try again at 2027-01-01 02:14:40 UTC." Only with the zone
		// written out; a bare "2027-01-01 02:14:40" could be anyone's local time.
		if len(rest) >= 23 && rest[4] == '-' && rest[7] == '-' && rest[10] == ' ' && rest[13] == ':' && rest[16] == ':' {
			if off, zok := lim_utc_zone(strings.trim_left_space(rest[19:])); zok {
				if u, uok := usage_parse_rfc3339_unix(rest[:19]); uok && u - off > now do return u - off, true
			}
		}
		if c, ok := limit_parse_clock(text, low, i + len(key)); ok {
			if u, uok := limit_clock_to_unix(c, now, tz); uok do return u, true
		}
	}
	return 0, false
}

// ── Display ──────────────────────────────────────────────────────────────────

// "15:00" today, "Wed 15:00" within a week, "Dec 9, 15:00" later; the Mac's own zone.
limit_format_time :: proc(buf: []u8, at, now: i64) -> string {
	if at <= 0 do return ""
	lr := at + limit_zone_offset("", at)
	ln := now + limit_zone_offset("", now)
	day_r := lr / 86400 - (lr < 0 ? 1 : 0)
	day_n := ln / 86400 - (ln < 0 ? 1 : 0)
	sod := lr - day_r * 86400
	hr, mn := int(sod / 3600), int((sod % 3600) / 60)
	if day_r <= day_n do return fmt.bprintf(buf, "%02d:%02d", hr, mn)
	if day_r - day_n < 7 {
		wd := [7]string{"Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"} // 1970-01-01 was a Thursday
		return fmt.bprintf(buf, "%s %02d:%02d", wd[((day_r % 7) + 7) % 7], hr, mn)
	}
	_, m, d := time.date(time.unix(lr, 0))
	months := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	return fmt.bprintf(buf, "%s %d, %02d:%02d", months[int(m) - 1], d, hr, mn)
}

// ── State JSON (state.json, the state event and `done`) ──────────────────────

limit_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread) {
	l := &t.limit
	if t.auto.network && t.auto.at > 0 do fmt.sbprintf(sb, ",\"network_at\":%d,\"network_n\":%d", t.auto.at, t.auto.n) // auto_resume.odin
	if l.resume_at > 0 {
		fmt.sbprintf(sb, ",\"limit_at\":%d", l.resume_at)
		if l.reset_known do strings.write_string(sb, ",\"limit_known\":true")
		if l.switching do strings.write_string(sb, ",\"limit_switch\":true")
	}
	if l.resumed_at > 0 do fmt.sbprintf(sb, ",\"limit_resumed\":%d", l.resumed_at)
	if l.rotated_at > 0 {
		fmt.sbprintf(sb, ",\"limit_rotated\":%d,\"limit_to\":", l.rotated_at)
		json_write_str(sb, limit_rotated_name(l))
	}
}

limit_parse_thread_json :: proc(obj: json.Object, t: ^Store_Thread) {
	l := &t.limit
	l.resume_at = json_obj_i64(obj, "limit_at", 0)
	if at := json_obj_i64(obj, "network_at", 0); at > 0 do t.auto = {at = at, n = json_obj_int(obj, "network_n", 0), network = true}
	l.reset_known = json_obj_bool(obj, "limit_known", false)
	l.switching = json_obj_bool(obj, "limit_switch", false)
	l.resumed_at = json_obj_i64(obj, "limit_resumed", 0)
	l.rotated_at = json_obj_i64(obj, "limit_rotated", 0)
	l.rotated_len = copy(l.rotated_buf[:], json_obj_str(obj, "limit_to", ""))
}

// ── Daemon ───────────────────────────────────────────────────────────────────

g_limit_next_due: i64 // earliest resume_at among paused sessions; 0 = none

limit_recompute_due :: proc(d: ^Daemon) {
	g_limit_next_due = 0
	for &th in d.state.threads {
		if th.limit.resume_at > 0 && (g_limit_next_due == 0 || th.limit.resume_at < g_limit_next_due) {
			g_limit_next_due = th.limit.resume_at
		}
	}
}

// Every turn line, before it is parsed. True when the line only reported the limit.
limit_daemon_on_line :: proc(d: ^Daemon, job: ^Daemon_Job, line: string) -> bool {
	h, swallow := limit_scan_line(job.provider, line, diri_now_unix())
	if !h.hit do return false
	x := Limit_Hit{hit = job.limit.hit, resets_at = job.limit.resets_at, known = job.limit.known}
	limit_hit_merge(&x, h)
	job.limit.hit, job.limit.resets_at, job.limit.known = x.hit, x.resets_at, x.known
	return swallow
}

// When the turn ends, before state is saved and broadcast. A limit clears the error and pauses
// the session, or moves it to the next free account.
limit_daemon_on_finish :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job) {
	if job.stopped_by_user do return
	now := diri_now_unix()
	if !job.limit.hit && (job.exit_code != 0 || len(th.last_error) > 0) {
		x := limit_text_detect(string(job.err_buf[:]), now)
		limit_hit_merge(&x, limit_text_detect(th.last_error, now))
		if x.hit do job.limit.hit, job.limit.resets_at, job.limit.known = true, x.resets_at, x.known
	}
	if !job.limit.hit do return
	delete(th.last_error)
	th.last_error = ""
	reset := job.limit.known ? job.limit.resets_at : 0
	l := &th.limit
	l.switching = false
	l.reset_known = job.limit.known && reset > 0
	l.resume_at = l.reset_known ? max(reset + LIMIT_RESUME_GRACE, now) : now + LIMIT_UNKNOWN_RETRY
	if job.provider == .Gemini {
		daemon_broadcast_rate_limit_line(d, "gemini", fmt.tprintf(`{{"limited":true,"resets_at":%d}}`, reset), limit_job_account(&job.limit))
	}
	space := daemon_thread_space(d, th)
	if name, ok := accounts_daemon_on_limit(d, job.provider, limit_job_account(&job.limit), reset, now, space); ok {
		l.switching = true
		l.resume_at = now
		l.rotated_at = now
		l.rotated_len = copy(l.rotated_buf[:], name)
		lim_say_switch(d, th, job, space, name, now)
	} else if at := space_account_next_reset(&g_accounts, job.provider, space, now); at > 0 {
		l.resume_at = min(l.resume_at, max(at + LIMIT_RESUME_GRACE, now)) // both are out: the first one back
	}
	limit_recompute_due(d)
}

// The reply that was cut off says where the rest of it runs.
@(private = "file")
lim_say_switch :: proc(d: ^Daemon, th: ^Store_Thread, job: ^Daemon_Job, space, name: string, now: i64) {
	if job.msg_idx < 0 || job.msg_idx >= len(th.messages) do return
	from := ""
	if a := accounts_find(&g_accounts, limit_job_account(&job.limit)); a != nil do from = a.name
	label := account_switch_label(from, name, accounts_for_space(&g_accounts, job.provider, space, now).until, now)
	meta := Step_Meta{kind = .Other, status = .Done}
	if msg_step_append(&th.messages[job.msg_idx], label, meta) do daemon_broadcast_step(d, th.id, job.msg_idx, label, meta)
}

// Paused sessions whose time has come (or that switched accounts) continue. Cheap: one compare
// until the earliest one is due. A wake from sleep past the time resumes at once.
limit_daemon_tick :: proc(d: ^Daemon) {
	if g_limit_next_due == 0 do return
	now := diri_now_unix()
	if now < g_limit_next_due do return
	ids := make([dynamic]string, 0, 4, context.temp_allocator)
	for &th in d.state.threads {
		if th.limit.resume_at > 0 && th.limit.resume_at <= now do append(&ids, strings.clone(th.id, context.temp_allocator))
	}
	for id in ids {
		if ti := store_find_thread(&d.state, id); ti >= 0 do limit_daemon_resume(d, ti, now)
	}
	limit_recompute_due(d)
}

// The pause ends without a turn: Stop, or the resume can't run here. Its parent stops waiting.
limit_daemon_let_go :: proc(d: ^Daemon, tidx: int) {
	th := &d.state.threads[tidx]
	if th.limit.resume_at <= 0 do return
	limit_daemon_tell_parent(d, tidx)
	limit_on_launch(th)
	limit_recompute_due(d)
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// What the paused session had written goes to the chat that tagged it.
limit_daemon_tell_parent :: proc(d: ^Daemon, tidx: int) {
	th := &d.state.threads[tidx]
	if len(th.parent_id) == 0 do return
	txt, worked := group_child_text(th)
	_ = group_settle_child_turn(&d.state, th.id, txt, worked, "")
}

// Back from ⌘⇧T, history or search: the resume is timed again. One whose time passed while the
// session was closed is dropped: reopening an old chat must not set its agent to work.
limit_daemon_reopened :: proc(d: ^Daemon, tid: string) {
	ti := store_find_thread(&d.state, tid)
	if ti < 0 do return
	th := &d.state.threads[ti]
	if th.limit.resume_at <= 0 do return
	if th.limit.resume_at <= diri_now_unix() do limit_on_launch(th)
	limit_recompute_due(d)
}

limit_daemon_resume :: proc(d: ^Daemon, tidx: int, now: i64) {
	th := &d.state.threads[tidx]
	limit_on_launch(th)
	spec := chat_spec(th) // chat_effort.odin
	if live_choose(d, th, spec, "", false) == .Queue || th.archived || th.closed_bg || len(th.host) > 0 {
		if daemon_find_job(d, th.id) < 0 do limit_daemon_tell_parent(d, tidx)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return
	}
	th.limit.resumed_at = now
	_ = daemon_submit(d, tidx, spec, LIMIT_RESUME_PROMPT, "", nil, by = strings.clone(th.turn_by, context.temp_allocator))
}

// A new turn (sent, queued or resumed) ends the pause.
limit_on_launch :: proc(th: ^Store_Thread) {
	th.limit.resume_at = 0
	th.limit.switching = false
}

// Switching accounts by hand: paused sessions of that agent continue now.
// Those in a space with an account of its own aren't on that one.
limit_daemon_resume_provider :: proc(d: ^Daemon, provider: Agent_Provider) {
	lim_resume_where(d, provider, "")
}

// A space got another account, or another backup: its paused sessions continue now if it has room.
limit_daemon_resume_space :: proc(d: ^Daemon, provider: Agent_Provider, space: string) {
	now := diri_now_unix()
	r := accounts_for_space(&g_accounts, provider, space, now)
	if r.use == nil || !r.use.has_login || r.use.limited_until > now do return
	lim_resume_where(d, provider, space)
}

@(private = "file")
lim_resume_where :: proc(d: ^Daemon, provider: Agent_Provider, space: string) {
	now := diri_now_unix()
	any := false
	for &th in d.state.threads {
		if th.limit.resume_at <= 0 do continue
		if p, ok := limit_thread_provider(&th); ok && p == provider {
			if len(th.host) > 0 && len(accounts_host_get(&g_accounts, th.host, provider)) > 0 do continue
			at := daemon_thread_space(d, &th, even_if_unassigned = len(space) > 0)
			if len(space) > 0 ? at != space : space_account_find(&g_accounts, provider, at) != nil do continue
			th.limit.resume_at = now
			th.limit.switching = true
			any = true
		}
	}
	if any do limit_recompute_due(d)
}

limit_thread_provider :: proc(th: ^Store_Thread) -> (Agent_Provider, bool) {
	if len(th.model_id) == 0 do return .Claude, false
	return model_spec_by_id(th.model_id).provider, true
}

limit_daemon_boot :: proc(d: ^Daemon) {
	limit_recompute_due(d)
}

// ── App: session banner, sidebar row, notifications ──────────────────────────

Limit_Str :: enum u8 {
	Paused_At,      // "Usage limit · resumes at %s"
	Paused_Retry,   // "Usage limit · trying again at %s"
	Resumed,        // notification body
	Continued_On,   // "Continued on %s"
	Paused_Body,    // notification body, "Usage limit · resumes at %s"
	Switch_To,      // "Switch to %s"
	Tip_Row,        // row tooltip
}

LIMIT_STRINGS := [Locale][Limit_Str]string{
	.EN = {
		.Paused_At    = "Usage limit · resumes at %s",
		.Paused_Retry = "Usage limit · trying again at %s",
		.Resumed      = "Resumed after the usage limit",
		.Continued_On = "Continued on %s",
		.Paused_Body  = "Usage limit · resumes at %s",
		.Switch_To    = "Switch to %s",
		.Tip_Row      = "Paused for the usage limit",
	},
	.ES = {
		.Paused_At    = "Límite de uso · se reanuda a las %s",
		.Paused_Retry = "Límite de uso · se reintenta a las %s",
		.Resumed      = "Reanudada tras el límite de uso",
		.Continued_On = "Continúa en %s",
		.Paused_Body  = "Límite de uso · se reanuda a las %s",
		.Switch_To    = "Cambiar a %s",
		.Tip_Row      = "En pausa por el límite de uso",
	},
	.ZH = {
		.Paused_At    = "已达用量上限 · %s 继续",
		.Paused_Retry = "已达用量上限 · %s 重试",
		.Resumed      = "用量上限后已继续",
		.Continued_On = "已切换到 %s 继续",
		.Paused_Body  = "已达用量上限 · %s 继续",
		.Switch_To    = "切换到 %s",
		.Tip_Row      = "因用量上限暂停",
	},
	.JA = {
		.Paused_At    = "利用上限 · %s に再開",
		.Paused_Retry = "利用上限 · %s に再試行",
		.Resumed      = "利用上限の解除後に再開しました",
		.Continued_On = "%s に切り替えて続行しました",
		.Paused_Body  = "利用上限 · %s に再開",
		.Switch_To    = "%s に切り替え",
		.Tip_Row      = "利用上限のため一時停止中",
	},
	.KO = {
		.Paused_At    = "사용량 한도 · %s에 재개",
		.Paused_Retry = "사용량 한도 · %s에 다시 시도",
		.Resumed      = "사용량 한도 해제 후 재개됨",
		.Continued_On = "%s에서 계속 진행함",
		.Paused_Body  = "사용량 한도 · %s에 재개",
		.Switch_To    = "%s 계정으로 전환",
		.Tip_Row      = "사용량 한도로 일시 중지됨",
	},
}

ltr :: proc(loc: Locale, id: Limit_Str) -> string {
	return LIMIT_STRINGS[loc][id]
}

limit_paused_line :: proc(loc: Locale, l: ^Thread_Limit, now: i64) -> string {
	buf := make([]u8, 32, context.temp_allocator)
	at := limit_format_time(buf, l.resume_at, now)
	return fmt.tprintf(ltr(loc, l.reset_known ? .Paused_At : .Paused_Retry), at)
}

LIMIT_BANNER_H :: CHAT_NOTICE_H

// Height the notice takes under the last reply (0 when not paused).
limit_banner_h :: proc(live: ^Store_Thread) -> f32 {
	if live == nil || !limit_paused(&live.limit) do return 0
	return LIMIT_BANNER_H + 10.0
}

g_limit_switch_r: Rect
g_limit_switch_id: [64]u8
g_limit_switch_len: int
g_limit_switch_space: int // the space whose account it is about, -1 = everyone's
g_limit_switch_agent: Agent_Provider

// "Usage limit · resumes at 15:00", with one action when another account of that agent is free.
limit_draw_banner :: proc(dl: ^Draw_List, app: ^App_State, live: ^Store_Thread, x, y, w: f32, vp: Rect, th: ^Theme, mx, my: f32, blocked: bool, focused := true) -> f32 {
	if focused do g_limit_switch_r = {} // a split's other chats leave the focused one's button alone
	if live == nil || !limit_paused(&live.limit) do return 0
	r := Rect{x, y, w, LIMIT_BANNER_H}
	chat_notice_page(dl, x, y, w, LIMIT_BANNER_H, th)
	text_w := w
	if p, ok := limit_thread_provider(live); ok {
		if acc := accounts_view_next_free(p, chat_space(app, live), live.host); acc != nil {
			label := fmt.tprintf(ltr(app.locale, .Switch_To), acc.name)
			bw := min(chat_notice_btn_w(label), w * 0.5)
			br := Rect{x + chat_notice_right(w) - bw, y + CHAT_NOTICE_EDGE, bw, CHAT_NOTICE_BTN_H}
			chat_notice_btn(dl, br, label, false, th, !blocked && rect_contains(br, mx, my) && rect_contains(vp, mx, my))
			text_w = br.x - x - CHAT_NOTICE_TEXT_GAP
			if focused {
				g_limit_switch_r = rect_intersect(br, vp)
				g_limit_switch_len = copy(g_limit_switch_id[:], acc.id)
				g_limit_switch_space, g_limit_switch_agent = chat_space(app, live), p
			}
		}
	}
	draw_text_ellipsized(dl, limit_paused_line(app.locale, &live.limit, diri_now_unix()), x, r, max(20, text_w), chat_notice_pt(app.size_tier), th.text, .Regular)
	return LIMIT_BANNER_H + 10.0
}

limit_banner_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if g_limit_switch_r.w <= 0 || !rect_contains(g_limit_switch_r, x, y) do return false
	to := string(g_limit_switch_id[:g_limit_switch_len])
	if c := space_account_view(g_limit_switch_agent, g_limit_switch_space); g_limit_switch_space >= 0 && c.space >= 0 {
		// For this limit only: Edit space is where it becomes what always happens.
		accounts_client_space_set(&app.client, space_id_str(c.space), g_limit_switch_agent, c.own.id, to, max(c.own.limited_until, diri_now_unix() + 60))
	} else {
		accounts_client_use(&app.client, to)
	}
	g_limit_switch_r = {}
	return true
}

// Sidebar row: the resume time in the age column, after a clock (like a snoozed row's wake time).
// Returns the width it took, 0 when the row is not paused.
limit_draw_row_slot :: proc(dl: ^Draw_List, app: ^App_State, a: ^Agent_Thread, r: Rect, th: ^Theme, sm: Size_Metrics, hov: bool, mx, my: f32) -> f32 {
	if a.limit_resume_at <= 0 do return 0
	buf: [32]u8
	lbl := limit_format_time(buf[:], a.limit_resume_at, diri_now_unix())
	pt := sm.cap_pt - 0.5
	lw := measure_text(lbl, pt, .Regular)
	right := r.x + r.w - 12
	col := th.text_secondary
	col[3] *= 0.9
	draw_text_centered_y(dl, lbl, right - lw, r, pt, col, .Regular)
	draw_ui_icon(dl, .Clock, right - lw - 10, r.y + r.h * 0.5, 11.0, col)
	ir := Rect{right - lw - 18, r.y, lw + 18, r.h}
	tip_hov(hov && rect_contains(ir, mx, my), ir, ltr(app.locale, .Tip_Row), "", 9100)
	return lw + 30
}

// A run that ended on a limit (paused, or moving to another account), or to wait for another agent's
// reply (group_wait.odin): it goes on by itself, so no "Finished" alert.
limit_agent_quiet :: proc(app: ^App_State, i: int) -> bool {
	if app.agents[i].limit_resume_at > 0 do return true
	if dt := app_store_thread_for_agent(app, i); dt != nil && (dt.limit.switching || len(dt.waits_on) > 0) do return true
	return false
}

// Value for Agent_Thread.limit_resume_at during the daemon sync.
limit_row_resume_at :: proc(dt: ^Store_Thread) -> i64 {
	if !limit_paused(&dt.limit) do return 0
	return dt.limit.resume_at
}

// Notifications: once when a session pauses, once when it resumes (or continues on another
// account). No sound: a limit is not a failure.
Limit_Alert_Slot :: struct {
	id_buf:  [ALERT_ID_CAP]u8,
	id_len:  int,
	paused:  bool,
	resumed: i64,
	rotated: i64,
}

g_limit_alerts: struct {
	slots: [MAX_AGENTS]Limit_Alert_Slot,
	count: int,
	ver:   u64,
}

Limit_Alert_Event :: enum u8 {
	None,
	Paused,
	Resumed,
	Rotated,
}

// Pure transition: what to say for one session between two observations. First sighting is silent.
limit_alert_transition :: proc(prev: Limit_Alert_Slot, seen: bool, paused: bool, resumed_at, rotated_at: i64) -> Limit_Alert_Event {
	if !seen do return .None
	if paused && !prev.paused do return .Paused
	if rotated_at > prev.rotated && rotated_at > 0 do return .Rotated
	if resumed_at > prev.resumed && resumed_at > 0 do return .Resumed
	return .None
}

// Once per frame from alerts_tick; only walks the roster when the client state changed.
limit_alerts_tick :: proc(app: ^App_State, br: ^Notify_Bridge, quiet: bool) {
	st := &g_limit_alerts
	if st.ver == app.client.dirty_version do return
	st.ver = app.client.dirty_version
	next: [MAX_AGENTS]Limit_Alert_Slot
	n := 0
	now := diri_now_unix()
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if row_kind(a) != .Chat || n >= MAX_AGENTS do continue
		dt := app_store_thread_for_agent(app, i)
		if dt == nil do continue
		id := agent_id(a)
		if len(id) == 0 || len(id) > ALERT_ID_CAP do continue
		cur := Limit_Alert_Slot{paused = limit_paused(&dt.limit), resumed = dt.limit.resumed_at, rotated = dt.limit.rotated_at}
		cur.id_len = copy(cur.id_buf[:], id)
		prev: Limit_Alert_Slot
		seen := false
		for k in 0 ..< st.count {
			if string(st.slots[k].id_buf[:st.slots[k].id_len]) == id {
				prev = st.slots[k]
				seen = true
				break
			}
		}
		ev := limit_alert_transition(prev, seen, cur.paused, cur.resumed, cur.rotated)
		if ev != .None && app.alerts_on && !a.archived {
			d := notify_decide(Notify_View{
				quiet      = quiet,
				master     = app.alerts_on,
				bg_only    = app.notify.bg_only,
				app_active = br.app_active(),
				window_key = br.window_key(),
				visible    = is_agent_visible(app, i),
				auth       = br.auth(),
			}, .Finished)
			if d.request_auth do br.request_auth()
			if d.post {
				body := ""
				switch ev {
				case .None:
				case .Paused:  body = limit_paused_line(app.locale, &dt.limit, now)
				case .Resumed: body = ltr(app.locale, .Resumed)
				case .Rotated: body = fmt.tprintf(ltr(app.locale, .Continued_On), limit_rotated_name(&dt.limit))
				}
				br.post(alert_ident(id), id, agent_title(a, app.locale), body)
			}
		}
		next[n] = cur
		n += 1
	}
	for k in 0 ..< n do st.slots[k] = next[k]
	st.count = n
}
