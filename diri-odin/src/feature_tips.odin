package diri

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

// ── Feature tips: quiet, self-retiring Corner Pocket hints ───────────────────
// Surfaces hidden Diri Odin capabilities (pinch-to-Canvas, hold ⌘T launch ring,
// sidebar row swipe, scheduled prompts, Computer Use, split shell) one at a time,
// only when relevant, and never again once tried or dismissed.
//
// Placement: top-right of the active workspace sheet, just below the toolbar,
// leaving the sidebar footer to Update_Note and keeping clear of the composer,
// approval cards, and native browser views (WKWebView sits above Metal).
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
}

Feature_Tip_Set :: bit_set[Feature_Tip_Id; u16]

FT_COOLDOWN_SEC   :: i64(48 * 3600) // at most one tip every two days
FT_WARMUP_SEC     :: 45.0      // keep launch calm
FT_TYPE_QUIET_SEC :: 2.0       // never pop in while typing
FT_CYCLE_SEC      :: f32(3.2)       // one calm loop of the miniature gesture stage
FT_LOOPS_INITIAL  :: 2              // play twice on appear, then rest at 0 Hz
FT_LOOPS_HOVER    :: 1              // hover replays one loop, then rests at 0 Hz

FT_CARD_MIN_W  :: f32(248.0)
FT_CARD_MAX_W  :: f32(296.0)
FT_CARD_H      :: f32(58.0)
FT_CARD_R      :: f32(14.0)
FT_PAD         :: f32(9.0)
FT_STAGE_W     :: f32(48.0)
FT_STAGE_H     :: f32(40.0)
FT_STAGE_R     :: f32(8.0)
FT_GAP         :: f32(10.0)
FT_CLOSE_SZ    :: f32(20.0)
FT_EDGE_X      :: f32(16.0)
FT_EDGE_Y      :: f32(16.0)
FT_MIN_SHEET_W :: f32(520.0)
FT_MIN_SHEET_H :: f32(240.0)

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
	last_shown_at: i64,
	disabled:      bool,

	// Live state
	has_active:       bool,
	active:           Feature_Tip_Id,
	drawn_tip:        Feature_Tip_Id, // kept during fade-out after dismiss/use
	vis:              Spring,         // 0 = hidden, 1 = visible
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
}

g_ftips: Feature_Tips
g_ftips_clock: f64 = -1       // >= 0 in tests / headless renders
g_ftips_unix: i64 = -1        // >= 0 in tests
g_ftips_force_reduce: bool    // tests / headless renders

// Settings › General row title and tooltip.
FT_SETTING := [Locale][2]string{
	.EN = {"Feature tips", "Subtle hints for gestures and shortcuts"},
	.ES = {"Consejos", "Sugerencias sutiles para gestos y atajos"},
	.ZH = {"功能提示", "手势与快捷键的轻提示"},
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
	case .Scheduled:     return 0.66 // clock swept + scheduled row arrived
	case .Computer_Use:  return 0.50 // perimeter light rounding the top-right corner
	case .Split_Shell:   return 0.64 // chat beside dark terminal split
	}
	return 0.5
}

ft_actionable :: proc(id: Feature_Tip_Id) -> bool {
	_ = id
	return true
}

