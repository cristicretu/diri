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
	.JA = {
		.Title = "スケジュール", .New = "新規", .Active = "有効", .Paused = "一時停止",
		.Empty = "スケジュールはありません。",
		.Last_Failed = "前回の実行に失敗しました",
		.Turn_On = "有効にする", .Turn_Off = "一時停止",
		.Back = "スケジュール", .Run_Now = "今すぐ実行", .Edit = "編集", .Delete = "削除",
		.Delete_Ask = "このスケジュールを削除しますか？", .Cancel = "キャンセル",
		.Show_All = "すべて表示", .Show_Less = "折りたたむ",
		.When = "日時", .Next_Run = "次回実行", .Project = "プロジェクト", .Agent = "エージェント",
		.Arguments = "引数", .Arguments_Hint = "任意の CLI フラグ",
		.Gate_Script = "実行前チェック", .Gate_Hint = "git status --porcelain | grep -q .",
		.Gate_Timeout = "タイムアウト", .Bad_Gate_Timeout = "タイムアウトは 1〜120 秒の範囲で指定してください。",
		.Templates = "テンプレート",
		.None = "なし", .No_Project = "プロジェクトなし",
		.Wake = "実行時に Mac のスリープを解除",
		.Runs = "最近の実行", .No_Runs = "まだ実行されていません。",
		.New_Title = "新規スケジュール", .Edit_Title = "スケジュールを編集", .Save = "保存",
		.Discard_Ask = "変更を破棄しますか？", .Discard = "破棄", .Keep_Editing = "編集を続ける",
		.Name = "名前", .Name_Hint = "プロンプトから自動設定",
		.Prompt = "プロンプト", .Prompt_Hint = "エージェントに何をさせますか？",
		.Repeat = "繰り返し", .Days = "曜日", .Every = "間隔", .Date = "日付", .Time = "時刻",
		.Once = "1 回のみ", .Interval = "数分または数時間ごと", .Daily = "毎日", .Weekdays = "平日", .Chosen = "曜日を指定",
		.Minutes = "分", .Hours = "時間",
		.Next_Is = "次回実行: %s",
		.Need_Prompt = "先にプロンプトを入力してください。", .Need_Day = "曜日を 1 つ以上選択してください。",
		.Need_Every = "5 分から 7 日の間で指定してください。",
		.Bad_Date = "有効な日付ではありません。", .Bad_Time = "有効な時刻ではありません。", .Past = "指定された時刻は過去です。",
		.Offline = "保存できませんでした: Diri のバックグラウンドサービスが応答していません。",
		.Too_Long = "プロンプトが長すぎて保存できません。",
		.R_Working = "実行中", .R_Failed = "失敗", .R_Skipped = "スキップ（前回の実行が継続中）",
		.R_Gate_Exit = "スキップ · チェック終了コード %d", .R_Gate_Timeout = "スキップ · チェックがタイムアウト", .R_Gate_Spawn = "スキップ · チェックを開始できません",
		.R_Missed = "未実行", .R_Missed_N = "%d 回の実行を逃しました", .R_Done = "%d 分で完了", .R_Late = "遅延実行",
		.Asleep = "Mac がスリープ中でした", .Closed = "Diri が起動していませんでした", .Busy = "Diri がビジー状態でした",
		.L_Ran = "%s に実行", .L_Failed = "%s に失敗", .L_Missed = "%s に未実行", .L_Skipped = "%s にスキップ",
		.On_Host = "%s（%s）", .Wait_D1 = "Diri 1.0 の終了を待機中",
	},
	.KO = {
		.Title = "예약 작업", .New = "새 예약", .Active = "활성", .Paused = "일시정지",
		.Empty = "예약된 작업이 없습니다.",
		.Last_Failed = "마지막 실행 실패",
		.Turn_On = "켜기", .Turn_Off = "끄기",
		.Back = "예약 작업", .Run_Now = "지금 실행", .Edit = "편집", .Delete = "삭제",
		.Delete_Ask = "이 예약을 삭제할까요?", .Cancel = "취소",
		.Show_All = "모두 보기", .Show_Less = "접기",
		.When = "일정", .Next_Run = "다음 실행", .Project = "프로젝트", .Agent = "에이전트",
		.Arguments = "인수", .Arguments_Hint = "선택적 CLI 플래그",
		.Gate_Script = "실행 전 확인", .Gate_Hint = "git status --porcelain | grep -q .",
		.Gate_Timeout = "제한 시간", .Bad_Gate_Timeout = "제한 시간은 1~120초 사이여야 합니다.",
		.Templates = "템플릿",
		.None = "없음", .No_Project = "프로젝트 없음",
		.Wake = "실행할 때마다 Mac 깨우기",
		.Runs = "최근 실행", .No_Runs = "아직 실행되지 않았습니다.",
		.New_Title = "새 예약", .Edit_Title = "예약 편집", .Save = "저장",
		.Discard_Ask = "변경 사항을 버릴까요?", .Discard = "버리기", .Keep_Editing = "계속 편집",
		.Name = "이름", .Name_Hint = "프롬프트에서 자동 입력",
		.Prompt = "프롬프트", .Prompt_Hint = "에이전트가 무엇을 해야 하나요?",
		.Repeat = "반복", .Days = "요일", .Every = "간격", .Date = "날짜", .Time = "시간",
		.Once = "한 번", .Interval = "몇 분 또는 몇 시간마다", .Daily = "매일", .Weekdays = "평일", .Chosen = "요일 선택",
		.Minutes = "분", .Hours = "시간",
		.Next_Is = "다음 실행: %s",
		.Need_Prompt = "먼저 프롬프트를 입력하세요.", .Need_Day = "요일을 하나 이상 선택하세요.",
		.Need_Every = "5분에서 7일 사이로 선택하세요.",
		.Bad_Date = "올바른 날짜가 아닙니다.", .Bad_Time = "올바른 시간이 아닙니다.", .Past = "이미 지난 시간입니다.",
		.Offline = "저장되지 않음: Diri 백그라운드 서비스가 응답하지 않습니다.",
		.Too_Long = "프롬프트가 너무 길어 저장할 수 없습니다.",
		.R_Working = "실행 중", .R_Failed = "실패", .R_Skipped = "건너뜀, 이전 실행이 진행 중입니다",
		.R_Gate_Exit = "건너뜀 · 확인 종료 코드 %d", .R_Gate_Timeout = "건너뜀 · 확인 시간 초과", .R_Gate_Spawn = "건너뜀 · 확인을 시작할 수 없음",
		.R_Missed = "놓침", .R_Missed_N = "%d회 실행 놓침", .R_Done = "%d분 만에 완료", .R_Late = "지연 실행",
		.Asleep = "Mac이 잠자기 상태였습니다", .Closed = "Diri가 실행 중이 아니었습니다", .Busy = "Diri가 바빴습니다",
		.L_Ran = "%s 실행됨", .L_Failed = "%s 실패", .L_Missed = "%s 놓침", .L_Skipped = "%s 건너뜀",
		.On_Host = "%s (%s)", .Wait_D1 = "Diri 1.0 종료 대기 중",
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
		case .JA: return fmt.tprintf("%d 分後", m)
		case .KO: return fmt.tprintf("%d분 후", m)
		}
	}
	lt, ln := sched_local(z, t), sched_local(z, now)
	hm := ff_time_text(lt.hour * 60 + lt.minute)
	day := lt.day - ln.day
	near := [Locale][3]string{
		.EN = {"yesterday", "today", "tomorrow"},
		.ES = {"ayer", "hoy", "mañana"},
		.ZH = {"昨天", "今天", "明天"},
		.JA = {"昨日", "今日", "明日"},
		.KO = {"어제", "오늘", "내일"},
	}
	if day >= -1 && day <= 1 do return fmt.tprintf("%s %s", near[loc][day + 1], hm)
	if day > -7 && day < 7 do return fmt.tprintf("%s %s", FF_DAYS[loc][lt.wday], hm)
	mo := FF_MONTHS[loc][lt.month - 1]
	same := lt.year == ln.year
	switch loc {
	case .EN: return same ? fmt.tprintf("%s %d, %s", mo, lt.mday, hm) : fmt.tprintf("%s %d, %d, %s", mo, lt.mday, lt.year, hm)
	case .ES: return same ? fmt.tprintf("%d %s, %s", lt.mday, mo, hm) : fmt.tprintf("%d %s %d, %s", lt.mday, mo, lt.year, hm)
	case .ZH, .JA: return same ? fmt.tprintf("%d月%d日 %s", lt.month, lt.mday, hm) : fmt.tprintf("%d年%d月%d日 %s", lt.year, lt.month, lt.mday, hm)
	case .KO: return same ? fmt.tprintf("%d월 %d일 %s", lt.month, lt.mday, hm) : fmt.tprintf("%d년 %d월 %d일 %s", lt.year, lt.month, lt.mday, hm)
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
			case .ZH, .JA: strings.write_string(&sb, "、")
			case .KO: strings.write_string(&sb, ", ")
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
		case .JA: return fmt.tprintf("1 回のみ、%s %s", d, hm)
		case .KO: return fmt.tprintf("한 번, %s %s", d, hm)
		}
	}
	if loc == .EN do return sched_rule_label(r, z)
	if r.kind == .Weekly {
		hm := ff_time_text(r.minute)
		days := ""
		switch r.days & SCHED_EVERY_DAY {
		case SCHED_EVERY_DAY:
			#partial switch loc {
			case .ES: days = "Todos los días"
			case .ZH: days = "每天"
			case .JA: days = "毎日"
			case .KO: days = "매일"
			}
		case SCHED_WEEKDAYS:
			#partial switch loc {
			case .ES: days = "De lunes a viernes"
			case .ZH: days = "工作日"
			case .JA: days = "平日"
			case .KO: days = "평일"
			}
		case SCHED_WEEKEND:
			#partial switch loc {
			case .ES: days = "Los fines de semana"
			case .ZH: days = "周末"
			case .JA: days = "週末"
			case .KO: days = "주말"
			}
		case:
			names: [7]string
			n := 0
			for k in 0 ..< 7 {
				d := (k + 1) % 7
				if r.days & (1 << uint(d)) == 0 do continue
				#partial switch loc {
				case .ES: names[n] = FF_DAYS_LONG[.ES][d]
				case .ZH: names[n] = FF_DAYS[.ZH][d]
				case .JA: names[n] = FF_DAYS[.JA][d]
				case .KO: names[n] = FF_DAYS_MIN[.KO][d]
				}
				n += 1
			}
			j := join(names[:n], loc)
			#partial switch loc {
			case .ES: days = fmt.tprintf("Cada %s", j)
			case .ZH: days = fmt.tprintf("每%s", j)
			case .JA: days = fmt.tprintf("毎週%s", j)
			case .KO: days = fmt.tprintf("매주 %s", j)
			}
		}
		return loc == .ES ? fmt.tprintf("%s a las %s", days, hm) : fmt.tprintf("%s %s", days, hm)
	}

	// Interval, maybe only in some hours or at exact minutes.
	base := ""
	if r.mins != 0 {
		parts := make([dynamic]string, 0, 60, context.temp_allocator)
		for m in 0 ..< 60 do if r.mins & (1 << uint(m)) != 0 do append(&parts, fmt.tprintf(":%02d", m))
		j := join(parts[:], loc)
		#partial switch loc {
		case .ES: base = fmt.tprintf("Cada hora a las %s", j)
		case .ZH: base = fmt.tprintf("每小时 %s", j)
		case .JA: base = fmt.tprintf("毎時 %s", j)
		case .KO: base = fmt.tprintf("매시간 %s", j)
		}
	} else if r.every_min % 1440 == 0 && r.every_min > 1440 {
		d := r.every_min / 1440
		#partial switch loc {
		case .ES: base = fmt.tprintf("Cada %d días", d)
		case .ZH: base = fmt.tprintf("每 %d 天", d)
		case .JA: base = fmt.tprintf("%d 日ごと", d)
		case .KO: base = fmt.tprintf("%d일마다", d)
		}
	} else if r.every_min % 60 == 0 {
		h := r.every_min / 60
		#partial switch loc {
		case .ES: base = h == 1 ? "Cada hora" : fmt.tprintf("Cada %d horas", h)
		case .ZH: base = h == 1 ? "每小时" : fmt.tprintf("每 %d 小时", h)
		case .JA: base = h == 1 ? "毎時" : fmt.tprintf("%d 時間ごと", h)
		case .KO: base = h == 1 ? "매시간" : fmt.tprintf("%d시간마다", h)
		}
	} else {
		#partial switch loc {
		case .ES: base = fmt.tprintf("Cada %d minutos", r.every_min)
		case .ZH: base = fmt.tprintf("每 %d 分钟", r.every_min)
		case .JA: base = fmt.tprintf("%d 分ごと", r.every_min)
		case .KO: base = fmt.tprintf("%d분마다", r.every_min)
		}
	}
	h := r.hours & 0xFFFFFF
	if h == 0 || h == 0xFFFFFF {
		if r.mins != 0 || r.phase_min == 0 || (r.every_min != 60 && 1440 % max(1, r.every_min) != 0) do return base
		if r.every_min == 60 {
			return loc == .ES ? fmt.tprintf("%s a las :%02d", base, r.phase_min) : fmt.tprintf("%s :%02d", base, r.phase_min)
		}
		if r.every_min > 60 {
			t := ff_time_text(r.phase_min)
			#partial switch loc {
			case .ES: return fmt.tprintf("%s desde las %s", base, t)
			case .ZH: return fmt.tprintf("%s，从 %s 开始", base, t)
			case .JA: return fmt.tprintf("%s（%s から）", base, t)
			case .KO: return fmt.tprintf("%s (%s부터)", base, t)
			}
		}
		return base
	}
	if sched_hours_contiguous(h) {
		a, b := -1, -1
		for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 {if a < 0 do a = i; b = i}
		#partial switch loc {
		case .ES: return fmt.tprintf("%s, de %d:00 a %d:59", base, a, b)
		case .ZH: return fmt.tprintf("%s，%d:00 至 %d:59", base, a, b)
		case .JA: return fmt.tprintf("%s、%d:00〜%d:59", base, a, b)
		case .KO: return fmt.tprintf("%s, %d:00~%d:59", base, a, b)
		}
	}
	parts := make([dynamic]string, 0, 24, context.temp_allocator)
	for i in 0 ..< 24 do if h & (1 << uint(i)) != 0 do append(&parts, fmt.tprintf("%d:00", i))
	j := join(parts[:], loc)
	#partial switch loc {
	case .ES: return fmt.tprintf("%s, en las horas de %s", base, j)
	case .ZH: return fmt.tprintf("%s，在 %s 的整点时段", base, j)
	case .JA: return fmt.tprintf("%s（%s の時間帯）", base, j)
	case .KO: return fmt.tprintf("%s (%s 시간대)", base, j)
	}
	return base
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
	sep := ", "
	#partial switch loc {
	case .ZH: sep = "，"
	case .JA: sep = "、"
	}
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
