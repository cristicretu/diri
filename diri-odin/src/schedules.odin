package diri

import "core:c/libc"
import "core:fmt"
import "core:strconv"
import "core:strings"

// Scheduled tasks: the rule a schedule runs on, the clock math, and the words for it.
//
// A schedule is one of three rules, in the Mac's local time:
//   Weekly    at one time of day on a set of weekdays (every day, weekdays, Mondays, ...)
//   Interval  every N minutes, aligned to the local clock (every hour = on the hour)
//   Once      at one moment
//
// Local time goes through a Sched_Zone (UTC offset at an instant), so the same code runs on the
// Mac's zone (localtime_r) and, in tests, on any IANA zone without touching the process TZ.
// Daylight-saving rules: a time that doesn't exist that day (02:30 when clocks jump to 03:00)
// runs right after the jump; a time that happens twice (01:30 when clocks fall back) runs once,
// at the first.
//
// The words come from the composer: "every weekday at 9, check CI and fix flakes" is a schedule
// phrase and a task. The parser is local and small on purpose: it knows the common phrases and
// says nothing about the rest, so a normal message never turns into a schedule by surprise
// (see sched_detect for when it offers one).

Sched_Kind :: enum u8 {
	Weekly,
	Interval,
	Once,
}

Sched_Rule :: struct {
	kind:      Sched_Kind,
	days:      u8,  // Weekly: bit 0 = Sunday .. bit 6 = Saturday
	minute:    int, // Weekly: minute of the local day, [0, 1440)
	every_min: int, // Interval: minutes between runs
	phase_min: int, // Interval: offset inside each period ("every hour at :15")
	at:        i64, // Once: unix seconds
	hours:     u32, // Interval: local hours it may run in (bit h = hour h); 0 = every hour
	mins:      u64, // Interval: exact minutes of each hour (bit m = :m), as cron's "*/25" = :00 :25 :50; 0 = every_min/phase
}

SCHED_EVERY_DAY :: u8(0x7f)
SCHED_WEEKDAYS  :: u8(0b0111110)
SCHED_WEEKEND   :: u8(0b1000001)
SCHED_MIN_EVERY :: 5 // shortest interval: agents need minutes, not seconds

// ── Zone ────────────────────────────────────────────────────────────────────

Sched_Zone :: struct {
	offset: proc(t: i64, user: rawptr) -> i64, // seconds east of UTC at instant t
	user:   rawptr,
}

foreign import sched_libsys "system:System"
@(default_calling_convention = "c")
foreign sched_libsys {
	@(link_name = "localtime_r")
	sched_localtime_r :: proc(t: ^libc.time_t, out: ^libc.tm) -> ^libc.tm ---
}

sched_local_offset :: proc(t: i64, _: rawptr) -> i64 {
	tt := libc.time_t(t)
	out: libc.tm
	if sched_localtime_r(&tt, &out) == nil do return 0
	return i64(out.tm_gmtoff)
}

SCHED_LOCAL_ZONE :: Sched_Zone{offset = sched_local_offset}

sched_zone_offset :: proc(z: Sched_Zone, t: i64) -> i64 {
	if z.offset == nil do return 0
	return z.offset(t, z.user)
}

// ── Civil calendar (proleptic Gregorian, days since 1970-01-01) ─────────────

sched_floor_div :: proc(a, b: i64) -> i64 {
	q := a / b
	if (a % b != 0) && ((a < 0) != (b < 0)) do q -= 1
	return q
}

