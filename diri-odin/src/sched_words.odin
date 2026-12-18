package diri

import "core:fmt"
import "core:strings"

// What the Scheduled page says (sched_page.odin, sched_editor.odin), in the app's language. Rules
// and times are worded here from the schedule itself; the daemon's own label stays English for agents.

Sched_Str :: enum u8 {
	Title,
	New,
	Active,
	Paused,
	Empty,
	Last_Failed,
	Turn_On,
	Turn_Off,
	Back,
	Run_Now,
	Edit,
	Delete,
	Delete_Ask,
	Cancel,
	Show_All,
	Show_Less,
	When,
	Next_Run,
	Project,
	Agent,
	Arguments,
	Arguments_Hint,
	Gate_Script,
	Gate_Hint,
	Gate_Timeout,
	Bad_Gate_Timeout,
	Templates,
	None,
	No_Project,
	Wake,
	Runs,
	No_Runs,
	New_Title,
	Edit_Title,
	Save,
	Discard_Ask,
	Discard,
	Keep_Editing,
	Name,
	Name_Hint,
	Prompt,
	Prompt_Hint,
	Repeat,
	Days,
	Every,
	Date,
	Time,
	Once,
	Interval,
	Daily,
	Weekdays,
	Chosen,
	Minutes,
	Hours,
	Next_Is, // %s
	Need_Prompt,
	Need_Day,
	Need_Every,
	Bad_Date,
	Bad_Time,
	Past,
	Offline,
	Too_Long,
	// Runs
	R_Working,
	R_Failed,
	R_Skipped,
	R_Gate_Exit,    // %d
	R_Gate_Timeout,
	R_Gate_Spawn,
	R_Missed,
	R_Missed_N, // %d
	R_Done,     // %d
	R_Late,
	Asleep,
	Closed,
	Busy,
	L_Ran,    // %s
	L_Failed, // %s
	L_Missed, // %s
	L_Skipped, // %s
	On_Host,  // %s %s
	Wait_D1,
}

