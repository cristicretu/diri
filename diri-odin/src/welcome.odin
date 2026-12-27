package diri

import "base:runtime"
import "core:os"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// WELCOME TO DIRI: first run, and Help › Welcome to Diri.
//
// diri.sh's ribbon writes the d; then it goes to the box you start in (welcome_arrive.odin) while
// the rows that were brought over show down the sidebar. There
// are no pages of questions. Everything has a default; one line under the new-chat page says where
// the rows came from, offers a backup, and the theme. Chats, terminals, layout and language are in
// Settings; feature tips teach the rest when it is useful.
//
//   welcome.odin          state, frame, events, the hand-over
//   welcome_intro.odin    the intro: the ribbon d (welcome_ribbon.odin) and its sound
//   welcome_arrive.odin   the arrival and the first line
//   welcome_sounds.odin   small UI sounds in the intro's voice
//   welcome_import.odin   what can come over (read-only scans) and applying it
//   welcome_copy.odin     the words, in English, Spanish and Chinese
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

Wl_State :: struct {
	choices:    Wl_Choices,
	plan:       Wl_Plan,
	plan_ready: bool,
	home:       string, // whose files are offered for import ($HOME)
	headless:   bool,
	reduce:     bool,
	mx, my:     f32,
	hover_id:   int,
	intro_on:   bool,
	intro_t:    f32,
	muted:      bool,
	audio_on:   bool,
	audio_fade: bool,
	audio_vol:  f32,
	done:       bool,
	replay:     bool, // opened from Help › Welcome to Diri, not first run
	owns_prefs: bool, // first run, before the daemon's state: its defaults stand
}

WL_ID_MUTE :: 1

wl: Wl_State

// Opens the welcome over the app; the intro plays, then the arrival.
welcome_open :: proc(app: ^App_State, replay: bool) {
	if app.onboarding.active do return
	wave_finish()
	arrive_finish()
	first_line_end(app)
	welcome_release()
	wl.replay = replay
	wl.owns_prefs = !replay
	wl.hover_id = -1
	wl.headless = g_welcome_headless
	wl.reduce = !wl.headless && diri_os_reduce_motion()
	wl.intro_on = true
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
	if !wl.headless do diri_os_audio_stop()
	wl.intro_on = false
	app.onboarding.active = false
	diri_os_request_render()
}

// Frees what the last welcome kept (its scan, its home path).
welcome_release :: proc() {
	wl_backup_reset()
	wl_import_forget()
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

// Starting answers: the language for the welcome's words, and every source on.
wl_choices_from_app :: proc(app: ^App_State) -> Wl_Choices {
	c := wl_choices_default()
	c.locale = app.locale
	return c
}

// ── Frame ────────────────────────────────────────────────────────────────────

// One frame of the welcome, drawn instead of the app while it is open: the intro.
welcome_frame :: proc(dl: ^Draw_List, events: []Event, w, h, dt: f32) -> bool {
	for ev in events do wl_handle_event(ev, w, h)
	th := theme_current(&g_app)
	_ = wl_step_intro(dt)
	// The mark has locked, or the intro was skipped: the ribbon goes to the box (welcome_arrive.odin).
	if !wl.intro_on || wl.intro_t >= wl_arrive_at() {
		wl_arrive(&th, w, h, !wl.intro_on)
		return true
	}
	wl.hover_id = -1
	wl_intro_draw(dl, &th, w, h, wl.intro_t)
	if HAS_SOUNDS {
		if rect_contains(wl_intro_mute_rect(w, h), wl.mx, wl.my) do wl.hover_id = WL_ID_MUTE
		wl_intro_draw_mute(dl, &th, w, h, 1)
	}
	diri_os_set_cursor(i32(wl.hover_id >= 0 ? Cursor_Kind.Pointer : Cursor_Kind.Arrow))
	return true
}

// Starts the sound with the first intro frame.
wl_step_intro :: proc(dt: f32) -> bool {
	if !wl.intro_on do return false
	if !wl.audio_on && wl.intro_t == 0 && !wl.headless {
		samples := wl_synth_intro(context.allocator)
		defer delete(samples)
		wl.audio_vol = wl.muted ? 0 : 1
		wl.audio_on = diri_os_audio_play(raw_data(samples), i32(len(samples) / 2), WL_SYNTH_RATE, wl.audio_vol)
	}
	wl.intro_t += dt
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

// When the ribbon leaves for the box. Reduce Motion: once the still ribbon has shown.
wl_arrive_at :: proc() -> f32 {
	return wl.reduce ? 1.7 : ARRIVE_AT
}

// The end of the welcome. A first run saves its defaults, brings everything it found over, and
// opens the new-chat page; Help › Welcome to Diri only replays the arrival over the app as it is.
wl_arrive :: proc(th: ^Theme, w, h: f32, skipped: bool) {
	if wl.done do return
	wl.done = true
	app := &g_app
	app.onboarding.active = false
	if !wl.replay {
		app.onboarding_completed = true
		persist_prefs_to_daemon(app) // not connected yet on a first run: the first sync sends them
		wl_import_start(app)
		start_new_chat_home(app)
		first_line_begin()
		analytics_mark(skipped ? "welcome.intro_skipped" : "welcome.intro_watched") // analytics.odin
	}
	arrive_begin(app, th, w, h, wl.intro_t, skipped)
	wl.intro_on = false
	if skipped do wl.audio_fade = true
	diri_os_request_render()
}

// ── Events ───────────────────────────────────────────────────────────────────

wl_handle_event :: proc(ev: Event, w, h: f32) {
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
}
