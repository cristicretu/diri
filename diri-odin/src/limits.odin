package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

// ── Real rate limits and context usage ──────────────────────────────────────
// Every number here comes from the agent CLIs themselves; nothing is estimated.
// - Claude rate limits: `get_usage` control request answered by `claude -p --input-format stream-json`,
//   plus `rate_limit_event` frames in the turn stream.
// - Codex rate limits: `codex app-server` `account/rateLimits/read`, falling back to the latest
//   `token_count` event recorded in ~/.codex/sessions.
// - Gemini / Antigravity rate limits: `agy usage --json` (read to EOF, no token-file gate since
//   agy can authenticate via OS keychain or ADC without writing a file under ~/.gemini).
// - Context: Claude `assistant.message.usage` + `result.modelUsage[*].contextWindow`;
//   Codex `token_count.info.last_token_usage.total_tokens` / `model_context_window`.
// A window whose reset time has passed is stale and is not shown.

LIMIT_MAX_WINDOWS :: 6

Limit_Window :: struct {
	key_buf:   [40]u8,
	key_len:   int,
	label_buf: [40]u8,
	label_len: int,
	used_pct:  f64, // 0..100; < 0 means the CLI reported no percentage (only a limited status)
	resets_at: i64, // unix seconds; 0 = unknown
	limited:   bool,
}

Provider_Limits :: struct {
	windows:    [LIMIT_MAX_WINDOWS]Limit_Window,
	count:      int,
	checked_at: i64,
	asked_at:   i64, // the last check of an account began
}

Limits_State :: struct {
	of_account:      [ACC_ROWS_MAX]Account_Limits, // each account's (limits_of)
	claude:          Provider_Limits, // the agents' own logins, no accounts set up
	codex:           Provider_Limits,
	gemini:          Provider_Limits,
	grok:            Provider_Limits,
	fetches:         int, // checks still running (limits_request_refresh)
	last_fetch_unix: i64,
	version:         u64,
}

Account_Limits :: struct {
	id:     [64]u8,
	id_len: int,
	pl:     Provider_Limits,
}

g_limits: Limits_State

// `p`'s windows for one account, "" = the agent's own login. `add`: make room for one not seen before;
// else nil when there is none.
limits_of :: proc(p: Agent_Provider, id: string, add := false) -> ^Provider_Limits {
	id := id
	if len(id) == 0 {
		#partial switch p {
		case .Claude: return &g_limits.claude
		case .Codex:  return &g_limits.codex
		case .Gemini: return &g_limits.gemini
		case .Grok:   return &g_limits.grok
		}
		return nil
	}
	if a := accounts_find(&g_accounts_view.store, id); a != nil && len(a.twin) > 0 do id = a.twin
	for &a in g_limits.of_account {
		if a.id_len > 0 && string(a.id[:a.id_len]) == id do return &a.pl
		if a.id_len > 0 || !add do continue
		a.id_len = copy(a.id[:], id)
		return &a.pl
	}
	return nil
}

// The account the open space's chats with `p` use (nil = no accounts set up), and its windows.
limits_open :: proc(p: Agent_Provider) -> (pl: ^Provider_Limits, a: ^Account) {
	@(static) none: Provider_Limits
	a = space_account_view(p, g_spaces.cur).use
	pl = limits_of(p, a != nil ? a.id : "")
	if pl == nil {
		none = {}
		pl = &none
	}
	return
}

limit_window_key :: proc(w: ^Limit_Window) -> string {return string(w.key_buf[:w.key_len])}
limit_window_label :: proc(w: ^Limit_Window) -> string {return string(w.label_buf[:w.label_len])}

limits_find_or_add :: proc(pl: ^Provider_Limits, key: string) -> ^Limit_Window {
	for i in 0 ..< pl.count {
		if limit_window_key(&pl.windows[i]) == key do return &pl.windows[i]
	}
	if pl.count >= LIMIT_MAX_WINDOWS do return nil
	w := &pl.windows[pl.count]
	w^ = {}
	w.key_len = copy(w.key_buf[:], key)
	w.used_pct = -1
	pl.count += 1
	return w
}

limits_set_window :: proc(pl: ^Provider_Limits, key, label: string, used_pct: f64, resets_at: i64, limited: bool) {
	w := limits_find_or_add(pl, key)
	if w == nil do return
	w.label_len = copy(w.label_buf[:], label)
	w.used_pct = used_pct >= 0 ? clamp(used_pct, 0, 100) : -1
	if resets_at > 0 do w.resets_at = resets_at
	w.limited = limited || (used_pct >= 100)
}

// Window visible at `now`: a passed reset means the reading is stale (unknown), so hide it.
limit_window_live :: proc(w: ^Limit_Window, now: i64) -> bool {
	if w.resets_at > 0 && w.resets_at <= now do return false
	return w.used_pct >= 0 || w.limited
}

limits_live_count :: proc(pl: ^Provider_Limits, now: i64) -> int {
	n := 0
	for i in 0 ..< pl.count do if limit_window_live(&pl.windows[i], now) do n += 1
	return n
}

@(private = "file")
lim_num :: proc(obj: json.Object, key: string) -> (f64, bool) {
	v, ok := obj[key]
	if !ok do return 0, false
	#partial switch n in v {
	case json.Float:   return f64(n), true
	case json.Integer: return f64(n), true
	}
	return 0, false
}

@(private = "file")
lim_obj :: proc(obj: json.Object, key: string) -> (json.Object, bool) {
	v, ok := obj[key]
	if !ok do return nil, false
	o, is_o := v.(json.Object)
	return o, is_o
}

@(private = "file")
lim_num2 :: proc(obj: json.Object, a, b: string) -> (f64, bool) {
	if v, ok := lim_num(obj, a); ok do return v, true
	return lim_num(obj, b)
}

@(private = "file")
lim_str2 :: proc(obj: json.Object, a, b: string) -> string {
	if s := json_obj_str(obj, a, ""); len(s) > 0 do return s
	return json_obj_str(obj, b, "")
}

// ── Claude ───────────────────────────────────────────────────────────────────

claude_limit_label :: proc(key: string) -> string {
	switch key {
	case "five_hour":        return "5-hour"
	case "seven_day":        return "Weekly"
	case "seven_day_opus":   return "Weekly · Opus"
	case "seven_day_sonnet": return "Weekly · Sonnet"
	}
	return ""
}