sched_days_from_civil :: proc(y_in, m, d: i64) -> i64 {
	y := m <= 2 ? y_in - 1 : y_in
	era := sched_floor_div(y, 400)
	yoe := y - era * 400
	mp := m > 2 ? m - 3 : m + 9
	doy := (153 * mp + 2) / 5 + d - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

sched_civil_from_days :: proc(z_in: i64) -> (y, m, d: i64) {
	z := z_in + 719468
	era := sched_floor_div(z, 146097)
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d = doy - (153 * mp + 2) / 5 + 1
	m = mp < 10 ? mp + 3 : mp - 9
	y = yoe + era * 400
	if m <= 2 do y += 1
	return
}

// 0 = Sunday
sched_weekday :: proc(day: i64) -> int {
	return int(((day % 7) + 7 + 4) % 7)
}

Sched_Local :: struct {
	day:    i64, // local calendar day number
	sod:    int, // seconds into that day
	year:   int,
	month:  int, // 1..12
	mday:   int,
	wday:   int, // 0 = Sunday
	hour:   int,
	minute: int,
}

sched_local :: proc(z: Sched_Zone, t: i64) -> Sched_Local {
	lt := t + sched_zone_offset(z, t)
	day := sched_floor_div(lt, 86400)
	sod := int(lt - day * 86400)
	y, m, d := sched_civil_from_days(day)
	return Sched_Local{day = day, sod = sod, year = int(y), month = int(m), mday = int(d), wday = sched_weekday(day), hour = sod / 3600, minute = (sod / 60) % 60}
}

// The instant a local wall-clock time names. Gap: the moment right after the jump. Overlap: the first.
sched_local_to_utc :: proc(z: Sched_Zone, day: i64, sod: int) -> i64 {
	L := day * 86400 + i64(sod)
	o1 := sched_zone_offset(z, L - 14 * 3600)
	o2 := sched_zone_offset(z, L + 14 * 3600)
	c1, c2 := L - o1, L - o2
	ok1 := c1 + sched_zone_offset(z, c1) == L
	ok2 := c2 + sched_zone_offset(z, c2) == L
	if ok1 && ok2 do return min(c1, c2)
	if ok1 do return c1
	if ok2 do return c2
	return L - o1 // in the gap: the earlier offset lands just past the jump
}

// ── Next run ────────────────────────────────────────────────────────────────

// The first run strictly after t, or 0 when there is none (a Once already past).
sched_next_after :: proc(r: Sched_Rule, t: i64, z: Sched_Zone) -> i64 {
	switch r.kind {
	case .Once:
		return r.at > t ? r.at : 0
	case .Weekly:
		if r.days & SCHED_EVERY_DAY == 0 do return 0
		l := sched_local(z, t)
		for k in i64(0) ..< 9 {
			day := l.day + k
			if r.days & (1 << uint(sched_weekday(day))) == 0 do continue
			c := sched_local_to_utc(z, day, clamp(r.minute, 0, 1439) * 60)
			if c > t do return c
		}
		return 0
	case .Interval:
		if r.mins != 0 do return sched_minutes_next(r, t, z)
		c := sched_interval_next(r, t, z)
		if r.hours & 0xFFFFFF == 0 do return c
		// Only inside the allowed hours: skip to the end of each local hour that isn't one.
		for _ in 0 ..< 64 {
			if c <= 0 do return 0
			l := sched_local(z, c)
			if r.hours & (1 << uint(l.hour)) != 0 do return c
			c = sched_interval_next(r, c + i64(3600 - (l.sod % 3600)) - 1, z)
		}
		return 0
	}
	return 0
}

sched_interval_next :: proc(r: Sched_Rule, t: i64, z: Sched_Zone) -> i64 {
	p := i64(max(r.every_min, 1)) * 60
	ph := i64(r.phase_min) * 60
	if 86400 % p == 0 {
		// Aligned to the local clock: every hour runs on the hour, also across a DST change.
		lt := t + sched_zone_offset(z, t)
		n := sched_floor_div(lt - ph, p) + 1
		return t + (n * p + ph - lt)
	}
	n := sched_floor_div(t - ph, p) + 1
	return n * p + ph
}

// An Interval with exact minutes: the first listed minute of an allowed local hour after t.
sched_minutes_next :: proc(r: Sched_Rule, t: i64, z: Sched_Zone) -> i64 {
	l := sched_local(z, t)
	for k in 0 ..< 50 {
		hh := l.hour + k
		day := l.day + i64(hh / 24)
		h := hh % 24
		if r.hours & 0xFFFFFF != 0 && r.hours & (1 << uint(h)) == 0 do continue
		for m in 0 ..< 60 {
			if r.mins & (1 << uint(m)) == 0 || (k == 0 && m <= l.minute) do continue
			if c := sched_local_to_utc(z, day, h * 3600 + m * 60); c > t do return c
		}
	}
	return 0
}

// ":00, :25 and :50"
sched_mins_words :: proc(mins: u64) -> string {
	sb := strings.builder_make(context.temp_allocator)
	n := 0
	for m in 0 ..< 60 do if mins & (1 << uint(m)) != 0 do n += 1
	k := 0
	for m in 0 ..< 60 {
		if mins & (1 << uint(m)) == 0 do continue
		if k > 0 do strings.write_string(&sb, k == n - 1 ? " and " : ", ")
		fmt.sbprintf(&sb, ":%02d", m)
		k += 1
	}
	return strings.to_string(sb)
}

sched_hours_contiguous :: proc(hours: u32) -> bool {
	h := hours & 0xFFFFFF
	if h == 0 do return true
	for h & 1 == 0 do h >>= 1
	return h & (h + 1) == 0
}

// The hour window of an Interval, as words after its base: " from 0:00 to 9:30", or for an hourly
// run on scattered hours " at 9:00, 13:00 and 17:00". Empty when it runs every hour.
sched_hours_words :: proc(r: Sched_Rule) -> string {
	h := r.hours & 0xFFFFFF
	if r.kind != .Interval || h == 0 || h == 0xFFFFFF do return ""
	every := max(r.every_min, 1)
	if r.mins != 0 {
		// Exact minutes: name the hours they run in.
		if sched_hours_contiguous(h) {
			a, b := -1, -1
			for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 {if a < 0 do a = i; b = i}
			return fmt.tprintf(", %d:00 to %d:59", a, b)
		}
		sbh := strings.builder_make(context.temp_allocator)
		strings.write_string(&sbh, ", in the hours of ")
		k := 0
		for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 {
			if k > 0 do strings.write_string(&sbh, ", ")
			fmt.sbprintf(&sbh, "%d:00", i)
			k += 1
		}
		return strings.to_string(sbh)
	}
	first_in :: proc(lo, hi, phase, every: int) -> int {
		for m in lo ..< hi do if (m - phase) %% every == 0 do return m
		return -1
	}
	last_in :: proc(lo, hi, phase, every: int) -> int {
		for m := hi - 1; m >= lo; m -= 1 do if (m - phase) %% every == 0 do return m
		return -1
	}
	tb1, tb2: [16]u8
	if sched_hours_contiguous(h) {
		a, b := -1, -1
		for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 {if a < 0 do a = i; b = i}
		f := first_in(a * 60, (b + 1) * 60, r.phase_min, every)
		l := last_in(a * 60, (b + 1) * 60, r.phase_min, every)
		if f < 0 do return ""
		return fmt.tprintf(" from %s to %s", sched_hhmm(tb1[:], f), sched_hhmm(tb2[:], l))
	}
	sb := strings.builder_make(context.temp_allocator)
	n := 0
	for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 do n += 1
	k := 0
	strings.write_string(&sb, every == 60 ? " at " : " in the hours of ")
	for i in 0 ..< 24 {
		if h & (1 << uint(i)) == 0 do continue
		if k > 0 do strings.write_string(&sb, k == n - 1 ? " and " : ", ")
		if every == 60 {
			strings.write_string(&sb, sched_hhmm(tb1[:], i * 60 + r.phase_min % 60))
		} else {
			fmt.sbprintf(&sb, "%d:00", i)
		}
		k += 1
	}
	return strings.to_string(sb)
}

sched_rule_recurs :: proc(r: Sched_Rule) -> bool {
	return r.kind != .Once
}

sched_rule_valid :: proc(r: Sched_Rule) -> bool {
	switch r.kind {
	case .Weekly:   return r.days & SCHED_EVERY_DAY != 0 && r.minute >= 0 && r.minute < 1440
	case .Interval: return r.every_min >= SCHED_MIN_EVERY && r.every_min <= 7 * 1440 && r.phase_min >= 0 && r.phase_min < r.every_min && r.hours < 1 << 24 && r.mins < 1 << 60
	case .Once:     return r.at > 0
	}
	return false
}

// ── Words ───────────────────────────────────────────────────────────────────

SCHED_DAY_NAMES := [7]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
SCHED_DAY_SHORT := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
SCHED_MONTH_SHORT := [12]string{"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

sched_hhmm :: proc(buf: []u8, minute: int) -> string {
	return fmt.bprintf(buf, "%d:%02d", minute / 60, minute % 60)
}

// "Every weekday at 9:00", "Every Monday at 9:00", "Every Mon, Wed and Fri at 9:00", "Every hour",
// "Every 30 minutes", "Every hour at :15", "Once, Tue Dec 9 at 9:00".
sched_rule_label :: proc(r: Sched_Rule, z: Sched_Zone, allocator := context.temp_allocator) -> string {
	tb: [16]u8
	switch r.kind {
	case .Weekly:
		t := sched_hhmm(tb[:], r.minute)
		days := sched_days_words(r.days, false)
		return fmt.aprintf("Every %s at %s", days, t, allocator = allocator)
	case .Interval:
		if r.mins != 0 do return fmt.aprintf("Every hour at %s%s", sched_mins_words(r.mins), sched_hours_words(r), allocator = allocator)
		base := ""
		if r.every_min % 60 == 0 {
			h := r.every_min / 60
			if h % 24 == 0 && h > 24 {
				base = fmt.tprintf("Every %d days", h / 24)
			} else if h == 24 {
				base = "Every 24 hours"
			} else {
				base = h == 1 ? "Every hour" : fmt.tprintf("Every %d hours", h)
			}
		} else {
			base = fmt.tprintf("Every %d minutes", r.every_min)
		}
		if w := sched_hours_words(r); len(w) > 0 do return fmt.aprintf("%s%s", r.every_min == 60 && !sched_hours_contiguous(r.hours) ? "Every day" : base, w, allocator = allocator)
		if r.phase_min > 0 && r.every_min == 60 do return fmt.aprintf("%s at :%02d", base, r.phase_min, allocator = allocator)
		if r.phase_min > 0 && r.every_min > 60 && 1440 % r.every_min == 0 {
			pb: [16]u8
			return fmt.aprintf("%s from %s", base, sched_hhmm(pb[:], r.phase_min), allocator = allocator)
		}
		return strings.clone(base, allocator)
	case .Once:
		l := sched_local(z, r.at)
		t := sched_hhmm(tb[:], l.hour * 60 + l.minute)
		return fmt.aprintf("Once, %s %s %d at %s", SCHED_DAY_SHORT[l.wday], SCHED_MONTH_SHORT[l.month - 1], l.mday, t, allocator = allocator)
	}
	return ""
}

// "day", "weekday", "weekend day", "Monday", "Mon, Wed and Fri". `phrase` = the parser's own words.
sched_days_words :: proc(days: u8, phrase: bool) -> string {
	if days == SCHED_EVERY_DAY do return "day"
	if days == SCHED_WEEKDAYS do return "weekday"
	if days == SCHED_WEEKEND do return phrase ? "weekend" : "weekend day"
	n := 0
	for i in 0 ..< 7 do if days & (1 << uint(i)) != 0 do n += 1
	sb := strings.builder_make(context.temp_allocator)
	k := 0
	// Monday first, the way a week reads.
	order := [7]int{1, 2, 3, 4, 5, 6, 0}
	for i in order {
		if days & (1 << uint(i)) == 0 do continue
		if k > 0 do strings.write_string(&sb, k == n - 1 ? " and " : ", ")
		if n == 1 || phrase {
			strings.write_string(&sb, phrase ? strings.to_lower(SCHED_DAY_NAMES[i], context.temp_allocator) : SCHED_DAY_NAMES[i])
		} else {
			strings.write_string(&sb, SCHED_DAY_SHORT[i])
		}
		k += 1
	}
	return strings.to_string(sb)
}

// "in 12 min", "today 14:30", "tomorrow 9:00", "Mon 9:00", "Dec 24 9:00". Empty when t is 0.
sched_when_label :: proc(buf: []u8, t, now: i64, z: Sched_Zone) -> string {
	if t <= 0 do return ""
	d := t - now
	if d >= 0 && d < 3600 {
		m := int((d + 59) / 60)
		if m <= 1 do return fmt.bprintf(buf, "in a minute")
		return fmt.bprintf(buf, "in %d min", m)
	}
	lt := sched_local(z, t)
	ln := sched_local(z, now)
	tb: [16]u8
	hm := sched_hhmm(tb[:], lt.hour * 60 + lt.minute)
	switch lt.day - ln.day {
	case 0:
		return fmt.bprintf(buf, "today %s", hm)
	case 1:
		return fmt.bprintf(buf, "tomorrow %s", hm)
	case -1:
		return fmt.bprintf(buf, "yesterday %s", hm)
	}
	if lt.day > ln.day && lt.day - ln.day < 7 do return fmt.bprintf(buf, "%s %s", SCHED_DAY_SHORT[lt.wday], hm)
	if lt.day < ln.day && ln.day - lt.day < 7 do return fmt.bprintf(buf, "%s %s", SCHED_DAY_SHORT[lt.wday], hm)
	return fmt.bprintf(buf, "%s %d %s", SCHED_MONTH_SHORT[lt.month - 1], lt.mday, hm)
}

// The words that parse back into `r`, for putting a schedule back into the composer to edit it.
sched_rule_phrase :: proc(r: Sched_Rule, now: i64, z: Sched_Zone, allocator := context.temp_allocator) -> string {
	tb: [16]u8
	switch r.kind {
	case .Weekly:
		return fmt.aprintf("every %s at %s", sched_days_words(r.days, true), sched_hhmm(tb[:], r.minute), allocator = allocator)
	case .Interval:
		if r.every_min == 60 && r.phase_min > 0 do return fmt.aprintf("every hour at :%02d", r.phase_min, allocator = allocator)
		if r.every_min % 60 == 0 {
			h := r.every_min / 60
			return h == 1 ? strings.clone("every hour", allocator) : fmt.aprintf("every %d hours", h, allocator = allocator)
		}
		return fmt.aprintf("every %d minutes", r.every_min, allocator = allocator)
	case .Once:
		lt := sched_local(z, r.at)
		ln := sched_local(z, now)
		hm := sched_hhmm(tb[:], lt.hour * 60 + lt.minute)
		switch lt.day - ln.day {
		case 0: return fmt.aprintf("today at %s", hm, allocator = allocator)
		case 1: return fmt.aprintf("tomorrow at %s", hm, allocator = allocator)
		}
		if lt.day > ln.day && lt.day - ln.day < 7 {
			return fmt.aprintf("on %s at %s", strings.to_lower(SCHED_DAY_NAMES[lt.wday], context.temp_allocator), hm, allocator = allocator)
		}
		mins := max(1, int((r.at - now + 59) / 60))
		if mins % 60 == 0 do return fmt.aprintf("in %d hours", mins / 60, allocator = allocator)
		return fmt.aprintf("in %d minutes", mins, allocator = allocator)
	}
	return ""
}

// Whether the composer's words can say this rule exactly. When they can't (an hour window, cron's
// exact minutes), editing keeps the rule as it is instead of simplifying it.
sched_rule_phrasable :: proc(r: Sched_Rule, now: i64, z: Sched_Zone) -> bool {
	toks := sched_tokenize(sched_rule_phrase(r, now, z))
	p := sched_parse_phrase(toks, 0, now, z)
	return p.ok && p.end == len(toks) && p.rule == r
}

// ── Cron (for agents that speak it: "M H * * DOW", "*/N * * * *", "M */N * * *") ──

sched_rule_from_cron :: proc(expr: string) -> (r: Sched_Rule, ok: bool) {
	f := strings.fields(strings.trim_space(expr), context.temp_allocator)
	if len(f) != 5 do return {}, false
	if f[2] != "*" || f[3] != "*" do return {}, false
	num :: proc(s: string, lo, hi: int) -> (int, bool) {
		v, okv := strconv.parse_int(s, 10)
		if !okv || v < lo || v > hi do return 0, false
		return v, true
	}
	if strings.has_prefix(f[0], "*/") && f[1] == "*" && f[4] == "*" {
		n, okn := num(f[0][2:], SCHED_MIN_EVERY, 59)
		if !okn do return {}, false
		return Sched_Rule{kind = .Interval, every_min = n}, true
	}
	m, okm := num(f[0], 0, 59)
	if !okm do return {}, false
	if f[1] == "*" && f[4] == "*" do return Sched_Rule{kind = .Interval, every_min = 60, phase_min = m}, true
	if strings.has_prefix(f[1], "*/") && f[4] == "*" {
		n, okn := num(f[1][2:], 1, 23)
		if !okn || 24 % n != 0 do return {}, false
		return Sched_Rule{kind = .Interval, every_min = n * 60, phase_min = m}, true
	}
	h, okh := num(f[1], 0, 23)
	if !okh do return {}, false
	days: u8 = 0
	if f[4] == "*" {
		days = SCHED_EVERY_DAY
	} else {
		for part in strings.split(f[4], ",", context.temp_allocator) {
			if dash := strings.index_byte(part, '-'); dash > 0 {
				a, oka := num(part[:dash], 0, 7)
				b, okb := num(part[dash + 1:], 0, 7)
				if !oka || !okb || b < a do return {}, false
				for d in a ..= b do days |= 1 << uint(d % 7)
			} else {
				d, okd := num(part, 0, 7)
				if !okd do return {}, false
				days |= 1 << uint(d % 7)
			}
		}
	}
	return Sched_Rule{kind = .Weekly, days = days, minute = h * 60 + m}, true
}

// ── Natural language ────────────────────────────────────────────────────────

Sched_Tok_Kind :: enum u8 {
	Word,
	Num,  // 9, 9:30, 9.30, 9am, 9:30pm (hour/minute/ampm filled)
	Sep,  // , ; : - — .  ! ?
}

Sched_Tok :: struct {
	kind:        Sched_Tok_Kind,
	s:           string, // lower-case word, or the separator byte(s)
	start, end:  int,    // byte range in the original text
	hour, min:   int,
	has_min:     bool,
	ampm:        int, // 0 none, 1 am, 2 pm
	lead_zero:   bool,
	minute_only: bool, // ":15"
}

@(private = "file")
is_alpha :: proc(b: u8) -> bool {return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')}
@(private = "file")
is_digit :: proc(b: u8) -> bool {return b >= '0' && b <= '9'}

sched_tokenize :: proc(text: string, allocator := context.temp_allocator) -> []Sched_Tok {
	toks := make([dynamic]Sched_Tok, 0, 16, allocator)
	i := 0
	n := len(text)
	for i < n {
		b := text[i]
		if is_alpha(b) {
			j := i
			for j < n && (is_alpha(text[j]) || text[j] == '\'') do j += 1
			w := strings.to_lower(text[i:j], allocator)
			// "a.m." / "p.m."
			if (w == "a" || w == "p") && j + 2 < n + 1 && j < n && text[j] == '.' && j + 1 < n && (text[j + 1] == 'm' || text[j + 1] == 'M') {
				k := j + 2
				if k < n && text[k] == '.' do k += 1
				w = w == "a" ? "am" : "pm"
				j = k
			}
			// Attach am/pm to a number right before it ("9 am").
			if (w == "am" || w == "pm") && len(toks) > 0 && toks[len(toks) - 1].kind == .Num && toks[len(toks) - 1].ampm == 0 && !toks[len(toks) - 1].minute_only {
				toks[len(toks) - 1].ampm = w == "am" ? 1 : 2
				toks[len(toks) - 1].end = j
			} else {
				append(&toks, Sched_Tok{kind = .Word, s = w, start = i, end = j})
			}
			i = j
			continue
		}
		if is_digit(b) || (b == ':' && i + 2 < n + 1 && i + 1 < n && is_digit(text[i + 1])) {
			t := Sched_Tok{kind = .Num, start = i}
			j := i
			if b == ':' {
				t.minute_only = true
				j += 1
			} else {
				t.lead_zero = b == '0' && i + 1 < n && is_digit(text[i + 1])
			}
			k := j
			for k < n && is_digit(text[k]) do k += 1
			v, _ := strconv.parse_int(text[j:k], 10)
			if t.minute_only {
				t.min = v
				t.has_min = true
			} else {
				t.hour = v
				if k + 2 < n + 1 && k < n && (text[k] == ':' || text[k] == '.') && k + 1 < n && is_digit(text[k + 1]) {
					m := k + 1
					for m < n && is_digit(text[m]) do m += 1
					mv, _ := strconv.parse_int(text[k + 1:m], 10)
					t.min = mv
					t.has_min = true
					k = m
				}
				// "9am", "9pm", "9:30pm"
				if k + 1 < n && (text[k] == 'a' || text[k] == 'p' || text[k] == 'A' || text[k] == 'P') && (text[k + 1] == 'm' || text[k + 1] == 'M') && (k + 2 >= n || !is_alpha(text[k + 2])) {
					t.ampm = (text[k] == 'a' || text[k] == 'A') ? 1 : 2
					k += 2
				}
			}
			t.s = text[i:k]
			t.end = k
			append(&toks, t)
			i = k
			continue
		}
		switch b {
		case ',', ';', ':', '!', '?', '.', '-':
			append(&toks, Sched_Tok{kind = .Sep, s = text[i:i + 1], start = i, end = i + 1})
			i += 1
			continue
		}
		// em / en dash
		if b == 0xE2 && i + 2 < n && text[i + 1] == 0x80 && (text[i + 2] == 0x93 || text[i + 2] == 0x94) {
			append(&toks, Sched_Tok{kind = .Sep, s = "-", start = i, end = i + 3})
			i += 3
			continue
		}
		i += 1
	}
	return toks[:]
}

@(private = "file")
day_index :: proc(w: string) -> (idx: int, plural: bool, ok: bool) {
	names := [7][3]string{
		{"sunday", "sun", "sundays"},
		{"monday", "mon", "mondays"},
		{"tuesday", "tue", "tuesdays"},
		{"wednesday", "wed", "wednesdays"},
		{"thursday", "thu", "thursdays"},
		{"friday", "fri", "fridays"},
		{"saturday", "sat", "saturdays"},
	}
	for nm, i in names {
		if w == nm[0] || w == nm[1] do return i, false, true
		if w == nm[2] do return i, true, true
	}
	switch w {
	case "tues": return 2, false, true
	case "thur", "thurs": return 4, false, true
	}
	return 0, false, false
}

Sched_Phrase :: struct {
	ok:          bool,
	rule:        Sched_Rule,
	end:         int,  // token index after the phrase
	strong:      bool, // names a recurrence or a day ("every", "daily", "tomorrow", "in 2 hours")
	has_time:    bool,
}

@(private = "file")
parse_time :: proc(toks: []Sched_Tok, i: int) -> (minute: int, next: int, ok: bool) {
	if i >= len(toks) do return 0, i, false
	t := toks[i]
	if t.kind == .Word {
		switch t.s {
		case "noon", "midday": return 12 * 60, i + 1, true
		case "midnight": return 0, i + 1, true
		}
		return 0, i, false
	}
	if t.kind != .Num || t.minute_only do return 0, i, false
	h, m := t.hour, t.min
	if m < 0 || m > 59 do return 0, i, false
	switch t.ampm {
	case 1:
		if h < 1 || h > 12 do return 0, i, false
		if h == 12 do h = 0
	case 2:
		if h < 1 || h > 12 do return 0, i, false
		if h != 12 do h += 12
	case:
		if h > 23 do return 0, i, false
		// "at 5" means the afternoon; "at 05:00" means what it says.
		if h >= 1 && h <= 6 && !t.lead_zero do h += 12
	}
	next = i + 1
	// "9 in the morning", "7 in the evening", "9 tonight"
	if next + 2 < len(toks) + 1 && next + 2 <= len(toks) && toks[next].s == "in" && next + 2 < len(toks) + 1 && next + 1 < len(toks) && toks[next + 1].s == "the" && next + 2 < len(toks) {
		switch toks[next + 2].s {
		case "morning":
			if t.ampm == 0 && h >= 12 && h < 18 do h -= 12
			next += 3
		case "afternoon", "evening":
			if t.ampm == 0 && h < 12 do h += 12
			next += 3
		}
	}
	return h * 60 + m, next, true
}

// "at 9", "at 9:30pm", "9am", "at noon". Bare numbers need "at" or am/pm.
@(private = "file")
parse_at_time :: proc(toks: []Sched_Tok, i: int) -> (minute: int, next: int, ok: bool) {
	if i < len(toks) && toks[i].kind == .Word && toks[i].s == "at" {
		return parse_time(toks, i + 1)
	}
	if i < len(toks) && toks[i].kind == .Num && toks[i].ampm != 0 do return parse_time(toks, i)
	if i < len(toks) && toks[i].kind == .Word && (toks[i].s == "noon" || toks[i].s == "midnight") do return parse_time(toks, i)
	return 0, i, false
}

@(private = "file")
part_of_day :: proc(w: string) -> (minute: int, ok: bool) {
	switch w {
	case "morning", "mornings": return 9 * 60, true
	case "afternoon", "afternoons": return 14 * 60, true
	case "evening", "evenings": return 18 * 60, true
	case "night", "nights", "tonight": return 22 * 60, true
	}
	return 0, false
}

// Day list after "every"/"on": "monday", "mon, wed and fri", "mondays and thursdays".
@(private = "file")
parse_days :: proc(toks: []Sched_Tok, i: int) -> (days: u8, next: int, plural: bool, ok: bool) {
	j := i
	for j < len(toks) {
		if toks[j].kind != .Word do break
		di, pl, okd := day_index(toks[j].s)
		if !okd do break
		days |= 1 << uint(di)
		plural |= pl
		j += 1
		// separators between days: ",", "and", "&"
		k := j
		if k < len(toks) && toks[k].kind == .Sep && toks[k].s == "," do k += 1
		if k < len(toks) && toks[k].kind == .Word && (toks[k].s == "and" || toks[k].s == "or") do k += 1
		if k < len(toks) && toks[k].kind == .Word {
			if _, _, more := day_index(toks[k].s); more {
				j = k
				continue
			}
		}
		break
	}
	return days, j, plural, days != 0
}

// One schedule phrase starting at token i, or ok = false.
sched_parse_phrase :: proc(toks: []Sched_Tok, i_in: int, now: i64, z: Sched_Zone) -> (p: Sched_Phrase) {
	i := i_in
	n := len(toks)
	if i >= n || toks[i].kind == .Sep do return
	// A time may lead: "at 9 every weekday".
	lead_min, lead_next, lead_ok := parse_at_time(toks, i)
	if lead_ok do i = lead_next

	w := i < n && toks[i].kind == .Word ? toks[i].s : ""
	r := Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 9 * 60}
	day_set := false
	time_set := false
	j := i
	once_day := i64(-1) // Once: days from today, -1 = not a once phrase

	switch w {
	case "every", "each":
		j = i + 1
		if j >= n do return
		x := toks[j]
		if x.kind == .Word && x.s == "other" do return // "every other day": not supported, say nothing
		if x.kind == .Num && !x.has_min && x.ampm == 0 && j + 1 < n && toks[j + 1].kind == .Word {
			unit := toks[j + 1].s
			v := x.hour
			switch unit {
			case "minutes", "minute", "mins", "min", "m":
				r = Sched_Rule{kind = .Interval, every_min = v}
			case "hours", "hour", "hrs", "hr", "h":
				r = Sched_Rule{kind = .Interval, every_min = v * 60}
			case "days", "day":
				r = Sched_Rule{kind = .Interval, every_min = v * 1440}
				if v == 1 do r = Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 9 * 60}
			case:
				return
			}
			j += 2
		} else if x.kind == .Word {
			switch x.s {
			case "day":
				j += 1
			case "weekday", "weekdays":
				r.days = SCHED_WEEKDAYS
				day_set = true
				j += 1
			case "weekend", "weekends":
				r.days = SCHED_WEEKEND
				day_set = true
				j += 1
				if j < n && toks[j].s == "day" do j += 1
			case "hour":
				r = Sched_Rule{kind = .Interval, every_min = 60}
				j += 1
			case "half":
				if j + 1 < n && toks[j + 1].s == "hour" {
					r = Sched_Rule{kind = .Interval, every_min = 30}
					j += 2
				} else {
					return
				}
			case "minute":
				return // every minute: too often for an agent
			case "week":
				// "every week" = this weekday
				r.days = 1 << uint(sched_local(z, now).wday)
				day_set = true
				j += 1
				if j < n && toks[j].s == "on" {
					if d, nj, _, okd := parse_days(toks, j + 1); okd {
						r.days = d
						j = nj
					}
				}
			case:
				if m, okp := part_of_day(x.s); okp {
					r.minute = m
					time_set = true
					j += 1
				} else if d, nj, _, okd := parse_days(toks, j); okd {
					r.days = d
					day_set = true
					j = nj
				} else {
					return
				}
			}
		} else {
			return
		}
		p.strong = true
	case "daily":
		j = i + 1
		p.strong = true
	case "nightly":
		j = i + 1
		r.minute = 22 * 60
		time_set = true
		p.strong = true
	case "hourly":
		r = Sched_Rule{kind = .Interval, every_min = 60}
		j = i + 1
		p.strong = true
	case "weekdays":
		r.days = SCHED_WEEKDAYS
		j = i + 1
		p.strong = true
	case "weekends":
		r.days = SCHED_WEEKEND
		j = i + 1
		p.strong = true
	case "on":
		j = i + 1
		if j < n && (toks[j].s == "weekdays") {
			r.days = SCHED_WEEKDAYS
			j += 1
		} else if j < n && toks[j].s == "weekends" {
			r.days = SCHED_WEEKEND
			j += 1
		} else if d, nj, plural, okd := parse_days(toks, j); okd {
			j = nj
			if plural {
				r.days = d
			} else {
				// "on monday": the next one, once
				wd := sched_local(z, now).wday
				target := 0
				for k in 0 ..< 7 do if d & (1 << uint(k)) != 0 {target = k; break}
				once_day = i64((target - wd + 7) % 7)
				if once_day == 0 do once_day = 7
			}
		} else {
			return
		}
		day_set = true
		p.strong = true
	case "tomorrow":
		once_day = 1
		j = i + 1
		p.strong = true
	case "today":
		once_day = 0
		j = i + 1
	case "tonight":
		once_day = 0
		r.minute = 21 * 60
		time_set = true
		j = i + 1
		p.strong = true
	case "in":
		// "in 20 minutes", "in 2 hours", "in an hour"
		j = i + 1
		if j + 1 >= n + 0 && j >= n do return
		v := 0
		if j < n && toks[j].kind == .Num && !toks[j].has_min && toks[j].ampm == 0 {
			v = toks[j].hour
		} else if j < n && toks[j].kind == .Word && (toks[j].s == "an" || toks[j].s == "a" || toks[j].s == "one") {
			v = 1
		} else {
			return
		}
		if j + 1 >= n do return
		mins := 0
		switch toks[j + 1].s {
		case "minutes", "minute", "mins", "min": mins = v
		case "hours", "hour", "hrs", "hr": mins = v * 60
		case: return
		}
		if mins <= 0 || mins > 7 * 1440 do return
		p.ok = true
		p.strong = true
		p.has_time = true
		p.end = j + 2
		p.rule = Sched_Rule{kind = .Once, at = now + i64(mins) * 60}
		return
	case "":
		if !lead_ok do return
		// "at 15:00, ..." alone: today, or tomorrow if that has passed
		once_day = -2
		j = i
	case:
		if lead_ok {
			once_day = -2
			j = i
		} else if _, plural, okd := day_index(w); okd && plural {
			d, nj, _, _ := parse_days(toks, i)
			r.days = d
			day_set = true
			j = nj
			p.strong = true
		} else {
			return
		}
	}

	// Trailing time: "at 9", "9am", "morning", "in the morning".
	if r.kind == .Weekly || once_day != -1 {
		if lead_ok {
			r.minute = lead_min
			time_set = true
		}
		if m, nj, okt := parse_at_time(toks, j); okt {
			r.minute = m
			time_set = true
			j = nj
		} else if j < n && toks[j].kind == .Word {
			if m2, okp := part_of_day(toks[j].s); okp && !time_set {
				r.minute = m2
				time_set = true
				j += 1
			} else if toks[j].s == "in" && j + 2 < n && toks[j + 1].s == "the" {
				if m3, okp3 := part_of_day(toks[j + 2].s); okp3 {
					r.minute = m3
					time_set = true
					j += 3
				}
			}
		}
		// "every weekday at 9" may also say the days after the time: "at 9 on weekdays"
		if !day_set && once_day == -1 && j < n && toks[j].s == "on" {
			if j + 1 < n && toks[j + 1].s == "weekdays" {
				r.days = SCHED_WEEKDAYS
				j += 2
			} else if d, nj, _, okd := parse_days(toks, j + 1); okd {
				r.days = d
				j = nj
			}
		}
	} else if r.kind == .Interval && r.every_min == 60 {
		// "every hour at :15"
		if j + 1 < n && toks[j].s == "at" && toks[j + 1].kind == .Num && toks[j + 1].minute_only && toks[j + 1].min < 60 {
			r.phase_min = toks[j + 1].min
			j += 2
		}
	}
	if once_day == -2 && !time_set do return

	if once_day != -1 {
		ln := sched_local(z, now)
		day := ln.day
		if once_day >= 0 {
			day += once_day
		}
		at := sched_local_to_utc(z, day, r.minute * 60)
		if at <= now {
			if once_day == 0 do return // "today at 9" when 9 has passed: nothing sensible to offer
			at = sched_local_to_utc(z, day + 1, r.minute * 60)
		}
		r = Sched_Rule{kind = .Once, at = at}
	}
	if !sched_rule_valid(r) do return
	p.ok = true
	p.rule = r
	p.end = j
	p.has_time = time_set || r.kind == .Interval
	return
}

Sched_Detect :: struct {
	ok:           bool,
	rule:         Sched_Rule,
	task:         string, // the prompt: the text without the schedule phrase
	phrase_start: int,    // byte range of the phrase in the text
	phrase_end:   int,
	repeat_this:  bool,   // "repeat this every morning": the task is the current chat
}

@(private = "file")
is_repeat_task :: proc(task: string) -> bool {
	t := strings.to_lower(strings.trim(task, " \t\r\n,.;:!-"), context.temp_allocator)
	switch t {
	case "", "repeat this", "repeat it", "repeat that", "run this", "run this again", "run it again",
	     "do this", "do this again", "do it again", "do that again", "repeat this chat", "repeat",
	     "again", "run this chat", "repeat this task", "run this task":
		return true
	}
	return false
}

// Whether `text` asks for a schedule, and which part is the task. It offers one only when:
//   the message starts with a phrase and a separator ("every weekday at 9, check CI"), or the phrase
//   names a time ("every weekday at 9 check CI"); or
//   the message ends with a recurring or dated phrase ("check CI every weekday at 9"), not a question.
// In an open chat a bare phrase or "repeat this every morning" repeats that chat (repeat_this).
sched_detect :: proc(text: string, now: i64, z: Sched_Zone, in_chat: bool) -> (out: Sched_Detect) {
	trimmed := strings.trim_space(text)
	if len(trimmed) < 5 || len(trimmed) > 8000 do return
	toks := sched_tokenize(text)
	n := len(toks)
	if n == 0 do return
	last := n - 1
	for last >= 0 && toks[last].kind == .Sep && (toks[last].s == "." || toks[last].s == "!") do last -= 1
	if last < 0 do return
	if toks[n - 1].kind == .Sep && toks[n - 1].s == "?" do return

	// Leading phrase.
	if p := sched_parse_phrase(toks, 0, now, z); p.ok {
		sep := p.end < n && toks[p.end].kind == .Sep && toks[p.end].s != "." && toks[p.end].s != "?"
		task_from := p.end
		if sep do task_from += 1
		rest := task_from < n ? text[toks[task_from].start:] : ""
		rest = strings.trim_space(rest)
		if p.end > last {
			// the whole message is the phrase
			if in_chat {
				return Sched_Detect{ok = true, rule = p.rule, task = "", phrase_start = toks[0].start, phrase_end = toks[min(p.end, n) - 1].end, repeat_this = true}
			}
			return
		}
		if (sep || (p.has_time && p.strong)) && len(rest) > 0 {
			rep := is_repeat_task(rest)
			if rep && !in_chat do return
			return Sched_Detect{ok = true, rule = p.rule, task = rep ? "" : rest, phrase_start = toks[0].start, phrase_end = toks[p.end - 1].end, repeat_this = rep}
		}
	}

	// Trailing phrase: the earliest start whose phrase runs to the end.
	for i in 1 ..= last {
		if toks[i].kind == .Sep do continue
		p := sched_parse_phrase(toks, i, now, z)
		if !p.ok || p.end != last + 1 || !p.strong do continue
		task := strings.trim_right(strings.trim_space(text[:toks[i].start]), " ,;:-")
		if len(task) == 0 do continue
		rep := is_repeat_task(task)
		if rep && !in_chat do return
		return Sched_Detect{ok = true, rule = p.rule, task = rep ? "" : task, phrase_start = toks[i].start, phrase_end = toks[last].end, repeat_this = rep}
	}
	return
}
