package diri

import "base:runtime"
import "core:os"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// WELCOME TO DIRI: first-run onboarding, and Help › Welcome to Diri.
//
// A short dot-matrix intro, then one chapter at a time: what to bring over, the look, layout
// and language, chat or terminal, computer use, and four short lessons. Choices land in the app
// as they are made (the same fields Settings shows); imports run in the background after Done.
// The preview on the right is a miniature Diri drawn with made-up projects, never the user's.
//
//   welcome.odin          state, frame, events, live choices, Done
//   welcome_page.odin     the chapters and their controls
//   welcome_stage.odin    the miniature Diri and its demos
//   welcome_intro.odin    the intro: dots, the ribbon d, and its sound
//   welcome_sounds.odin   small UI sounds in the intro's voice
//   welcome_import.odin   what can come over (read-only scans) and applying it
//   welcome_copy.odin     the words, in English, Spanish and Chinese
//   wave.odin             the wave that carries the last chapter into the app
// ═════════════════════════════════════════════════════════════════════════════

when NATIVE_PLATFORM {
	foreign import welcome_lib { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign welcome_lib { // welcome_bridge.m
		diri_os_reduce_motion    :: proc() -> bool ---
		diri_os_audio_play       :: proc(samples: [^]f32, frames: i32, rate: f64, volume: f32) -> bool ---
		diri_os_audio_set_volume :: proc(volume: f32) ---
		diri_os_audio_stop       :: proc() ---
		diri_os_sfx_play         :: proc(samples: [^]f32, frames: i32, rate: f64, volume: f32) -> bool ---
	}
}

Wl_Hit :: struct {
	id: int,
	r:  Rect,
}

Wl_State :: struct {
	choices:      Wl_Choices,
	plan:         Wl_Plan,
	plan_ready:   bool,
	home:         string, // whose files are offered for import ($HOME)
	headless:     bool,
	reduce:       bool,
	dt:           f32,
	view_w:       f32,
	view_h:       f32,

	mx, my:       f32,
	click:        Maybe([2]f32), // where the button being activated was clicked; nil from the keyboard
	pressed:      int,
	hits:         [96]Wl_Hit,
	hit_n:        int,
	hover_id:     int,
	measuring:    bool,

	section:      Wl_Section,
	ch_prev:      Wl_Section,
	ch_t:         f32, // since the last chapter change
	ch_dir:       int, // +1 forward, -1 back
	wheel:        f32, // accumulated scroll toward a chapter change
	wheel_quiet:  f32, // seconds since the last scroll event
	wheel_locked: bool, // one gesture moves one chapter

	scene_t:      f32,
	key_i:        int, // reduce motion: which still
	key_at:       f64, // app clock when it was put up
	prev_scene:   Wl_Scene,
	prev_t:       f32,
	fade_t:       f32, // 0..FADE_LEN after a scene change
	elapsed:      f32,

	intro_on:     bool,
	intro_t:      f32,
	muted:        bool,
	audio_on:     bool,
	audio_fade:   bool,
	audio_vol:    f32,

	look_t:       f32, // 0 = preset row showing .. 1 = editor revealed
	editor_dy:    f32,
	editor_vis:   Rect,

	seg:          [Wl_Seg]Spring,
	done:         bool,
	replay:       bool, // opened from Help › Welcome to Diri, not first run
	owns_prefs:   bool, // first run, before the daemon's state: the choices stand over its defaults
	ticked:       bool, // this chapter's demo already ticked at its moment
}

WL_FADE_OUT :: f32(0.10)
WL_FADE_IN :: f32(0.18)

wl: Wl_State
// Opens the welcome over the app. First run plays the intro; replay starts on the first
// chapter with the current settings, and offers imports again.
welcome_open :: proc(app: ^App_State, replay: bool) {
	if app.onboarding.active do return
	wave_finish()
	welcome_release()
	wl.replay = replay
	wl.owns_prefs = !replay
	wl.pressed = -1
	wl.hover_id = -1
	wl.fade_t = 10
	wl.ch_t = 10
	wl.headless = g_welcome_headless
	wl.reduce = !wl.headless && diri_os_reduce_motion()
	wl.intro_on = !replay
	wl.choices = wl_choices_from_app(app)
	home := os.get_env("HOME", context.temp_allocator)
	wl.home = strings.clone(strings.trim_right(home, "/"))
	app.onboarding.active = true
	if wl.headless {
		wl.plan = wl_plan_scan(wl.home)
		wl.plan_ready = true
	} else {
		wl_start_scan()
	}
}

// Closes without saving anything: the saved state turned out to be someone's (see
// sync_app_from_daemon), whose settings then apply as usual.
welcome_close :: proc(app: ^App_State) {
	wl_look_editor_close()
	wave_finish() // closed, not finished: no wave
	if !wl.headless do diri_os_audio_stop()
	wl.intro_on = false
	app.onboarding.active = false
	diri_os_request_render()
}

// Frees what the last welcome kept (its scan, its home path).
welcome_release :: proc() {
	wl_backup_reset()
	wl_plan_destroy(&wl.plan)
	delete(wl.home)
	wl = {}
}

// Set by tests and the headless renderer: no sound, no system appearance, scans run inline.
g_welcome_headless: bool

// ── Background scan ──────────────────────────────────────────────────────────

@(private = "file")
wl_scan_result: ^Wl_Plan

wl_start_scan :: proc() {
	diri_os_dispatch_async_bg(wl_scan_work, wl_scan_done, nil)
}

@(private = "file")
wl_scan_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	p := new(Wl_Plan)
	p^ = wl_plan_scan(wl.home)
	wl_scan_result = p
	free_all(context.temp_allocator)
}