SCHED_STRINGS := [Locale][Sched_Str]string {
	.EN = {
		.Title = "Scheduled", .New = "New", .Active = "Active", .Paused = "Paused",
		.Empty = "Nothing is scheduled.",
		.Last_Failed = "The last run failed",
		.Turn_On = "Turn on", .Turn_Off = "Turn off",
		.Back = "Scheduled", .Run_Now = "Run now", .Edit = "Edit", .Delete = "Delete",
		.Delete_Ask = "Delete this schedule?", .Cancel = "Cancel",
		.Show_All = "Show all", .Show_Less = "Show less",
		.When = "When", .Next_Run = "Next run", .Project = "Project", .Agent = "Agent",
		.Arguments = "Arguments", .Arguments_Hint = "Optional CLI flags",
		.Gate_Script = "Pre-run check", .Gate_Hint = "git status --porcelain | grep -q .",
		.Gate_Timeout = "Timeout", .Bad_Gate_Timeout = "Timeout must be between 1 and 120 seconds.",
		.Templates = "Templates",
		.None = "None", .No_Project = "No project",
		.Wake = "Wake the Mac for each run",
		.Runs = "Recent runs", .No_Runs = "It hasn't run yet.",
		.New_Title = "New schedule", .Edit_Title = "Edit schedule", .Save = "Save",
		.Discard_Ask = "Discard your changes?", .Discard = "Discard", .Keep_Editing = "Keep editing",
		.Name = "Name", .Name_Hint = "Taken from the prompt",
		.Prompt = "Prompt", .Prompt_Hint = "What should the agent do?",
		.Repeat = "Repeat", .Days = "Days", .Every = "Every", .Date = "Date", .Time = "Time",
		.Once = "Once", .Interval = "Every few minutes or hours", .Daily = "Every day", .Weekdays = "Weekdays", .Chosen = "Chosen days",
		.Minutes = "minutes", .Hours = "hours",
		.Next_Is = "Next run %s",
		.Need_Prompt = "Write a prompt first.", .Need_Day = "Choose at least one day.",
		.Need_Every = "Choose between 5 minutes and 7 days.",
		.Bad_Date = "That isn't a date.", .Bad_Time = "That isn't a time.", .Past = "That time has passed.",
		.Offline = "Not saved: Diri's background service isn't answering.",
		.Too_Long = "The prompt is too long to save.",
		.R_Working = "Working", .R_Failed = "Failed", .R_Skipped = "Skipped, the previous run was still working",
		.R_Gate_Exit = "Skipped · check exited %d", .R_Gate_Timeout = "Skipped · check timed out", .R_Gate_Spawn = "Skipped · check couldn't start",
		.R_Missed = "Missed", .R_Missed_N = "Missed %d runs", .R_Done = "Finished in %d min", .R_Late = "Ran late",
		.Asleep = "the Mac was asleep", .Closed = "Diri wasn't running", .Busy = "Diri was busy",
		.L_Ran = "Ran %s", .L_Failed = "Failed %s", .L_Missed = "Missed %s", .L_Skipped = "Skipped %s",
		.On_Host = "%s on %s", .Wait_D1 = "Waiting for Diri 1.0 to close",
	},
	.ES = {
		.Title = "Programadas", .New = "Nueva", .Active = "Activas", .Paused = "En pausa",
		.Empty = "No hay nada programado.",
		.Last_Failed = "La última ejecución falló",
		.Turn_On = "Activar", .Turn_Off = "Desactivar",
		.Back = "Programadas", .Run_Now = "Ejecutar ahora", .Edit = "Editar", .Delete = "Eliminar",
		.Delete_Ask = "¿Eliminar esta tarea?", .Cancel = "Cancelar",
		.Show_All = "Mostrar todo", .Show_Less = "Mostrar menos",
		.When = "Cuándo", .Next_Run = "Próxima ejecución", .Project = "Proyecto", .Agent = "Agente",
		.Arguments = "Argumentos", .Arguments_Hint = "Opciones CLI opcionales",
		.Gate_Script = "Comprobación previa", .Gate_Hint = "git status --porcelain | grep -q .",
		.Gate_Timeout = "Límite", .Bad_Gate_Timeout = "El límite debe estar entre 1 y 120 segundos.",
		.Templates = "Plantillas",
		.None = "Ninguna", .No_Project = "Sin proyecto",
		.Wake = "Despertar el Mac para cada ejecución",
		.Runs = "Ejecuciones recientes", .No_Runs = "Aún no se ha ejecutado.",
		.New_Title = "Nueva tarea programada", .Edit_Title = "Editar tarea programada", .Save = "Guardar",
		.Discard_Ask = "¿Descartar los cambios?", .Discard = "Descartar", .Keep_Editing = "Seguir editando",
		.Name = "Nombre", .Name_Hint = "Se toma del mensaje",
		.Prompt = "Mensaje", .Prompt_Hint = "¿Qué debe hacer el agente?",
		.Repeat = "Repetir", .Days = "Días", .Every = "Cada", .Date = "Fecha", .Time = "Hora",
		.Once = "Una vez", .Interval = "Cada ciertos minutos u horas", .Daily = "Todos los días", .Weekdays = "De lunes a viernes", .Chosen = "Días elegidos",
		.Minutes = "minutos", .Hours = "horas",
		.Next_Is = "Próxima ejecución %s",
		.Need_Prompt = "Escribe primero un mensaje.", .Need_Day = "Elige al menos un día.",
		.Need_Every = "Elige entre 5 minutos y 7 días.",
		.Bad_Date = "Eso no es una fecha.", .Bad_Time = "Eso no es una hora.", .Past = "Esa hora ya pasó.",
		.Offline = "No se guardó: el servicio en segundo plano de Diri no responde.",
		.Too_Long = "El mensaje es demasiado largo para guardarlo.",
		.R_Working = "Trabajando", .R_Failed = "Falló", .R_Skipped = "Omitida, la anterior seguía trabajando",
		.R_Gate_Exit = "Omitida · código %d", .R_Gate_Timeout = "Omitida · tiempo agotado", .R_Gate_Spawn = "Omitida · no se pudo iniciar",
		.R_Missed = "Perdida", .R_Missed_N = "%d ejecuciones perdidas", .R_Done = "Terminó en %d min", .R_Late = "Se ejecutó tarde",
		.Asleep = "el Mac estaba en reposo", .Closed = "Diri no estaba abierto", .Busy = "Diri estaba ocupado",
		.L_Ran = "Ejecutada %s", .L_Failed = "Falló %s", .L_Missed = "Perdida %s", .L_Skipped = "Omitida %s",
		.On_Host = "%s en %s", .Wait_D1 = "Esperando a que se cierre Diri 1.0",
	},
	.ZH = {
		.Title = "定时任务", .New = "新建", .Active = "已启用", .Paused = "已暂停",
		.Empty = "还没有定时任务。",
		.Last_Failed = "上次运行失败",
		.Turn_On = "启用", .Turn_Off = "暂停",
		.Back = "定时任务", .Run_Now = "立即运行", .Edit = "编辑", .Delete = "删除",
		.Delete_Ask = "删除此定时任务？", .Cancel = "取消",
		.Show_All = "显示全部", .Show_Less = "收起",
		.When = "时间", .Next_Run = "下次运行", .Project = "项目", .Agent = "智能体",
		.Arguments = "参数", .Arguments_Hint = "可选 CLI 参数",
		.Gate_Script = "运行前检查", .Gate_Hint = "git status --porcelain | grep -q .",
		.Gate_Timeout = "超时", .Bad_Gate_Timeout = "超时需在 1 到 120 秒之间。",
		.Templates = "模板",
		.None = "无", .No_Project = "无项目",
		.Wake = "每次运行时唤醒 Mac",
		.Runs = "最近运行", .No_Runs = "尚未运行。",
		.New_Title = "新建定时任务", .Edit_Title = "编辑定时任务", .Save = "保存",
		.Discard_Ask = "放弃更改？", .Discard = "放弃", .Keep_Editing = "继续编辑",
		.Name = "名称", .Name_Hint = "取自提示词",
		.Prompt = "提示词", .Prompt_Hint = "智能体应该做什么？",
		.Repeat = "重复", .Days = "星期", .Every = "每隔", .Date = "日期", .Time = "时间",
		.Once = "单次", .Interval = "每隔几分钟或几小时", .Daily = "每天", .Weekdays = "工作日", .Chosen = "指定日期",
		.Minutes = "分钟", .Hours = "小时",
		.Next_Is = "下次运行：%s",
		.Need_Prompt = "请先填写提示词。", .Need_Day = "请至少选择一天。",
		.Need_Every = "请选择 5 分钟到 7 天之间。",
		.Bad_Date = "无法识别该日期。", .Bad_Time = "无法识别该时间。", .Past = "该时间已过。",
		.Offline = "未保存：Diri 后台服务没有响应。",
		.Too_Long = "提示词过长，无法保存。",
		.R_Working = "运行中", .R_Failed = "失败", .R_Skipped = "已跳过，上一次仍在运行",
		.R_Gate_Exit = "已跳过 · 检查退出 %d", .R_Gate_Timeout = "已跳过 · 检查超时", .R_Gate_Spawn = "已跳过 · 检查无法启动",
		.R_Missed = "已错过", .R_Missed_N = "错过 %d 次运行", .R_Done = "用时 %d 分钟", .R_Late = "延迟运行",
		.Asleep = "Mac 处于睡眠状态", .Closed = "Diri 未运行", .Busy = "Diri 正忙",
		.L_Ran = "%s运行", .L_Failed = "%s失败", .L_Missed = "%s错过", .L_Skipped = "%s跳过",
		.On_Host = "%s（%s）", .Wait_D1 = "等待 Diri 1.0 关闭",
	},
}

