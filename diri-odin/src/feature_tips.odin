package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

// ── Feature tips: quiet, self-retiring hints ─────────────────────────────────
// Surfaces what Diri can do one at a time, when it has just become useful, and never again once
// tried or dismissed. The gestures (pinch-to-Canvas, hold ⌘T, row swipe, split shell) show a small
// picture of the app; what the first-run pages used to explain (@ another agent, agents starting
// agents, events, another computer) and scheduling and computer use are drawn with the ribbon
// (feature_tips_ribbon.odin). The first comes after the first answer; then at most one a day.
//
// Placement: above the sidebar's footer, where the update note opens (update_ready.odin). A tip is
// about the app, not the session on screen, so it never sits over a pane. The session list gets
// shorter for it and its rows don't move. An update that is ready goes first; with the sidebar
// hidden the tip waits.
//
// Persistence: never auto-fades — a person may step away from their computer and
// come back to see it. Instead it plays two calm cycles of its miniature gesture
// stage and rests at 0 Hz (zero idle wakeups) until clicked, dismissed, or the
// person performs the feature themselves. Hovering replays one cycle.

Feature_Tip_Id :: enum u8 {
	Pinch_Canvas,
	Launch_Ring,
	Sidebar_Swipe,
	Scheduled,
	Computer_Use,
	Split_Shell,
	// What the old welcome pages showed, now said when it is useful (feature_tips_ribbon.odin).
	Tag_Agent, // after the first answer: @ another agent about it
	Many_Agents, // after a long task: an agent can start others
	Events, // once scheduling is known: start agents on events
	Remote, // after the Mac slept with an agent working: run on another computer
}

Feature_Tip_Set :: bit_set[Feature_Tip_Id; u16]

FT_COOLDOWN_SEC   :: i64(24 * 3600) // at most one tip a day
FT_LONG_TURN_SEC  :: f64(180)       // a task this long is worth splitting
FT_WARMUP_SEC     :: 45.0      // keep launch calm
FT_TYPE_QUIET_SEC :: 2.0       // never pop in while typing
FT_CYCLE_SEC      :: f32(3.2)       // one calm loop of the miniature gesture stage
FT_LOOPS_INITIAL  :: 2              // play twice on appear, then rest at 0 Hz
FT_LOOPS_HOVER    :: 1              // hover replays one loop, then rests at 0 Hz

FT_PAD         :: f32(10.0)
FT_STAGE_W     :: f32(48.0)
FT_STAGE_H     :: f32(40.0)
FT_STAGE_R     :: f32(8.0)
FT_GAP         :: f32(10.0)
FT_CLOSE_SZ    :: f32(20.0)
FT_TITLE_PT    :: f32(12.5)
FT_TITLE_LINE  :: f32(17.0)
FT_SUB_PT      :: f32(11.5)
FT_SUB_LINE    :: f32(15.0)
FT_STAGE_MIN_W :: f32(200.0) // a narrower sidebar shows only the words
FT_MIN_WIN_H   :: f32(480.0) // a shorter window keeps its rows

Ft_Hit :: enum u8 {
	None,
	Card,
	Close,
}

Feature_Tips :: struct {
	// Persisted in ~/.diri-odin/tips.json
	path:          string, // "" = no disk I/O (tests, headless renders)
	used:          Feature_Tip_Set,
	dismissed:     Feature_Tip_Set,
	shown:         Feature_Tip_Set, // came up at least once (for telling "did it after the tip" from "knew it")
	last_shown_at: i64,
	disabled:      bool,

	// Live state
	clicking:         bool, // the tip's own click is marking it used: counted as a click, not as doing it
	has_active:       bool,
	active:           Feature_Tip_Id,
	drawn_tip:        Feature_Tip_Id, // kept during fade-out after dismiss/use
	vis:              Spring,         // 0 = hidden, 1 = visible
	h:                f32,            // its height at the sidebar's width
	press:            Ft_Hit,
	press_sp:         Spring,
	card_r:           Rect,
	close_r:          Rect,
	card_hov:         bool,
	close_hov:        bool,
	reduce:           bool,

	// Miniature gesture animation clock (stops at rest -> 0 Hz idle)
	anim_phase:       f32, // 0..1 within a cycle
	anim_playing:     bool,
	anim_remaining:   f32, // remaining cycle progress (in cycles) before settling at rest

	// Quiet behavioral signals (in-memory per run)
	last_active_agent: int,
	session_switches:  int,
	new_taps:          int,
	last_key_at:       f64,
	started_at:        f64,
	started_init:      bool,
	working:           int, // agents working at the last frame
	turns_done:        int, // turns that finished while the app was open
	busy_since:        f64, // when the agents last went from none to some working
	long_turns:        int, // of those, ones that ran past FT_LONG_TURN_SEC
	slept_mid_turn:    bool, // the computer slept while an agent here was working
	sleep:             Sleep_Watch,
	kids_seen_n:       int, // agent_count when children were last counted
}

g_ftips: Feature_Tips
g_ftips_clock: f64 = -1       // >= 0 in tests / headless renders
g_ftips_unix: i64 = -1        // >= 0 in tests
g_ftips_force_reduce: bool    // tests / headless renders

// Settings › General row title and tooltip.
FT_SETTING := [Locale][2]string{
	.EN = {"Feature tips", "One hint at a time, when it is useful"},
	.ES = {"Consejos", "Una sugerencia a la vez, cuando sirve"},
	.ZH = {"功能提示", "在用得上时，一次一条提示"},
	.JA = {"機能のヒント", "役立つタイミングで 1 つずつ表示"},
	.KO = {"기능 팁", "필요할 때 하나씩 표시"},
}

@(private = "file")
ft_id_key :: proc(id: Feature_Tip_Id) -> string {
	switch id {
	case .Pinch_Canvas:  return "pinch_canvas"
	case .Launch_Ring:   return "launch_ring"
	case .Sidebar_Swipe: return "sidebar_swipe"
	case .Scheduled:     return "scheduled"
	case .Computer_Use:  return "computer_use"
	case .Split_Shell:   return "split_shell"
	case .Tag_Agent:     return "tag_agent"
	case .Many_Agents:   return "many_agents"
	case .Events:        return "events"
	case .Remote:        return "remote"
	}
	return ""
}

@(private = "file")
ft_id_parse :: proc(s: string) -> (Feature_Tip_Id, bool) {
	for id in Feature_Tip_Id {
		if ft_id_key(id) == s do return id, true
	}
	return .Pinch_Canvas, false
}

// Clear resting keyframe for each tip (also used under Reduce Motion).
ft_rest_phase :: proc(id: Feature_Tip_Id) -> f32 {
	switch id {
	case .Pinch_Canvas:  return 0.54 // 2×2 tile cluster with subtle pinch dots
	case .Launch_Ring:   return 0.64 // open radial ring with one slice highlighted
	case .Sidebar_Swipe: return 0.28 // middle row slid left revealing settle stop
	case .Scheduled:     return 0.7  // a line a day, looped at nine
	case .Computer_Use:  return 0.85 // rings round the window
	case .Split_Shell:   return 0.64 // chat beside dark terminal split
	case .Tag_Agent:     return 0.75 // two strands landed on the other agent
	case .Many_Agents:   return 0.7  // three lanes open
	case .Events:        return 0.8  // the ribbon has run on
	case .Remote:        return 0.9  // running round the other computer
	}
	return 0.5
}