// `get_usage` control response body (`response.response`). Percentages are 0-100.
limits_apply_claude_get_usage :: proc(pl: ^Provider_Limits, resp: json.Object, now: i64) -> bool {
	if !json_obj_bool(resp, "rate_limits_available", false) {
		pl^ = {checked_at = now}
		return true
	}
	rl, ok := lim_obj(resp, "rate_limits")
	if !ok do return false
	next := Provider_Limits{checked_at = now}
	for key in ([4]string{"five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"}) {
		wo, has := lim_obj(rl, key)
		if !has do continue
		used, has_u := lim_num2(wo, "utilization_precise", "utilization")
		if !has_u do continue
		reset, _ := usage_parse_rfc3339_unix(json_obj_str(wo, "resets_at", ""))
		limits_set_window(&next, key, claude_limit_label(key), used, reset, false)
	}
	// Model-scoped weekly allowances ("Weekly · Fable") are listed in `limits`.
	if lv, has_l := rl["limits"]; has_l {
		if arr, is_a := lv.(json.Array); is_a {
			for item in arr {
				lo, is_o := item.(json.Object)
				if !is_o || json_obj_str(lo, "kind", "") != "weekly_scoped" do continue
				name := ""
				if so, has_s := lim_obj(lo, "scope"); has_s {
					if mo, has_m := lim_obj(so, "model"); has_m do name = json_obj_str(mo, "display_name", "")
				}
				used, has_u := lim_num2(lo, "percent_precise", "percent")
				if len(name) == 0 || !has_u do continue
				reset, _ := usage_parse_rfc3339_unix(json_obj_str(lo, "resets_at", ""))
				limits_set_window(&next, fmt.tprintf("scoped:%s", name), fmt.tprintf("Weekly · %s", name), used, reset, false)
			}
		}
	}
	pl^ = next
	return true
}

// Scans `claude -p --input-format stream-json` output for the `get_usage` control response.
limits_parse_claude_usage_output :: proc(out: string, request_id: string, pl: ^Provider_Limits, now: i64) -> bool {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if !strings.contains(line, "control_response") || !strings.contains(line, request_id) do continue
		val, err := json.parse(transmute([]u8)line)
		if err != .None do continue
		defer json.destroy_value(val)
		root, is_o := val.(json.Object)
		if !is_o do continue
		r1, ok1 := lim_obj(root, "response")
		if !ok1 || json_obj_str(r1, "request_id", "") != request_id do continue
		if json_obj_str(r1, "subtype", "") != "success" do return false
		r2, ok2 := lim_obj(r1, "response")
		if !ok2 do return false
		return limits_apply_claude_get_usage(pl, r2, now)
	}
	return false
}

// `rate_limit_event.rate_limit_info` from the turn stream. Utilization here is 0-1.
limits_apply_claude_rate_limit_info :: proc(pl: ^Provider_Limits, info: json.Object, now: i64) {
	if uw, has := lim_obj(info, "unifiedWindows"); has {
		for key, v in uw {
			label := claude_limit_label(key)
			wo, is_o := v.(json.Object)
			if len(label) == 0 || !is_o do continue
			u, has_u := lim_num(wo, "utilization")
			reset := i64(0)
			if r, has_r := lim_num(wo, "resetsAt"); has_r do reset = i64(r)
			rejected := json_obj_str(wo, "status", "") == "rejected"
			if !has_u && !rejected do continue
			limits_set_window(pl, key, label, has_u ? u * 100 : -1, reset, rejected)
		}
	}
	typ := json_obj_str(info, "rateLimitType", "")
	label := claude_limit_label(typ)
	if len(label) > 0 {
		status := json_obj_str(info, "status", "")
		overage := json_obj_bool(info, "isUsingOverage", false) || json_obj_bool(info, "overageInUse", false)
		ov_status := json_obj_str(info, "overageStatus", "")
		overage ||= ov_status == "allowed" || ov_status == "allowed_warning"
		rejected := status == "rejected" && !overage
		reset := i64(0)
		if r, has_r := lim_num(info, "resetsAt"); has_r do reset = i64(r)
		u, has_u := lim_num(info, "utilization")
		has_existing := false
		prev_used: f64 = -1
		for i in 0 ..< pl.count {
			if limit_window_key(&pl.windows[i]) == typ {
				has_existing = true
				prev_used = pl.windows[i].used_pct
			}
		}
		// Nothing measurable for a window never seen: leave it unknown.
		if has_u || rejected || has_existing {
			limits_set_window(pl, typ, label, has_u ? u * 100 : prev_used, reset, rejected)
		}
	}
	pl.checked_at = now
}

// Applies a raw Claude `rate_limit_event` line. Returns true when it was one.
limits_apply_claude_rate_limit_line :: proc(pl: ^Provider_Limits, line: string, now: i64) -> bool {
	if !strings.contains(line, "rate_limit_event") do return false
	val, err := json.parse(transmute([]u8)line)
	if err != .None do return false
	defer json.destroy_value(val)
	root, is_o := val.(json.Object)
	if !is_o || json_obj_str(root, "type", "") != "rate_limit_event" do return false
	info, ok := lim_obj(root, "rate_limit_info")
	if !ok do return false
	limits_apply_claude_rate_limit_info(pl, info, now)
	return true
}

// ── Codex ────────────────────────────────────────────────────────────────────

codex_window_label :: proc(mins: i64, buf: []u8) -> string {
	switch {
	case mins <= 0:                 return ""
	case mins == 300:               return "5-hour"
	case mins >= 30 * 24 * 60:      return "Monthly"
	case mins >= 7 * 24 * 60:       return "Weekly"
	case mins % 60 == 0:            return fmt.bprintf(buf, "%d-hour", mins / 60)
	}
	return fmt.bprintf(buf, "%d-min", mins)
}

// Codex rate-limit snapshot: app-server camelCase (`usedPercent`) or session JSONL snake_case.
limits_apply_codex_snapshot :: proc(pl: ^Provider_Limits, snap: json.Object, now: i64) -> bool {
	lid := lim_str2(snap, "limitId", "limit_id")
	if len(lid) > 0 && lid != "codex" do return false
	reached := lim_str2(snap, "rateLimitReachedType", "rate_limit_reached_type")
	next := Provider_Limits{checked_at = now}
	for pos in ([2]string{"primary", "secondary"}) {
		wo, has := lim_obj(snap, pos)
		if !has do continue
		used, has_u := lim_num2(wo, "usedPercent", "used_percent")
		if !has_u do continue
		mins_f, has_m := lim_num2(wo, "windowDurationMins", "window_minutes")
		// Without a stated duration the window length is unknown; do not guess a label.
		if !has_m do continue
		reset_f, _ := lim_num2(wo, "resetsAt", "resets_at")
		lbuf: [24]u8
		label := codex_window_label(i64(mins_f), lbuf[:])
		if len(label) == 0 do continue
		limits_set_window(&next, pos, label, used, i64(reset_f), false)
	}
	if len(reached) > 0 {
		// The CLI names which allowance stopped work but not always its window; mark full windows.
		for i in 0 ..< next.count do if next.windows[i].used_pct >= 100 do next.windows[i].limited = true
	}
	pl^ = next
	return true
}

