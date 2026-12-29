package diri

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

// Form controls after Fluid Functionalism (fluidfunctionalism.com, MIT, see NOTICE): a grouped card,
// a checkbox, a calendar, a date and a time you can type or pick, and a plain menu. They are drawn
// here with the app's theme and springs; a screen keeps their state and gives them rects and events.
//
// Days are local calendar day numbers (sched_days_from_civil), never instants, so a month with a
// clock change draws like any other.

// Springs that respect Reduce Motion: the value is simply there.
ff_spring :: proc(s: ^Spring, dt, duration: f32) -> bool {
	if g_marks_still {
		s.value = s.target
		s.vel = 0
		return false
	}
	return spring_step(s, dt, duration)
}

ff_hover_step :: proc(h: ^Fluid_Hover, dt: f32) -> bool {
	if !g_marks_still do return fluid_hover_step(h, dt)
	for s in ([5]^Spring{&h.x, &h.y, &h.w, &h.h, &h.opacity}) do s.value, s.vel = s.target, 0
	return false
}

ff_alpha :: proc(c: Color, a: f32) -> Color {return Color{c[0], c[1], c[2], c[3] * a}}

// ── Grouped card ─────────────────────────────────────────────────────────────
// Rows in one surface. A single highlight glides between the rows that can be clicked, and the
// hairlines it touches step aside.

FF_CARD_RADIUS :: f32(14)
FF_CARD_PAD :: f32(16)

ff_card :: proc(dl: ^Draw_List, r: Rect, th: ^Theme) {
	draw_rect(dl, r, surface_color(th, 2), FF_CARD_RADIUS, th.border, 1)
}

ff_card_row_highlight :: proc(r: Rect) -> Rect {return rect_inset(r, 4)}

ff_card_divider :: proc(dl: ^Draw_List, card: Rect, y: f32, h: ^Fluid_Hover, th: ^Theme) {
	a: f32 = 0.6
	if h != nil && y >= h.y.value - 6 && y <= h.y.value + h.h.value + 6 do a *= 1 - clamp(h.opacity.value, 0, 1)
	if a > 0.01 do draw_rect(dl, Rect{card.x + FF_CARD_PAD, y, card.w - FF_CARD_PAD * 2, 1}, ff_alpha(th.border, a))
}

// ── Checkbox ─────────────────────────────────────────────────────────────────

Ff_Check :: struct {
	t:    f32, // how much of the tick is drawn
	init: bool,
}

FF_FOCUS :: Color{0.42, 0.592, 1, 1} // #6B97FF, for the keyboard's focus only

// A 16 pt box. Its tick runs along its own path: both of its strokes
// lie at 45 degrees, so revealing it left to right is the same thing.
ff_checkbox :: proc(dl: ^Draw_List, r: Rect, st: ^Ff_Check, on, hov, focus: bool, th: ^Theme, dt: f32) -> bool {
	want: f32 = on ? 1 : 0
	if !st.init || g_marks_still {
		st.t = want
		st.init = true
	} else if st.t < want {
		st.t = min(1, st.t + dt / 0.08)
	} else if st.t > want {
		st.t = max(0, st.t - dt / 0.04)
	}
	draw_rect(dl, r, {}, 5, hov ? ff_alpha(th.text, 0.40) : th.border_strong, 1.5)
	if focus do draw_rect(dl, rect_inset(r, -2.5), {}, 7.5, FF_FOCUS, 1.5)
	if st.t > 0 {
		p := on ? 1 - (1 - st.t) * (1 - st.t) : st.t * st.t
		old := clip_push(dl, Rect{r.x - 1, r.y - 1, (r.w + 2) * p, r.h + 2})
		draw_ui_icon(dl, .Check, r.x + r.w * 0.5, r.y + r.h * 0.5, 12, th.text)
		dl.clip = old
	}
	return st.t != want
}

// ── Words ────────────────────────────────────────────────────────────────────