ft_actionable :: proc(id: Feature_Tip_Id) -> bool {
	_ = id
	return true
}

// What clicking "Agents can start agents" starts the message with.
ft_many_prompt :: proc(loc: Locale) -> string {
	switch loc {
	case .EN: return "Split this across a few agents: "
	case .ES: return "Reparte esto entre varios agentes: "
	case .ZH: return "把这个分给几个智能体："
	case .JA: return "複数のエージェントに分担させて進めてください: "
	case .KO: return "여러 에이전트에 나눠서 진행해 줘: "
	}
	return ""
}

// The keys in a tip are the command's own, as this system writes them, so a rebinding shows.
ft_copy :: proc(loc: Locale, id: Feature_Tip_Id) -> (title, sub: string) {
	zoom, ring, shell := keys_label(.Canvas_Out), keys_label(.Session_New), keys_label(.Terminal_New)
	f :: fmt.tprintf
	when ODIN_OS == .Darwin {
		switch loc {
		case .EN:
			switch id {
			case .Pinch_Canvas:  return "Pinch for all sessions", len(zoom) > 0 ? f("Two fingers out, or %s", zoom) : "Two fingers out"
			case .Launch_Ring:   return f("Hold %s to pick", ring), "Chat, shell, note, browser"
			case .Sidebar_Swipe: return "Swipe a row to close", "Right: unread. Left: close"
			case .Scheduled:     return "Schedule a prompt", "For work that repeats"
			case .Computer_Use:  return "Let agents use apps", "Browser or desktop apps"
			case .Split_Shell:   return "Shell beside a chat", f("%s, and agents see it", shell)
			case .Tag_Agent:     return "Ask another agent", "Type @ and its name"
			case .Many_Agents:   return "Agents can start agents", "Ask it to split the work"
			case .Events:        return "Start agents on events", "A webhook, a file or Slack"
			case .Remote:        return "Keep going while you sleep", "Run on another computer"
			}
		case .ES:
			switch id {
			case .Pinch_Canvas:  return "Pellizca para ver tus sesiones", len(zoom) > 0 ? f("Dos dedos hacia fuera, o %s", zoom) : "Dos dedos hacia fuera"
			case .Launch_Ring:   return f("Mantén %s para elegir", ring), "Chat, terminal, nota o navegador"
			case .Sidebar_Swipe: return "Desliza una fila", "Derecha no leído, izquierda archivar"
			case .Scheduled:     return "Programa un mensaje", "Tareas periódicas en segundo plano"
			case .Computer_Use:  return "Deja que usen tus apps", "Navegador o escritorio"
			case .Split_Shell:   return "Abre una terminal al lado", f("Pulsa %s — el agente ve tu división", shell)
			case .Tag_Agent:     return "Pregunta a otro agente", "Escribe @ y su nombre"
			case .Many_Agents:   return "Un agente inicia otros", "Pídele que reparta el trabajo"
			case .Events:        return "Inicia agentes con eventos", "Un webhook, un archivo o Slack"
			case .Remote:        return "Sigue mientras duermes", "En otro ordenador"
			}
		case .ZH:
			switch id {
			case .Pinch_Canvas:  return "捏合查看全部会话", len(zoom) > 0 ? f("双指捏合，或按 %s", zoom) : "双指捏合"
			case .Launch_Ring:   return f("长按 %s 快速选择", ring), "对话、终端、笔记或浏览器"
			case .Sidebar_Swipe: return "轻扫会话行", "右滑标为未读，左滑归档"
			case .Scheduled:     return "定时运行提示词", "按计划自动执行重复任务"
			case .Computer_Use:  return "让代理操作你的应用", "控制浏览器或桌面应用"
			case .Split_Shell:   return "在对话旁打开终端", f("按 %s，代理能看到分屏内容", shell)
			case .Tag_Agent:     return "问另一个智能体", "输入 @ 和它的名字"
			case .Many_Agents:   return "智能体可以启动智能体", "让它把工作分出去"
			case .Events:        return "由事件启动智能体", "Webhook、文件或 Slack 消息"
			case .Remote:        return "睡觉时也继续", "在另一台电脑上运行会话"
			}
		case .JA:
			switch id {
			case .Pinch_Canvas:  return "ピンチで全セッション表示", len(zoom) > 0 ? f("2 本指でピンチ、または %s", zoom) : "2 本指でピンチ"
			case .Launch_Ring:   return f("%s 長押しで選択", ring), "チャット、シェル、メモ、ブラウザ"
			case .Sidebar_Swipe: return "行をスワイプして閉じる", "右で未読、左で閉じる"
			case .Scheduled:     return "プロンプトを予約実行", "繰り返しの作業に"
			case .Computer_Use:  return "エージェントでアプリを操作", "ブラウザやデスクトップアプリ"
			case .Split_Shell:   return "チャットの横にシェル", f("%s で分割、エージェントも参照", shell)
			case .Tag_Agent:     return "別のエージェントに聞く", "@ と名前を入力"
			case .Many_Agents:   return "エージェントが他を起動", "作業の分担を頼めます"
			case .Events:        return "イベントでエージェント起動", "Webhook、ファイル、Slack"
			case .Remote:        return "スリープ中も作業を継続", "別のコンピュータで実行"
			}
		case .KO:
			switch id {
			case .Pinch_Canvas:  return "핀치로 모든 세션 보기", len(zoom) > 0 ? f("두 손가락 핀치 또는 %s", zoom) : "두 손가락 핀치"
			case .Launch_Ring:   return f("%s 길게 눌러 선택", ring), "채팅, 셸, 메모, 브라우저"
			case .Sidebar_Swipe: return "행을 밀어서 닫기", "오른쪽 읽지 않음, 왼쪽 닫기"
			case .Scheduled:     return "프롬프트 예약 실행", "반복되는 작업에"
			case .Computer_Use:  return "에이전트의 앱 사용 허용", "브라우저 또는 데스크톱 앱"
			case .Split_Shell:   return "채팅 옆에 셸 열기", f("%s로 열면 에이전트도 확인", shell)
			case .Tag_Agent:     return "다른 에이전트에게 묻기", "@와 이름 입력"
			case .Many_Agents:   return "에이전트가 에이전트 실행", "작업을 나눠 달라고 요청"
			case .Events:        return "이벤트로 에이전트 시작", "웹훅, 파일 또는 Slack"
			case .Remote:        return "자는 동안에도 계속 실행", "다른 컴퓨터에서 실행"
			}
		}
	} else {
		switch loc {
		case .EN:
			switch id {
			case .Pinch_Canvas:  return "Zoom out to all sessions", f("Press %s anytime", zoom)
			case .Launch_Ring:   return f("Hold %s to pick", ring), "Chat, shell, note, browser"
			case .Sidebar_Swipe: return "Swipe a row to close", "Right: unread. Left: close"
			case .Scheduled:     return "Schedule a prompt", "For work that repeats"
			case .Computer_Use:  return "Let agents use apps", "Browser or desktop apps"
			case .Split_Shell:   return "Shell beside a chat", f("%s, and agents see it", shell)
			case .Tag_Agent:     return "Ask another agent", "Type @ and its name"
			case .Many_Agents:   return "Agents can start agents", "Ask it to split the work"
			case .Events:        return "Start agents on events", "A webhook, a file or Slack"
			case .Remote:        return "Keep going while you sleep", "Run on another computer"
			}
		case .ES:
			switch id {
			case .Pinch_Canvas:  return "Aleja para ver tus sesiones", f("Pulsa %s cuando quieras", zoom)
			case .Launch_Ring:   return f("Mantén %s para elegir", ring), "Chat, terminal, nota o navegador"
			case .Sidebar_Swipe: return "Desliza una fila", "Derecha no leído, izquierda archivar"
			case .Scheduled:     return "Programa un mensaje", "Tareas periódicas en segundo plano"
			case .Computer_Use:  return "Deja que usen tus apps", "Navegador o escritorio"
			case .Split_Shell:   return "Abre una terminal al lado", f("Pulsa %s — el agente ve tu división", shell)
			case .Tag_Agent:     return "Pregunta a otro agente", "Escribe @ y su nombre"
			case .Many_Agents:   return "Un agente inicia otros", "Pídele que reparta el trabajo"
			case .Events:        return "Inicia agentes con eventos", "Un webhook, un archivo o Slack"
			case .Remote:        return "Sigue mientras duermes", "En otro ordenador"
			}
		case .ZH:
			switch id {
			case .Pinch_Canvas:  return "缩小查看全部会话", f("随时按 %s", zoom)
			case .Launch_Ring:   return f("长按 %s 快速选择", ring), "对话、终端、笔记或浏览器"
			case .Sidebar_Swipe: return "轻扫会话行", "右滑标为未读，左滑归档"
			case .Scheduled:     return "定时运行提示词", "按计划自动执行重复任务"
			case .Computer_Use:  return "让代理操作你的应用", "控制浏览器或桌面应用"
			case .Split_Shell:   return "在对话旁打开终端", f("按 %s，代理能看到分屏内容", shell)
			case .Tag_Agent:     return "问另一个智能体", "输入 @ 和它的名字"
			case .Many_Agents:   return "智能体可以启动智能体", "让它把工作分出去"
			case .Events:        return "由事件启动智能体", "Webhook、文件或 Slack 消息"
			case .Remote:        return "睡觉时也继续", "在另一台电脑上运行会话"
			}
		case .JA:
			switch id {
			case .Pinch_Canvas:  return "縮小して全セッション表示", f("いつでも %s", zoom)
			case .Launch_Ring:   return f("%s 長押しで選択", ring), "チャット、シェル、メモ、ブラウザ"
			case .Sidebar_Swipe: return "行をスワイプして閉じる", "右で未読、左で閉じる"
			case .Scheduled:     return "プロンプトを予約実行", "繰り返しの作業に"
			case .Computer_Use:  return "エージェントでアプリを操作", "ブラウザやデスクトップアプリ"
			case .Split_Shell:   return "チャットの横にシェル", f("%s で分割、エージェントも参照", shell)
			case .Tag_Agent:     return "別のエージェントに聞く", "@ と名前を入力"
			case .Many_Agents:   return "エージェントが他を起動", "作業の分担を頼めます"
			case .Events:        return "イベントでエージェント起動", "Webhook、ファイル、Slack"
			case .Remote:        return "スリープ中も作業を継続", "別のコンピュータで実行"
			}
		case .KO:
			switch id {
			case .Pinch_Canvas:  return "축소해 모든 세션 보기", f("언제든 %s 누르기", zoom)
			case .Launch_Ring:   return f("%s 길게 눌러 선택", ring), "채팅, 셸, 메모, 브라우저"
			case .Sidebar_Swipe: return "행을 밀어서 닫기", "오른쪽 읽지 않음, 왼쪽 닫기"
			case .Scheduled:     return "프롬프트 예약 실행", "반복되는 작업에"
			case .Computer_Use:  return "에이전트의 앱 사용 허용", "브라우저 또는 데스크톱 앱"
			case .Split_Shell:   return "채팅 옆에 셸 열기", f("%s로 열면 에이전트도 확인", shell)
			case .Tag_Agent:     return "다른 에이전트에게 묻기", "@와 이름 입력"
			case .Many_Agents:   return "에이전트가 에이전트 실행", "작업을 나눠 달라고 요청"
			case .Events:        return "이벤트로 에이전트 시작", "웹훅, 파일 또는 Slack"
			case .Remote:        return "자는 동안에도 계속 실행", "다른 컴퓨터에서 실행"
			}
		}
	}
	return "", ""
}