// Scans `codex app-server` output for the `account/rateLimits/read` answer (JSON-RPC id 2).
limits_parse_codex_appserver_output :: proc(out: string, pl: ^Provider_Limits, now: i64) -> bool {
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, `{"id":2,`) do continue
		val, err := json.parse(transmute([]u8)line)
		if err != .None do continue
		defer json.destroy_value(val)
		root, is_o := val.(json.Object)
		if !is_o do continue
		res, ok := lim_obj(root, "result")
		if !ok do return false
		if by, has_by := lim_obj(res, "rateLimitsByLimitId"); has_by {
			if cx, has_cx := lim_obj(by, "codex"); has_cx do return limits_apply_codex_snapshot(pl, cx, now)
		}
		if snap, has_s := lim_obj(res, "rateLimits"); has_s do return limits_apply_codex_snapshot(pl, snap, now)
		return false
	}
	return false
}

Codex_Token_Count :: struct {
	has_ctx:    bool,
	ctx_used:   i64,
	ctx_window: i64,
	has_limits: bool,
}

// One `~/.codex/sessions` rollout line. Applies `rate_limits` into `pl` when present.
limits_parse_codex_token_count_line :: proc(line: string, pl: ^Provider_Limits, now: i64) -> (tc: Codex_Token_Count, ok: bool) {
	if !strings.contains(line, `"token_count"`) do return tc, false
	val, err := json.parse(transmute([]u8)line)
	if err != .None do return tc, false
	defer json.destroy_value(val)
	root, is_o := val.(json.Object)
	if !is_o do return tc, false
	payload, has_p := lim_obj(root, "payload")
	if !has_p || json_obj_str(payload, "type", "") != "token_count" do return tc, false
	if info, has_i := lim_obj(payload, "info"); has_i {
		if last, has_l := lim_obj(info, "last_token_usage"); has_l {
			if tot, has_t := lim_num(last, "total_tokens"); has_t {
				tc.has_ctx = true
				tc.ctx_used = i64(tot)
				if w, has_w := lim_num(info, "model_context_window"); has_w && w > 0 do tc.ctx_window = i64(w)
			}
		}
	}
	if rl, has_rl := lim_obj(payload, "rate_limits"); has_rl && pl != nil {
		tc.has_limits = limits_apply_codex_snapshot(pl, rl, now)
	}
	return tc, true
}

// Last context reading and last rate-limit snapshot in a rollout file's tail.
limits_scan_codex_rollout_tail :: proc(content: string, pl: ^Provider_Limits, now: i64) -> (ctx: Codex_Token_Count) {
	got_ctx, got_limits := false, false
	rest := content
	// Walk lines backwards: only the newest readings matter.
	end := len(rest)
	for end > 0 && !(got_ctx && got_limits) {
		start := strings.last_index_byte(rest[:end], '\n') + 1
		line := rest[start:end]
		end = max(0, start - 1)
		if !strings.contains(line, `"token_count"`) do continue
		tmp: Provider_Limits
		tc, ok := limits_parse_codex_token_count_line(line, &tmp, now)
		if !ok do continue
		if !got_ctx && tc.has_ctx {
			ctx.has_ctx = true
			ctx.ctx_used = tc.ctx_used
			ctx.ctx_window = tc.ctx_window
			got_ctx = true
		}
		if !got_limits && tc.has_limits {
			if pl != nil do pl^ = tmp
			ctx.has_limits = true
			got_limits = true
		}
		if start == 0 do break
	}
	return ctx
}

codex_home_dir :: proc(allocator := context.temp_allocator) -> string {
	if ch, ok := os.lookup_env("CODEX_HOME", allocator); ok && len(ch) > 0 do return ch
	home := os.get_env("HOME", allocator)
	return fmt.aprintf("%s/.codex", home, allocator = allocator)
}

lim_read_tail :: proc(path: string, max_bytes: i64, allocator := context.temp_allocator) -> string {
	f, err := os.open(path)
	if err != nil do return ""
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size <= 0 do return ""
	off := max(0, size - max_bytes)
	n := int(size - off)
	buf := make([]u8, n, allocator)
	got, rerr := os.read_at(f, buf, off)
	if rerr != nil && got <= 0 do return ""
	s := string(buf[:got])
	if off > 0 {
		// Drop the partial first line.
		if nl := strings.index_byte(s, '\n'); nl >= 0 do s = s[nl + 1:]
	}
	return s
}

// Rollout files live in sessions/YYYY/MM/DD/. Lists the most recent `days` day-dirs, newest first.
@(private = "file")
lim_codex_recent_day_dirs :: proc(days: int, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, days, allocator)
	now := diri_now_unix()
	now += limits_utc_offset(now) // Codex names day dirs by local date.
	for d in 0 ..< days {
		t := time.unix(now - i64(d) * 86400, 0)
		y, m, dd := time.date(t)
		append(&out, fmt.aprintf("%s/sessions/%04d/%02d/%02d", codex_home_dir(allocator), y, int(m), dd, allocator = allocator))
	}
	return out[:]
}

// Path of the rollout file for a Codex thread id (rollout-<ts>-<id>.jsonl), searched in recent days.
codex_find_rollout_for_thread :: proc(thread_id: string, allocator := context.temp_allocator) -> string {
	if len(thread_id) < 8 do return ""
	suffix := fmt.tprintf("%s.jsonl", thread_id)
	for dir in lim_codex_recent_day_dirs(31) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil do continue
		for e in entries {
			if strings.has_suffix(e.name, suffix) do return strings.clone(e.fullpath, allocator)
		}
	}
	return ""
}

// Newest rollout file overall (fallback rate-limit source when the app-server is unavailable).
codex_find_newest_rollout :: proc(allocator := context.temp_allocator) -> string {
	for dir in lim_codex_recent_day_dirs(14) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil || len(entries) == 0 do continue
		best := -1
		best_t: time.Time
		for e, i in entries {
			if !strings.has_suffix(e.name, ".jsonl") do continue
			if best < 0 || time.diff(best_t, e.modification_time) > 0 {
				best = i
				best_t = e.modification_time
			}
		}
		if best >= 0 do return strings.clone(entries[best].fullpath, allocator)
	}
	return ""
}

codex_rollout_tail :: proc(path: string, allocator := context.temp_allocator) -> string {
	return lim_read_tail(path, 512 * 1024, allocator)
}

