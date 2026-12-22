package diri

import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"

// Making and changing a schedule, in the Scheduled page (sched_page.odin). The editor works on its
// own copy of the schedule. Save sends only what the person changed, so a schedule keeps whatever
// this form can't show: an hour window, exact minutes, the machine it runs on. Nothing here touches
// the new-chat composer.
//
// Leaving with unsaved changes keeps them: opening Scheduled again comes back to them. Cancel and
// Escape ask before dropping them.

Ed_Focus :: enum u8 {
	None,
	Name,
	Prompt,
	Project,
	Agent,
	Arguments,
	Repeat,
	Days,
	Every,
	Unit,
	Date,
	Time,
	Gate_Script,
	Gate_Timeout,
}

Sched_Template :: struct {
	name:           string,
	summary:        string,
	prompt:         string,
	rule:           Sched_Rule,
	gate_script:    string,
	gate_timeout_s: int,
}

SCHED_TEMPLATES := [3]Sched_Template{
	{
		name           = "Morning PR triage",
		summary        = "Review open pull requests and flag blockers",
		prompt         = "Review open pull requests in this repository. Summarize what changed, flag failing checks or merge blockers, and list the PRs that need attention first.",
		rule           = Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = 9 * 60},
		gate_script    = "gh pr list --state open --json number --jq 'length > 0' | grep -q true",
		gate_timeout_s = 15,
	},
	{
		name           = "CI flake check",
		summary        = "Investigate failing checks on main",
		prompt         = "Inspect recent failed CI runs on main. Separate flaky failures from real regressions, fix any clear flakes, and report what remains broken.",
		rule           = Sched_Rule{kind = .Interval, every_min = 120},
		gate_script    = "gh run list --branch main --status failure --limit 1 --json databaseId --jq 'length > 0' | grep -q true",
		gate_timeout_s = 15,
	},
	{
		name           = "Weekly dependency audit",
		summary        = "Check outdated packages and security advisories",
		prompt         = "Audit project dependencies for outdated versions and known security advisories. Group updates by risk and summarize any breaking changes before opening a PR.",
		rule           = Sched_Rule{kind = .Weekly, days = 1 << 1, minute = 10 * 60},
		gate_script    = "",
		gate_timeout_s = 15,
	},
}

Ed_Repeat :: enum u8 {
	Once,
	Interval,
	Daily,
	Weekdays,
	Chosen,
	Keep, // a rule these controls can't say: it stays exactly as it is
}

Ed_Pop :: enum u8 {
	None,
	Repeat,
	Unit,
	Model,
	Date,
	Time,
}

// What the controls say. While it equals what they said on opening, the schedule's own rule stands.
Ed_Time :: struct {
	repeat: Ed_Repeat,
	days:   u8,
	minute: int,
	day:    i64,
	every:  int,
	hours:  bool, // `every` counts hours, not minutes
}

Sched_Ed :: struct {
	open:       bool,
	id:         [64]u8, // "" = a new one
	id_len:     int,
	gen:        i64, // tells one editing session's undo history from the next
	arena:      virtual.Arena, // the texts below, until the next one is opened
	arena_ok:   bool,

	name:           Text_Field,
	prompt:         Text_Field,
	args_f:         Text_Field,
	every_f:        Text_Field,
	date_f:         Text_Field,
	time_f:         Text_Field,
	gate_f:         Text_Field,
	gate_timeout_f: Text_Field,
	gate_timeout_s: int,
	group:          int,
	model:          [160]u8,
	model_len:      int,
	effort:         Effort_Level,
	sub_pick:       string, // the agent's own model being taken (frame memory)
	tm:             Ed_Time,

	was_name:           string,
	was_prompt:         string,
	was_model:          string,
	was_effort:         Effort_Level,
	was_args:           string,
	was_gate_script:    string,
	was_gate_timeout_s: int,
	was_cwd:            string,
	was_host:   string,
	was_group:  int,
	was_tm:     Ed_Time,
	rule:       Sched_Rule, // the schedule's own
	paused:     bool,

	focus:      Ed_Focus,
	keys:       bool, // the keyboard moved the focus: show where it is
	day_at:     int,  // the weekday the arrow keys are on
	confirm:    bool,
	err:        Sched_Str,
	has_err:    bool,
	reveal:     bool, // bring the focused control into view

	ctl:        [Ed_Focus]Rect, // as last drawn
	text_x:     [Ed_Focus]f32,
	drag:       Ed_Focus,
	anchor:     int,

	pop:        Ed_Pop,
	pop_r:      Rect,
	pop_sp:     Spring,
	pop_nav:    bool, // the arrow keys moved inside it
	list:       Ff_List,
	cal:        Ff_Calendar,
	roving:     int, // model menu
	projects:   bool, // the project menu is open for this editor
}

g_sched_ed: Sched_Ed

// ── Opening and leaving ─────────────────────────────────────────────────────

@(private = "file")
put_field :: proc(f: ^Text_Field, s: string) {
	b := field_bytes(f)
	f.len = copy(b, s)
	f.cursor, f.sel_anchor = f.len, -1
	f.cursor_active = true
	f.marked_len = 0
}

@(private = "file")
now_local :: proc() -> Sched_Local {return sched_local(SCHED_LOCAL_ZONE, diri_now_unix())}

sched_ed_time_of :: proc(r: Sched_Rule, now: i64, z: Sched_Zone) -> Ed_Time {
	today := sched_local(z, now).day
	t := Ed_Time{repeat = .Daily, days = 1 << uint(sched_weekday(today)), minute = 9 * 60, day = today + 1, every = 2, hours = true}
	switch r.kind {
	case .Once:
		l := sched_local(z, r.at)
		t.repeat, t.day, t.minute = .Once, l.day, l.hour * 60 + l.minute
	case .Weekly:
		t.minute = r.minute
		t.days = r.days & SCHED_EVERY_DAY
		t.repeat = t.days == SCHED_EVERY_DAY ? .Daily : t.days == SCHED_WEEKDAYS ? .Weekdays : .Chosen
	case .Interval:
		h := r.hours & 0xFFFFFF
		if r.mins != 0 || (h != 0 && h != 0xFFFFFF) {
			t.repeat = .Keep
		} else {
			t.repeat = .Interval
			t.hours = r.every_min % 60 == 0
			t.every = t.hours ? r.every_min / 60 : r.every_min
		}
	}
	return t
}