// A tip that names a key needs the command to have one.
@(private = "file")
ft_has_key :: proc(id: Feature_Tip_Id) -> bool {
	#partial switch id {
	case .Pinch_Canvas: return ODIN_OS == .Darwin || len(keys_label(.Canvas_Out)) > 0 // or a pinch
	case .Launch_Ring:  return len(keys_label(.Session_New)) > 0
	case .Split_Shell:  return len(keys_label(.Terminal_New)) > 0
	}
	return true
}

// ── Persistence (~/.diri-odin/tips.json) ─────────────────────────────────────

ft_save :: proc(f: ^Feature_Tips) {
	if len(f.path) == 0 do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"used":[`)
	first := true
	for id in Feature_Tip_Id {
		if id not_in f.used do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, ft_id_key(id))
	}
	strings.write_string(&sb, `],"dismissed":[`)
	first = true
	for id in Feature_Tip_Id {
		if id not_in f.dismissed do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, ft_id_key(id))
	}
	strings.write_string(&sb, `],"shown":[`)
	first = true
	for id in Feature_Tip_Id {
		if id not_in f.shown do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		json_write_str(&sb, ft_id_key(id))
	}
	fmt.sbprintf(&sb, `],"last_shown_at":%d,"disabled":%s}`, f.last_shown_at, f.disabled ? "true" : "false")
	tmp := fmt.tprintf("%s.tmp", f.path)
	if os.write_entire_file(tmp, transmute([]u8)strings.to_string(sb)) == nil {
		_ = os.rename(tmp, f.path)
	}
}

ft_load :: proc(f: ^Feature_Tips, path: string) {
	f.path = strings.clone(path)
	f.last_active_agent = -1
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	o, ok := v.(json.Object)
	if !ok do return
	if arr, aok := o["used"].(json.Array); aok {
		for item in arr {
			if s, sok := item.(json.String); sok {
				if id, pok := ft_id_parse(s); pok do f.used += {id}
			}
		}
	}
	if arr, aok := o["dismissed"].(json.Array); aok {
		for item in arr {
			if s, sok := item.(json.String); sok {
				if id, pok := ft_id_parse(s); pok do f.dismissed += {id}
			}
		}
	}
	if arr, aok := o["shown"].(json.Array); aok {
		for item in arr {
			if s, sok := item.(json.String); sok {
				if id, pok := ft_id_parse(s); pok do f.shown += {id}
			}
		}
	}
	f.last_shown_at = json_obj_i64(o, "last_shown_at", 0)
	f.disabled = json_obj_bool(o, "disabled", false)
}

feature_tips_init :: proc() {
	ft_load(&g_ftips, fmt.tprintf("%s/tips.json", diri_ensure_data_dir()))
}

feature_tips_enabled :: proc() -> bool {
	return !g_ftips.disabled
}

feature_tips_set_enabled :: proc(on: bool) {
	if g_ftips.disabled == !on do return
	g_ftips.disabled = !on
	if !on {
		g_ftips.has_active = false
		g_ftips.vis.target = 0
		g_ftips.anim_playing = false
	}
	ft_save(&g_ftips)
}

// ── Usage & signal hooks ─────────────────────────────────────────────────────

feature_tips_mark_used :: proc(id: Feature_Tip_Id) {
	f := &g_ftips
	changed := id not_in f.used
	// Telemetry (analytics.odin): did it after the tip came up, or knew it before it ever did.
	if changed && !f.clicking && len(f.path) > 0 do ft_mark(id, id in f.shown ? "used" : "knew")
	f.used += {id}
	if f.has_active && f.active == id {
		f.has_active = false
		f.vis.target = 0
		f.anim_playing = false
	}
	if changed do ft_save(f)
}

feature_tips_note_new_tap :: proc() {
	g_ftips.new_taps += 1
}

feature_tips_note_key :: proc(app: ^App_State) {
	g_ftips.last_key_at = ft_now(app)
}

@(private = "file")
ft_now :: proc(app: ^App_State) -> f64 {
	return g_ftips_clock >= 0 ? g_ftips_clock : app.elapsed_sec
}

@(private = "file")
ft_unix :: proc() -> i64 {
	return g_ftips_unix >= 0 ? g_ftips_unix : diri_now_unix()
}

@(private = "file")
ft_reduce_motion :: proc() -> bool {
	if g_ftips_force_reduce do return true
	if g_ftips_clock >= 0 do return false
	when ODIN_TEST {
		return false
	} else {
		return diri_os_reduce_motion()
	}
}

@(private = "file")
ft_has_any_split :: proc(app: ^App_State) -> bool {
	for &sp in app.splits {
		if sp.active && sp.pane_count > 1 do return true
	}
	return false
}

@(private = "file")
ft_sync_implicit_usage :: proc(app: ^App_State) {
	f := &g_ftips
	if len(g_sched_ui.list) > 0 do feature_tips_mark_used(.Scheduled)
	if g_bext.status == .Connected do feature_tips_mark_used(.Computer_Use)
	if ft_has_any_split(app) do feature_tips_mark_used(.Split_Shell)
	if len(app.client.events.sources) > 0 do feature_tips_mark_used(.Events)
	if len(g_remote.hosts) > 0 do feature_tips_mark_used(.Remote)
	// Children: one means another agent was asked something, several from one parent mean an agent
	// started them. Counted again only when the list changes.
	if app.agent_count != f.kids_seen_n {
		f.kids_seen_n = app.agent_count
		for i in 0 ..< app.agent_count {
			a := &app.agents[i]
			if remote_agent_is(a) do feature_tips_mark_used(.Remote)
			if a.parent_id_len == 0 do continue
			feature_tips_mark_used(.Tag_Agent)
			kids := 0
			pid := string(a.parent_id_buf[:a.parent_id_len])
			for j in 0 ..< app.agent_count {
				b := &app.agents[j]
				if b.parent_id_len > 0 && string(b.parent_id_buf[:b.parent_id_len]) == pid do kids += 1
			}
			if kids >= 2 do feature_tips_mark_used(.Many_Agents)
		}
	}
}

// What the agents are doing, once a frame: turns that end, long ones, and a sleep in the middle.
@(private = "file")
ft_watch_turns :: proc(app: ^App_State, now: f64) {
	f := &g_ftips
	w := 0
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if row_working(a) && !remote_agent_is(a) do w += 1
	}
	if w > 0 && f.working == 0 do f.busy_since = now
	if w < f.working {
		f.turns_done += f.working - w
		if w == 0 && now - f.busy_since >= FT_LONG_TURN_SEC do f.long_turns += 1
	}
	when !ODIN_TEST {
		if g_ftips_clock < 0 && sleep_watch(&f.sleep, diri_now_unix(), diri_awake_ms()) > 0 && f.working > 0 do f.slept_mid_turn = true
	}
	f.working = w
}

@(private = "file")
ft_eligible :: proc(f: ^Feature_Tips, id: Feature_Tip_Id) -> bool {
	return id not_in f.used && id not_in f.dismissed && ft_has_key(id)
}

ft_pick_candidate :: proc(f: ^Feature_Tips, app: ^App_State) -> (Feature_Tip_Id, bool) {
	n := app.agent_count
	// Said when it just became useful, before the ones that wait for habits.
	if ft_eligible(f, .Remote) && f.slept_mid_turn {
		return .Remote, true
	}
	if ft_eligible(f, .Tag_Agent) && f.turns_done >= 1 {
		return .Tag_Agent, true
	}
	if ft_eligible(f, .Many_Agents) && f.long_turns >= 1 {
		return .Many_Agents, true
	}
	if ft_eligible(f, .Pinch_Canvas) && n >= 3 && f.session_switches >= 3 {
		return .Pinch_Canvas, true
	}
	if ft_eligible(f, .Launch_Ring) && f.new_taps >= 3 {
		return .Launch_Ring, true
	}
	when ODIN_OS == .Darwin {
		if ft_eligible(f, .Sidebar_Swipe) && app.sidebar_open && n >= 5 {
			return .Sidebar_Swipe, true
		}
	}
	if ft_eligible(f, .Split_Shell) && n >= 2 && f.session_switches >= 4 {
		return .Split_Shell, true
	}
	if ft_eligible(f, .Scheduled) && n >= 3 {
		return .Scheduled, true
	}
	when HAS_COMPUTER_USE {
		if ft_eligible(f, .Computer_Use) && n >= 3 && (ODIN_OS == .Darwin || app.computer_use.status == .Ready) {
			return .Computer_Use, true
		}
	}
	if ft_eligible(f, .Events) && n >= 5 && .Scheduled in (f.used | f.dismissed) {
		return .Events, true
	}
	return .Pinch_Canvas, false
}

// A one-time fact about a tip for usage analytics: `tip.<key>.<what>`.
ft_mark :: proc(id: Feature_Tip_Id, what: string) {
	analytics_mark(fmt.tprintf("tip.%s.%s", ft_id_key(id), what))
}

// Show a specific tip immediately (also used by tests and headless renders).
feature_tips_show :: proc(f: ^Feature_Tips, id: Feature_Tip_Id, now_unix: i64, save := true) {
	if save {
		f.shown += {id}
		ft_mark(id, "shown")
	}
	f.has_active = true
	f.active = id
	f.drawn_tip = id
	f.last_shown_at = now_unix
	f.vis.target = 1.0
	f.reduce = ft_reduce_motion()
	if f.reduce {
		f.anim_phase = ft_rest_phase(id)
		f.anim_playing = false
		f.anim_remaining = 0
	} else {
		f.anim_phase = 0
		f.anim_playing = true
		f.anim_remaining = f32(FT_LOOPS_INITIAL) + ft_rest_phase(id)
	}
	if save do ft_save(f)
}

ft_dismiss :: proc(f: ^Feature_Tips) {
	if !f.has_active do return
	id := f.active
	f.dismissed += {id}
	if len(f.path) > 0 do ft_mark(id, "dismissed")
	f.has_active = false
	f.vis.target = 0
	f.anim_playing = false
	ft_save(f)
}

// ── Layout & frame step ──────────────────────────────────────────────────────

// A ruled skin's footer is a bar of its own, so the card stands clear of it.
@(private = "file")
ft_gap :: proc() -> f32 {return active_skin_spec().list_style == .Ruled ? 10.0 : 0}
@(private = "file")
ft_pad :: proc() -> f32 {return active_skin_spec().list_style == .Ruled ? 12.0 : FT_PAD}

// What the words get beside the stage, if there is one.
@(private = "file")
ft_text_w :: proc(w: f32) -> (tw: f32, stage: bool) {
	stage = w >= FT_STAGE_MIN_W
	return max(60, w - ft_pad() * 2 - (stage ? FT_STAGE_W + FT_GAP : 0)), stage
}

ft_height :: proc(loc: Locale, id: Feature_Tip_Id, w: f32) -> f32 {
	title, sub := ft_copy(loc, id)
	tw, stage := ft_text_w(w)
	_, h1 := measure_text_wrapped(title, tw - FT_CLOSE_SZ + 4, FT_TITLE_PT, FT_TITLE_LINE, .Medium)
	_, h2 := measure_text_wrapped(sub, tw, FT_SUB_PT, FT_SUB_LINE)
	return max(stage ? FT_STAGE_H : 0, h1 + 1 + h2) + ft_pad() * 2
}

// Height it takes from the bottom of the session list.
feature_tips_list_inset :: proc() -> f32 {
	a := clamp(g_ftips.vis.value, 0, 1)
	return a <= 0.004 ? 0 : (g_ftips.h + ft_gap() + skin_sidebar_note_gap() + UN_GAP) * a
}

// Once per frame, before the sidebar is laid out. `w` is the width its rows get; `place` = the sidebar is
// open and nothing else is there; `quiet` = now is a moment to come up (a menu that opens later doesn't
// send it away, so the rows stay put).
feature_tips_frame :: proc(app: ^App_State, w: f32, mx, my: f32, place, quiet: bool, dt: f32) -> (anim: bool) {
	f := &g_ftips
	now := ft_now(app)
	if !f.started_init {
		f.started_init = true
		f.started_at = now
		f.last_active_agent = app.active_agent
	}

	// Track natural session switches without scattering hooks across main.odin.
	if app.active_agent != f.last_active_agent {
		if f.last_active_agent >= 0 && app.active_agent >= 0 {
			f.session_switches += 1
		}
		f.last_active_agent = app.active_agent
	}

	ft_watch_turns(app, now)
	ft_sync_implicit_usage(app)
	f.reduce = ft_reduce_motion()

	visible_ok := !f.disabled && place

	// Never pop in while the person is actively typing or during startup warmup.
	if visible_ok && quiet && !f.has_active && f.vis.value <= 0.01 {
		quiet_ok := (now - f.started_at) >= FT_WARMUP_SEC && (now - f.last_key_at) >= FT_TYPE_QUIET_SEC
		u_now := ft_unix()
		cool_ok := f.last_shown_at == 0 || (u_now - f.last_shown_at) >= FT_COOLDOWN_SEC
		if quiet_ok && cool_ok {
			if id, ok := ft_pick_candidate(f, app); ok {
				feature_tips_show(f, id, u_now, true)
			}
		}
	}

	f.vis.target = (f.has_active && visible_ok) ? 1.0 : 0.0
	if f.reduce {
		if f.vis.value != f.vis.target {
			f.vis = spring_init(f.vis.target)
		}
	} else {
		anim |= spring_step(&f.vis, dt, 0.20)
	}
	anim |= spring_step(&f.press_sp, dt, 0.11)

	if f.vis.value <= 0.004 {
		f.card_r = {}
		f.close_r = {}
		f.card_hov = false
		f.close_hov = false
		return
	}

	tip_id := f.has_active ? f.active : f.drawn_tip
	f.h = ft_height(app.locale, tip_id, w)

	// Where the last frame drew it; this one's draw sets it again.
	was_hov := f.card_hov
	f.card_hov = quiet && visible_ok && f.has_active && rect_contains(f.card_r, mx, my)
	f.close_hov = f.card_hov && rect_contains(f.close_r, mx, my)
	f.card_r, f.close_r = {}, {}

	// Re-hovering a resting tip replays one calm cycle of the gesture animation, then returns to 0 Hz.
	if f.card_hov && !was_hov && !f.anim_playing && !f.reduce && f.has_active {
		f.anim_playing = true
		f.anim_remaining = f32(FT_LOOPS_HOVER)
	}

	if f.anim_playing && !f.reduce && f.has_active && visible_ok {
		step := clamp(dt, 0, 0.05) / FT_CYCLE_SEC
		if step >= f.anim_remaining {
			f.anim_phase = ft_rest_phase(tip_id)
			f.anim_remaining = 0
			f.anim_playing = false
		} else {
			f.anim_phase += step
			for f.anim_phase >= 1.0 do f.anim_phase -= 1.0
			f.anim_remaining -= step
			anim = true
		}
	} else if f.reduce {
		f.anim_phase = ft_rest_phase(tip_id)
		f.anim_playing = false
	}
	return
}

// ── Pointer ──────────────────────────────────────────────────────────────────

@(private = "file")
ft_hit :: proc(x, y: f32) -> Ft_Hit {
	f := &g_ftips
	if !f.has_active || f.vis.value < 0.4 do return .None
	if rect_contains(f.close_r, x, y) do return .Close
	if rect_contains(f.card_r, x, y) do return .Card
	return .None
}

feature_tips_hover_pointer :: proc(x, y: f32) -> bool {
	h := ft_hit(x, y)
	if h == .Close do return true
	if h == .Card do return ft_actionable(g_ftips.active)
	return false
}

feature_tips_mouse_down :: proc(app: ^App_State, sidebar_shown: bool, x, y: f32) -> bool {
	if !sidebar_shown || app.beh.overlay_count > 0 do return false
	h := ft_hit(x, y)
	if h == .None do return false
	g_ftips.press = h
	if h == .Close || ft_actionable(g_ftips.active) {
		g_ftips.press_sp.target = 1.0
	}
	return true
}

feature_tips_mouse_up :: proc(app: ^App_State, win_w, win_h, x, y: f32) -> bool {
	f := &g_ftips
	if f.press == .None do return false
	was := f.press
	f.press = .None
	f.press_sp.target = 0
	if ft_hit(x, y) != was do return true
	switch was {
	case .None:
	case .Close:
		ft_dismiss(f)
	case .Card:
		if !f.has_active || !ft_actionable(f.active) do return true
		id := f.active
		if len(f.path) > 0 do ft_mark(id, "clicked")
		f.clicking = true
		feature_tips_mark_used(id)
		f.clicking = false
		ft_run_action(app, id, win_w, win_h)
	}
	return true
}

// Does what a tip is about. Help's buttons for the same things come here too (help_settings.odin).
ft_run_action :: proc(app: ^App_State, id: Feature_Tip_Id, win_w, win_h: f32) {
	switch id {
	case .Pinch_Canvas:
		canvas_request(.Out)
	case .Launch_Ring:
		items: [RING_MAX]Launcher_Item
		n := ring_build_items(app, &items)
		if n > 0 {
			for app.beh.overlay_count > 0 do behavior_dismiss_top(&app.beh)
			cx, cy := win_w * 0.5, win_h * 0.5
			ring_open(&g_ring, cx, cy, items[:n], ring_group(app), cx, cy, ring_now())
			g_ring.sticky = true
		}
	case .Sidebar_Swipe:
		sb_swipe_preview(app)
	case .Scheduled:
		sched_page_open(app, .List, "")
	case .Computer_Use:
		cua_onboarding_open(app, .Full, win_w, win_h)
	case .Split_Shell:
		_ = terminal_open_here(app, true)
	case .Tag_Agent:
		// The @ goes in the message box, and the names come up under it.
		app.beh.focused_id = ID_COMPOSER_INPUT
		cur := field_str(&app.composer_field)
		at := clamp(field_cursor(&app.composer_field), 0, len(cur))
		need_space := at > 0 && cur[at - 1] != ' ' && cur[at - 1] != '\n'
		_ = field_append_text(&app.composer_field, need_space ? " @" : "@", true)
		mention_popup_sync(&app.mention_popup, field_str(&app.composer_field), field_cursor(&app.composer_field))
	case .Many_Agents:
		app.beh.focused_id = ID_COMPOSER_INPUT
		_ = field_append_text(&app.composer_field, ft_many_prompt(app.locale), true)
	case .Events:
		settings_open_tab(app, .Events, compute_settings_geom(app, win_w, win_h).dlg_r, g_ftips.card_r)
	case .Remote:
		settings_open_tab(app, .Hosts, compute_settings_geom(app, win_w, win_h).dlg_r, g_ftips.card_r)
	}
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
ft_a :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * clamp(a, 0, 1)}
}

@(private = "file")
ft_mix :: proc(a, b, t: f32) -> f32 {
	return a + (b - a) * t
}

@(private = "file")
ft_smooth :: proc(t, a, b: f32) -> f32 {
	x := clamp((t - a) / (b - a), 0, 1)
	return x * x * (3 - 2 * x)
}

// Part of the sidebar, drawn with it: the same quiet fill as the update note.
feature_tips_draw :: proc(dl: ^Draw_List, sg: ^Sidebar_Geom, loc: Locale, th: ^Theme, mx, my: f32, blocked: bool) {
	f := &g_ftips
	if f.vis.value <= 0.004 || f.h <= 0 do return
	x := sg.footer_r.x + SBG_MARGIN
	ft_draw_at(dl, skin_sidebar_note_rect(Rect{x, sg.footer_r.y - f.h - ft_gap(), sg.settings_r.x + sg.settings_r.w - x, f.h}), loc, th, blocked)
}

ft_place :: proc(f: ^Feature_Tips, r: Rect) {
	f.card_r = r
	f.close_r = Rect{r.x + r.w - FT_CLOSE_SZ - 5.0, r.y + 5.0, FT_CLOSE_SZ, FT_CLOSE_SZ}
}

ft_draw_at :: proc(dl: ^Draw_List, at: Rect, loc: Locale, th: ^Theme, blocked: bool) {
	f := &g_ftips
	a := clamp(f.vis.value, 0, 1)
	tip_id := f.has_active ? f.active : f.drawn_tip
	r := at
	ft_place(f, r)
	if !f.reduce do r.y += (1.0 - a) * 6.0
	if f.press == .Card && ft_actionable(tip_id) do r = rect_scale_center(r, 1.0 - 0.015 * f.press_sp.value)

	hov_card := !blocked && f.card_hov && !f.close_hov && ft_actionable(tip_id)
	if !skin_draw_card(dl, r, th, hov_card, a, UN_RADIUS) {
		draw_rect(dl, r, ft_a(th.hover_fill, a), UN_RADIUS)
		if hov_card do draw_rect(dl, r, ft_a(th.hover_fill, a * 0.6), UN_RADIUS)
	}

	tx := r.x + ft_pad()
	tw, has_stage := ft_text_w(r.w)
	if has_stage {
		stage := Rect{tx, r.y + ft_pad(), FT_STAGE_W, FT_STAGE_H}
		stage_r := skin_surface_radius(th, 2, FT_STAGE_R)
		if !skin_draw_card_icon(dl, stage, th, a) do draw_rect(dl, stage, ft_a(surface_color(th, th.dark ? 1 : (theme_skin(th).id != .Default ? 2 : 0)), a), stage_r, ft_a(th.border, a * 0.75), 1.0)
		ft_draw_stage(dl, stage, tip_id, f.anim_phase, th, a)
		tx += FT_STAGE_W + FT_GAP
	}

	title, sub := ft_copy(loc, tip_id)
	_, h1 := measure_text_wrapped(title, tw - FT_CLOSE_SZ + 4, FT_TITLE_PT, FT_TITLE_LINE, .Medium)
	_, h2 := measure_text_wrapped(sub, tw, FT_SUB_PT, FT_SUB_LINE)
	ty := r.y + (r.h - h1 - h2 - 1) * 0.5
	draw_text_wrapped(dl, title, tx, ty, tw - FT_CLOSE_SZ + 4, FT_TITLE_PT, FT_TITLE_LINE, ft_a(th.text, a), skin_has_ruled_lists(th) ? .Bold : .Medium)
	draw_text_wrapped(dl, sub, tx, ty + h1 + 1, tw, FT_SUB_PT, FT_SUB_LINE, ft_a(th.text_secondary, a))

	// Top-right: quiet close button (subtle at rest, crisp on hover).
	cr := Rect{r.x + r.w - FT_CLOSE_SZ - 5.0, r.y + 5.0, FT_CLOSE_SZ, FT_CLOSE_SZ}
	if !blocked && f.close_hov {
		cr_s := f.press == .Close ? rect_scale_center(cr, 1.0 - 0.06 * f.press_sp.value) : cr
		if !skin_draw_button(dl, cr_s, cr_s.h * 0.5, th, .Toolbar_Icon, true, f.press == .Close, -1.0) {
			draw_rect(dl, cr_s, ft_a(th.hover_fill, a), cr_s.h * 0.5)
		}
	}
	close_alpha: f32 = (!blocked && f.close_hov) ? 0.95 : ((!blocked && f.card_hov) ? 0.72 : 0.42)
	close_col := (!blocked && f.close_hov) ? th.text : th.text_muted
	draw_close_icon(dl, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5, ft_a(close_col, a * close_alpha))
}

// ── Procedural micro-animations (48×40pt, Metal/GL/D3D SDF quads) ────────────

@(private = "file")
ft_draw_stage :: proc(dl: ^Draw_List, s: Rect, id: Feature_Tip_Id, p: f32, th: ^Theme, a: f32) {
	old := clip_push(dl, Rect{s.x + 1, s.y + 1, s.w - 2, s.h - 2})
	defer dl.clip = old

	switch id {
	case .Pinch_Canvas:  ft_anim_pinch(dl, s, p, th, a)
	case .Launch_Ring:   ft_anim_ring(dl, s, p, th, a)
	case .Sidebar_Swipe: ft_anim_swipe(dl, s, p, th, a)
	case .Scheduled:     ftr_draw_scheduled(dl, s, p, th, a)
	case .Computer_Use:  ftr_draw_cua(dl, s, p, th, a)
	case .Split_Shell:   ft_anim_split(dl, s, p, th, a)
	case .Tag_Agent:     ftr_draw_tag(dl, s, p, th, a)
	case .Many_Agents:   ftr_draw_many(dl, s, p, th, a)
	case .Events:        ftr_draw_events(dl, s, p, th, a)
	case .Remote:        ftr_draw_remote(dl, s, p, th, a)
	}
}

// 1. Pinch out / in: a single session pane shrinks into a 2×2 canvas of tiles as two fingertips converge.
@(private = "file")
ft_anim_pinch :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	// Zoom factor z: 0 = single pane, 1 = 2×2 canvas
	z_in := ft_smooth(p, 0.14, 0.46)
	z_out := ft_smooth(p, 0.72, 0.94)
	z := z_in * (1.0 - z_out)

	cx, cy := s.x + s.w * 0.5, s.y + s.h * 0.5
	accent := theme_tok(th, .Link)
	tile_bg := surface_color(th, th.dark ? 3 : 7)
	tile_dim := surface_color(th, th.dark ? 2 : 5)

	// 2×2 canvas geometry (in stage coordinates)
	tw, th_h, gap := f32(15.0), f32(11.0), f32(3.5)
	grid_w := tw * 2 + gap
	grid_h := th_h * 2 + gap
	gx0 := cx - grid_w * 0.5
	gy0 := cy - grid_h * 0.5

	// Other three tiles appear around the shrinking active tile as z rises.
	if z > 0.04 {
		others := [3][2]f32{
			{gx0 + tw + gap, gy0},
			{gx0, gy0 + th_h + gap},
			{gx0 + tw + gap, gy0 + th_h + gap},
		}
		oa := a * ft_smooth(z, 0.18, 0.85)
		for pos in others {
			ox := ft_mix(cx - tw * 0.5, pos[0], z)
			oy := ft_mix(cy - th_h * 0.5, pos[1], z)
			tr_r := Rect{ox, oy, tw, th_h}
			draw_rect(dl, tr_r, ft_a(tile_dim, oa), 2.5, ft_a(th.border, oa), 0.75)
			// Tiny content bar inside each background tile
			draw_rect(dl, Rect{ox + 2.5, oy + 3.0, tw - 6.0, 1.5}, ft_a(th.text_muted, oa * 0.55), 0.75)
			draw_rect(dl, Rect{ox + 2.5, oy + 6.0, tw - 9.0, 1.5}, ft_a(th.text_muted, oa * 0.35), 0.75)
		}
	}

	// Primary (active) pane morphs seamlessly from full single session into top-left canvas tile.
	single := Rect{cx - 16.5, cy - 12.0, 33.0, 24.0}
	active_tile := Rect{gx0, gy0, tw, th_h}
	ar := Rect{
		x = ft_mix(single.x, active_tile.x, z),
		y = ft_mix(single.y, active_tile.y, z),
		w = ft_mix(single.w, active_tile.w, z),
		h = ft_mix(single.h, active_tile.h, z),
	}
	active_border := mix_rgb(th.border_strong, accent, z * 0.75, ft_mix(0.9, 0.85, z))
	draw_rect(dl, ar, ft_a(tile_bg, a), ft_mix(4.0, 2.5, z), ft_a(active_border, a), 1.0)

	// Tiny header + text lines inside the active pane scale with it.
	pad := ft_mix(3.5, 2.2, z)
	lh := ft_mix(2.0, 1.4, z)
	draw_rect(dl, Rect{ar.x + pad, ar.y + pad, max(3.0, ar.w * 0.52), lh}, ft_a(th.text_secondary, a * 0.7), lh * 0.5)
	draw_rect(dl, Rect{ar.x + pad, ar.y + pad + lh + 2.2, max(2.5, ar.w * 0.36), lh}, ft_a(th.text_muted, a * 0.45), lh * 0.5)
	if z < 0.7 {
		ba := a * (1.0 - ft_smooth(z, 0.25, 0.7))
		draw_rect(dl, Rect{ar.x + pad, ar.y + ar.h - pad - 3.0, ar.w - pad * 2, 3.0}, ft_a(th.hover_fill, ba), 1.5)
	}

	// Two translucent fingertip indicators gliding diagonally inward on pinch-out and outward on pinch-in.
	pinch_vis := ft_smooth(p, 0.08, 0.20) * (1.0 - ft_smooth(p, 0.90, 0.99))
	if pinch_vis > 0.02 {
		// Diagonal offset shrinks from 13pt (apart) to 5.5pt (pinched together)
		d := ft_mix(13.0, 5.5, z)
		dx := d * 0.92
		dy := d * 0.68
		pts := [2][2]f32{
			{cx + dx, cy - dy},
			{cx - dx, cy + dy},
		}
		fa := a * pinch_vis
		ring_col := th.dark ? Color{1, 1, 1, 0.72} : Color{0.1, 0.1, 0.12, 0.62}
		core_col := th.dark ? Color{1, 1, 1, 0.24} : Color{0.1, 0.1, 0.12, 0.14}
		for pt in pts {
			draw_rect(dl, Rect{pt[0] - 3.6, pt[1] - 3.6, 7.2, 7.2}, ft_a(core_col, fa), 3.6, ft_a(ring_col, fa), 1.0)
		}
	}
}

// 2. Hold ⌘T launch ring: center keycap presses, 6-node ring blooms around it, highlight glides to a slice.
@(private = "file")
ft_anim_ring :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	cx, cy := s.x + s.w * 0.5, s.y + s.h * 0.5
	open := ft_smooth(p, 0.18, 0.44) * (1.0 - ft_smooth(p, 0.80, 0.96))
	press := ft_smooth(p, 0.04, 0.14) * (1.0 - ft_smooth(p, 0.24, 0.36))
	accent := theme_tok(th, .Link)

	// Outer ring + 6 radial launcher dots
	if open > 0.02 {
		rad := ft_mix(5.0, 14.0, open)
		ring_r := Rect{cx - rad, cy - rad, rad * 2, rad * 2}
		draw_rect(dl, ring_r, Color{0, 0, 0, 0}, rad, ft_a(th.border_strong, a * open * 0.75), 1.0)

		sel_t := ft_smooth(p, 0.44, 0.68)
		sel_ang := ft_mix(-math.PI * 0.5, -math.PI * 0.5 + math.PI * 2.0 / 3.0, sel_t)
		for i in 0 ..< 6 {
			ang := -math.PI * 0.5 + f32(i) * (math.PI / 3.0)
			nx := cx + math.cos(ang) * rad
			ny := cy + math.sin(ang) * rad
			// Distance from gliding selector angle
			diff := math.abs(math.atan2(math.sin(ang - sel_ang), math.cos(ang - sel_ang)))
			hot := clamp(1.0 - diff / 0.55, 0, 1) * ft_smooth(p, 0.36, 0.50)
			dot_d := ft_mix(3.4, 5.2, hot)
			col := mix_rgb(th.text_muted, accent, hot, ft_mix(0.65, 0.95, hot))
			draw_rect(dl, Rect{nx - dot_d * 0.5, ny - dot_d * 0.5, dot_d, dot_d}, ft_a(col, a * open), dot_d * 0.5)
		}
	}

	// Center keycap shrinks cleanly into the ring's hub when open
	kw := ft_mix(20.0, 12.0, open) * (1.0 - 0.08 * press)
	kh := ft_mix(13.0, 12.0, open) * (1.0 - 0.08 * press)
	kr := Rect{cx - kw * 0.5, cy - kh * 0.5, kw, kh}
	kfill := surface_color(th, th.dark ? 3 : 7)
	draw_rect(dl, kr, ft_a(kfill, a), ft_mix(3.5, kh * 0.5, open), ft_a(th.border_strong, a * 0.85), 1.0)
	if open < 0.75 {
		ka := a * (1.0 - ft_smooth(open, 0.25, 0.75))
		lbl := ODIN_OS == .Darwin ? "⌘T" : "^T"
		draw_text_center(dl, lbl, kr, 7.5, ft_a(th.text_secondary, ka), .Medium)
	}
}

// 3. Sidebar row swipe: middle row slides left to reveal a settle mark, then right for an unread dot.
@(private = "file")
ft_anim_swipe :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	cx, cy := s.x + s.w * 0.5, s.y + s.h * 0.5
	rw, rh, gap := f32(28.0), f32(7.5), f32(3.5)
	rx := cx - rw * 0.5
	y0 := cy - (rh * 3 + gap * 2) * 0.5

	left_t := ft_smooth(p, 0.08, 0.26) * (1.0 - ft_smooth(p, 0.36, 0.50))
	right_t := ft_smooth(p, 0.56, 0.74) * (1.0 - ft_smooth(p, 0.84, 0.96))
	dx := (right_t - left_t) * 6.5

	row_bg := surface_color(th, th.dark ? 3 : 7)
	row_dim := surface_color(th, th.dark ? 2 : 5)
	accent := theme_tok(th, .Link)

	// Top and bottom static rows
	for i in ([2]int{0, 2}) {
		ry := y0 + f32(i) * (rh + gap)
		draw_rect(dl, Rect{rx, ry, rw, rh}, ft_a(row_dim, a * 0.8), 2.5)
		draw_rect(dl, Rect{rx + 3.0, ry + 3.0, rw * 0.48, 1.5}, ft_a(th.text_muted, a * 0.4), 0.75)
	}

	// Middle row + revealed action mark in its gap
	my := y0 + (rh + gap)
	if left_t > 0.05 {
		// Quiet settle pill revealed on the right
		draw_rect(dl, Rect{rx + rw - 5.5, my + 1.5, 5.5, rh - 3.0}, ft_a(th.text_secondary, a * left_t * 0.8), 2.0)
	}
	if right_t > 0.05 {
		// Unread dot revealed on the left
		draw_rect(dl, Rect{rx + 1.0, my + (rh - 4.0) * 0.5, 4.0, 4.0}, ft_a(accent, a * right_t), 2.0)
	}
	mr := Rect{rx + dx, my, rw, rh}
	draw_rect(dl, mr, ft_a(row_bg, a), 2.5, ft_a(th.border_strong, a * 0.85), 0.75)
	draw_rect(dl, Rect{mr.x + 3.0, mr.y + 3.0, rw * 0.56, 1.5}, ft_a(th.text, a * 0.75), 0.75)
}

@(private = "file")
ft_rect_perim_pt :: proc(r: Rect, dist: f32) -> (f32, f32) {
	d := dist
	if d <= r.w do return r.x + d, r.y
	d -= r.w
	if d <= r.h do return r.x + r.w, r.y + d
	d -= r.h
	if d <= r.w do return r.x + r.w - d, r.y + r.h
	d -= r.w
	return r.x, r.y + r.h - clamp(d, 0, r.h)
}

// 6. Split shell: single chat pane narrows left as a dark terminal slides open beside it.
@(private = "file")
ft_anim_split :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	cx, cy := s.x + s.w * 0.5, s.y + s.h * 0.5
	sp := ft_smooth(p, 0.16, 0.46) * (1.0 - ft_smooth(p, 0.80, 0.96))
	accent := theme_tok(th, .Link)

	full_w, h := f32(34.0), f32(23.0)
	x0 := cx - full_w * 0.5
	y0 := cy - h * 0.5
	gap := f32(3.0)

	left_w := ft_mix(full_w, (full_w - gap) * 0.5, sp)
	left_r := Rect{x0, y0, left_w, h}
	draw_rect(dl, left_r, ft_a(surface_color(th, th.dark ? 3 : 7), a), 3.5, ft_a(th.border_strong, a * 0.85), 0.9)
	draw_rect(dl, Rect{left_r.x + 3.0, left_r.y + 5.0, max(3.0, left_w - 7.0), 1.8}, ft_a(th.text_secondary, a * 0.65), 0.9)
	draw_rect(dl, Rect{left_r.x + 3.0, left_r.y + 9.0, max(2.0, left_w - 9.0), 1.8}, ft_a(th.text_muted, a * 0.45), 0.9)
	draw_rect(dl, Rect{left_r.x + 3.0, left_r.y + h - 5.5, max(3.0, left_w - 6.0), 2.5}, ft_a(th.hover_fill, a), 1.25)

	if sp > 0.04 {
		rw := (full_w - gap) * 0.5
		rx := x0 + left_w + gap
		term_r := Rect{rx, y0, rw, h}
		term_bg := th.dark ? Color{0.06, 0.06, 0.07, 1} : Color{0.14, 0.14, 0.16, 1}
		draw_rect(dl, term_r, ft_a(term_bg, a * sp), 3.5, ft_a(th.border_strong, a * sp * 0.85), 0.9)
		// Prompt bar + accent cursor inside miniature terminal
		draw_rect(dl, Rect{rx + 3.0, y0 + 5.5, 3.0, 1.5}, ft_a(accent, a * sp), 0.75)
		draw_rect(dl, Rect{rx + 7.0, y0 + 5.5, 5.5, 1.5}, ft_a(Color{0.85, 0.85, 0.88, 0.75}, a * sp), 0.75)
		draw_rect(dl, Rect{rx + 3.0, y0 + 9.5, 2.5, 3.5}, ft_a(Color{0.92, 0.92, 0.95, 0.85}, a * sp), 0.5)
	}
}