FF_DAYS := [Locale][7]string {
	.EN = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"},
	.ES = {"dom", "lun", "mar", "mié", "jue", "vie", "sáb"},
	.ZH = {"周日", "周一", "周二", "周三", "周四", "周五", "周六"},
	.JA = {"日曜", "月曜", "火曜", "水曜", "木曜", "金曜", "土曜"},
	.KO = {"일요일", "월요일", "화요일", "수요일", "목요일", "금요일", "토요일"},
}
FF_DAYS_MIN := [Locale][7]string {
	.EN = {"Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"},
	.ES = {"do", "lu", "ma", "mi", "ju", "vi", "sá"},
	.ZH = {"日", "一", "二", "三", "四", "五", "六"},
	.JA = {"日", "月", "火", "水", "木", "金", "土"},
	.KO = {"일", "월", "화", "수", "목", "금", "토"},
}
FF_DAYS_LONG := [Locale][7]string {
	.EN = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"},
	.ES = {"domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado"},
	.ZH = {"星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"},
	.JA = {"日曜日", "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日"},
	.KO = {"일요일", "월요일", "화요일", "수요일", "목요일", "금요일", "토요일"},
}
FF_MONTHS := [Locale][12]string {
	.EN = {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"},
	.ES = {"ene", "feb", "mar", "abr", "may", "jun", "jul", "ago", "sep", "oct", "nov", "dic"},
	.ZH = {"1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月"},
	.JA = {"1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月"},
	.KO = {"1월", "2월", "3월", "4월", "5월", "6월", "7월", "8월", "9월", "10월", "11월", "12월"},
}
FF_MONTHS_LONG := [Locale][12]string {
	.EN = {"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"},
	.ES = {"enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre"},
	.ZH = {"1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月"},
	.JA = {"1月", "2月", "3月", "4月", "5月", "6月", "7月", "8月", "9月", "10月", "11月", "12月"},
	.KO = {"1월", "2월", "3월", "4월", "5월", "6월", "7월", "8월", "9월", "10월", "11월", "12월"},
}

// "Fri, Dec 12", with the year when it isn't this one.
ff_date_text :: proc(day, today: i64, loc: Locale) -> string {
	y, m, d := sched_civil_from_days(day)
	ty, _, _ := sched_civil_from_days(today)
	wd := sched_weekday(day)
	w := FF_DAYS[loc][wd]
	mo := FF_MONTHS[loc][m - 1]
	switch loc {
	case .EN: return y == ty ? fmt.tprintf("%s, %s %d", w, mo, d) : fmt.tprintf("%s, %s %d, %d", w, mo, d, y)
	case .ES: return y == ty ? fmt.tprintf("%s, %d %s", w, d, mo) : fmt.tprintf("%s, %d %s %d", w, d, mo, y)
	case .ZH: return y == ty ? fmt.tprintf("%d月%d日 %s", m, d, w) : fmt.tprintf("%d年%d月%d日 %s", y, m, d, w)
	case .JA: return y == ty ? fmt.tprintf("%d月%d日 (%s)", m, d, FF_DAYS_MIN[.JA][wd]) : fmt.tprintf("%d年%d月%d日 (%s)", y, m, d, FF_DAYS_MIN[.JA][wd])
	case .KO: return y == ty ? fmt.tprintf("%d월 %d일 (%s)", m, d, FF_DAYS_MIN[.KO][wd]) : fmt.tprintf("%d년 %d월 %d일 (%s)", y, m, d, FF_DAYS_MIN[.KO][wd])
	}
	return ""
}

ff_month_text :: proc(view: i64, loc: Locale) -> string {
	y, m := sched_floor_div(view, 12), view %% 12
	switch loc {
	case .EN: return fmt.tprintf("%s %d", FF_MONTHS_LONG[.EN][m], y)
	case .ES: return fmt.tprintf("%s de %d", FF_MONTHS_LONG[.ES][m], y)
	case .ZH, .JA: return fmt.tprintf("%d年%d月", y, m + 1)
	case .KO: return fmt.tprintf("%d년 %d월", y, m + 1)
	}
	return ""
}

ff_days_in_month :: proc(y, m: i64) -> i64 {
	ny, nm := m == 12 ? y + 1 : y, m == 12 ? 1 : m + 1
	return sched_days_from_civil(ny, nm, 1) - sched_days_from_civil(y, m, 1)
}

// ── Typed dates and times ────────────────────────────────────────────────────

// "today", "tomorrow", "fri", "Nov 4", "4 nov 2027", "11/4", "2026-11-04", "11月4日", and what
// ff_date_text writes. A date without a year is the next one that isn't past. Day comes first in
// "4/11" for Spanish.
ff_parse_date :: proc(text: string, today: i64, loc: Locale) -> (day: i64, ok: bool) {
	s := strings.to_lower(strings.trim_space(text), context.temp_allocator)
	if len(s) == 0 do return 0, false
	for w in ([]string{"today", "hoy", "今天", "今日", "오늘"}) do if s == w do return today, true
	for w in ([]string{"tomorrow", "mañana", "manana", "明天", "明日", "내일"}) do if s == w do return today + 1, true

	ty, _, _ := sched_civil_from_days(today)
	nums: [4]i64
	digits: [4]int
	n := 0
	month: i64 = 0
	wday := -1
	mar := false
	i := 0
	for i < len(s) {
		c := s[i]
		if c >= '0' && c <= '9' {
			j := i
			v: i64 = 0
			for j < len(s) && s[j] >= '0' && s[j] <= '9' {
				if j - i >= 4 do return 0, false
				v = v * 10 + i64(s[j] - '0')
				j += 1
			}
			if n >= 3 do return 0, false
			nums[n], digits[n] = v, j - i
			n += 1
			i = j
			continue
		}
		if c == ' ' || c == ',' || c == '.' || c == '/' || c == '-' || c == '(' || c == ')' {
			i += 1
			continue
		}
		j := i
		for j < len(s) && !(s[j] >= '0' && s[j] <= '9') && s[j] != ' ' && s[j] != ',' && s[j] != '.' && s[j] != '/' && s[j] != '-' && s[j] != '(' && s[j] != ')' do j += 1
		w := s[i:j]
		i = j
		switch w {
		case "de", "del", "of", "年", "月", "日", "년", "월", "일", "st", "nd", "rd", "th", "号": continue
		}
		hit := false
		for l in Locale {
			if l != .EN && l != .ES do continue
			for name, k in FF_MONTHS_LONG[l] {
				if len(w) >= 3 && strings.has_prefix(strings.to_lower(name, context.temp_allocator), w) && !hit {
					if month != 0 && !(mar && loc == .ES) do return 0, false // "mar, 2 ene": that mar was martes
					mar = w == "mar"
					month, hit = i64(k) + 1, true
				}
			}
		}
		for l in Locale {
			if hit do break
			for name, k in FF_DAYS_LONG[l] {
				short := strings.to_lower(FF_DAYS[l][k], context.temp_allocator)
				full := strings.to_lower(name, context.temp_allocator)
				min_ := (l == .JA || l == .KO) ? FF_DAYS_MIN[l][k] : ""
				if w == short || ((l == .EN || l == .ES) && len(w) >= 3 && strings.has_prefix(full, w)) || w == full || (len(min_) > 0 && w == min_) {
					wday, hit = k, true
					break
				}
			}
		}
		if !hit do return 0, false
	}
	if n == 0 {
		if mar && loc == .ES do month, wday = 0, 2
		if month != 0 || wday < 0 do return 0, false
		return today + i64((wday - sched_weekday(today) + 7) %% 7), true
	}
	y: i64 = -1
	m, d: i64
	switch {
	case month != 0:
		if n > 2 do return 0, false
		m = month
		if n == 2 && digits[0] == 4 {y, d = nums[0], nums[1]} else {
			d = nums[0]
			if n == 2 do y = nums[1]
		}
	case n == 3 && digits[0] == 4: y, m, d = nums[0], nums[1], nums[2]
	case n >= 2:
		m, d = nums[0], nums[1]
		if loc == .ES do m, d = d, m
		if n == 3 do y = nums[2]
	case: return 0, false
	}
	if y >= 0 && y < 100 do y += 2000
	if m < 1 || m > 12 || d < 1 || (y >= 0 && (y < 1970 || y > 9999)) do return 0, false
	if y >= 0 {
		if d > ff_days_in_month(y, m) do return 0, false
		return sched_days_from_civil(y, m, d), true
	}
	for k in i64(0) ..< 9 { // Feb 29 can be eight years away
		if d > ff_days_in_month(ty + k, m) do continue
		v := sched_days_from_civil(ty + k, m, d)
		if v >= today do return v, true
	}
	return 0, false
}

// "9", "9:30", "930", "9.30", "9pm", "9:30 p.m.", "21h", "noon" as a minute of the day.
ff_parse_time :: proc(text: string) -> (minute: int, ok: bool) {
	s := strings.to_lower(strings.trim_space(text), context.temp_allocator)
	s, _ = strings.remove_all(s, " ", context.temp_allocator)
	switch s {
	case "noon", "mediodía", "mediodia", "中午", "正午", "정오": return 720, true
	case "midnight", "medianoche", "午夜", "자정": return 0, true
	}
	pm, am := false, false
	for suf in ([]string{"p.m.", "pm", "p"}) do if strings.has_suffix(s, suf) {
		s, pm = s[:len(s) - len(suf)], true
		break
	}
	if !pm do for suf in ([]string{"a.m.", "am", "a"}) do if strings.has_suffix(s, suf) {
		s, am = s[:len(s) - len(suf)], true
		break
	}
	if len(s) == 0 do return 0, false
	h, m := 0, 0
	if k := strings.index_any(s, ":.h"); k >= 0 {
		v, okh := strconv.parse_int(s[:k], 10)
		if !okh || k > 2 do return 0, false
		h = v
		if rest := s[k + 1:]; len(rest) > 0 {
			w, okm := strconv.parse_int(rest, 10)
			if !okm || len(rest) != 2 do return 0, false
			m = w
		} else if s[k] != 'h' do return 0, false
	} else {
		v, okv := strconv.parse_int(s, 10)
		if !okv || len(s) > 4 do return 0, false
		if len(s) <= 2 do h = v
		else do h, m = v / 100, v % 100
	}
	for c in s do if c == '-' || c == '+' || c == '_' do return 0, false
	if pm || am {
		if h < 1 || h > 12 do return 0, false
		h = h % 12 + (pm ? 12 : 0)
	}
	if h > 23 || m > 59 do return 0, false
	return h * 60 + m, true
}

ff_time_text :: proc(minute: int) -> string {return fmt.tprintf("%d:%02d", minute / 60, minute % 60)}

// ── Calendar ─────────────────────────────────────────────────────────────────

when ODIN_OS == .Darwin {
	foreign import ff_corefoundation "system:CoreFoundation.framework"
	@(default_calling_convention = "c")
	foreign ff_corefoundation {
		CFCalendarCopyCurrent :: proc() -> rawptr ---
		CFCalendarGetFirstWeekday :: proc(cal: rawptr) -> int ---
		@(link_name = "CFRelease")
		ff_cf_release :: proc(ref: rawptr) ---
	}
}

// 0 = Sunday, as the Mac's region settings have it.
ff_week_start :: proc() -> int {
	when ODIN_OS == .Darwin {
		c := CFCalendarCopyCurrent()
		if c == nil do return 0
		defer ff_cf_release(c)
		return clamp(CFCalendarGetFirstWeekday(c) - 1, 0, 6)
	} else do return 0
}

FF_CAL_HEAD :: f32(36)
FF_CAL_WEEK :: f32(26)
FF_CAL_PAD :: f32(10)

Ff_Calendar :: struct {
	view:       i64, // year * 12 + month - 1
	prev:       i64, // the month sliding out
	slide:      Spring, // 1 -> 0 while the month changes
	dir:        f32,
	sel:        i64,
	cursor:     i64, // the day the arrow keys are on
	min_day:    i64, // earlier days can't be picked
	today:      i64,
	week_start: int,
	keys:       bool, // the arrow keys moved last: show where they are
	cell:       f32,
	hover:      Fluid_Hover,
	ring:       Fluid_Hover,
}

ff_cal_month_of :: proc(day: i64) -> i64 {
	y, m, _ := sched_civil_from_days(day)
	return y * 12 + m - 1
}

ff_cal_open :: proc(c: ^Ff_Calendar, sel, today, min_day: i64, cell: f32 = 36) {
	c^ = Ff_Calendar{view = ff_cal_month_of(sel), sel = sel, cursor = sel, today = today, min_day = min_day, week_start = ff_week_start(), cell = cell}
	c.prev = c.view
}

ff_cal_size :: proc(cell: f32) -> (w, h: f32) {
	return cell * 7 + FF_CAL_PAD * 2, FF_CAL_HEAD + FF_CAL_WEEK + cell * 6 + FF_CAL_PAD * 2
}

ff_cal_show :: proc(c: ^Ff_Calendar, view: i64) {
	if view == c.view do return
	c.prev = c.view
	c.dir = view > c.view ? 1 : -1
	c.view = view
	c.slide = Spring{value = 1}
	c.hover.opacity = {}
	c.ring.opacity = {}
}

// The same day `months` later, or the last one that month has.
ff_add_months :: proc(day, months: i64) -> i64 {
	_, _, d := sched_civil_from_days(day)
	v := ff_cal_month_of(day) + months
	y, m := sched_floor_div(v, 12), v %% 12 + 1
	return sched_days_from_civil(y, m, min(d, ff_days_in_month(y, m)))
}

// First cell of the six weeks the month is drawn in.
ff_cal_first :: proc(c: ^Ff_Calendar, view: i64) -> i64 {
	first := sched_days_from_civil(sched_floor_div(view, 12), view %% 12 + 1, 1)
	return first - i64((sched_weekday(first) - c.week_start + 7) % 7)
}

ff_cal_key :: proc(c: ^Ff_Calendar, key: Key_Code, shift: bool) -> (picked, used: bool) {
	col := i64((sched_weekday(c.cursor) - c.week_start + 7) % 7)
	to := c.cursor
	#partial switch key {
	case .Left:      to -= 1
	case .Right:     to += 1
	case .Up:        to -= 7
	case .Down:      to += 7
	case .Home:      to -= col
	case .End:       to += 6 - col
	case .Page_Up:   to = ff_add_months(to, shift ? -12 : -1)
	case .Page_Down: to = ff_add_months(to, shift ? 12 : 1)
	case .Enter:
		if c.cursor < c.min_day do return false, true
		c.sel = c.cursor
		return true, true
	case: return false, false
	}
	c.cursor = max(to, c.min_day)
	c.keys = true
	ff_cal_show(c, ff_cal_month_of(c.cursor))
	return false, true
}