// Starts editing `s`, or a new schedule. Unsaved changes to another one come first.
sched_ed_begin :: proc(app: ^App_State, s: ^Sched_C) {
	e := &g_sched_ed
	if !sched_ed_dirty() {
		if !e.arena_ok {
			if virtual.arena_init_growing(&e.arena) != nil do return
			e.arena_ok = true
		}
		free_all(virtual.arena_allocator(&e.arena))
		al := virtual.arena_allocator(&e.arena)
		gen, arena := e.gen + 1, e.arena
		now := diri_now_unix()
		// Not `e^ = {}` with a literal: text fields are a lot of stack.
		e.name.len, e.prompt.len, e.args_f.len, e.every_f.len, e.date_f.len, e.time_f.len = 0, 0, 0, 0, 0, 0
		e.gate_f.len, e.gate_timeout_f.len = 0, 0
		e.arena, e.gen = arena, gen
		e.open, e.confirm, e.has_err, e.keys, e.pop, e.drag = true, false, false, false, .None, .None
		e.was_name, e.was_prompt, e.was_args, e.was_gate_script, e.was_host, e.was_cwd = "", "", "", "", "", ""
		e.was_gate_timeout_s = SCHED_GATE_TIMEOUT_DEFAULT
		e.was_effort = .Default
		e.paused = false
		if s != nil {
			e.id_len = set_buf(e.id[:], s.id)
			e.was_name = strings.clone(s.name, al)
			e.was_prompt = strings.clone(s.prompt, al)
			e.was_model = strings.clone(s.model_id, al)
			e.was_effort = s.effort
			e.was_args = strings.clone(s.extra_args, al)
			e.was_gate_script = strings.clone(s.gate_script, al)
			e.was_gate_timeout_s = sched_gate_timeout_clamp(s.gate_timeout_s)
			e.was_cwd = strings.clone(s.cwd, al)
			e.was_host = strings.clone(s.host, al)
			e.was_group = s.group_idx
			e.rule = s.rule
			e.paused = s.paused
		} else {
			e.id_len = 0
			cur_spec := model_current(app)
			e.was_model = strings.clone(cur_spec.id, al)
			e.was_effort = effort_current(app, cur_spec)
			e.was_group = g_sched_ui.from_group >= 0 && g_sched_ui.from_group < app.group_count ? g_sched_ui.from_group : -1
			e.rule = Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = 9 * 60}
		}
		e.prompt.ext = make([]u8, max(64 << 10, len(e.was_prompt) * 2), al)
		put_field(&e.name, e.was_name)
		put_field(&e.prompt, e.was_prompt)
		put_field(&e.args_f, e.was_args)
		put_field(&e.gate_f, e.was_gate_script)
		e.gate_timeout_s = e.was_gate_timeout_s
		put_field(&e.gate_timeout_f, fmt.tprintf("%d", e.gate_timeout_s))
		e.model_len = set_buf(e.model[:], e.was_model)
		e.effort = e.was_effort
		e.group = e.was_group
		e.tm = sched_ed_time_of(e.rule, now, SCHED_LOCAL_ZONE)
		e.was_tm = e.tm
		e.day_at = sched_weekday(e.tm.day)
		write_times(app.locale)
		e.focus = .Prompt
	}
	sched_page_open(app, .Edit, "")
	g_sched_ui.page_id_len = set_buf(g_sched_ui.page_id[:], ed_id())
	e.reveal = s == nil
}

// Opens a new schedule pre-filled from one of the starter templates so it can be edited or saved in one click.
sched_ed_begin_template :: proc(app: ^App_State, idx: int) {
	if idx < 0 || idx >= len(SCHED_TEMPLATES) do return
	tpl := SCHED_TEMPLATES[idx]
	e := &g_sched_ed
	if !sched_ed_dirty() {
		if !e.arena_ok {
			if virtual.arena_init_growing(&e.arena) != nil do return
			e.arena_ok = true
		}
		free_all(virtual.arena_allocator(&e.arena))
		al := virtual.arena_allocator(&e.arena)
		gen, arena := e.gen + 1, e.arena
		now := diri_now_unix()
		e.name.len, e.prompt.len, e.args_f.len, e.every_f.len, e.date_f.len, e.time_f.len = 0, 0, 0, 0, 0, 0
		e.gate_f.len, e.gate_timeout_f.len = 0, 0
		e.arena, e.gen = arena, gen
		e.open, e.confirm, e.has_err, e.keys, e.pop, e.drag = true, false, false, false, .None, .None
		e.id_len = 0
		cur_spec := model_current(app)
		e.was_name = strings.clone(tpl.name, al)
		e.was_prompt = strings.clone(tpl.prompt, al)
		e.was_model = strings.clone(cur_spec.id, al)
		e.was_effort = effort_current(app, cur_spec)
		e.was_args = ""
		e.was_gate_script = strings.clone(tpl.gate_script, al)
		e.was_gate_timeout_s = sched_gate_timeout_clamp(tpl.gate_timeout_s)
		e.was_cwd, e.was_host = "", ""
		e.was_group = g_sched_ui.from_group >= 0 && g_sched_ui.from_group < app.group_count ? g_sched_ui.from_group : -1
		e.rule = tpl.rule
		e.paused = false
		e.prompt.ext = make([]u8, max(64 << 10, len(e.was_prompt) * 2), al)
		put_field(&e.name, e.was_name)
		put_field(&e.prompt, e.was_prompt)
		put_field(&e.args_f, "")
		put_field(&e.gate_f, e.was_gate_script)
		e.gate_timeout_s = e.was_gate_timeout_s
		put_field(&e.gate_timeout_f, fmt.tprintf("%d", e.gate_timeout_s))
		e.model_len = set_buf(e.model[:], e.was_model)
		e.effort = e.was_effort
		e.group = e.was_group
		e.tm = sched_ed_time_of(e.rule, now, SCHED_LOCAL_ZONE)
		e.was_tm = e.tm
		e.day_at = sched_weekday(e.tm.day)
		write_times(app.locale)
		e.focus = .Prompt
	}
	sched_page_open(app, .Edit, "")
	g_sched_ui.page_id_len = set_buf(g_sched_ui.page_id[:], ed_id())
	e.reveal = false
}

@(private = "file")
ed_id :: proc() -> string {return string(g_sched_ed.id[:g_sched_ed.id_len])}

// The typed fields say what the controls hold.
@(private = "file")
write_times :: proc(loc: Locale) {
	e := &g_sched_ed
	put_field(&e.every_f, fmt.tprintf("%d", e.tm.every))
	put_field(&e.date_f, ff_date_text(e.tm.day, now_local().day, loc))
	put_field(&e.time_f, ff_time_text(e.tm.minute))
}

sched_ed_dirty :: proc() -> bool {
	e := &g_sched_ed
	if !e.open do return false
	return field_str(&e.name) != e.was_name || field_str(&e.prompt) != e.was_prompt || e.tm != e.was_tm ||
		e.group != e.was_group || string(e.model[:e.model_len]) != e.was_model ||
		e.effort != e.was_effort || strings.trim_space(field_str(&e.args_f)) != e.was_args ||
		strings.trim_space(field_str(&e.gate_f)) != e.was_gate_script ||
		e.gate_timeout_s != e.was_gate_timeout_s
}

// The page went away: an untouched form is dropped, a changed one waits.
sched_ed_leave :: proc() {
	e := &g_sched_ed
	if !e.open do return
	e.pop, e.drag, e.confirm, e.projects = .None, .None, false, false
	e.name.marked_len, e.prompt.marked_len, e.args_f.marked_len = 0, 0, 0
	e.gate_f.marked_len, e.gate_timeout_f.marked_len = 0, 0
	if !sched_ed_dirty() do e.open = false
}

sched_ed_confirming :: proc() -> bool {return g_sched_ed.confirm}

sched_ed_title :: proc(loc: Locale) -> string {return sched_tr(loc, g_sched_ed.id_len > 0 ? .Edit_Title : .New_Title)}

// Where leaving the form goes: the schedule it was about, or the list.
@(private = "file")
ed_exit :: proc(app: ^App_State) {
	e := &g_sched_ed
	e.open = false
	e.pop = .None
	id := strings.clone(ed_id(), context.temp_allocator)
	if len(id) > 0 && sched_ui_find(id) >= 0 do sched_page_open(app, .Detail, id)
	else do sched_page_open(app, .List, "")
}

// ── What it says ────────────────────────────────────────────────────────────