sched_tr :: proc(loc: Locale, s: Sched_Str) -> string {return SCHED_STRINGS[loc][s]}

// A translated format: the table's strings aren't constants.
sched_trf :: proc(loc: Locale, s: Sched_Str, args: ..any) -> string {return fmt.tprintf(SCHED_STRINGS[loc][s], ..args)}

sched_cap :: proc(s: string) -> string {
	if len(s) == 0 || s[0] < 'a' || s[0] > 'z' do return s
	return fmt.tprintf("%c%s", s[0] - 32, s[1:])
}

// "today 9:00", "in 5 min", "Fri 9:00", "Dec 24 9:00"; the year when it isn't this one.
sched_when_words :: proc(t, now: i64, z: Sched_Zone, loc: Locale) -> string {
	if t <= 0 do return ""
	if d := t - now; d >= 0 && d < 3600 {
		m := max(1, int((d + 59) / 60))
		switch loc {
		case .EN: return m == 1 ? "in a minute" : fmt.tprintf("in %d min", m)
		case .ES: return fmt.tprintf("en %d min", m)
		case .ZH: return fmt.tprintf("%d 分钟后", m)
		}
	}
	lt, ln := sched_local(z, t), sched_local(z, now)
	hm := ff_time_text(lt.hour * 60 + lt.minute)
	day := lt.day - ln.day
	near := [Locale][3]string{.EN = {"yesterday", "today", "tomorrow"}, .ES = {"ayer", "hoy", "mañana"}, .ZH = {"昨天", "今天", "明天"}}
	if day >= -1 && day <= 1 do return fmt.tprintf("%s %s", near[loc][day + 1], hm)
	if day > -7 && day < 7 do return fmt.tprintf("%s %s", FF_DAYS[loc][lt.wday], hm)
	mo := FF_MONTHS[loc][lt.month - 1]
	same := lt.year == ln.year
	switch loc {
	case .EN: return same ? fmt.tprintf("%s %d, %s", mo, lt.mday, hm) : fmt.tprintf("%s %d, %d, %s", mo, lt.mday, lt.year, hm)
	case .ES: return same ? fmt.tprintf("%d %s, %s", lt.mday, mo, hm) : fmt.tprintf("%d %s %d, %s", lt.mday, mo, lt.year, hm)
	case .ZH: return same ? fmt.tprintf("%d月%d日 %s", lt.month, lt.mday, hm) : fmt.tprintf("%d年%d月%d日 %s", lt.year, lt.month, lt.mday, hm)
	}
	return ""
}