// ── Local time formatting ────────────────────────────────────────────────────

@(private = "file")
g_lim_tz: ^datetime.TZ_Region
@(private = "file")
g_lim_tz_tried: bool

// Local UTC offset at `unix` (DST-aware via the system zoneinfo); 0 if unavailable.
limits_utc_offset :: proc(unix: i64) -> i64 {
	if !g_lim_tz_tried {
		g_lim_tz_tried = true
		reg, ok := timezone.region_load("local", runtime.heap_allocator())
		if ok do g_lim_tz = reg
	}
	if g_lim_tz == nil do return 0
	utc, ok1 := time.time_to_datetime(time.unix(unix, 0))
	if !ok1 do return 0
	loc, ok2 := timezone.datetime_to_tz(utc, g_lim_tz)
	if !ok2 do return 0
	// Read the local wall-clock fields back as if they were UTC; the difference is the offset.
	wall, ok3 := time.components_to_time(loc.year, loc.month, loc.day, loc.hour, loc.minute, loc.second)
	if !ok3 do return 0
	return time.to_unix_seconds(wall) - unix
}

// "3:40 PM" today, "Wed 9:59 AM" within a week, otherwise "Dec 9".
limits_format_reset_with_offset :: proc(buf: []u8, reset, now, reset_off, now_off: i64) -> string {
	if reset <= 0 do return ""
	lr := reset + reset_off
	ln := now + now_off
	day_r := lr / 86400 - (lr < 0 ? 1 : 0)
	day_n := ln / 86400 - (ln < 0 ? 1 : 0)
	sod := lr - day_r * 86400
	hr := int(sod / 3600)
	mn := int((sod % 3600) / 60)
	h12 := hr % 12
	if h12 == 0 do h12 = 12
	ampm := hr < 12 ? "AM" : "PM"
	if day_r == day_n do return fmt.bprintf(buf, "%d:%02d %s", h12, mn, ampm)
	if day_r > day_n && day_r - day_n < 7 {
		// 1970-01-01 was a Thursday.
		wd := [7]string{"Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"}
		return fmt.bprintf(buf, "%s %d:%02d %s", wd[((day_r % 7) + 7) % 7], h12, mn, ampm)
	}
	t := time.unix(lr, 0)
	_, m, d := time.date(t)
	months := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
	return fmt.bprintf(buf, "%s %d", months[int(m) - 1], d)
}

limits_format_reset :: proc(buf: []u8, reset, now: i64) -> string {
	return limits_format_reset_with_offset(buf, reset, now, limits_utc_offset(reset), limits_utc_offset(now))
}

// Right-hand text of a window row: "33% · resets Wed 9:59 AM" / "Limited · resets 3:40 PM".
limits_window_detail :: proc(buf: []u8, w: ^Limit_Window, now: i64) -> string {
	rbuf: [32]u8
	rs := limits_format_reset(rbuf[:], w.resets_at, now)
	if w.limited {
		if len(rs) > 0 do return fmt.bprintf(buf, "Limited · resets %s", rs)
		return fmt.bprintf(buf, "Limited")
	}
	if len(rs) > 0 do return fmt.bprintf(buf, "%d%% · resets %s", int(w.used_pct + 0.5), rs)
	return fmt.bprintf(buf, "%d%%", int(w.used_pct + 0.5))
}

// Compact countdown until `reset` relative to `now`: "45m", "2h 14m", "3d 4h" ("" if unknown/past).
limits_format_countdown :: proc(buf: []u8, reset, now: i64) -> string {
	if reset <= 0 || reset <= now do return ""
	rem := reset - now
	if rem < 60 do return fmt.bprintf(buf, "<1m")
	mins := (rem + 30) / 60
	if mins < 60 do return fmt.bprintf(buf, "%dm", mins)
	hrs := mins / 60
	rm := mins % 60
	if hrs < 24 {
		if rm == 0 do return fmt.bprintf(buf, "%dh", hrs)
		return fmt.bprintf(buf, "%dh %dm", hrs, rm)
	}
	days := hrs / 24
	rh := hrs % 24
	if rh == 0 do return fmt.bprintf(buf, "%dd", days)
	return fmt.bprintf(buf, "%dd %dh", days, rh)
}

// Compact readout for the Settings > Usage limits strip: "38% · 2h 14m" / "Limited · 45m".
limits_window_countdown_detail :: proc(buf: []u8, w: ^Limit_Window, now: i64) -> string {
	cbuf: [24]u8
	cd := limits_format_countdown(cbuf[:], w.resets_at, now)
	if w.limited {
		if len(cd) > 0 do return fmt.bprintf(buf, "Limited · %s", cd)
		return fmt.bprintf(buf, "Limited")
	}
	if len(cd) > 0 do return fmt.bprintf(buf, "%d%% · %s", int(w.used_pct + 0.5), cd)
	return fmt.bprintf(buf, "%d%%", int(w.used_pct + 0.5))
}

// ── Antigravity / Gemini (`agy usage --json`) ───────────────────────────────

@(private = "file")
agy_trim_models_suffix :: proc(name: string) -> string {
	t := strings.trim_space(name)
	low := strings.to_lower(t, context.temp_allocator)
	if low == "gemini models" do return "Gemini"
	if low == "claude and gpt models" do return "Claude and GPT"
	if strings.has_suffix(low, " models") && len(t) > 7 {
		return strings.trim_space(t[:len(t) - 7])
	}
	return t
}

@(private = "file")
agy_window_order :: proc(key: string) -> int {
	switch key {
	case "gemini-5h":     return 0
	case "gemini-weekly": return 1
	case "3p-5h":         return 2
	case "3p-weekly":     return 3
	}
	if strings.has_prefix(key, "gemini-") do return 10
	if strings.has_prefix(key, "3p-") do return 20
	return 30
}