@(private = "file")
wl_scan_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	if wl_scan_result != nil {
		wl.plan = wl_scan_result^
		free(wl_scan_result)
		wl_scan_result = nil
	}
	wl.plan_ready = true
	welcome_tick(&g_app)
	diri_os_request_render()
}

// ── Choices, live ───────────────────────────────────────────────────────────
// The welcome's choices are the app's settings: every frame they are written into g_app and the
// theme store, so the page, the app behind it and Settings all agree.

wl_resolved_dark :: proc(mode: Theme_Mode) -> bool {
	switch mode {
	case .Light: return false
	case .Dark:  return true
	case .Auto:  return wl.headless ? true : diri_os_system_is_dark()
	}
	return true
}

// Starting answers: what the app has now (replay), or its defaults (first run).
wl_choices_from_app :: proc(app: ^App_State) -> Wl_Choices {
	c := wl_choices_default()
	c.preset = app.theme_preset
	c.mode = theme_active_mode(app)
	c.custom_idx = -1
	if g_themes.selected >= 0 && g_themes.selected < g_themes.count {
		c.custom = true
		c.custom_idx = g_themes.selected
	} else if g_themes.count > 0 {
		c.custom_idx = g_themes.count - 1 // "Your theme" is the latest one made
	}
	c.sidebar_right = app.sidebar_side == .Right
	c.compact = app.size_tier == .Compact
	c.locale = app.locale
	c.start_in = app.start_in_terminal ? .Terminal : .Chat
	// Never pre-select Set_Up just because diri-cua is bundled: real setup only happens when the
	// person asks for it (opens the guided Computer Use onboarding after Welcome finishes).
	c.computer_use = .Unset
	return c
}

wl_has_custom :: proc() -> bool {
	return wl.choices.custom_idx >= 0 && wl.choices.custom_idx < g_themes.count
}

// The seed of "Your theme", live from the editor while it is open.
wl_custom_seed :: proc() -> Theme_Seed {
	if wl.choices.custom && theme_editor_is_open() do return g_te.seed
	if wl_has_custom() do return g_themes.items[wl.choices.custom_idx].seed
	return {}
}