ff_cal_nav_rect :: proc(r: Rect, dir: int) -> Rect {
	x := r.x + r.w - FF_CAL_PAD - 28 - (dir < 0 ? 30 : 0)
	return Rect{x, r.y + FF_CAL_PAD + 2, 28, 28}
}

ff_cal_cell :: proc(c: ^Ff_Calendar, r: Rect, k: int) -> Rect {
	return Rect{r.x + FF_CAL_PAD + f32(k % 7) * c.cell, r.y + FF_CAL_PAD + FF_CAL_HEAD + FF_CAL_WEEK + f32(k / 7) * c.cell, c.cell, c.cell}
}

ff_cal_day_at :: proc(c: ^Ff_Calendar, r: Rect, x, y: f32) -> (day: i64, ok: bool) {
	first := ff_cal_first(c, c.view)
	for k in 0 ..< 42 {
		d := first + i64(k)
		if rect_contains(ff_cal_cell(c, r, k), x, y) do return d, d >= c.min_day
	}
	return 0, false
}

ff_cal_press :: proc(c: ^Ff_Calendar, r: Rect, x, y: f32) -> (picked: bool) {
	c.keys = false
	for d in ([2]int{-1, 1}) do if rect_contains(ff_cal_nav_rect(r, d), x, y) {
		ff_cal_show(c, c.view + i64(d))
		return false
	}
	day, ok := ff_cal_day_at(c, r, x, y)
	if !ok do return false
	c.sel, c.cursor = day, day
	return true
}