// Parses `agy usage --json` output into `pl` (mirrors t3code antigravityUsageLimits.ts).
// `managed_admin` is true when Google reports an enterprise/managed account with admin-only quota.
limits_parse_antigravity_usage_output :: proc(out: string, pl: ^Provider_Limits, now: i64) -> (ok: bool, managed_admin: bool) {
	trimmed := strings.trim_space(out)
	if len(trimmed) == 0 do return false, false

	// Find the JSON object payload (handles any leading CLI log lines before `{`).
	json_str := trimmed
	if !strings.has_prefix(json_str, "{") {
		if i := strings.index_byte(json_str, '{'); i >= 0 {
			json_str = json_str[i:]
		} else {
			return false, false
		}
	}

	val, err := json.parse(transmute([]u8)json_str, allocator = context.temp_allocator)
	if err != .None do return false, false
	root, is_o := val.(json.Object)
	if !is_o || json_obj_str(root, "status", "") != "SUCCESS" do return false, false
	cmd, has_cmd := lim_obj(root, "command")
	if !has_cmd || json_obj_str(cmd, "name", "") != "usage" do return false, false
	data, has_data := lim_obj(cmd, "data")
	if !has_data do return false, false
	groups, has_g := data["groups"].(json.Array)
	if !has_g do return false, false

	all_empty := true
	admin_hint := false
	for gv in groups {
		go, is_go := gv.(json.Object)
		if !is_go do continue
		if barr, has_b := go["buckets"].(json.Array); has_b && len(barr) > 0 {
			all_empty = false
		}
		if desc := json_obj_str(go, "description", ""); len(desc) > 0 {
			if strings.contains(strings.to_lower(desc, context.temp_allocator), "contact your administrator for usage details") {
				admin_hint = true
			}
		}
	}
	if all_empty && admin_hint {
		pl^ = {checked_at = now}
		return true, true
	}

	Parsed_Win :: struct {
		key:      string,
		label:    string,
		used_pct: f64,
		resets:   i64,
		limited:  bool,
		order:    int,
	}
	wins := make([dynamic]Parsed_Win, 0, LIMIT_MAX_WINDOWS, context.temp_allocator)

	for gv in groups {
		go, is_go := gv.(json.Object)
		if !is_go do continue
		gname := agy_trim_models_suffix(json_obj_str(go, "name", ""))
		barr, has_b := go["buckets"].(json.Array)
		if !has_b do continue
		for bv in barr {
			bo, is_bo := bv.(json.Object)
			if !is_bo do continue
			bid := strings.trim_space(json_obj_str(bo, "id", ""))
			if len(bid) == 0 do continue
			frac, has_f := lim_num(bo, "remaining_fraction")
			if !has_f || frac != frac do continue
			frac = clamp(frac, 0.0, 1.0)
			used_pct := clamp((1.0 - frac) * 100.0, 0.0, 100.0)

			win_kind := strings.trim_space(json_obj_str(bo, "window", ""))
			win_lbl := ""
			switch win_kind {
			case "5h":     win_lbl = "5-hour"
			case "weekly": win_lbl = "Weekly"
			}
			family := gname
			if len(family) == 0 {
				if strings.has_prefix(bid, "gemini-") do family = "Gemini"
				else if strings.has_prefix(bid, "3p-") do family = "Claude and GPT"
				else do family = "Antigravity"
			}
			label := ""
			if len(win_lbl) > 0 && strings.equal_fold(family, "gemini") {
				label = win_lbl
			} else if len(win_lbl) > 0 {
				short_fam := strings.equal_fold(family, "claude and gpt") ? "Claude & GPT" : family
				short_win := win_kind == "5h" ? "5h" : (win_kind == "weekly" ? "7d" : win_lbl)
				label = fmt.tprintf("%s · %s", short_fam, short_win)
			} else if bn := strings.trim_space(json_obj_str(bo, "name", "")); len(bn) > 0 {
				label = strings.equal_fold(family, "gemini") ? bn : fmt.tprintf("%s · %s", family, bn)
			} else {
				label = family
			}

			// An untouched bucket reports the Unix epoch ("1970-01-01T00:00:00Z"): no reset yet.
			resets_at: i64 = 0
			if rt := strings.trim_space(json_obj_str(bo, "reset_time", "")); len(rt) > 0 {
				if ts, tok := usage_parse_rfc3339_unix(rt); tok && ts > 0 {
					resets_at = ts
				}
			}

			append(&wins, Parsed_Win{
				key      = bid,
				label    = label,
				used_pct = used_pct,
				resets   = resets_at,
				limited  = frac <= 0.0,
				order    = agy_window_order(bid),
			})
		}
	}

	if len(wins) == 0 do return false, false
	// Insertion sort by deterministic priority order (Gemini 5-hour, Weekly, then 3p).
	for i := 1; i < len(wins); i += 1 {
		key := wins[i]
		j := i - 1
		for j >= 0 && wins[j].order > key.order {
			wins[j + 1] = wins[j]
			j -= 1
		}
		wins[j + 1] = key
	}

	next := Provider_Limits{checked_at = now}
	for w in wins {
		limits_set_window(&next, w.key, w.label, w.used_pct, w.resets, w.limited)
	}
	pl^ = next
	return next.count > 0, false
}

// Applies a live quota-limit event broadcast from a Gemini/Antigravity turn (`usage_limit.odin`).
limits_apply_gemini_limit_line :: proc(pl: ^Provider_Limits, line: string, now: i64) -> bool {
	val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return false
	o, is_o := val.(json.Object)
	if !is_o || !json_obj_bool(o, "limited", false) do return false
	reset := json_obj_i64(o, "resets_at", 0)
	limits_set_window(pl, "gemini-quota", "Quota", 100.0, reset, true)
	pl.checked_at = now
	return true
}

// ── Context meter text ───────────────────────────────────────────────────────

limits_format_ctx_tokens :: proc(buf: []u8, n: i64) -> string {
	switch {
	case n >= 1_000_000: return fmt.bprintf(buf, "%.1fM", f64(n) / 1_000_000)
	case n >= 10_000:    return fmt.bprintf(buf, "%dk", (n + 500) / 1000)
	case n >= 1_000:     return fmt.bprintf(buf, "%.1fk", f64(n) / 1000)
	}
	return fmt.bprintf(buf, "%d", n)
}

// Short meter label: "42%" with a known window, otherwise the token count ("84k").
limits_ctx_short :: proc(buf: []u8, used, window: i64) -> string {
	if used <= 0 do return ""
	if window > 0 do return fmt.bprintf(buf, "%d%%", int(min(100.0, f64(used) * 100.0 / f64(window)) + 0.5))
	return limits_format_ctx_tokens(buf, used)
}

// Tooltip: "84k of 200k tokens in context" / "84k tokens in context".
limits_ctx_long :: proc(buf: []u8, used, window: i64) -> string {
	ub: [16]u8
	wb: [16]u8
	if window > 0 {
		return fmt.bprintf(buf, "%s of %s tokens in context", limits_format_ctx_tokens(ub[:], used), limits_format_ctx_tokens(wb[:], window))
	}
	return fmt.bprintf(buf, "%s tokens in context", limits_format_ctx_tokens(ub[:], used))
}

// ── Stream lines (daemon side) ───────────────────────────────────────────────

Stream_Usage_Info :: struct {
	has_ctx_used:   bool,
	ctx_used:       i64,
	model:          string, // assistant model id (temp allocator)
	window_by_model: bool, // result carried modelUsage windows
	ctx_window:     i64,
	is_rate_limit:  bool,
}