@(private = "file")
join :: proc(parts: []string, loc: Locale) -> string {
	sb := strings.builder_make(context.temp_allocator)
	for p, i in parts {
		if i > 0 {
			switch loc {
			case .EN: strings.write_string(&sb, i == len(parts) - 1 ? " and " : ", ")
			case .ES: strings.write_string(&sb, i == len(parts) - 1 ? " y " : ", ")
			case .ZH: strings.write_string(&sb, "、")
			}
		}
		strings.write_string(&sb, p)
	}
	return strings.to_string(sb)
}

// When a rule runs: "Every weekday at 9:00", "Every 2 hours", "Once, Fri, Dec 12 at 9:00".
sched_rule_words :: proc(r: Sched_Rule, now: i64, z: Sched_Zone, loc: Locale) -> string {
	if r.kind == .Once {
		l := sched_local(z, r.at)
		d := ff_date_text(l.day, sched_local(z, now).day, loc)
		hm := ff_time_text(l.hour * 60 + l.minute)
		switch loc {
		case .EN: return fmt.tprintf("Once, %s at %s", d, hm)
		case .ES: return fmt.tprintf("Una vez, %s a las %s", d, hm)
		case .ZH: return fmt.tprintf("单次，%s %s", d, hm)
		}
	}
	if loc == .EN do return sched_rule_label(r, z)
	es := loc == .ES
	if r.kind == .Weekly {
		hm := ff_time_text(r.minute)
		days := ""
		switch r.days & SCHED_EVERY_DAY {
		case SCHED_EVERY_DAY: days = es ? "Todos los días" : "每天"
		case SCHED_WEEKDAYS:  days = es ? "De lunes a viernes" : "工作日"
		case SCHED_WEEKEND:   days = es ? "Los fines de semana" : "周末"
		case:
			names: [7]string
			n := 0
			for k in 0 ..< 7 {
				d := (k + 1) % 7
				if r.days & (1 << uint(d)) == 0 do continue
				names[n] = es ? FF_DAYS_LONG[.ES][d] : FF_DAYS[.ZH][d]
				n += 1
			}
			days = fmt.tprintf(es ? "Cada %s" : "每%s", join(names[:n], loc))
		}
		return es ? fmt.tprintf("%s a las %s", days, hm) : fmt.tprintf("%s %s", days, hm)
	}

	// Interval, maybe only in some hours or at exact minutes.
	base := ""
	if r.mins != 0 {
		parts := make([dynamic]string, 0, 60, context.temp_allocator)
		for m in 0 ..< 60 do if r.mins & (1 << uint(m)) != 0 do append(&parts, fmt.tprintf(":%02d", m))
		base = fmt.tprintf(es ? "Cada hora a las %s" : "每小时 %s", join(parts[:], loc))
	} else if r.every_min % 1440 == 0 && r.every_min > 1440 {
		base = fmt.tprintf(es ? "Cada %d días" : "每 %d 天", r.every_min / 1440)
	} else if r.every_min % 60 == 0 {
		h := r.every_min / 60
		base = h == 1 ? (es ? "Cada hora" : "每小时") : fmt.tprintf(es ? "Cada %d horas" : "每 %d 小时", h)
	} else {
		base = fmt.tprintf(es ? "Cada %d minutos" : "每 %d 分钟", r.every_min)
	}
	h := r.hours & 0xFFFFFF
	if h == 0 || h == 0xFFFFFF {
		if r.mins != 0 || r.phase_min == 0 || (r.every_min != 60 && 1440 % max(1, r.every_min) != 0) do return base
		if r.every_min == 60 do return fmt.tprintf(es ? "%s a las :%02d" : "%s :%02d", base, r.phase_min)
		return r.every_min > 60 ? fmt.tprintf(es ? "%s desde las %s" : "%s，从 %s 开始", base, ff_time_text(r.phase_min)) : base
	}
	if sched_hours_contiguous(h) {
		a, b := -1, -1
		for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 {if a < 0 do a = i; b = i}
		return fmt.tprintf(es ? "%s, de %d:00 a %d:59" : "%s，%d:00 至 %d:59", base, a, b)
	}
	parts := make([dynamic]string, 0, 24, context.temp_allocator)
	for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 do append(&parts, fmt.tprintf("%d:00", i))
	return fmt.tprintf(es ? "%s, en las horas de %s" : "%s，在 %s 的整点时段", base, join(parts[:], loc))
}