// The keys in a tip are the command's own, as this system writes them, so a rebinding shows.
ft_copy :: proc(loc: Locale, id: Feature_Tip_Id) -> (title, sub: string) {
	zoom, ring, shell := keys_label(.Canvas_Out), keys_label(.Session_New), keys_label(.Terminal_New)
	f :: fmt.tprintf
	when ODIN_OS == .Darwin {
		switch loc {
		case .EN:
			switch id {
			case .Pinch_Canvas:  return "Pinch to see all sessions", len(zoom) > 0 ? f("Two fingers out, or %s", zoom) : "Two fingers out"
			case .Launch_Ring:   return f("Hold %s to pick", ring), "Chat, terminal, note, or browser"
			case .Sidebar_Swipe: return "Swipe a row to close it", "Right for unread, left to close"
			case .Scheduled:     return "Schedule a prompt", "Run recurring work on its own"
			case .Computer_Use:  return "Let agents use your apps", "Browser or desktop apps"
			case .Split_Shell:   return "Open a shell beside chat", f("Press %s — agents see your split", shell)
			}
		case .ES:
			switch id {
			case .Pinch_Canvas:  return "Pellizca para ver tus sesiones", len(zoom) > 0 ? f("Dos dedos hacia fuera, o %s", zoom) : "Dos dedos hacia fuera"
			case .Launch_Ring:   return f("Mantén %s para elegir", ring), "Chat, terminal, nota o navegador"
			case .Sidebar_Swipe: return "Desliza una fila", "Derecha no leído, izquierda archivar"
			case .Scheduled:     return "Programa un mensaje", "Tareas periódicas en segundo plano"
			case .Computer_Use:  return "Deja que usen tus apps", "Navegador o escritorio"
			case .Split_Shell:   return "Abre una terminal al lado", f("Pulsa %s — el agente ve tu división", shell)
			}
		case .ZH:
			switch id {
			case .Pinch_Canvas:  return "捏合查看全部会话", len(zoom) > 0 ? f("双指捏合，或按 %s", zoom) : "双指捏合"
			case .Launch_Ring:   return f("长按 %s 快速选择", ring), "对话、终端、笔记或浏览器"
			case .Sidebar_Swipe: return "轻扫会话行", "右滑标为未读，左滑归档"
			case .Scheduled:     return "定时运行提示词", "按计划自动执行重复任务"
			case .Computer_Use:  return "让代理操作你的应用", "控制浏览器或桌面应用"
			case .Split_Shell:   return "在对话旁打开终端", f("按 %s，代理能看到分屏内容", shell)
			}
		}
	} else {
		switch loc {
		case .EN:
			switch id {
			case .Pinch_Canvas:  return "Zoom out to all sessions", f("Press %s anytime", zoom)
			case .Launch_Ring:   return f("Hold %s to pick", ring), "Chat, terminal, note, or browser"
			case .Sidebar_Swipe: return "Swipe a row to close it", "Right for unread, left to close"
			case .Scheduled:     return "Schedule a prompt", "Run recurring work on its own"
			case .Computer_Use:  return "Let agents use your apps", "Browser or desktop apps"
			case .Split_Shell:   return "Open a shell beside chat", f("Press %s — agents see your split", shell)
			}
		case .ES:
			switch id {
			case .Pinch_Canvas:  return "Aleja para ver tus sesiones", f("Pulsa %s cuando quieras", zoom)
			case .Launch_Ring:   return f("Mantén %s para elegir", ring), "Chat, terminal, nota o navegador"
			case .Sidebar_Swipe: return "Desliza una fila", "Derecha no leído, izquierda archivar"
			case .Scheduled:     return "Programa un mensaje", "Tareas periódicas en segundo plano"
			case .Computer_Use:  return "Deja que usen tus apps", "Navegador o escritorio"
			case .Split_Shell:   return "Abre una terminal al lado", f("Pulsa %s — el agente ve tu división", shell)
			}
		case .ZH:
			switch id {
			case .Pinch_Canvas:  return "缩小查看全部会话", f("随时按 %s", zoom)
			case .Launch_Ring:   return f("长按 %s 快速选择", ring), "对话、终端、笔记或浏览器"
			case .Sidebar_Swipe: return "轻扫会话行", "右滑标为未读，左滑归档"
			case .Scheduled:     return "定时运行提示词", "按计划自动执行重复任务"
			case .Computer_Use:  return "让代理操作你的应用", "控制浏览器或桌面应用"
			case .Split_Shell:   return "在对话旁打开终端", f("按 %s，代理能看到分屏内容", shell)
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
	if len(g_sched_ui.list) > 0 do feature_tips_mark_used(.Scheduled)
	if g_bext.status == .Connected do feature_tips_mark_used(.Computer_Use)
	if ft_has_any_split(app) do feature_tips_mark_used(.Split_Shell)
}

@(private = "file")
ft_eligible :: proc(f: ^Feature_Tips, id: Feature_Tip_Id) -> bool {
	return id not_in f.used && id not_in f.dismissed && ft_has_key(id)
}

ft_pick_candidate :: proc(f: ^Feature_Tips, app: ^App_State) -> (Feature_Tip_Id, bool) {
	n := app.agent_count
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
	if ft_eligible(f, .Computer_Use) && n >= 3 {
		return .Computer_Use, true
	}
	return .Pinch_Canvas, false
}

// Show a specific tip immediately (also used by tests and headless renders).
feature_tips_show :: proc(f: ^Feature_Tips, id: Feature_Tip_Id, now_unix: i64, save := true) {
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
	f.has_active = false
	f.vis.target = 0
	f.anim_playing = false
	ft_save(f)
}

// ── Layout & frame step ──────────────────────────────────────────────────────

ft_card_rect :: proc(sheet: Rect, hdr_h: f32, comp_r: Rect, loc: Locale, id: Feature_Tip_Id) -> (card, close_r: Rect) {
	title, sub := ft_copy(loc, id)
	tw := max(measure_text(title, 12.5, .Medium), measure_text(sub, 11.5, .Regular))
	need_w := FT_PAD + FT_STAGE_W + FT_GAP + tw + FT_CLOSE_SZ + FT_PAD + 6.0
	max_w := min(FT_CARD_MAX_W, max(FT_CARD_MIN_W, sheet.w - FT_EDGE_X * 2))
	w := clamp(need_w, FT_CARD_MIN_W, max_w)
	x := sheet.x + sheet.w - w - FT_EDGE_X
	// Bottom-right corner of the sheet; when the composer's right edge reaches into this width,
	// lift cleanly above the composer so send/mic controls and top message bubbles stay untouched.
	y := sheet.y + sheet.h - FT_CARD_H - FT_EDGE_Y
	if comp_r.h > 0 && comp_r.x + comp_r.w > x - 14.0 {
		y = max(sheet.y + hdr_h + 12.0, comp_r.y - FT_CARD_H - 14.0)
	}
	card = Rect{x, y, w, FT_CARD_H}
	close_r = Rect{card.x + card.w - FT_CLOSE_SZ - 6.0, card.y + 6.0, FT_CLOSE_SZ, FT_CLOSE_SZ}
	return
}

feature_tips_frame :: proc(app: ^App_State, sheet: Rect, hdr_h: f32, comp_r: Rect, mx, my: f32, can_show: bool, dt: f32) -> (anim: bool) {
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

	ft_sync_implicit_usage(app)
	f.reduce = ft_reduce_motion()

	room_ok := sheet.w >= FT_MIN_SHEET_W && (sheet.h - hdr_h) >= FT_MIN_SHEET_H
	visible_ok := !f.disabled && can_show && room_ok

	// Never pop in while the person is actively typing or during startup warmup.
	if visible_ok && !f.has_active && f.vis.value <= 0.01 {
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
	f.card_r, f.close_r = ft_card_rect(sheet, hdr_h, comp_r, app.locale, tip_id)

	was_hov := f.card_hov
	f.card_hov = visible_ok && f.has_active && rect_contains(f.card_r, mx, my)
	f.close_hov = f.card_hov && rect_contains(f.close_r, mx, my)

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

feature_tips_mouse_down :: proc(app: ^App_State, x, y: f32) -> bool {
	if app.beh.overlay_count > 0 do return false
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
		feature_tips_mark_used(id)
		ft_run_action(app, id, win_w, win_h)
	}
	return true
}

@(private = "file")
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

@(private = "file")
ft_draw_surface_alpha :: proc(dl: ^Draw_List, r: Rect, radius: f32, th: ^Theme, a: f32, hovered: bool) {
	if th.dark {
		draw_shadow(dl, r, radius, 18.0, 6.0, Color{0, 0, 0, 0.36 * a})
		draw_shadow(dl, r, radius, 4.0, 1.0, Color{0, 0, 0, 0.20 * a})
	} else {
		draw_shadow(dl, r, radius, 18.0, 5.0, Color{0, 0, 0, 0.075 * a})
		draw_shadow(dl, r, radius, 3.5, 1.0, Color{0, 0, 0, 0.04 * a})
	}
	fill := surface_color(th, hovered ? 4 : 3)
	border := hovered ? th.border_strong : th.border
	draw_rect(dl, r, ft_a(fill, a), radius, ft_a(border, a), 1.0)
}

feature_tips_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, mx, my: f32, blocked: bool) {
	f := &g_ftips
	a := clamp(f.vis.value, 0, 1)
	if a <= 0.004 || f.card_r.w <= 0 do return

	tip_id := f.has_active ? f.active : f.drawn_tip
	r := f.card_r
	if !f.reduce {
		r.y += (1.0 - a) * 6.0
	}
	if f.press == .Card && ft_actionable(tip_id) {
		r = rect_scale_center(r, 1.0 - 0.015 * f.press_sp.value)
	}

	action_hov := !blocked && f.card_hov && !f.close_hov && ft_actionable(tip_id)
	ft_glass := glass_enabled() && !glass_workspace_covered()
	ft_tok: Glass_Token
	if ft_glass {
		ft_tok = glass_surface_begin(dl, GLASS_ID_FEATURE_TIP, r, FT_CARD_R, alpha = a)
		if action_hov {
			draw_rect(dl, r, ft_a(th.hover_fill, a * 0.65), FT_CARD_R)
		}
	} else {
		ft_draw_surface_alpha(dl, r, FT_CARD_R, th, a, action_hov)
	}
	defer if ft_glass do glass_surface_end(dl, ft_tok)

	// Left: miniature procedural gesture stage.
	stage := Rect{r.x + FT_PAD, r.y + (r.h - FT_STAGE_H) * 0.5, FT_STAGE_W, FT_STAGE_H}
	stage_bg := surface_color(th, th.dark ? 1 : 0)
	draw_rect(dl, stage, ft_a(stage_bg, a), FT_STAGE_R, ft_a(th.border, a * 0.65), 1.0)
	ft_draw_stage(dl, stage, tip_id, f.anim_phase, th, a)

	// Middle: two clean lines of sentence-case copy (zero eyebrow, zero badge, zero emoji).
	title, sub := ft_copy(app.locale, tip_id)
	tx := stage.x + stage.w + FT_GAP
	tw := max(0, (r.x + r.w - FT_CLOSE_SZ - 10.0) - tx)
	title_box := Rect{tx, r.y + 11.0, tw, 18.0}
	sub_box := Rect{tx, r.y + 30.0, tw, 16.0}
	draw_text_ellipsized(dl, title, tx, title_box, tw, 12.5, ft_a(th.text, a), .Medium)
	draw_text_ellipsized(dl, sub, tx, sub_box, tw, 11.5, ft_a(th.text_secondary, a), .Regular)

	// Top-right: quiet close button (subtle at rest, crisp on hover).
	cr := Rect{r.x + r.w - FT_CLOSE_SZ - 6.0, r.y + 6.0, FT_CLOSE_SZ, FT_CLOSE_SZ}
	if !blocked && f.close_hov {
		cr_s := f.press == .Close ? rect_scale_center(cr, 1.0 - 0.06 * f.press_sp.value) : cr
		draw_rect(dl, cr_s, ft_a(th.hover_fill, a), cr_s.h * 0.5)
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
	case .Scheduled:     ft_anim_scheduled(dl, s, p, th, a)
	case .Computer_Use:  ft_anim_cua(dl, s, p, th, a)
	case .Split_Shell:   ft_anim_split(dl, s, p, th, a)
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

// 4. Scheduled prompt: minimal clock sweeps clockwise and spawns a quiet new session row beside it.
@(private = "file")
ft_anim_scheduled :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	cy := s.y + s.h * 0.5
	clock_cx := s.x + 14.5
	clock_r := f32(7.5)
	sweep := ft_smooth(p, 0.10, 0.52)
	row_in := ft_smooth(p, 0.44, 0.66) * (1.0 - ft_smooth(p, 0.86, 0.98))

	// Minimal clock circle
	draw_rect(
		dl,
		Rect{clock_cx - clock_r, cy - clock_r, clock_r * 2, clock_r * 2},
		ft_a(surface_color(th, th.dark ? 3 : 7), a),
		clock_r,
		ft_a(th.border_strong, a * 0.9),
		1.1,
	)
	// Center pivot + static vertical hour hand + sweeping minute dot/hand
	draw_rect(dl, Rect{clock_cx - 0.75, cy - 4.2, 1.5, 4.6}, ft_a(th.text_secondary, a * 0.85), 0.75)
	ang := ft_mix(-math.PI * 0.9, -math.PI * 0.15, sweep)
	hx := clock_cx + math.cos(ang) * 4.2
	hy := cy + math.sin(ang) * 4.2
	draw_rect(dl, Rect{hx - 1.1, hy - 1.1, 2.2, 2.2}, ft_a(th.text, a * 0.9), 1.1)

	// Spawned session card arriving on the right
	if row_in > 0.02 {
		rx := s.x + 25.5
		ry := cy - 5.5 + (1.0 - row_in) * 4.0
		rr := Rect{rx, ry, 17.5, 11.0}
		draw_rect(dl, rr, ft_a(surface_color(th, th.dark ? 3 : 7), a * row_in), 3.0, ft_a(th.border_strong, a * row_in * 0.85), 0.9)
		draw_rect(dl, Rect{rx + 3.0, ry + 4.0, 3.0, 3.0}, ft_a(th.status_active, a * row_in), 1.5)
		draw_rect(dl, Rect{rx + 7.5, ry + 4.75, 7.0, 1.5}, ft_a(th.text_secondary, a * row_in * 0.8), 0.75)
	}
}

// 5. Computer Use: mini browser/app frame with a smooth travelling perimeter edge light and button press.
@(private = "file")
ft_anim_cua :: proc(dl: ^Draw_List, s: Rect, p: f32, th: ^Theme, a: f32) {
	cx, cy := s.x + s.w * 0.5, s.y + s.h * 0.5
	win := Rect{cx - 17.0, cy - 11.5, 34.0, 23.0}
	accent := theme_tok(th, .Link)

	draw_rect(dl, win, ft_a(surface_color(th, th.dark ? 3 : 7), a), 4.5, ft_a(th.border, a), 1.0)
	// Tiny traffic-light dots + title divider
	for i in 0 ..< 3 {
		draw_rect(dl, Rect{win.x + 3.5 + f32(i) * 3.0, win.y + 3.2, 1.8, 1.8}, ft_a(th.text_muted, a * 0.55), 0.9)
	}
	draw_rect(dl, Rect{win.x + 1.0, win.y + 6.8, win.w - 2.0, 0.75}, ft_a(th.border, a * 0.8), 0)

	// Content lines + tiny target button inside the window
	click_pulse := ft_smooth(p, 0.42, 0.50) * (1.0 - ft_smooth(p, 0.54, 0.64))
	draw_rect(dl, Rect{win.x + 4.0, win.y + 10.5, 13.0, 2.0}, ft_a(th.text_muted, a * 0.45), 1.0)
	draw_rect(dl, Rect{win.x + 4.0, win.y + 14.5, 9.0, 2.0}, ft_a(th.text_muted, a * 0.35), 1.0)
	btn := Rect{win.x + 20.5, win.y + 11.5, 9.5, 6.0}
	btn_fill := mix_rgb(th.hover_fill, accent, click_pulse * 0.65, ft_mix(0.9, 0.85, click_pulse))
	draw_rect(dl, rect_scale_center(btn, 1.0 - 0.08 * click_pulse), ft_a(btn_fill, a), 2.0, ft_a(accent, a * (0.35 + 0.55 * click_pulse)), 0.75)

	// Travelling perimeter light sweep orbiting the rounded frame edges (echoing CUA's browser edge light).
	perim := 2.0 * (win.w + win.h)
	head := math.mod(p * 1.05 + 0.12, 1.0) * perim
	for k in 0 ..< 8 {
		d := math.mod(head - f32(k) * 1.25 + perim, perim)
		px, py := ft_rect_perim_pt(win, d)
		ka := a * (1.0 - f32(k) / 8.0)
		sz := ft_mix(2.4, 1.4, f32(k) / 7.0)
		draw_rect(dl, Rect{px - sz * 0.5, py - sz * 0.5, sz, sz}, ft_a(accent, ka * 0.9), sz * 0.5)
	}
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