// Claude stream-json line → context usage. `prev_model` picks the window in `result.modelUsage`.
claude_stream_usage :: proc(line: string, prev_model: string, allocator := context.temp_allocator) -> (info: Stream_Usage_Info) {
	is_asst := strings.contains(line, `"type":"assistant"`)
	is_result := strings.contains(line, `"type":"result"`)
	is_rl := strings.contains(line, `"type":"rate_limit_event"`)
	if !is_asst && !is_result && !is_rl do return info
	val, err := json.parse(transmute([]u8)line)
	if err != .None do return info
	defer json.destroy_value(val)
	root, is_o := val.(json.Object)
	if !is_o do return info
	switch json_obj_str(root, "type", "") {
	case "rate_limit_event":
		info.is_rate_limit = true
	case "assistant":
		// Subagent traffic has a parent tool use; only the main thread fills this context.
		if pv, has := root["parent_tool_use_id"]; has {
			if _, is_null := pv.(json.Null); !is_null do return info
		}
		msg, ok := lim_obj(root, "message")
		if !ok do return info
		u, has_u := lim_obj(msg, "usage")
		if !has_u do return info
		total: f64 = 0
		any := false
		for k in ([4]string{"input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"}) {
			if v, has_v := lim_num(u, k); has_v {
				total += v
				any = true
			}
		}
		if !any do return info
		info.has_ctx_used = true
		info.ctx_used = i64(total)
		info.model = strings.clone(json_obj_str(msg, "model", ""), allocator)
	case "result":
		mu, ok := lim_obj(root, "modelUsage")
		if !ok do return info
		best_key := ""
		best_w: f64 = 0
		single_w: f64 = 0
		n := 0
		for k, v in mu {
			mo, is_mo := v.(json.Object)
			if !is_mo do continue
			w, has_w := lim_num(mo, "contextWindow")
			if !has_w || w <= 0 do continue
			n += 1
			single_w = w
			// The assistant reports "claude-haiku-4-5-20251001"; modelUsage keys "claude-haiku-4-5".
			if len(prev_model) > 0 && (prev_model == k || strings.has_prefix(prev_model, k)) && len(k) > len(best_key) {
				best_key = k
				best_w = w
			}
		}
		if len(best_key) > 0 {
			info.window_by_model = true
			info.ctx_window = i64(best_w)
		} else if n == 1 {
			info.window_by_model = true
			info.ctx_window = i64(single_w)
		}
	}
	return info
}

daemon_broadcast_context :: proc(d: ^Daemon, th: ^Store_Thread, parts := false) {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"context\",\"thread_id\":")
	json_write_str(&sb, th.id)
	fmt.sbprintf(&sb, ",\"used\":%d,\"window\":%d", th.ctx_used_tokens, th.ctx_window_tokens)
	if parts {
		strings.write_string(&sb, ",\"parts\":")
		json_write_str(&sb, th.ctx_parts)
	}
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

daemon_broadcast_rate_limit_line :: proc(d: ^Daemon, provider: string, raw: string, account := "") {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"rate_limit\",\"provider\":")
	json_write_str(&sb, provider)
	strings.write_string(&sb, ",\"line\":")
	json_write_str(&sb, strings.trim_space(raw))
	if len(account) > 0 {
		strings.write_string(&sb, ",\"account\":")
		json_write_str(&sb, account)
	}
	strings.write_byte(&sb, '}')
	daemon_broadcast_line(d, strings.to_string(sb))
}

// Extracts token/context usage from a remote Grok Build streaming-json / cursor-agent stream-json line.
grok_stream_usage :: proc(line: string) -> (used, window: i64, model: string, ok: bool) {
	if !strings.contains(line, "usage") && !strings.contains(line, "Tokens") && !strings.contains(line, "tokens") do return
	val, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	u, has_u := lim_obj(root, "usage")
	if !has_u {
		if msg, hm := lim_obj(root, "message"); hm do u, has_u = lim_obj(msg, "usage")
	}
	if !has_u {
		if res, hr := lim_obj(root, "result"); hr do u, has_u = lim_obj(res, "usage")
	}
	if !has_u do return
	// `grok` adds up every model call of the turn, and "usage" doesn't say how many there were. Only the
	// count of a single call is how full the context is.
	if json_obj_str(root, "type", "") == "usage" || json_obj_i64(root, "num_turns", 1) > 1 do return
	in_t, _ := lim_num2(u, "inputTokens", "input_tokens")
	cr_t, _ := lim_num2(u, "cacheReadTokens", "cache_read_input_tokens")
	if cr_t == 0 do cr_t, _ = lim_num2(u, "cachedInputTokens", "cached_input_tokens")
	cw_t, _ := lim_num2(u, "cacheWriteTokens", "cache_creation_input_tokens")
	out_t, _ := lim_num2(u, "outputTokens", "output_tokens")
	tot := i64(in_t + cr_t + cw_t)
	if tot <= 0 {
		tt, _ := lim_num2(u, "totalTokens", "total_tokens")
		tot = i64(tt)
	}
	if tot <= 0 && out_t > 0 do tot = i64(out_t)
	if tot <= 0 do return
	win_f, _ := lim_num2(u, "contextWindow", "context_window")
	if win_f <= 0 do win_f, _ = lim_num2(u, "maxContextTokens", "size")
	m := json_obj_str(root, "model", "")
	return tot, i64(win_f), m, true
}

// Called for every provider stdout line of a running job.
daemon_usage_on_line :: proc(d: ^Daemon, th: ^Store_Thread, provider: Agent_Provider, line: string, account := "") {
	if provider == .Grok {
		if used, win, mdl, ok := grok_stream_usage(line); ok {
			changed := false
			if len(mdl) > 0 && mdl != th.ctx_model {
				delete(th.ctx_model)
				th.ctx_model = strings.clone(mdl)
				th.ctx_window_tokens = 0
				changed = true
			}
			if th.ctx_used_tokens != used {
				th.ctx_used_tokens = used
				changed = true
			}
			if win > 0 && th.ctx_window_tokens != win {
				th.ctx_window_tokens = win
				changed = true
			}
			thread_record_provider_ctx(th, .Grok, th.ctx_used_tokens, th.ctx_window_tokens)
			if changed do daemon_broadcast_context(d, th)
		}
		return
	}
	if provider != .Claude do return
	info := claude_stream_usage(line, th.ctx_model)
	if info.is_rate_limit {
		daemon_broadcast_rate_limit_line(d, "claude", line, account)
		return
	}
	changed := false
	if info.has_ctx_used {
		if len(info.model) > 0 && info.model != th.ctx_model {
			// A different model has a different window; unknown until its result reports it.
			delete(th.ctx_model)
			th.ctx_model = strings.clone(info.model)
			th.ctx_window_tokens = 0
			ctx_parts_drop(d, th)
		}
		if th.ctx_used_tokens != info.ctx_used do changed = true
		th.ctx_used_tokens = info.ctx_used
	}
	// With a breakdown the window is the one Claude compacts by, which this isn't (context_usage.odin).
	if info.window_by_model && len(th.ctx_parts) == 0 && info.ctx_window != th.ctx_window_tokens {
		th.ctx_window_tokens = info.ctx_window
		changed = true
	}
	if info.has_ctx_used || info.window_by_model {
		thread_record_provider_ctx(th, .Claude, th.ctx_used_tokens, th.ctx_window_tokens)
	}
	if changed do daemon_broadcast_context(d, th)
}