sched_gate_skip_words :: proc(exit_code: int, timed_out: bool, loc: Locale) -> string {
	if timed_out || exit_code == SCHED_GATE_EXIT_TIMEOUT do return sched_tr(loc, .R_Gate_Timeout)
	if exit_code == SCHED_GATE_EXIT_SPAWN do return sched_tr(loc, .R_Gate_Spawn)
	return sched_trf(loc, .R_Gate_Exit, exit_code)
}

// What happened in a run, in a few words. The run's own result or error comes first.
sched_run_words :: proc(r: ^Sched_C_Run, loc: Locale) -> string {
	late := ""
	#partial switch r.why {
	case .Asleep: late = sched_tr(loc, .Asleep)
	case .Closed: late = sched_tr(loc, .Closed)
	case .Late:   late = sched_tr(loc, .Busy)
	}
	sep := loc == .ZH ? "，" : ", "
	switch r.state {
	case .Running:
		if len(late) > 0 do return fmt.tprintf("%s%s%s", sched_tr(loc, .R_Working), sep, late)
		return sched_tr(loc, .R_Working)
	case .Failed:  return len(r.err) > 0 ? r.err : sched_tr(loc, .R_Failed)
	case .Skipped:
		if r.gate_skipped do return sched_gate_skip_words(r.gate_exit, r.gate_timeout, loc)
		return sched_tr(loc, .R_Skipped)
	case .Missed:
		what := r.missed > 0 ? sched_trf(loc, .R_Missed_N, r.missed + 1) : sched_tr(loc, .R_Missed)
		return fmt.tprintf("%s%s%s", what, sep, len(late) > 0 ? late : sched_tr(loc, .Closed))
	case .Done:
		if len(r.result) > 0 do return r.result
		if len(late) > 0 do return fmt.tprintf("%s%s%s", sched_tr(loc, .R_Late), sep, late)
		return sched_trf(loc, .R_Done, max(1, int((r.end - r.at + 30) / 60)))
	}
	return ""
}