sched_ed_rule :: proc(now: i64, z: Sched_Zone) -> (r: Sched_Rule, err: Sched_Str, ok: bool) {
	e := &g_sched_ed
	if e.tm == e.was_tm do return e.rule, .None, true
	t := e.tm
	switch t.repeat {
	case .Keep:
		return e.rule, .None, true
	case .Once:
		at := sched_local_to_utc(z, t.day, t.minute * 60)
		if at <= now do return {}, .Past, false
		return Sched_Rule{kind = .Once, at = at}, .None, true
	case .Interval:
		m := t.hours ? t.every * 60 : t.every
		if m < SCHED_MIN_EVERY || m > 7 * 1440 do return {}, .Need_Every, false
		return Sched_Rule{kind = .Interval, every_min = m}, .None, true
	case .Daily:    return Sched_Rule{kind = .Weekly, days = SCHED_EVERY_DAY, minute = t.minute}, .None, true
	case .Weekdays: return Sched_Rule{kind = .Weekly, days = SCHED_WEEKDAYS, minute = t.minute}, .None, true
	case .Chosen:
		if t.days == 0 do return {}, .Need_Day, false
		return Sched_Rule{kind = .Weekly, days = t.days, minute = t.minute}, .None, true
	}
	return {}, .None, false
}

@(private = "file")
shows :: proc(f: Ed_Focus) -> bool {
	r := g_sched_ed.tm.repeat
	#partial switch f {
	case .None:         return false
	case .Days:         return r == .Chosen
	case .Every, .Unit: return r == .Interval
	case .Date:         return r == .Once
	case .Time:         return r != .Interval && r != .Keep
	}
	return true
}

// What typing couldn't be read as, if anything.
@(private = "file")
typed_error :: proc(loc: Locale) -> (Sched_Str, bool) {
	e := &g_sched_ed
	if shows(.Date) do if _, ok := ff_parse_date(field_str(&e.date_f), now_local().day, loc); !ok do return .Bad_Date, true
	if shows(.Time) do if _, ok := ff_parse_time(field_str(&e.time_f)); !ok do return .Bad_Time, true
	if shows(.Every) do if _, ok := strconv.parse_int(field_str(&e.every_f), 10); !ok do return .Need_Every, true
	if ts := strings.trim_space(field_str(&e.gate_timeout_f)); len(ts) > 0 {
		if v, ok := strconv.parse_int(ts, 10); !ok || v < SCHED_GATE_TIMEOUT_MIN || v > SCHED_GATE_TIMEOUT_MAX do return .Bad_Gate_Timeout, true
	}
	return .None, false
}