wl_apply_live :: proc(app: ^App_State) {
	c := &wl.choices
	if c.custom && wl_has_custom() {
		if g_themes.selected != c.custom_idx {
			g_themes.selected = c.custom_idx
			themes_bump()
		}
	} else {
		auto := c.mode == .Auto
		dark := wl_resolved_dark(c.mode)
		if g_themes.selected != -1 || app.theme_preset != c.preset || g_themes.builtin_auto != auto || (!auto && app.dark_mode != dark) {
			g_themes.selected = -1
			g_themes.builtin_auto = auto
			app.theme_preset = c.preset
			app.dark_mode = dark
			themes_bump()
		}
	}
	side := c.sidebar_right ? Sidebar_Side.Right : Sidebar_Side.Left
	if app.sidebar_side != side {
		app.sidebar_side = side
		app.sidebar_side_sp = spring_init(side == .Right ? 1 : 0)
	}
	app.size_tier = c.compact ? .Compact : .Default
	app.locale = c.locale
	app.start_in_terminal = c.start_in == .Terminal
}

// The page draws in the app's own theme, which the choices above just set.
wl_current_theme :: proc() -> Theme {
	return theme_current(&g_app)
}

// The editor only ever edits your theme. It opens on it when it exists; the first time, "Your
// theme" is made from the last preset picked, with the sliders at their defaults. Presets are
// never changed.
wl_look_editor_open :: proc() {
	c := &wl.choices
	if !wl_has_custom() {
		seed := theme_preset_seed(int(c.preset), c.mode)
		wl_look_slider_defaults(&seed)
		nb: [48]u8
		c.custom_idx = themes_upsert(&g_themes, -1, theme_auto_name(seed, nb[:]), seed, true)
		if c.custom_idx < 0 do return // the store is full
		themes_bump()
	}
	theme_editor_open(&g_app, c.custom_idx)
}

// Where the three sliders start for a new theme, so none of them opens looking empty: the colour
// visibly tints the window, the grain shows, and a little of the desktop comes through. Presets
// whose seed already asks for more colour keep theirs.
WL_LOOK_INTENSITY_MIN :: f32(0.55)
WL_LOOK_GRAIN :: f32(0.3)
WL_LOOK_CLEAR :: f32(0.3)

wl_look_slider_defaults :: proc(s: ^Theme_Seed) {
	s.intensity = max(s.intensity, WL_LOOK_INTENSITY_MIN)
	if s.grain <= 0 do s.grain = WL_LOOK_GRAIN
	s.clear = WL_LOOK_CLEAR
}

// "Your theme" picked: made on first pick (from the last preset), then edited.
wl_look_pick_custom :: proc() {
	c := &wl.choices
	if c.custom do return
	wl_look_editor_close()
	wl_look_editor_open()
	if !wl_has_custom() do return
	c.custom = true
	c.mode = g_themes.items[c.custom_idx].seed.mode
}

// A preset picked: the editor goes away; your theme is kept for later but not used.
wl_look_pick_preset :: proc(p: Theme_Preset) {
	c := &wl.choices
	if c.custom {
		wl_look_editor_close()
		c.mode = wl_custom_seed().mode
	}
	c.custom = false
	c.preset = p
}

wl_look_editor_reopen :: proc() {
	if !theme_editor_is_open() do return
	wl_look_editor_close()
	wl_look_editor_open()
}

// Closes the inline editor, keeping what it made: the seed goes into the store entry, and a name
// that still follows the colours is regenerated, exactly as the editor's own Done would.
wl_look_editor_close :: proc() {
	if !theme_editor_is_open() do return
	seed := g_te.seed
	g_te.open = false
	g_te.drag_pt = -1
	g_te.slider_drag = 0
	g_themes.preview_on = false
	if wl_has_custom() {
		it := &g_themes.items[wl.choices.custom_idx]
		name := string(it.name[:it.name_len])
		nb: [48]u8
		if it.name_auto do name = theme_auto_name(seed, nb[:])
		_ = themes_upsert(&g_themes, wl.choices.custom_idx, name, seed, it.name_auto)
	}
	themes_bump()
}

// Every frame in Look while your theme is chosen: its appearance toggle is the appearance.
wl_look_editor_sync :: proc() {
	if !g_te.open || !wl.choices.custom do return
	wl.choices.mode = g_te.seed.mode
}

// ── Frame ────────────────────────────────────────────────────────────────────