// Codex `exec --json` does not stream token counts; its rollout file does. Read it after the turn.
daemon_usage_on_job_finish :: proc(d: ^Daemon, th: ^Store_Thread, provider: Agent_Provider, account := "") {
	if provider != .Codex || len(th.codex_sid) == 0 do return
	path := codex_find_rollout_for_thread(th.codex_sid)
	if len(path) == 0 do return
	tail := codex_rollout_tail(path)
	if len(tail) == 0 do return
	pl: Provider_Limits
	tc := limits_scan_codex_rollout_tail(tail, &pl, diri_now_unix())
	if tc.has_ctx {
		th.ctx_used_tokens = tc.ctx_used
		th.ctx_window_tokens = tc.ctx_window
		thread_record_provider_ctx(th, .Codex, tc.ctx_used, tc.ctx_window)
		delete(th.ctx_model)
		th.ctx_model = strings.clone("codex")
		daemon_broadcast_context(d, th)
	}
	if tc.has_limits {
		// Re-send the newest token_count line so clients parse it with the same code path.
		end := len(tail)
		for end > 0 {
			start := strings.last_index_byte(tail[:end], '\n') + 1
			line := tail[start:end]
			if strings.contains(line, `"token_count"`) && strings.contains(line, `"rate_limits":{`) {
				daemon_broadcast_rate_limit_line(d, "codex", line, account)
				break
			}
			if start == 0 do break
			end = start - 1
		}
	}
}

// Client side of `{"ev":"rate_limit"}`.
limits_apply_broadcast :: proc(provider, line: string, account := "") -> bool {
	now := diri_now_unix()
	switch provider {
	case "claude":
		if pl := limits_of(.Claude, account, add = true); pl != nil && limits_apply_claude_rate_limit_line(pl, line, now) {
			g_limits.version += 1
			return true
		}
	case "codex":
		tmp: Provider_Limits
		if tc, ok := limits_parse_codex_token_count_line(line, &tmp, now); ok && tc.has_limits {
			pl := limits_of(.Codex, account, add = true)
			if pl == nil do return false
			tmp.asked_at = pl.asked_at
			pl^ = tmp
			g_limits.version += 1
			return true
		}
	case "gemini":
		if pl := limits_of(.Gemini, account, add = true); pl != nil && limits_apply_gemini_limit_line(pl, line, now) {
			g_limits.version += 1
			return true
		}
	}
	return false
}

// ── Probes (app side, background thread only) ───────────────────────────────

// Runs argv with `stdin_data` on stdin and returns stdout once a line containing `marker` arrives,
// the process exits, or `timeout_ms` passes. stdin closes right away when `close_stdin` is set
// (claude answers then exits); otherwise it stays open until the answer (codex app-server).
limits_run_cli :: proc(argv: []string, env: []string, stdin_data, marker: string, close_stdin: bool, timeout_ms: i64, allocator := context.temp_allocator, marker2 := "") -> (out: string, ok: bool) {
	in_r, in_w, e1 := os.pipe()
	if e1 != nil do return "", false
	out_r, out_w, e2 := os.pipe()
	if e2 != nil {
		os.close(in_r); os.close(in_w)
		return "", false
	}
	p, perr := proc_start(os.Process_Desc{
		working_dir = diri_ensure_data_dir(),
		command     = argv,
		env         = env,
		stdin       = in_r,
		stdout      = out_w,
		stderr      = nil,
	})
	os.close(in_r)
	os.close(out_w)
	if perr != nil {
		os.close(in_w)
		os.close(out_r)
		return "", false
	}
	_, _ = os.write(in_w, transmute([]u8)stdin_data)
	in_open := true
	if close_stdin {
		os.close(in_w)
		in_open = false
	}

	buf := make([dynamic]u8, 0, 16 * 1024, allocator)
	tmp: [16 * 1024]u8
	deadline := time.tick_now()
	rfd := i32(os.fd(out_r))
	found := false
	for !found {
		elapsed := i64(time.duration_milliseconds(time.tick_since(deadline)))
		if elapsed >= timeout_ms do break
		fds := [1]i32{rfd}
		ready := [1]u8{0}
		if diri_fd_poll(raw_data(fds[:]), 1, i32(min(timeout_ms - elapsed, 250)), raw_data(ready[:])) <= 0 || ready[0] == 0 do continue
		n, rerr := os.read(out_r, tmp[:])
		if n <= 0 || rerr != nil do break
		if len(buf) < 8 * 1024 * 1024 do append(&buf, ..tmp[:n])
		// Only look at complete lines.
		s := string(buf[:])
		if lnl := strings.last_index_byte(s, '\n'); lnl >= 0 && strings.contains(s[:lnl], marker) && strings.contains(s[:lnl], marker2) do found = true
	}
	if in_open do os.close(in_w)
	if found {
		// Give it a moment to exit by itself before the kill.
		_, _ = os.process_wait(p, 1500 * time.Millisecond)
	}
	_ = os.process_kill(p)
	_, _ = os.process_wait(p, 2 * time.Second)
	os.close(out_r)
	return string(buf[:]), found
}

// PATH for probes: the CLI's own dir first (npm/nvm scripts find their `node`), then login-shell PATH.
lim_probe_env :: proc(bin_dir: string, allocator := context.temp_allocator) -> []string {
	return cli_probe_env(bin_dir, wait_shell = true, allocator = allocator)
}

// codex is often installed under a node version manager that a Finder-launched app cannot see.
limits_find_codex_bin :: proc() -> string {
	return cli_find_bin("codex", wait_shell = true)
}

CLAUDE_USAGE_REQUEST_ID :: "diri-usage"