@(private = "file")
cal_month :: proc(dl: ^Draw_List, c: ^Ff_Calendar, r: Rect, view: i64, dx: f32, hot: i64, loc: Locale, th: ^Theme) {
	first := ff_cal_first(c, view)
	for k in 0 ..< 42 {
		d := first + i64(k)
		cr := ff_cal_cell(c, r, k)
		cr.x += dx
		_, _, md := sched_civil_from_days(d)
		col := th.text
		inside := ff_cal_month_of(d) == view
		if !inside do col = th.text_muted
		if d < c.min_day do col = ff_alpha(th.text_muted, 0.45)
		sel := d == c.sel && inside
		rad := c.cell * 0.28
		if sel {
			draw_rect(dl, rect_inset(cr, 1), th.primary_bg, rad)
			if hot == d do draw_rect(dl, rect_inset(cr, 2), {}, rad - 1, ff_alpha(th.primary_fg, 0.40), 1)
			col = th.primary_fg
		}
		nb: [4]u8
		draw_text_center(dl, fmt.bprintf(nb[:], "%d", md), cr, 13, col, d == c.today || sel ? .Semibold : .Regular)
	}
}

ff_cal_draw :: proc(dl: ^Draw_List, c: ^Ff_Calendar, r: Rect, loc: Locale, mx, my: f32, live: bool, th: ^Theme, dt: f32) -> (anim: bool) {
	draw_text_ellipsized(dl, ff_month_text(c.view, loc), r.x + FF_CAL_PAD + 10, Rect{r.x, r.y + FF_CAL_PAD, r.w, 32}, r.w - 100, 13.5, th.text, .Medium)
	for d in ([2]int{-1, 1}) {
		nr := ff_cal_nav_rect(r, d)
		hov := live && rect_contains(nr, mx, my)
		if hov do draw_rect(dl, nr, th.hover_fill, 8)
		draw_ui_icon(dl, d < 0 ? .Chevron_Left : .Chevron_Right, nr.x + 14, nr.y + 14, 13, hov ? th.text : th.text_secondary)
	}
	for k in 0 ..< 7 {
		wr := Rect{r.x + FF_CAL_PAD + f32(k) * c.cell, r.y + FF_CAL_PAD + FF_CAL_HEAD, c.cell, FF_CAL_WEEK}
		draw_text_center(dl, FF_DAYS_MIN[loc][(c.week_start + k) % 7], wr, 11.5, th.text_muted, .Regular)
	}
	anim |= ff_spring(&c.slide, dt, 0.16)
	hot: i64 = min(i64)
	hr: Rect
	if live && !c.keys && c.slide.value == 0 {
		if d, ok := ff_cal_day_at(c, r, mx, my); ok {
			hot = d
			hr = rect_inset(ff_cal_cell(c, r, int(d - ff_cal_first(c, c.view))), 1)
		}
	}
	fluid_hover_target(&c.hover, hr, hot != min(i64))
	anim |= ff_hover_step(&c.hover, dt)
	draw_fluid_hover(dl, &c.hover, th.hover_fill, c.cell * 0.28)

	grid := Rect{r.x + FF_CAL_PAD - 3, r.y + FF_CAL_PAD + FF_CAL_HEAD + FF_CAL_WEEK - 3, c.cell * 7 + 6, c.cell * 6 + 6}
	old := clip_push(dl, grid)
	w := grid.w
	if c.slide.value > 0.001 do cal_month(dl, c, r, c.prev, -c.dir * w * (1 - c.slide.value), hot, loc, th)
	cal_month(dl, c, r, c.view, c.dir * w * c.slide.value, hot, loc, th)
	dl.clip = old

	// Where the keyboard is, and only for the keyboard.
	kr := rect_inset(ff_cal_cell(c, r, clamp(int(c.cursor - ff_cal_first(c, c.view)), 0, 41)), -1)
	fluid_hover_target(&c.ring, kr, c.keys && c.slide.value == 0)
	anim |= ff_hover_step(&c.ring, dt)
	if a := c.ring.opacity.value; a > 0.01 {
		draw_rect(dl, Rect{c.ring.x.value, c.ring.y.value, c.ring.w.value, c.ring.h.value}, {}, c.cell * 0.28 + 2, ff_alpha(FF_FOCUS, a), 1.5)
	}
	return
}