// One frame of the welcome, drawn instead of the app while it is open.
welcome_frame :: proc(dl: ^Draw_List, events: []Event, w, h, dt: f32) -> bool {
	wl.elapsed += dt
	wl.dt = dt
	wl.view_w = w
	wl.view_h = h
	in_look := wl.section == .Look && !wl.intro_on
	if in_look && !theme_editor_is_open() do wl_look_editor_open()
	if !in_look && theme_editor_is_open() do wl_look_editor_close()
	for ev in events do wl_handle_event(ev, w, h)
	wl_look_editor_sync()
	wl_apply_live(&g_app)

	th := wl_current_theme()
	if wl.section == .More || wl.hover_id == WL_ID_DONE do wave_prepare() // Done is next

	anim := false
	anim |= wl_step_clock(dt)
	anim |= wl_step_springs(dt)
	anim |= wl_step_intro(dt)

	wl.hit_n = 0
	if wl.intro_on && wl.intro_t < wl_intro_reveal_at() {
		wl.hover_id = -1
	} else {
		anim |= wl_draw_page(dl, &th, w, h)
	}
	if wl.intro_on {
		wl_intro_draw(dl, &th, w, h, wl.intro_t)
		a := 1 - wl_ease_out((wl.intro_t - wl_intro_reveal_at()) / 0.4)
		if a > 0 && HAS_SOUNDS {
			wl_hit_add(WL_ID_MUTE, wl_intro_mute_rect(w, h))
			wl_intro_draw_mute(dl, &th, w, h, a)
		}
		anim = true
	}
	wl_set_cursor()
	return anim || !g_app.onboarding.active // one more frame shows the app after Done
}

// Starts the sound with the first intro frame, fades it when the intro is skipped or ends.
wl_step_intro :: proc(dt: f32) -> bool {
	if !wl.intro_on {
		if wl.audio_on {
			diri_os_audio_stop()
			wl.audio_on = false
		}
		return false
	}
	if !wl.audio_on && wl.intro_t == 0 && !wl.headless {
		samples := wl_synth_intro(context.temp_allocator)
		wl.audio_vol = wl.muted ? 0 : 1
		wl.audio_on = diri_os_audio_play(raw_data(samples), i32(len(samples) / 2), WL_SYNTH_RATE, wl.audio_vol)
	}
	wl.intro_t += dt
	if wl.audio_on && wl.audio_fade {
		wl.audio_vol = max(0, wl.audio_vol - dt / 0.6)
		diri_os_audio_set_volume(wl.audio_vol)
	}
	if wl.intro_t >= wl_intro_len() {
		wl.intro_on = false
		wl.ch_t = 10
	}
	return true
}

wl_toggle_mute :: proc() {
	wl.muted = !wl.muted
	if !wl.muted do wl_sfx(.Toggle)
	if wl.audio_on {
		wl.audio_vol = wl.muted ? 0 : (wl.audio_fade ? wl.audio_vol : 1)
		diri_os_audio_set_volume(wl.audio_vol)
	}
}

wl_set_cursor :: proc() {
	diri_os_set_cursor(i32(wl.hover_id >= 0 ? Cursor_Kind.Pointer : Cursor_Kind.Arrow))
}

// Scene clock: loops animated demos, steps stills under Reduce Motion, runs the crossfade.
wl_step_clock :: proc(dt: f32) -> bool {
	anim := false
	if wl.fade_t < WL_FADE_OUT + WL_FADE_IN {
		wl.fade_t += dt
		anim = true
	}
	if wl.ch_t < WL_CH_OUT + WL_CH_IN {
		wl.ch_t += dt
		anim = true
	}
	sc := wl_scene_for(wl.section)
	l := WL_SCENE_LEN[sc]
	if l <= 0 {
		// Static scenes still play their entrance once (the import rows arriving).
		if wl.scene_t < 3 {
			wl.scene_t += dt
			anim = true
		}
		return anim
	}
	if wl.reduce {
		if g_app.elapsed_sec - wl.key_at >= 2.6 {
			wl.key_at = g_app.elapsed_sec
			wl.key_i = (wl.key_i + 1) % 4
			wl.prev_scene, wl.prev_t = sc, wl_scene_time(sc)
			wl.fade_t = 0
		}
		wl.scene_t = WL_SCENE_KEYS[sc][wl.key_i]
		diri_os_request_render_after(max(0.05, 2.6 - (g_app.elapsed_sec - wl.key_at)) * 1000)
		return anim
	}
	before := wl.scene_t
	wl.scene_t += dt
	// A soft tick when the demo lands its moment, once per visit (loops stay quiet).
	if tk := WL_SCENE_TICK[sc]; !wl.ticked && tk > 0 && before < tk && wl.scene_t >= tk && !wl.intro_on {
		wl.ticked = true
		wl_sfx(.Tick)
	}
	if wl.scene_t > l + WL_SCENE_HOLD {
		wl.prev_scene, wl.prev_t = sc, l + WL_SCENE_HOLD
		wl.scene_t = 0
		wl.fade_t = 0
	}
	return true
}