sched_run_time :: proc(r: ^Sched_C_Run) -> i64 {return r.due > 0 ? r.due : r.at}

// The newest run in the list's right column: "Ran yesterday 9:00", "Failed Mon 9:00".
sched_last_run_words :: proc(s: ^Sched_C, now: i64, loc: Locale) -> (words: string, failed: bool) {
	if len(s.runs) == 0 do return "", false
	r := &s.runs[0]
	at := sched_when_words(sched_run_time(r), now, SCHED_LOCAL_ZONE, loc)
	switch r.state {
	case .Running: return sched_tr(loc, .R_Working), false
	case .Failed:  return sched_trf(loc, .L_Failed, at), true
	case .Skipped:
		if r.gate_skipped do return sched_gate_skip_words(r.gate_exit, r.gate_timeout, loc), false
		return sched_trf(loc, .L_Skipped, at), false
	case .Missed:  return sched_trf(loc, .L_Missed, at), false
	case .Done:
	}
	return sched_trf(loc, .L_Ran, at), false
}

sched_note_words :: proc(s: ^Sched_C, loc: Locale) -> string {
	return d1_note_waiting(s.note) ? sched_tr(loc, .Wait_D1) : s.note
}

sched_project_words :: proc(app: ^App_State, group: int, cwd, host: string) -> string {
	proj := ""
	if group >= 0 && group < app.group_count do proj = group_label(&app.groups[group], app.locale)
	if len(proj) == 0 && len(cwd) > 0 {
		q := strings.trim_right(cwd, "/")
		proj = q[strings.last_index_byte(q, '/') + 1:]
	}
	if len(proj) == 0 do proj = sched_tr(app.locale, .No_Project)
	return len(host) > 0 ? sched_trf(app.locale, .On_Host, proj, host) : proj
}

sched_agent_words :: proc(model_id: string, effort: Effort_Level = .Default) -> string {
	spec := model_spec_by_id(model_id)
	name := ""
	#partial switch spec.provider {
	case .Claude: name = strings.has_prefix(spec.label, "Claude") ? "" : "Claude Code"
	case .Codex:  name = strings.has_prefix(spec.label, "Codex") ? "" : "Codex"
	case .Gemini: name = strings.has_prefix(spec.label, "Gemini") ? "" : "Gemini"
	}
	base := len(name) == 0 ? spec.label : fmt.tprintf("%s, %s", name, spec.label)
	eff := effort_clamp(spec, effort)
	if eff == .Default || eff == spec.default_effort do return base
	return fmt.tprintf("%s · %s", base, effort_label(eff))
}