// ── List popup: a menu, or the times of a day ────────────────────────────────

FF_LIST_ROW :: f32(30)
FF_LIST_PAD :: f32(4)
FF_LIST_MAX_H :: f32(240)

Ff_List :: struct {
	n:      int,
	cur:    int, // what is chosen now, -1 = nothing
	at:     int, // highlighted row, -1 = none
	scroll: f32,
	hover:  Fluid_Hover,
}

ff_list_open :: proc(l: ^Ff_List, n, cur: int, max_h := FF_LIST_MAX_H) {
	l^ = Ff_List{n = n, cur = cur, at = cur}
	l.scroll = clamp(f32(cur) * FF_LIST_ROW - max_h * 0.5 + FF_LIST_ROW, 0, ff_list_max_scroll(l, max_h))
}

ff_list_h :: proc(n: int, max_h := FF_LIST_MAX_H) -> f32 {return min(f32(n) * FF_LIST_ROW + FF_LIST_PAD * 2, max_h)}

ff_list_max_scroll :: proc(l: ^Ff_List, h: f32) -> f32 {return max(0, f32(l.n) * FF_LIST_ROW + FF_LIST_PAD * 2 - h)}

ff_list_row :: proc(l: ^Ff_List, r: Rect, i: int) -> Rect {
	return Rect{r.x + FF_LIST_PAD, r.y + FF_LIST_PAD + f32(i) * FF_LIST_ROW - l.scroll, r.w - FF_LIST_PAD * 2, FF_LIST_ROW}
}