// `id` in each: the account to ask about, "" = the agent's own login.
limits_probe_claude :: proc(pl: ^Provider_Limits, now: i64, id: string) -> bool {
	bin := cli_find_bin("claude", wait_shell = true)
	run, known := login_run_for(id)
	if len(bin) == 0 || !known do return false
	env := login_run_env(lim_probe_env(lim_dir_of(bin)), run)
	cfg_dir, is_def, non_oauth := claude_refresh_config_dir_for_env(env)
	rlock, _ := claude_refresh_lock_acquire_blocking(cfg_dir, is_def, non_oauth)
	defer claude_refresh_lock_release(&rlock)
	argv := []string{bin, "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"}
	req := `{"type":"control_request","request_id":"` + CLAUDE_USAGE_REQUEST_ID + `","request":{"subtype":"get_usage","skip_behaviors":true}}` + "\n"
	out, ok := limits_run_cli(argv, env, req, CLAUDE_USAGE_REQUEST_ID, true, 20_000)
	_ = claude_refresh_settle_blocking(cfg_dir)
	if !ok do return false
	return limits_parse_claude_usage_output(out, CLAUDE_USAGE_REQUEST_ID, pl, now)
}

limits_probe_codex :: proc(pl: ^Provider_Limits, now: i64, id: string) -> bool {
	bin := limits_find_codex_bin()
	run, known := login_run_for(id)
	if !known do return false
	if len(bin) > 0 {
		argv := login_run_cmd(run, bin, "app-server")
		req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"diri","version":"1.0"}}}` + "\n" +
			`{"jsonrpc":"2.0","method":"initialized"}` + "\n" +
			`{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":null}` + "\n"
		out, ok := limits_run_cli(argv, login_run_env(lim_probe_env(lim_dir_of(bin)), run), req, `{"id":2,`, false, 20_000)
		if ok && limits_parse_codex_appserver_output(out, pl, now) do return true
	}
	if len(id) > 0 do return false // the session log doesn't say whose turn it was
	// Fallback: what Codex last recorded in its own session log.
	path := codex_find_newest_rollout()
	if len(path) == 0 do return false
	tc := limits_scan_codex_rollout_tail(codex_rollout_tail(path), pl, now)
	return tc.has_limits
}

limits_probe_gemini_bin :: proc(bin: string, env: []string, pl: ^Provider_Limits, now: i64, run := Login_Run{}) -> bool {
	if len(bin) == 0 do return false
	// Do not gate on gemini_token_path(home): agy can authenticate via OS keychain, ADC, or
	// another credential store without writing a token file under ~/.gemini/antigravity-cli/.
	// Read to EOF via run_capture_timed so both compact and multi-line JSON payloads parse intact.
	out, _, ran := run_capture_timed(login_run_cmd(run, bin, "usage", "--json"), "", diri_ensure_data_dir(), login_run_env(env, run), 20 * time.Second, max_out = 1 << 20)
	if !ran || len(out) == 0 do return false
	ok, _ := limits_parse_antigravity_usage_output(out, pl, now)
	return ok
}

limits_probe_gemini :: proc(pl: ^Provider_Limits, now: i64, id: string) -> bool {
	bin := cli_find_bin("agy", wait_shell = true)
	run, known := login_run_for(id)
	if len(bin) == 0 || !known do return false
	return limits_probe_gemini_bin(bin, lim_probe_env(lim_dir_of(bin)), pl, now, run)
}

@(private = "file")
lim_dir_of :: proc(p: string) -> string {
	if i := strings.last_index_byte(p, '/'); i > 0 do return p[:i]
	return p
}

// One provider's check. Each runs on its own, so a slow CLI holds back only its own numbers.
Limits_Probe :: struct {
	p:   Agent_Provider,
	ask: proc(pl: ^Provider_Limits, now: i64, id: string) -> bool,
	to:  ^Provider_Limits,
	got: Provider_Limits,
	ok:  bool,
	id:     [64]u8, // an account's; none = the agent's own login
	id_len: int,
}

// The accounts: the open space's, or all of them when a list shows how much each has left.
@(private = "file")
g_lim_account_probes: [ACC_ROWS_MAX]Limits_Probe

@(private = "file")
g_lim_probes := [?]Limits_Probe{
	{p = .Claude, ask = limits_probe_claude, to = &g_limits.claude},
	{p = .Codex, ask = limits_probe_codex, to = &g_limits.codex},
	{p = .Gemini, ask = limits_probe_gemini, to = &g_limits.gemini},
	{p = .Grok, ask = limits_probe_grok, to = &g_limits.grok},
}

@(private = "file")
lim_bg_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	p := (^Limits_Probe)(ctx)
	p.got = {}
	p.ok = p.ask(&p.got, diri_now_unix(), string(p.id[:p.id_len]))
}

@(private = "file")
lim_bg_done :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	limits_probe_land((^Limits_Probe)(ctx))
	diri_os_request_render()
}

// Shows what one check found. A failed one leaves the last numbers. Main thread.
limits_probe_land :: proc(p: ^Limits_Probe) {
	g_limits.fetches -= 1
	if !p.ok do return
	p.got.asked_at = p.to.asked_at
	p.to^ = p.got
	g_limits.version += 1
}

// Asks every provider in the background, at most once a minute and never while one is still answering.
// Of an agent's accounts it asks about the one the open space uses, or about all of them with `every_account`.
limits_request_refresh :: proc(every_account := false) {
	if g_limits.fetches > 0 do return
	now := diri_now_unix()
	recent := g_limits.last_fetch_unix > 0 && now - g_limits.last_fetch_unix < 60
	ask := make([dynamic]^Limits_Probe, 0, len(g_lim_probes) + ACC_ROWS_MAX, context.temp_allocator)
	n := 0
	for &own in g_lim_probes {
		_, open := limits_open(own.p)
		if open == nil {
			if !recent do append(&ask, &own)
			continue
		}
		for &a in g_accounts_view.store.accounts {
			if a.provider != own.p || !a.has_login || n >= len(g_lim_account_probes) || (every_account ? len(a.twin) > 0 : a.id != open.id) do continue
			to := limits_of(a.provider, a.id, add = true)
			if to == nil || now - to.asked_at < 60 do continue
			to.asked_at = now
			p := &g_lim_account_probes[n]
			n += 1
			p.p, p.ask, p.to = own.p, own.ask, to
			p.id_len = copy(p.id[:], a.id)
			append(&ask, p)
		}
	}
	if len(ask) == 0 do return
	g_limits.fetches = len(ask)
	if !recent do g_limits.last_fetch_unix = now
	for p in ask do diri_os_dispatch_async_bg(lim_bg_work, lim_bg_done, p)
}
