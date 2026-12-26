package diri

import "core:testing"

@(private = "file")
day :: proc(y, m, d: i64) -> i64 {return sched_days_from_civil(y, m, d)}

@(test)
test_ff_dates_typed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	today := day(2026, 12, 11) // a Friday
	Case :: struct {
		text: string,
		loc:  Locale,
		want: i64, // 0 = not a date
	}
	cases := []Case{
		{"today", .EN, today}, {"Tomorrow", .EN, today + 1}, {"hoy", .ES, today}, {"mañana", .ES, today + 1}, {"明天", .ZH, today + 1},
		{"今日", .JA, today}, {"明日", .JA, today + 1}, {"오늘", .KO, today}, {"내일", .KO, today + 1},
		{"Nov 4", .EN, day(2027, 11, 4)}, {"dec 24", .EN, day(2026, 12, 24)}, {"24 December 2027", .EN, day(2027, 12, 24)},
		{"11/4", .EN, day(2027, 11, 4)}, {"4/11", .ES, day(2027, 11, 4)}, {"11/4/28", .EN, day(2028, 11, 4)},
		{"2026-12-31", .EN, day(2026, 12, 31)}, {"2026-12-31", .ES, day(2026, 12, 31)},
		{"24 de enero", .ES, day(2027, 1, 24)}, {"12月24日", .ZH, day(2026, 12, 24)}, {"2027年1月2日", .ZH, day(2027, 1, 2)},
		{"12月24日", .JA, day(2026, 12, 24)}, {"2027年1月2日", .JA, day(2027, 1, 2)},
		{"12월 24일", .KO, day(2026, 12, 24)}, {"2027년 1월 2일", .KO, day(2027, 1, 2)},
		{"monday", .EN, today + 3}, {"Fri", .EN, today}, {"sábado", .ES, today + 1}, {"mar", .ES, today + 4}, {"3 mar", .ES, day(2027, 3, 3)},
		{"月曜", .JA, today + 3}, {"월요일", .KO, today + 3},
		{"feb 29", .EN, day(2028, 2, 29)}, {"feb 29 2027", .EN, 0}, {"2/30", .EN, 0}, {"13/1", .EN, 0},
		{"", .EN, 0}, {"soonish", .EN, 0}, {"12", .EN, 0}, {"nov", .EN, 0}, {"nov dec 3", .EN, 0},
	}
	for c in cases {
		got, ok := ff_parse_date(c.text, today, c.loc)
		testing.expectf(t, ok == (c.want != 0) && (!ok || got == c.want), "%q: %d %v, want %d", c.text, got, ok, c.want)
	}
	// Whatever it writes, it reads back, over a leap year and both year ends.
	for l in Locale do for d in day(2027, 12, 20) ..= day(2029, 1, 10) {
		s := ff_date_text(d, today, l)
		got, ok := ff_parse_date(s, today, l)
		testing.expectf(t, ok && got == d, "%v %q", l, s)
	}
}

@(test)
test_ff_times_typed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Case :: struct {
		text: string,
		want: int,
	}
	for c in ([]Case{
		{"9", 540}, {"9:30", 570}, {"930", 570}, {"1730", 1050}, {"9.05", 545}, {"9pm", 1260}, {"9:30 p.m.", 1290}, {"12am", 0}, {"12 pm", 720},
		{"21h", 1260}, {"21h15", 1275}, {"noon", 720}, {"正午", 720}, {"정오", 720}, {"자정", 0}, {"0:00", 0}, {"23:59", 1439},
		{"24:00", -1}, {"9:60", -1}, {"9:3", -1}, {"13pm", -1}, {"", -1}, {"x", -1}, {"-5", -1}, {"9:", -1}, {"99999", -1},
	}) {
		got, ok := ff_parse_time(c.text)
		testing.expectf(t, ok == (c.want >= 0) && (!ok || got == c.want), "%q: %d %v, want %d", c.text, got, ok, c.want)
	}
}

@(test)
test_ff_calendar_keys_and_edges :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	today := day(2026, 12, 11)
	c: Ff_Calendar
	key :: proc(c: ^Ff_Calendar, k: Key_Code, shift := false) -> i64 {
		_, _ = ff_cal_key(c, k, shift)
		return c.cursor
	}
	ff_cal_open(&c, day(2026, 12, 31), today, today)
	c.week_start = 1
	testing.expect_value(t, key(&c, .Right), day(2027, 1, 1)) // over the year end
	testing.expect_value(t, c.view, i64(2027 * 12))
	testing.expect_value(t, key(&c, .Home), day(2026, 12, 28)) // Monday
	testing.expect_value(t, key(&c, .End), day(2027, 1, 3)) // Sunday
	testing.expect_value(t, key(&c, .Page_Up), today) // never before today
	ff_cal_open(&c, day(2027, 1, 31), today, today)
	testing.expect_value(t, key(&c, .Page_Down), day(2027, 2, 28)) // the last day February has
	testing.expect_value(t, key(&c, .Page_Down, true), day(2028, 2, 28))
	testing.expect_value(t, key(&c, .Right), day(2028, 2, 29)) // leap day
	testing.expect_value(t, key(&c, .Down), day(2028, 3, 7))
	picked, _ := ff_cal_key(&c, .Enter, false)
	testing.expect(t, picked && c.sel == day(2028, 3, 7))

	// Every month: 42 cells in a row that hold the whole month, for either first weekday.
	for ws in 0 ..< 2 {
		c.week_start = ws
		for v in i64(2026 * 12) ..< i64(2033 * 12) {
			y, m := v / 12, v % 12 + 1
			first := ff_cal_first(&c, v)
			testing.expect_value(t, sched_weekday(first), ws)
			testing.expect(t, first <= day(y, m, 1) && first + 41 >= day(y, m, ff_days_in_month(y, m)))
		}
	}
	// A click on each cell is that day, in the order drawn.
	ff_cal_open(&c, day(2027, 3, 14), today, today) // a month with a clock change
	r := Rect{10, 10, 0, 0}
	r.w, r.h = ff_cal_size(c.cell)
	first := ff_cal_first(&c, c.view)
	for k in 0 ..< 42 {
		cr := ff_cal_cell(&c, r, k)
		d, ok := ff_cal_day_at(&c, r, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5)
		testing.expect(t, ok && d == first + i64(k))
	}
}