ff_list_at :: proc(l: ^Ff_List, r: Rect, x, y: f32) -> int {
	if !rect_contains(r, x, y) do return -1
	for i in 0 ..< l.n do if rect_contains(ff_list_row(l, r, i), x, y) do return i
	return -1
}

ff_list_reveal :: proc(l: ^Ff_List, i: int, h: f32) {
	if i < 0 do return
	top := f32(i) * FF_LIST_ROW
	l.scroll = clamp(l.scroll, top + FF_LIST_ROW + FF_LIST_PAD * 2 - h, top)
	l.scroll = clamp(l.scroll, 0, ff_list_max_scroll(l, h))
}

ff_list_key :: proc(l: ^Ff_List, key: Key_Code, h: f32) -> (used: bool) {
	if l.n == 0 do return false
	#partial switch key {
	case .Down:      l.at = l.at < 0 ? 0 : min(l.n - 1, l.at + 1)
	case .Up:        l.at = l.at < 0 ? l.n - 1 : max(0, l.at - 1)
	case .Home:      l.at = 0
	case .End:       l.at = l.n - 1
	case .Page_Down: l.at = min(l.n - 1, max(0, l.at) + 7)
	case .Page_Up:   l.at = max(0, l.at - 7)
	case: return false
	}
	ff_list_reveal(l, l.at, h)
	return true
}