wl_scene_time :: proc(sc: Wl_Scene) -> f32 {
	return wl.scene_t
}

wl_restart_scene :: proc() {
	sc := wl_scene_for(wl.section)
	wl.prev_scene, wl.prev_t = sc, wl.scene_t
	wl.scene_t = 0
	wl.key_i = 0
	wl.key_at = g_app.elapsed_sec
	wl.fade_t = 0
}

wl_set_section :: proc(s: Wl_Section) {
	if s == wl.section do return
	old := wl_scene_for(wl.section)
	wl.prev_scene, wl.prev_t = old, wl.scene_t
	wl.ch_dir = int(s) > int(wl.section) ? 1 : -1
	wl.ch_prev = wl.section
	wl.ch_t = 0
	wl.section = s
	wl.ticked = false
	if wl_scene_for(s) != old || s == .Import {
		wl.fade_t = wl_scene_for(s) != old ? 0 : 10
		wl.scene_t = 0
		wl.key_i = 0
		wl.key_at = g_app.elapsed_sec
	}
}

wl_go_to :: proc(s: Wl_Section) {
	if s == wl.section do return
	wl_sfx(int(s) > int(wl.section) ? .Next : .Back, int(s))
	wl_set_section(s)
}

wl_go_chapter :: proc(dir: int) {
	i := int(wl.section) + dir
	for i >= 0 && i < len(Wl_Section) && !wl_section_here(Wl_Section(i)) do i += dir
	if i < 0 || i >= len(Wl_Section) do return
	wl_go_to(Wl_Section(i))
}

// ── Events ───────────────────────────────────────────────────────────────────

wl_hit_at :: proc(x, y: f32) -> int {
	for i := wl.hit_n - 1; i >= 0; i -= 1 {
		if rect_contains(wl.hits[i].r, x, y) do return wl.hits[i].id
	}
	return -1
}

wl_hit_add :: proc(id: int, r: Rect) {
	if wl.hit_n >= len(wl.hits) do return
	wl.hits[wl.hit_n] = Wl_Hit{id, r}
	wl.hit_n += 1
	if rect_contains(r, wl.mx, wl.my) do wl.hover_id = id
}