// A one-off at an hour the clocks skip or repeat still runs once, on that day.
@(test)
test_sched_once_across_clock_changes :: proc(t: ^testing.T) {
	// New York, 2027: forward on Mar 14 at 2:00 (7:00 UTC), back on Nov 7 at 2:00 (6:00 UTC).
	ny := Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {
		spring := sched_days_from_civil(2027, 3, 14) * 86400 + 7 * 3600
		fall := sched_days_from_civil(2027, 11, 7) * 86400 + 6 * 3600
		return t >= spring && t < fall ? -4 * 3600 : -5 * 3600
	}}
	for d in ([]i64{day(2027, 3, 13), day(2027, 3, 14), day(2027, 3, 15), day(2027, 11, 6), day(2027, 11, 7), day(2027, 11, 8), day(2026, 12, 31), day(2027, 1, 1)}) {
		for m := 0; m < 1440; m += 15 {
			at := sched_local_to_utc(ny, d, m * 60)
			l := sched_local(ny, at)
			testing.expect_value(t, l.day, d)
			skipped := d == day(2027, 3, 14) && m >= 120 && m < 180
			if !skipped do testing.expect_value(t, l.hour * 60 + l.minute, m)
			tm := sched_ed_time_of({kind = .Once, at = at}, at - 86400, ny)
			testing.expect_value(t, tm.day, d)
		}
	}
}

@(test)
test_sched_words_in_every_language :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for l in Locale do for s in Sched_Str {
		if s != .None || l != .EN do testing.expectf(t, len(SCHED_STRINGS[l][s]) > 0, "%v %v", l, s)
	}
	z := Sched_Zone{offset = proc(t: i64, _: rawptr) -> i64 {return 0}}
	now := day(2026, 12, 11) * 86400 + 8 * 3600
	Case :: struct {
		r:                  Sched_Rule,
		en, es, zh, ja, ko: string,
	}
	for c in ([]Case{
		{{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 540}, "Every weekday at 9:00", "De lunes a viernes a las 9:00", "工作日 9:00", "平日 9:00", "평일 9:00"},
		{{kind = .Weekly, days = 0b0001010, minute = 540}, "Every Mon and Wed at 9:00", "Cada lunes y miércoles a las 9:00", "每周一、周三 9:00", "毎週月曜、水曜 9:00", "매주 월, 수 9:00"},
		{{kind = .Interval, every_min = 120}, "Every 2 hours", "Cada 2 horas", "每 2 小时", "2 時間ごと", "2시간마다"},
		{{kind = .Interval, every_min = 60, phase_min = 15}, "Every hour at :15", "Cada hora a las :15", "每小时 :15", "毎時 :15", "매시간 :15"},
		{{kind = .Interval, every_min = 60, mins = 1 | 1 << 25}, "Every hour at :00 and :25", "Cada hora a las :00 y :25", "每小时 :00、:25", "毎時 :00、:25", "매시간 :00, :25"},
		{{kind = .Once, at = now + 13 * 86400 + 3600}, "Once, Thu, Dec 24 at 9:00", "Una vez, jue, 24 dic a las 9:00", "单次，12月24日 周四 9:00", "1 回のみ、12月24日 (木) 9:00", "한 번, 12월 24일 (목) 9:00"},
	}) {
		testing.expect_value(t, sched_rule_words(c.r, now, z, .EN), c.en)
		testing.expect_value(t, sched_rule_words(c.r, now, z, .ES), c.es)
		testing.expect_value(t, sched_rule_words(c.r, now, z, .ZH), c.zh)
		testing.expect_value(t, sched_rule_words(c.r, now, z, .JA), c.ja)
		testing.expect_value(t, sched_rule_words(c.r, now, z, .KO), c.ko)
	}
	testing.expect_value(t, sched_when_words(now + 600, now, z, .EN), "in 10 min")
	testing.expect_value(t, sched_when_words(now + 86400, now, z, .ES), "mañana 8:00")
	testing.expect_value(t, sched_when_words(now + 40 * 86400, now, z, .EN), "Jan 20, 2027, 8:00")
	testing.expect_value(t, sched_when_words(now + 600, now, z, .JA), "10 分後")
	testing.expect_value(t, sched_when_words(now + 86400, now, z, .JA), "明日 8:00")
	testing.expect_value(t, sched_when_words(now + 40 * 86400, now, z, .JA), "2027年1月20日 8:00")
	testing.expect_value(t, sched_when_words(now + 600, now, z, .KO), "10분 후")
	testing.expect_value(t, sched_when_words(now + 86400, now, z, .KO), "내일 8:00")
	testing.expect_value(t, sched_when_words(now + 40 * 86400, now, z, .KO), "2027년 1월 20일 8:00")
}