// The message for the daemon: everything for a new schedule, only what changed for one that exists.
// "" when nothing changed.
sched_ed_line :: proc(app: ^App_State, rule: Sched_Rule, id: string, create: bool) -> string {
	e := &g_sched_ed
	name, prompt, model := field_str(&e.name), field_str(&e.prompt), string(e.model[:e.model_len])
	extra_args := strings.trim_space(field_str(&e.args_f))
	gate_script := strings.trim_space(field_str(&e.gate_f))
	gate_timeout_s := sched_gate_timeout_clamp(e.gate_timeout_s)
	cwd := ed_cwd(app)
	if create do return sched_create_line(id, name, prompt, rule, model, cwd, e.group, effort = e.effort, extra_args = extra_args, gate_script = gate_script, gate_timeout_s = gate_timeout_s)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"sched_upsert","schedule":{"id":`)
	json_write_str(&sb, id)
	n := 0
	if name != e.was_name {strings.write_string(&sb, `,"name":`); json_write_str(&sb, name); n += 1}
	if prompt != e.was_prompt {strings.write_string(&sb, `,"prompt":`); json_write_str(&sb, prompt); n += 1}
	if rule != e.rule {strings.write_string(&sb, `,"rule":`); sched_write_rule(&sb, rule); n += 1}
	if model != e.was_model {strings.write_string(&sb, `,"model_id":`); json_write_str(&sb, model); n += 1}
	if e.effort != e.was_effort {strings.write_string(&sb, `,"effort":`); json_write_str(&sb, effort_wire(e.effort)); n += 1}
	if extra_args != e.was_args {strings.write_string(&sb, `,"extra_args":`); json_write_str(&sb, extra_args); n += 1}
	if gate_script != e.was_gate_script {strings.write_string(&sb, `,"gate_script":`); json_write_str(&sb, gate_script); n += 1}
	if gate_timeout_s != e.was_gate_timeout_s {fmt.sbprintf(&sb, `,"gate_timeout_s":%d`, gate_timeout_s); n += 1}
	if e.group != e.was_group {
		fmt.sbprintf(&sb, `,"group_idx":%d,"cwd":`, e.group)
		json_write_str(&sb, cwd)
		// Another project is a folder on this Mac; the old one may have lived on another machine.
		if len(e.was_host) > 0 do strings.write_string(&sb, `,"host":"","remote_cwd":"","origin":""`)
		n += 1
	}
	strings.write_string(&sb, "}}")
	return n > 0 ? strings.to_string(sb) : ""
}

@(private = "file")
ed_cwd :: proc(app: ^App_State) -> string {
	e := &g_sched_ed
	if e.group == e.was_group && e.id_len > 0 do return e.was_cwd
	if e.group < 0 || e.group >= app.group_count do return ""
	g := &app.groups[e.group]
	return string(g.path_buf[:g.path_len])
}

@(private = "file")
fail :: proc(s: Sched_Str) {
	g_sched_ed.err, g_sched_ed.has_err = s, true
}

sched_ed_save :: proc(app: ^App_State) -> bool {
	e, u := &g_sched_ed, &g_sched_ui
	now := diri_now_unix()
	if len(strings.trim_space(field_str(&e.prompt))) == 0 {
		fail(.Need_Prompt)
		focus(.Prompt)
		return false
	}
	if bad, is := typed_error(app.locale); is {
		fail(bad)
		return false
	}
	rule, err, ok := sched_ed_rule(now, SCHED_LOCAL_ZONE)
	if !ok {
		fail(err)
		return false
	}
	si := sched_ui_find(ed_id())
	create := si < 0 // new, or deleted while it was being edited
	id := create ? sched_new_id() : strings.clone(ed_id(), context.temp_allocator)
	line := sched_ed_line(app, rule, id, create)
	if len(line) > 0 {
		if !sched_client_send(app, line) {
			fail(.Offline)
			return false
		}
		// Shown at once; the daemon's next sched_state replaces it.
		al := virtual.arena_allocator(&u.arena)
		if !u.arena_ok {
			if virtual.arena_init_growing(&u.arena) != nil do return true
			u.arena_ok = true
			al = virtual.arena_allocator(&u.arena)
		}
		if create {
			list := make([]Sched_C, len(u.list) + 1, al)
			copy(list, u.list)
			si = len(u.list)
			list[si].id = strings.clone(id, al)
			u.list = list
		}
		s := &u.list[si]
		s.prompt = strings.clone(strings.trim_space(field_str(&e.prompt)), al)
		name := strings.trim_space(field_str(&e.name))
		s.name = strings.clone(len(name) > 0 ? name : clean_provisional_title(s.prompt), al)
		s.model_id = strings.clone(string(e.model[:e.model_len]), al)
		s.effort = e.effort
		s.extra_args = strings.clone(strings.trim_space(field_str(&e.args_f)), al)
		s.gate_script = strings.clone(strings.trim_space(field_str(&e.gate_f)), al)
		s.gate_timeout_s = sched_gate_timeout_clamp(e.gate_timeout_s)
		if create || e.group != e.was_group {
			s.cwd = strings.clone(ed_cwd(app), al)
			s.host = ""
		}
		s.group_idx = e.group
		s.rule = rule
		if !s.paused do s.next_due = sched_next_after(rule, now, SCHED_LOCAL_ZONE)
		u.version += 1
	}
	e.open = false
	e.pop = .None
	sched_page_open(app, .Detail, id)
	u.wait_until = app.elapsed_sec + 10
	return true
}

// ── Focus and popups ────────────────────────────────────────────────────────

sched_ed_is_text :: proc(f: Ed_Focus) -> bool {
	return f == .Name || f == .Prompt || f == .Arguments || f == .Every || f == .Date || f == .Time || f == .Gate_Script || f == .Gate_Timeout
}

@(private = "file")
field_for :: proc(f: Ed_Focus) -> ^Text_Field {
	e := &g_sched_ed
	#partial switch f {
	case .Name:         return &e.name
	case .Prompt:       return &e.prompt
	case .Arguments:    return &e.args_f
	case .Every:        return &e.every_f
	case .Date:         return &e.date_f
	case .Time:         return &e.time_f
	case .Gate_Script:  return &e.gate_f
	case .Gate_Timeout: return &e.gate_timeout_f
	}
	return nil
}

// edit_commands.odin: ⌘X/C/V/A/Z for the focused field.
sched_ed_takes_text :: proc(app: ^App_State) -> bool {
	e := &g_sched_ed
	return g_sched_ui.page == .Edit && e.open && app.beh.overlay_count == 0 && field_for(e.focus) != nil
}

sched_ed_focus_field :: proc() -> (f: ^Text_Field, ctx_key: i64, allow_newlines: bool) {
	e := &g_sched_ed
	return field_for(e.focus), e.gen, e.focus == .Prompt
}

// Moving on settles what was typed: a date or time that can't be read goes back to the last one.
@(private = "file")
focus :: proc(to: Ed_Focus) {
	e := &g_sched_ed
	if e.focus == to do return
	if f := field_for(e.focus); f != nil do f.marked_len = 0
	if e.focus == .Date || e.focus == .Time || e.focus == .Every do write_times(g_app.locale)
	if e.focus == .Gate_Timeout {
		e.gate_timeout_s = sched_gate_timeout_clamp(e.gate_timeout_s)
		put_field(&e.gate_timeout_f, fmt.tprintf("%d", e.gate_timeout_s))
	}
	e.focus = to
	if to != .Prompt {
		if f := field_for(to); f != nil do field_select_all(f) // the next thing typed replaces it
	}
}

sched_ed_popup_open :: proc() -> bool {return g_sched_ed.pop != .None && g_sched_ui.page == .Edit}

sched_ed_popup_close :: proc() {g_sched_ed.pop = .None}

REPEATS := [Ed_Repeat]Sched_Str{.Once = .Once, .Interval = .Interval, .Daily = .Daily, .Weekdays = .Weekdays, .Chosen = .Chosen, .Keep = .None}

@(private = "file")
repeat_label :: proc(r: Ed_Repeat) -> string {
	loc := g_app.locale
	if r == .Keep do return sched_rule_words(g_sched_ed.rule, diri_now_unix(), SCHED_LOCAL_ZONE, loc)
	return sched_tr(loc, REPEATS[r])
}

// The list's `i` as a repeat: a rule the form can't say leads, so it can be chosen again.
@(private = "file")
repeat_at :: proc(i: int) -> Ed_Repeat {
	if g_sched_ed.was_tm.repeat == .Keep do return i == 0 ? .Keep : Ed_Repeat(i - 1)
	return Ed_Repeat(i)
}

@(private = "file")
pop_open :: proc(app: ^App_State, p: Ed_Pop) {
	e := &g_sched_ed
	e.pop = p
	e.pop_nav = false
	e.pop_sp = Spring{value = 0, target = 1}
	switch p {
	case .None:
	case .Repeat:
		n := e.was_tm.repeat == .Keep ? 6 : 5
		cur := 0
		for i in 0 ..< n do if repeat_at(i) == e.tm.repeat do cur = i
		ff_list_open(&e.list, n, cur)
	case .Unit:
		ff_list_open(&e.list, 2, e.tm.hours ? 1 : 0)
	case .Time:
		ff_list_open(&e.list, 96, e.tm.minute % 15 == 0 ? e.tm.minute / 15 : -1)
		e.list.at = e.tm.minute / 15
		ff_list_reveal(&e.list, min(95, e.list.at + 3), FF_LIST_MAX_H)
	case .Date:
		today := now_local().day
		ff_cal_open(&e.cal, e.tm.day, today, min(today, e.tm.day), g_sched_ui.sheet_r.h < 620 ? 32 : 36)
	case .Model:
		_ = models_reload_acp()
		e.roving = model_row_by_id(string(e.model[:e.model_len]))
		model_picker_open_scoped(model_catalog_slice(), string(e.model[:e.model_len]), e.effort)
	}
}

@(private = "file")
open_for :: proc(app: ^App_State, f: Ed_Focus) {
	e := &g_sched_ed
	#partial switch f {
	case .Repeat: pop_open(app, .Repeat)
	case .Unit:   pop_open(app, .Unit)
	case .Agent:  pop_open(app, .Model)
	case .Date:   pop_open(app, .Date)
	case .Time:   pop_open(app, .Time)
	case .Project:
		e.pop = .None
		e.projects = true
		pp_open(app, e.ctl[.Project], g_pp.vw, g_pp.vh)
	}
}

// project_picker.odin: the menu is this editor's, and where it hangs from.
sched_ed_project_trigger :: proc(app: ^App_State) -> (Rect, bool) {
	e := &g_sched_ed
	if !e.projects do return {}, false
	if !pp_is_open(app) {
		e.projects = false
		return {}, false
	}
	return e.ctl[.Project], sched_page_active(app)
}

sched_ed_project_group :: proc() -> (int, bool) {return g_sched_ed.group, g_sched_ed.projects}

// Runs the menu's own choice for this editor instead of the new chat.
sched_ed_project_pick :: proc(app: ^App_State, entry: Project_Target_Entry) -> bool {
	e := &g_sched_ed
	if !e.projects do return false
	e.projects = false
	kept := app.new_chat_group
	app.new_chat_group = e.group
	execute_project_target_entry(app, entry)
	e.group = app.new_chat_group
	app.new_chat_group = kept
	e.has_err = false
	return true
}

@(private = "file")
set_repeat :: proc(r: Ed_Repeat) {
	e := &g_sched_ed
	e.tm.repeat = r
	if r == e.was_tm.repeat {
		e.tm = e.was_tm // back to what it was, exactly
		write_times(g_app.locale)
	}
	e.has_err = false
}

// Takes what the open popup points at.
@(private = "file")
pop_take :: proc(app: ^App_State) {
	e := &g_sched_ed
	switch e.pop {
	case .None:
	case .Repeat: if e.list.at >= 0 do set_repeat(repeat_at(e.list.at))
	case .Unit:   if e.list.at >= 0 do e.tm.hours = e.list.at == 1
	case .Time:
		if e.list.at >= 0 do e.tm.minute = e.list.at * 15
		write_times(app.locale)
	case .Date:
		e.tm.day = e.cal.sel
		write_times(app.locale)
	case .Model:
		cat := model_catalog_slice()
		if len(e.sub_pick) > 0 do e.model_len = set_buf(e.model[:], e.sub_pick)
		else if e.roving >= 0 && e.roving < len(cat) do e.model_len = set_buf(e.model[:], cat[e.roving].id)
		e.effort = effort_clamp(model_spec_by_id(string(e.model[:e.model_len])), model_picker_scoped_effort())
		e.sub_pick = ""
	}
	e.has_err = false
	e.pop = .None
}

// After typing in a field: the controls follow when it can be read.
@(private = "file")
typed :: proc(app: ^App_State) {
	e := &g_sched_ed
	e.has_err = false
	#partial switch e.focus {
	case .Every:
		if v, ok := strconv.parse_int(field_str(&e.every_f), 10); ok do e.tm.every = clamp(v, 0, 99999)
	case .Gate_Timeout:
		if v, ok := strconv.parse_int(strings.trim_space(field_str(&e.gate_timeout_f)), 10); ok {
			e.gate_timeout_s = clamp(v, SCHED_GATE_TIMEOUT_MIN, SCHED_GATE_TIMEOUT_MAX)
		}
	case .Date:
		if e.pop != .Date do pop_open(app, .Date)
		e.cal.keys = false
		if d, ok := ff_parse_date(field_str(&e.date_f), now_local().day, app.locale); ok {
			e.tm.day = d
			e.cal.sel, e.cal.cursor = d, max(d, e.cal.min_day)
			ff_cal_show(&e.cal, ff_cal_month_of(d))
		}
	case .Time:
		if e.pop != .Time do pop_open(app, .Time)
		e.pop_nav = false
		if m, ok := ff_parse_time(field_str(&e.time_f)); ok {
			e.tm.minute = m
			e.list.cur = m % 15 == 0 ? m / 15 : -1
			e.list.at = min(95, (m + 7) / 15)
			ff_list_reveal(&e.list, e.list.at, FF_LIST_MAX_H)
		} else {
			e.list.at = -1
		}
	}
}

// ── Events ──────────────────────────────────────────────────────────────────

sched_ed_text :: proc(app: ^App_State, ev_in: Event) {
	ev := ev_in
	e := &g_sched_ed
	if e.pop == .Model {
		_, used := model_picker_event(e.pop_r, model_catalog_slice(), ev, true)
		if used || ev.kind != .Text || string(ev.text[:ev.text_len]) != " " do return
	}
	if ev.kind == .Text && string(ev.text[:ev.text_len]) == " " && field_for(e.focus) == nil {
		space := ev
		space.kind, space.key, space.mods = .Key_Down, .Space, 0
		_ = sched_ed_key(app, space)
		return
	}
	f := field_for(e.focus)
	if f == nil do return
	if (e.focus == .Every || e.focus == .Gate_Timeout) && ev.kind == .Text {
		for c in ev.text[:ev.text_len] do if c < '0' || c > '9' do return
		max_digits := e.focus == .Gate_Timeout ? 3 : 4
		if _, _, sel := field_sel_range(f); !sel && f.len >= max_digits do return
	}
	e.confirm = false
	if field_handle_event(f, ev) && ev.kind == .Text do typed(app)
	e.reveal = true
}

@(private = "file")
tab :: proc(dir: int) {
	e := &g_sched_ed
	e.pop = .None
	f := int(e.focus)
	for _ in 0 ..< len(Ed_Focus) {
		f = (f + dir + len(Ed_Focus)) % len(Ed_Focus)
		if shows(Ed_Focus(f)) do break
	}
	focus(Ed_Focus(f))
	e.keys = true
	e.reveal = true
}

// True when the key was the editor's.
sched_ed_key :: proc(app: ^App_State, ev: Event) -> bool {
	e := &g_sched_ed
	cmd, shift := ev.mods & MOD_CMD != 0, ev.mods & MOD_SHIFT != 0
	if cmd && ev.key == .Enter {
		_ = sched_ed_save(app)
		return true
	}
	if cmd && edit_cmd_from_key(ev.key, ev.mods) != .None {
		e.confirm = false
		return false // edit_dispatch, then sched_ed_draw picks the change up
	}
	nav := ev.key == .Left || ev.key == .Right || ev.key == .Up || ev.key == .Down || ev.key == .Backspace || ev.key == .Delete || ev.key == .Home || ev.key == .End
	if cmd && !(nav && (field_for(e.focus) != nil || e.pop == .Model)) do return false
	if ev.key == .Escape {
		switch {
		case e.pop != .None:    e.pop = .None
		case e.confirm:         e.confirm = false
		case sched_ed_dirty():  e.confirm = true
		case:                   ed_exit(app)
		}
		return true
	}
	if ev.key == .Tab {
		tab(shift ? -1 : 1)
		return true
	}

	// Inside an open popup
	switch e.pop {
	case .None:
	case .Repeat, .Unit:
		if ev.key == .Enter || ev.key == .Space do pop_take(app)
		else do _ = ff_list_key(&e.list, ev.key, e.pop_r.h)
		return true
	case .Model:
		if pick, used := model_picker_event(e.pop_r, model_catalog_slice(), ev, true); used {
			e.effort = effort_clamp(model_spec_by_id(string(e.model[:e.model_len])), model_picker_scoped_effort())
			if len(pick) > 0 {
				e.sub_pick = pick
				pop_take(app)
			}
			return true
		}
		if ev.key == .Space { // space with nothing typed takes the highlighted model
			e.sub_pick = model_picker_highlighted(model_catalog_slice())
			pop_take(app)
		}
		return true
	case .Time:
		#partial switch ev.key {
		case .Up, .Down, .Page_Up, .Page_Down:
			_ = ff_list_key(&e.list, ev.key, e.pop_r.h)
			e.pop_nav = true
			return true
		case .Enter:
			if e.pop_nav {
				pop_take(app)
			} else if _, ok := ff_parse_time(field_str(&e.time_f)); ok {
				e.pop = .None
				write_times(app.locale)
			}
			return true
		}
	case .Date:
		#partial switch ev.key {
		case .Up, .Down, .Page_Up, .Page_Down, .Left, .Right, .Home, .End:
			if !e.cal.keys && (ev.key == .Left || ev.key == .Right || ev.key == .Home || ev.key == .End) do break // the caret
			if e.cal.keys || ev.key == .Page_Up || ev.key == .Page_Down do _, _ = ff_cal_key(&e.cal, ev.key, shift)
			else do e.cal.keys = true // the first arrow steps into the grid
			return true
		case .Enter:
			if e.cal.keys {
				if picked, _ := ff_cal_key(&e.cal, .Enter, false); picked do pop_take(app)
			} else if _, ok := ff_parse_date(field_str(&e.date_f), now_local().day, app.locale); ok {
				e.pop = .None
				write_times(app.locale)
			}
			return true
		}
	}

	#partial switch e.focus {
	case .Project, .Agent, .Repeat, .Unit:
		if ev.key == .Enter || ev.key == .Space || ev.key == .Down do open_for(app, e.focus)
		return true
	case .Days:
		ws := ff_week_start()
		col := (e.day_at - ws + 7) % 7
		#partial switch ev.key {
		case .Left:          e.day_at = (max(0, col - 1) + ws) % 7
		case .Right:         e.day_at = (min(6, col + 1) + ws) % 7
		case .Space, .Enter: toggle_day(e.day_at)
		}
		return true
	case .Date, .Time:
		if ev.key == .Down || ev.key == .Enter {
			open_for(app, e.focus)
			return true
		}
	case .Name:
		if ev.key == .Enter {
			focus(.Prompt)
			return true
		}
	case .Prompt:
		if ev.key == .Enter {
			_ = field_append_text(&e.prompt, "\n", true)
			e.has_err, e.confirm = false, false
			e.reveal = true
			return true
		}
		if ev.key == .Up || ev.key == .Down {
			prompt_vertical(ev.key == .Up ? -1 : 1, shift, cmd || ev.mods & MOD_ALT != 0)
			return true
		}
	}
	if f := field_for(e.focus); f != nil {
		before := f.len
		if field_handle_event(f, ev) {
			if f.len != before {
				typed(app)
				e.confirm = false
			}
			e.reveal = true
		}
	}
	return true
}

// Up and Down move by the lines as they are drawn, not by paragraphs.
@(private = "file")
prompt_vertical :: proc(dir: int, extend, all: bool) {
	e := &g_sched_ed
	f := &e.prompt
	s := field_str(f)
	r := e.ctl[.Prompt]
	to := dir < 0 ? 0 : len(s)
	if !all && r.w > 0 {
		lines := make([dynamic]Composer_Wrapped_Line, 0, 64, context.temp_allocator)
		w := r.w - 28
		composer_wrap_lines(s, w, FF_AREA_PT, &lines)
		c := field_cursor(f)
		at := 0
		for ln, i in lines do if c >= ln.start && c <= ln.end do at = i
		x := len(lines) > 0 ? measure_text(s[lines[at].start:c], FF_AREA_PT, .Regular) : 0
		if next := at + dir; next >= 0 && next < len(lines) do to = lines[next].start + ff_text_index(s[lines[next].start:lines[next].end], x, FF_AREA_PT)
	}
	field_move_cursor(f, to, extend)
	e.reveal = true
}

@(private = "file")
toggle_day :: proc(d: int) {
	g_sched_ed.tm.days ~= 1 << uint(d)
	g_sched_ed.has_err = false
}

sched_ed_wheel :: proc(ev: Event) -> bool {
	e := &g_sched_ed
	if e.pop == .None || !rect_contains(e.pop_r, ev.x, ev.y) do return false
	if e.pop == .Model do model_picker_wheel(e.pop_r, model_catalog_slice(), ev.x, ev.y, ev.dy, true)
	if e.pop == .Time || e.pop == .Repeat {
		e.list.scroll = clamp(e.list.scroll - ev.dy, 0, ff_list_max_scroll(&e.list, e.pop_r.h))
		if i := ff_list_at(&e.list, e.pop_r, ev.x, ev.y); i >= 0 {
			e.list.at = i
			e.pop_nav = true
		}
	}
	return true
}

@(private = "file")
index_at :: proc(f: Ed_Focus, x, y: f32) -> int {
	e := &g_sched_ed
	if f == .Prompt do return ff_area_index(&e.prompt, rect_inset(e.ctl[.Prompt], 14), x, y)
	if f == .Gate_Script do return ff_text_index(field_str(field_for(f)), x - e.text_x[f], 12.5, .Mono)
	return ff_text_index(field_str(field_for(f)), x - e.text_x[f], 13.5)
}

sched_ed_move :: proc(app: ^App_State, ev: Event) {
	e := &g_sched_ed
	if e.drag != .None {
		if f := field_for(e.drag); f != nil {
			at := index_at(e.drag, ev.x, ev.y)
			f.cursor, f.sel_anchor, f.cursor_active = at, at == e.anchor ? -1 : e.anchor, true
		}
		return
	}
	if e.pop == .None || (ev.x == app.mouse_x && ev.y == app.mouse_y) do return
	#partial switch e.pop {
	case .Repeat, .Unit, .Time:
		if i := ff_list_at(&e.list, e.pop_r, ev.x, ev.y); i >= 0 {
			e.list.at = i
			e.pop_nav = true
		}
	case .Model:
		model_picker_hover(e.pop_r, model_catalog_slice(), ev.x, ev.y, true)
		e.effort = effort_clamp(model_spec_by_id(string(e.model[:e.model_len])), model_picker_scoped_effort())
	case .Date:
		if rect_contains(e.pop_r, ev.x, ev.y) do e.cal.keys = false
	}
}

sched_ed_up :: proc() {
	g_sched_ed.drag = .None
	model_picker_release()
}

// A press while a popup is open, or one that places the caret. True when nothing else should see it.
sched_ed_press :: proc(app: ^App_State, ev: Event) -> bool {
	e := &g_sched_ed
	e.keys = false
	if e.pop != .None {
		if rect_contains(e.pop_r, ev.x, ev.y) {
			app.mouse_x, app.mouse_y = ev.x, ev.y
			#partial switch e.pop {
			case .Repeat, .Unit, .Time:
				if i := ff_list_at(&e.list, e.pop_r, ev.x, ev.y); i >= 0 {
					e.list.at = i
					pop_take(app)
				}
			case .Date:
				if ff_cal_press(&e.cal, e.pop_r, ev.x, ev.y) do pop_take(app)
			case .Model:
				if pick, _ := model_picker_click(e.pop_r, model_catalog_slice(), ev.x, ev.y, true, int(ev.key), ev.mods); len(pick) > 0 {
					e.sub_pick = pick
					pop_take(app)
				} else {
					e.effort = effort_clamp(model_spec_by_id(string(e.model[:e.model_len])), model_picker_scoped_effort())
				}
			}
			diri_os_request_render()
			return true
		}
		was := e.pop
		e.pop = .None
		// Its own control only closes it; a text field also takes the click.
		h := sched_hit_at(ev.x, ev.y)
		if h.act == .Field && !sched_ed_is_text(Ed_Focus(h.arg)) && pop_of(Ed_Focus(h.arg)) == was do return true
	}
	h := sched_hit_at(ev.x, ev.y)
	if h.act != .Field do return false
	f := Ed_Focus(h.arg)
	tf := field_for(f)
	if tf == nil do return false
	app.mouse_x, app.mouse_y, app.mouse_down = ev.x, ev.y, ev.kind == .Mouse_Down
	sbsel_clear(app)
	fresh := e.focus != f
	if ev.kind == .Right_Mouse_Down && !fresh do return true // keep the selection the menu acts on
	focus(f)
	e.confirm = false
	at := index_at(f, ev.x, ev.y)
	clicks := int(ev.key)
	switch {
	case ev.kind == .Right_Mouse_Down: field_move_cursor(tf, at, false)
	case clicks >= 2:
		lo, hi := text_unit_range(field_str(tf), at, clicks) // edit_commands.odin
		tf.sel_anchor, tf.cursor, tf.cursor_active = lo, hi, true
	case ev.mods & MOD_SHIFT != 0: field_move_cursor(tf, at, true)
	case (f == .Date || f == .Time || f == .Every || f == .Gate_Timeout) && fresh: // a first click selects it all: typing replaces it
	case:
		field_move_cursor(tf, at, false)
		e.drag, e.anchor = f, at
	}
	if ev.kind == .Mouse_Down && (f == .Date || f == .Time) do open_for(app, f)
	diri_os_request_render()
	return true
}

@(private = "file")
pop_of :: proc(f: Ed_Focus) -> Ed_Pop {
	#partial switch f {
	case .Repeat: return .Repeat
	case .Unit:   return .Unit
	case .Agent:  return .Model
	case .Date:   return .Date
	case .Time:   return .Time
	}
	return .None
}

sched_ed_act :: proc(app: ^App_State, h: Sched_Hit) {
	e := &g_sched_ed
	#partial switch h.act {
	case .Field: // a menu's button
		focus(Ed_Focus(h.arg))
		e.confirm = false
		open_for(app, e.focus)
	case .Day:
		focus(.Days)
		e.day_at = h.arg
		toggle_day(h.arg)
	case .Save:    _ = sched_ed_save(app)
	case .Cancel:
		if sched_ed_dirty() do e.confirm = true
		else do ed_exit(app)
	case .Discard: ed_exit(app)
	case .Keep:    e.confirm = false
	}
}

// ── Drawing ─────────────────────────────────────────────────────────────────

sched_ed_draw :: proc(dl: ^Draw_List, app: ^App_State, x, y0, w: f32, vp: Rect, th: ^Theme, mx, my: f32, live_in: bool, now: i64, dt: f32, out_ime: ^[4]f32) -> (h: f32, anim: bool) {
	e, u := &g_sched_ed, &g_sched_ui
	loc := app.locale
	live := live_in && rect_contains(vp, mx, my)
	for f in Ed_Focus do e.ctl[f] = {}
	y := y0
	kb := app.beh.overlay_count == 0
	ime: [4]f32
	caret: Rect

	label :: proc(dl: ^Draw_List, s: string, x, y, w: f32, th: ^Theme) {
		draw_text_ellipsized(dl, s, x + 2, Rect{x, y, w, 20}, w, 12.5, th.text_secondary, .Regular)
	}
	label(dl, sched_tr(loc, .Name), x, y, w, th)
	y += 26
	nr := Rect{x, y, w, 36}
	e.ctl[.Name] = nr
	sched_hit(.Field, nr, int(Ed_Focus.Name))
	ff_field_box(dl, nr, e.focus == .Name && kb, live && rect_contains(nr, mx, my), th)
	e.text_x[.Name] = ff_line_draw(dl, Rect{nr.x + 14, nr.y, nr.w - 28, nr.h}, &e.name, sched_tr(loc, .Name_Hint), e.focus == .Name && kb, th, &ime)
	y += 36 + 20

	label(dl, sched_tr(loc, .Prompt), x, y, w, th)
	y += 26
	text := field_marked(&e.prompt) == "" ? field_str(&e.prompt) : fmt.tprintf("%s%s", field_str(&e.prompt), field_marked(&e.prompt))
	ph := max(FF_AREA_LINE * 5, ff_area_height(text, w - 28)) + 28
	pr := Rect{x, y, w, ph}
	e.ctl[.Prompt] = pr
	sched_hit(.Field, pr, int(Ed_Focus.Prompt))
	ff_field_box(dl, pr, e.focus == .Prompt && kb, live && rect_contains(pr, mx, my), th, 14)
	caret = ff_area_draw(dl, rect_inset(pr, 14), &e.prompt, sched_tr(loc, .Prompt_Hint), e.focus == .Prompt && kb, th, &ime)
	y += ph + 24

	// Where, who and when
	ROW :: f32(50)
	rows: [9]struct {f: Ed_Focus, k: Sched_Str}
	n := 0
	for r in ([?]struct {f: Ed_Focus, k: Sched_Str}{{.Project, .Project}, {.Agent, .Agent}, {.Arguments, .Arguments}, {.Repeat, .Repeat}, {.Days, .Days}, {.Every, .Every}, {.Date, .Date}, {.Time, .Time}}) {
		if !shows(r.f) do continue
		rows[n] = r
		n += 1
	}
	card := Rect{x, y, w, f32(n) * ROW}
	ff_card(dl, card, th)
	cw := min(f32(260), w * 0.62)
	for r, i in rows[:n] {
		row := Rect{x, y, w, ROW}
		if i > 0 do ff_card_divider(dl, card, y, nil, th)
		draw_text_ellipsized(dl, sched_tr(loc, r.k), x + FF_CARD_PAD, row, w - cw - FF_CARD_PAD * 2 - 8, 13, th.text, .Regular)
		right := x + w - FF_CARD_PAD
		c := Rect{right - cw, y + 9, cw, 32}
		#partial switch r.f {
		case .Project:
			select_draw(dl, .Project, c, sched_project_words(app, e.group, ed_cwd(app), e.group == e.was_group ? e.was_host : ""), e.projects, live, mx, my, th)
		case .Agent:
			spec := model_spec_by_id(string(e.model[:e.model_len]))
			select_draw(dl, .Agent, c, sched_agent_words(string(e.model[:e.model_len]), e.effort), e.pop == .Model, live, mx, my, th, spec.logo_id)
		case .Arguments:
			typed_draw(dl, .Arguments, c, kb, live, mx, my, th, &ime, sched_tr(loc, .Arguments_Hint))
		case .Repeat:
			select_draw(dl, .Repeat, c, repeat_label(e.tm.repeat), e.pop == .Repeat, live, mx, my, th)
		case .Days:
			step := min(f32(36), (w - 120) / 7)
			ws := ff_week_start()
			e.ctl[.Days] = Rect{right - step * 7, y, step * 7, ROW}
			for k in 0 ..< 7 {
				d := (ws + k) % 7
				dr := Rect{right - step * f32(7 - k) + (step - 30) * 0.5, y + 10, min(30, step - 2), 30}
				on := e.tm.days & (1 << uint(d)) != 0
				hov := live && rect_contains(dr, mx, my)
				if on do draw_rect(dl, dr, hov ? ff_alpha(th.primary_bg, 0.9) : th.primary_bg, 8)
				else if hov do draw_rect(dl, dr, th.hover_fill, 8)
				if e.focus == .Days && e.keys && e.day_at == d do draw_rect(dl, rect_inset(dr, -2.5), {}, 10, FF_FOCUS, 1.5)
				draw_text_center(dl, FF_DAYS_MIN[loc][d], Rect{dr.x - 6, dr.y, dr.w + 12, dr.h}, 12.5, on ? th.primary_fg : th.text_secondary, .Regular)
				tip_hov(hov, dr, FF_DAYS_LONG[loc][d], "", 140 + d)
				sched_hit(.Day, dr, d)
			}
		case .Every:
			uw := min(f32(130), cw - 78)
			select_draw(dl, .Unit, Rect{right - uw, c.y, uw, c.h}, sched_tr(loc, e.tm.hours ? .Hours : .Minutes), e.pop == .Unit, live, mx, my, th)
			typed_draw(dl, .Every, Rect{right - uw - 8 - 70, c.y, 70, c.h}, kb, live, mx, my, th, &ime)
		case .Date:
			dr := Rect{right - min(cw, 190), c.y, min(cw, 190), c.h}
			typed_draw(dl, .Date, dr, kb, live, mx, my, th, &ime)
		case .Time:
			typed_draw(dl, .Time, Rect{right - 104, c.y, 104, c.h}, kb, live, mx, my, th, &ime)
		}
		y += ROW
	}
	y += 20

	// Optional local pre-run check + compact timeout
	tw: f32 = w < 360 ? 68 : 72
	gap: f32 = 10
	gw := max(f32(120), w - tw - gap)
	label(dl, sched_tr(loc, .Gate_Script), x, y, gw, th)
	label(dl, sched_tr(loc, .Gate_Timeout), x + gw + gap, y, tw, th)
	y += 26
	gr := Rect{x, y, gw, 36}
	e.ctl[.Gate_Script] = gr
	sched_hit(.Field, gr, int(Ed_Focus.Gate_Script))
	ff_field_box(dl, gr, e.focus == .Gate_Script && kb, live && rect_contains(gr, mx, my), th)
	e.text_x[.Gate_Script] = ff_line_draw(dl, Rect{gr.x + 14, gr.y, gr.w - 28, gr.h}, &e.gate_f, sched_tr(loc, .Gate_Hint), e.focus == .Gate_Script && kb, th, &ime, 12.5, .Mono)
	tr := Rect{x + gw + gap, y, tw, 36}
	e.ctl[.Gate_Timeout] = tr
	sched_hit(.Field, tr, int(Ed_Focus.Gate_Timeout))
	ff_field_box(dl, tr, e.focus == .Gate_Timeout && kb, live && rect_contains(tr, mx, my), th)
	e.text_x[.Gate_Timeout] = ff_line_draw(dl, Rect{tr.x + 12, tr.y, max(0, tr.w - 32), tr.h}, &e.gate_timeout_f, "15", e.focus == .Gate_Timeout && kb, th, &ime, 13.5, .Regular)
	draw_text_centered_y(dl, "s", tr.x + tr.w - 18, tr, 13, th.text_muted, .Regular)
	y += 36 + 14

	// When it runs next, or why it can't be saved
	line := ""
	bad := e.has_err
	es := e.err
	if !bad do es, bad = typed_error(loc)
	if !bad {
		rule, why, ok := sched_ed_rule(now, SCHED_LOCAL_ZONE)
		if !ok {
			es, bad = why, true
		} else if next := sched_next_after(rule, now, SCHED_LOCAL_ZONE); next > 0 && !e.paused {
			line = sched_trf(loc, .Next_Is, sched_when_words(next, now, SCHED_LOCAL_ZONE, loc))
		} else {
			line = sched_rule_words(rule, now, SCHED_LOCAL_ZONE, loc)
		}
	}
	if bad do line = sched_tr(loc, es)
	lh := draw_text_wrapped(dl, line, x + 2, y, w - 4, 13, 19, bad ? sbg_failed_color(th) : th.text_secondary, .Regular)
	y += max(lh, 19)

	if ime != {} do out_ime^ = ime

	// Follow the caret, or the control Tab went to.
	if e.reveal {
		e.reveal = false
		r := e.focus == .Prompt ? caret : e.ctl[e.focus]
		if r.h > 0 {
			d: f32 = 0
			if r.y < vp.y + 24 do d = r.y - vp.y - 24
			else if r.y + r.h > vp.y + vp.h - 32 do d = r.y + r.h - vp.y - vp.h + 32
			to := clamp(u.sa.offset + d, 0, max(0, y - y0 + 48 - vp.h))
			if abs(to - u.sa.offset) > 0.5 {
				u.sa.offset = to
				anim = true
			}
		}
	}
	return y - y0, anim
}

@(private = "file")
select_draw :: proc(dl: ^Draw_List, f: Ed_Focus, r: Rect, label: string, open, live: bool, mx, my: f32, th: ^Theme, logo: Logo_Kind = .None) {
	e := &g_sched_ed
	e.ctl[f] = r
	sched_hit(.Field, r, int(f))
	hov := live && rect_contains(r, mx, my)
	ff_field_box(dl, r, open, hov, th)
	x := r.x + 12
	if logo != .None {
		draw_agent_logo(dl, logo, x + 7, r.y + r.h * 0.5, 14, agent_logo_tint(logo, th))
		x += 22
	}
	draw_text_ellipsized(dl, label, x, r, r.x + r.w - 30 - x, 13, th.text, .Regular)
	draw_ui_icon(dl, .Chevron_Down, r.x + r.w - 17, r.y + r.h * 0.5, 13, th.text_muted)
	if e.focus == f && e.keys && !open do draw_rect(dl, rect_inset(r, -2.5), {}, 12.5, FF_FOCUS, 1.5)
}

@(private = "file")
typed_draw :: proc(dl: ^Draw_List, f: Ed_Focus, r: Rect, kb, live: bool, mx, my: f32, th: ^Theme, ime: ^[4]f32, hint := "") {
	e := &g_sched_ed
	e.ctl[f] = r
	sched_hit(.Field, r, int(f))
	on := e.focus == f && kb
	ff_field_box(dl, r, on, live && rect_contains(r, mx, my), th)
	icon: f32 = f == .Date || f == .Time ? 24 : 0
	e.text_x[f] = ff_line_draw(dl, Rect{r.x + 12, r.y, r.w - 24 - icon, r.h}, field_for(f), hint, on, th, ime)
	if icon > 0 do draw_ui_icon(dl, f == .Date ? .Calendar : .Clock, r.x + r.w - 18, r.y + r.h * 0.5, 14, th.text_muted)
}

sched_ed_popup_draw :: proc(dl: ^Draw_List, app: ^App_State, sheet: Rect, th: ^Theme, mx, my: f32, now: i64, dt: f32) -> (anim: bool) {
	e := &g_sched_ed
	if e.pop == .None do return
	loc := app.locale
	trig: Rect
	w, h: f32
	switch e.pop {
	case .None:
	case .Repeat:
		trig = e.ctl[.Repeat]
		w, h = trig.w, ff_list_h(e.list.n)
	case .Unit:
		trig = e.ctl[.Unit]
		w, h = trig.w, ff_list_h(e.list.n)
	case .Time:
		trig = e.ctl[.Time]
		w, h = max(112, trig.w), FF_LIST_MAX_H
	case .Date:
		trig = e.ctl[.Date]
		w, h = ff_cal_size(e.cal.cell)
	case .Model:
		trig = e.ctl[.Agent]
		w, h = model_picker_size(model_catalog_slice(), true)
	}
	h = min(h, sheet.h - 16)
	// Right edges line up with the control; the popup stays inside the page, above it if need be.
	r := Rect{clamp(trig.x + trig.w - w, sheet.x + 8, max(sheet.x + 8, sheet.x + sheet.w - w - 8)), trig.y + trig.h + 6, w, h}
	if r.y + h > sheet.y + sheet.h - 8 do r.y = trig.y - 6 - h >= sheet.y + 8 ? trig.y - 6 - h : max(sheet.y + 8, sheet.y + sheet.h - 8 - h)
	e.pop_r = r
	anim |= ff_spring(&e.pop_sp, dt, 0.08)
	ff_popup_surface(dl, r, trig, e.pop_sp.value, th)
	if e.pop_sp.value < 0.5 do return true
	switch e.pop {
	case .None:
	case .Repeat: anim |= ff_list_draw(dl, &e.list, r, proc(i: int) -> string {return repeat_label(repeat_at(i))}, th, dt)
	case .Unit:   anim |= ff_list_draw(dl, &e.list, r, proc(i: int) -> string {return sched_tr(g_app.locale, i == 1 ? .Hours : .Minutes)}, th, dt)
	case .Time:   anim |= ff_list_draw(dl, &e.list, r, proc(i: int) -> string {return ff_time_text(i * 15)}, th, dt, true)
	case .Date:   anim |= ff_cal_draw(dl, &e.cal, r, loc, mx, my, true, th, dt)
	case .Model:
		old := clip_push(dl, r)
		anim |= draw_model_picker(dl, r, model_catalog_slice(), string(e.model[:e.model_len]), mx, my, th, 13, dt, true)
		dl.clip = old
	}
	return
}