// `centred` lines the labels up in the middle (times); a menu ticks the current row instead.
ff_list_draw :: proc(dl: ^Draw_List, l: ^Ff_List, r: Rect, label: proc(i: int) -> string, th: ^Theme, dt: f32, times := false) -> (anim: bool) {
	old := clip_push(dl, rect_inset(r, 1))
	defer dl.clip = old
	fade := scroll_fade_push(dl, r, l.scroll, f32(l.n) * FF_LIST_ROW + FF_LIST_PAD * 2)
	defer dl.fade = fade
	fluid_hover_target(&l.hover, l.at >= 0 ? ff_list_row(l, Rect{r.x, l.scroll, r.w, r.h}, l.at) : {}, l.at >= 0)
	anim |= ff_hover_step(&l.hover, dt)
	h := l.hover // glides in the list's own space, so scrolling doesn't drag it
	h.y.value += r.y - l.scroll
	draw_fluid_hover(dl, &h, th.hover_fill, 9)
	i0 := clamp(int(l.scroll / FF_LIST_ROW) - 1, 0, l.n)
	i1 := min(l.n, i0 + int(math.ceil(r.h / FF_LIST_ROW)) + 3)
	for i in i0 ..< i1 {
		rr := ff_list_row(l, r, i)
		on := i == l.cur
		draw_text_ellipsized(dl, label(i), rr.x + 12, rr, rr.w - (times ? 16 : 36), 13, on || i == l.at ? th.text : th.text_secondary, on && times ? .Semibold : .Regular)
		if on && !times do draw_check_icon(dl, rr.x + rr.w - 14, rr.y + rr.h * 0.5, th.text_secondary)
	}
	return
}

// Popup surface: opens from 96 % of its height, away from the control it belongs to.
ff_popup_surface :: proc(dl: ^Draw_List, r, trigger: Rect, open: f32, th: ^Theme) {
	s := 0.96 + 0.04 * clamp(open, 0, 1)
	sr := r
	sr.h = r.h * s
	if r.y < trigger.y do sr.y = r.y + r.h - sr.h
	draw_surface(dl, sr, 4, 12, th, 2)
	fill := surface_color(th, 4)
	fill[3] = 1
	draw_rect(dl, sr, fill, 12, th.border, 1)
}

// ── Text ─────────────────────────────────────────────────────────────────────

FF_SEL_DARK :: Color{0.28, 0.56, 0.98, 0.36}
FF_SEL_LIGHT :: Color{0.20, 0.50, 0.96, 0.24}

ff_field_box :: proc(dl: ^Draw_List, r: Rect, focused, hov: bool, th: ^Theme, radius: f32 = 10) {
	if theme_skin(th).input_style == .Luna_Box {
		luna_draw_field(dl, r, focused)
		return
	}
	draw_rect(dl, r, surface_color(th, th.dark ? 1 : 2), radius, focused ? th.border_strong : hov ? th.border_strong : th.border, 1)
}

// One line with a real caret and selection. Text wider than the box scrolls with the caret.
// Returns the x the text starts at, for ff_line_index.
ff_line_draw :: proc(dl: ^Draw_List, r: Rect, f: ^Text_Field, placeholder: string, focused: bool, th: ^Theme, out_ime: ^[4]f32, pt: f32 = 13.5, style := Font_Style.Regular) -> (x0: f32) {
	old := clip_push(dl, Rect{r.x - 1, r.y, r.w + 2, r.h})
	defer dl.clip = old
	txt, marked := field_str(f), field_marked(f)
	ch := pt + 4
	cy := r.y + (r.h - ch) * 0.5
	if len(txt) == 0 && len(marked) == 0 {
		px := r.x + (focused ? 3.5 : 0.0)
		draw_text_ellipsized(dl, placeholder, px, r, max(0, r.w - (px - r.x)), pt, th.text_muted, style)
		if focused {
			if caret_visible(r.x, cy, 1.5, ch) do draw_rect(dl, Rect{r.x, cy, 1.5, ch}, ff_alpha(th.text, 0.8), 0.75)
			out_ime^ = {r.x, cy, 2, ch}
		}
		return r.x
	}
	if !focused {
		draw_text_ellipsized(dl, txt, r.x, r, r.w, pt, th.text, style)
		return r.x
	}
	c := field_cursor(f)
	cx := measure_text(txt[:c], pt, style) + measure_text(marked, pt, style)
	x0 = r.x - max(0, cx - (r.w - 4))
	lo, hi, has := field_sel_range(f)
	show_sel := has && len(marked) == 0
	if show_sel {
		a, b := measure_text(txt[:lo], pt, style), measure_text(txt[:hi], pt, style)
		draw_rect(dl, Rect{x0 + a, cy - 1, b - a, ch + 2}, th.dark ? FF_SEL_DARK : FF_SEL_LIGHT, 3)
	}
	x := x0 + draw_text_centered_y(dl, txt[:c], x0, r, pt, th.text, style)
	if len(marked) > 0 {
		w := draw_text_centered_y(dl, marked, x, r, pt, th.text, style)
		draw_rect(dl, Rect{x, cy + ch, w, 1}, ff_alpha(th.text, 0.8))
		x += w
	}
	draw_text_centered_y(dl, txt[c:], x, r, pt, th.text, style)
	if !show_sel && caret_visible(x, cy, 1.5, ch) do draw_rect(dl, Rect{x, cy, 1.5, ch}, ff_alpha(th.text, 0.8), 0.75)
	out_ime^ = {x, cy, 2, ch}
	return
}