wl_handle_event :: proc(ev: Event, w, h: f32) {
	if wl.intro_on {
		#partial switch ev.kind {
		case .Mouse_Move:
			wl.mx, wl.my = ev.x, ev.y
		case .Mouse_Down:
			if HAS_SOUNDS && rect_contains(wl_intro_mute_rect(w, h), ev.x, ev.y) {
				wl_toggle_mute()
			} else if !chrome_mac() && ev.y < toolbar_row_height(toolbar_row_center_y()) {
				diri_os_begin_titlebar_drag()
			} else {
				wl_intro_skip()
			}
		case .Key_Down:
			wl_intro_skip()
		}
		return
	}

	// The inline theme editor gets pointer events over itself, and all of them mid-drag.
	te := &g_te
	if theme_editor_is_open() && wl.choices.custom {
		dragging := te.drag_pt >= 0 || te.slider_drag > 0
		over := rect_contains(wl.editor_vis, ev.x, ev.y)
		fwd := false
		#partial switch ev.kind {
		case .Mouse_Move, .Mouse_Up: fwd = true
		case .Mouse_Down:            fwd = over
		}
		if fwd {
			ew, eh := wl_editor_space()
			e := ev
			e.y -= wl.editor_dy
			_ = theme_editor_event(&g_app, e, ew, eh)
			if (ev.kind == .Mouse_Down && over) || dragging do return
		}
	}

	#partial switch ev.kind {
	case .Mouse_Move:
		wl.mx, wl.my = ev.x, ev.y
		wl.hover_id = wl_hit_at(ev.x, ev.y)
	case .Mouse_Down:
		wl.mx, wl.my = ev.x, ev.y
		wl.pressed = wl_hit_at(ev.x, ev.y)
		// macOS moves the window by its own title bar; elsewhere the top row is ours.
		if wl.pressed < 0 && !chrome_mac() && ev.y < toolbar_row_height(toolbar_row_center_y()) do diri_os_begin_titlebar_drag()
	case .Mouse_Up:
		id := wl_hit_at(ev.x, ev.y)
		if id >= 0 && id == wl.pressed {
			wl.click = [2]f32{ev.x, ev.y}
			wl_activate(id)
			wl.click = nil
		}
		wl.pressed = -1
	case .Scroll:
		// Scroll pages through chapters: one gesture, one chapter.
		wl.wheel_quiet = 0
		if wl.wheel_locked do return
		wl.wheel += ev.dy
		if abs(wl.wheel) > 50 {
			wl_go_chapter(wl.wheel < 0 ? 1 : -1)
			wl.wheel = 0
			wl.wheel_locked = true
		}
	case .Key_Down:
		shift := (ev.mods & MOD_SHIFT) != 0
		#partial switch ev.key {
		case .Right, .Down:
			wl_go_chapter(1)
		case .Space:
			wl_go_chapter(shift ? -1 : 1)
		case .Left, .Up:
			wl_go_chapter(-1)
		case .Enter:
			wl_activate(WL_ID_CONTINUE)
		case .Home:
			wl_go_to(.Import)
		case .End:
			wl_go_to(.More)
		}
	}
}

wl_step_springs :: proc(dt: f32) -> bool {
	anim := false
	// The editor's reveal: 0.2 s either way.
	lt := f32(wl.choices.custom ? 1 : 0)
	if wl.look_t != lt {
		wl.look_t = lt > wl.look_t ? min(lt, wl.look_t + dt / 0.2) : max(lt, wl.look_t - dt / 0.2)
		anim = true
	}
	wl.wheel_quiet += dt
	if wl.wheel_locked && wl.wheel_quiet > 0.25 {
		wl.wheel_locked = false
		wl.wheel = 0
	}
	for s in Wl_Seg {
		target := f32(wl_seg_value(s))
		if wl.seg[s].target != target do wl.seg[s].target = target
		if wl.reduce {
			wl.seg[s] = spring_init(target)
		} else if spring_step(&wl.seg[s], dt, 0.16) {
			anim = true
		}
	}
	return anim
}

// Done: the choices are already live; this saves them, starts what was asked for, and hands the
// window back to the app. Imports run in the background (welcome_import.odin).
wl_done :: proc() {
	if wl.done do return
	wl.done = true
	app := &g_app
	wl_sfx(.Done)
	wl_look_editor_close()
	wl_apply_live(app)
	if wl.intro_on do wl.intro_on = false
	if !wl.headless do diri_os_audio_stop()
	app.onboarding_completed = true
	app.onboarding.active = false
	themes_save()
	persist_prefs_to_daemon(app) // not connected yet on a first run: the first sync sends them
	if wl.choices.computer_use == .Set_Up && !wl.headless {
		cua_onboarding_open(app, .Full, wl.view_w > 0 ? wl.view_w : 1280, wl.view_h > 0 ? wl.view_h : 800)
	}
	wl_import_start(app)
	if wl.choices.start_in == .Terminal && !wl.headless {
		execute_launcher_item(app, Launcher_Item{kind = .Terminal, id = "tool:terminal"}, -2, false)
	} else {
		start_new_chat_home(app)
	}
	// This frame is the welcome's last; the next ones are the app's, seen through the wave.
	wave_start(wl_hit_rect(wl.section == .More ? WL_ID_CONTINUE : WL_ID_DONE), wl.click, wl.view_w, wl.view_h, wl.reduce)
	diri_os_request_render()
}

wl_hit_rect :: proc(id: int) -> Rect {
	for h in wl.hits[:wl.hit_n] do if h.id == id do return h.r
	return {}
}