// The byte boundary of `s` nearest to `x` from its start.
ff_text_index :: proc(s: string, x, pt: f32, style := Font_Style.Regular) -> int {
	if x <= 0 do return 0
	prev: f32 = 0
	i := 0
	for i < len(s) {
		n := i + 1
		for n < len(s) && (s[n] & 0xC0) == 0x80 do n += 1
		w := measure_text(s[:n], pt, style)
		if x < (prev + w) * 0.5 do return i
		prev = w
		i = n
	}
	return len(s)
}

FF_AREA_PT :: f32(13.5)
FF_AREA_LINE :: f32(21)

ff_area_height :: proc(text: string, w: f32) -> f32 {
	lines := make([dynamic]Composer_Wrapped_Line, 0, 64, context.temp_allocator)
	composer_wrap_lines(text, w, FF_AREA_PT, &lines)
	return f32(max(1, len(lines))) * FF_AREA_LINE
}

// Text of any length, as tall as it is; the page around it scrolls. Returns the caret's rect.
ff_area_draw :: proc(dl: ^Draw_List, r: Rect, f: ^Text_Field, placeholder: string, focused: bool, th: ^Theme, out_ime: ^[4]f32) -> (caret: Rect) {
	txt, marked := field_str(f), field_marked(f)
	if len(txt) == 0 && len(marked) == 0 {
		lr := Rect{r.x, r.y, r.w, FF_AREA_LINE}
		_ = ff_line_draw(dl, lr, f, placeholder, focused, th, out_ime, FF_AREA_PT)
		return lr
	}
	c := field_cursor(f)
	full := len(marked) > 0 ? fmt.tprintf("%s%s%s", txt[:c], marked, txt[c:]) : txt
	at := c + len(marked)
	lines := make([dynamic]Composer_Wrapped_Line, 0, 64, context.temp_allocator)
	composer_wrap_lines(full, r.w, FF_AREA_PT, &lines)
	lo, hi, has := field_sel_range(f)
	has &&= focused && len(marked) == 0
	for ln, i in lines {
		lr := Rect{r.x, r.y + f32(i) * FF_AREA_LINE, r.w, FF_AREA_LINE}
		on := at >= ln.start && at <= ln.end && !(at == ln.end && i + 1 < len(lines) && lines[i + 1].start == at)
		if on {
			caret = Rect{r.x + measure_text(full[ln.start:at], FF_AREA_PT, .Regular), lr.y + 2, 1.5, FF_AREA_LINE - 4}
		}
		if dl.clip.h > 0 && (lr.y > dl.clip.y + dl.clip.h || lr.y + lr.h < dl.clip.y) do continue
		if has && hi > ln.start && lo <= ln.end {
			a := measure_text(full[ln.start:clamp(lo, ln.start, ln.end)], FF_AREA_PT, .Regular)
			b := measure_text(full[ln.start:clamp(hi, ln.start, ln.end)], FF_AREA_PT, .Regular)
			if hi > ln.end do b += 5 // the line break is selected too
			if b > a do draw_rect(dl, Rect{r.x + a, lr.y + 1, b - a, FF_AREA_LINE - 2}, th.dark ? FF_SEL_DARK : FF_SEL_LIGHT, 3)
		}
		if ln.end > ln.start do draw_text(dl, full[ln.start:ln.end], r.x, lr.y + FF_AREA_LINE * 0.5 + FF_AREA_PT * 0.35, FF_AREA_PT, th.text, .Regular)
		if m0, m1 := max(ln.start, c), min(ln.end, at); len(marked) > 0 && m1 > m0 {
			a := measure_text(full[ln.start:m0], FF_AREA_PT, .Regular)
			b := measure_text(full[ln.start:m1], FF_AREA_PT, .Regular)
			draw_rect(dl, Rect{r.x + a, lr.y + FF_AREA_LINE - 3, b - a, 1}, ff_alpha(th.text, 0.8))
		}
	}
	if focused {
		if caret_visible(caret.x, caret.y, caret.w, caret.h) do draw_rect(dl, caret, ff_alpha(th.text, 0.8), 0.75)
		out_ime^ = {caret.x, caret.y, 2, caret.h}
	}
	return
}

ff_area_index :: proc(f: ^Text_Field, r: Rect, x, y: f32) -> int {
	txt := field_str(f)
	lines := make([dynamic]Composer_Wrapped_Line, 0, 64, context.temp_allocator)
	composer_wrap_lines(txt, r.w, FF_AREA_PT, &lines)
	if len(lines) == 0 || y < r.y do return 0
	i := int((y - r.y) / FF_AREA_LINE)
	if i >= len(lines) do return len(txt)
	return lines[i].start + ff_text_index(txt[lines[i].start:lines[i].end], x - r.x, FF_AREA_PT)
}
