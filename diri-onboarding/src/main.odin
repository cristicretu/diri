package onboarding

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import diri "../../diri-odin/src"

// Diri Onboarding: one calm page, setup choices on the left, a live mini Diri on the right that
// follows whatever is in view. Writes only ~/.diri-onboarding/result.json.
//
//   diri-onboarding                     the window
//   diri-onboarding --replay            the window, starting from the last answers
//   diri-onboarding --dry-run [--home DIR]          what would be imported, JSON on stdout
//   diri-onboarding --render OUT [--home DIR]       headless PNGs/frames of every section and demo
//   diri-onboarding --make-fixture DIR              a made-up home with something from every source

when ODIN_OS == .Darwin {
	foreign import native "../build/obj/native.a"
	@(default_calling_convention = "c")
	foreign native {
		dob_reduce_motion    :: proc() -> bool ---
		dob_quit             :: proc() ---
		dob_audio_play       :: proc(samples: [^]f32, frames: i32, rate: f64, volume: f32) -> bool ---
		dob_audio_set_volume :: proc(volume: f32) ---
		dob_audio_stop       :: proc() ---
		dob_sfx_play         :: proc(samples: [^]f32, frames: i32, rate: f64, volume: f32) -> bool ---
	}
}

Hit :: struct {
	id: int,
	r:  diri.Rect,
}

App :: struct {
	choices:      Choices,
	plan:         Plan,
	plan_ready:   bool,
	home:         string, // whose files are read (real home, or --home)
	ob_dir:       string, // <home>/.diri-onboarding: the only place anything is written
	dapp:         ^diri.App_State, // Odin's app state, only for theme_current and the theme editor
	headless:     bool,
	reduce:       bool,
	dt:           f32,
	view_h:       f32,

	mx, my:       f32,
	pressed:      int,
	hits:         [96]Hit,
	hit_n:        int,
	hover_id:     int,
	measuring:    bool,

	section:      Section,
	ch_prev:      Section,
	ch_t:         f32, // since the last chapter change
	ch_dir:       int, // +1 forward, -1 back
	wheel:        f32, // accumulated scroll toward a chapter change
	wheel_quiet:  f32, // seconds since the last scroll event
	wheel_locked: bool, // one gesture moves one chapter

	scene_t:      f32,
	key_i:        int, // reduce motion: which still
	key_clock:    f32,
	prev_scene:   Scene,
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
	editor_vis:   diri.Rect,

	seg:          [Seg]diri.Spring,
	done:         bool,
	quit_in:      f32, // after Done, seconds until the window closes
	ticked:       bool, // this chapter's demo already ticked at its moment
}

FADE_OUT :: f32(0.10)
FADE_IN :: f32(0.18)

g: App
g_ctx: runtime.Context

main :: proc() {
	g_ctx = context
	home_override := ""
	render_dir := ""
	dry := false
	replay := false
	args := os.args
	for i := 1; i < len(args); i += 1 {
		switch args[i] {
		case "--home":
			if i + 1 < len(args) { i += 1; home_override = args[i] }
		case "--render":
			if i + 1 < len(args) { i += 1; render_dir = args[i] }
		case "--dry-run":
			dry = true
		case "--replay":
			replay = true
		case "--make-fixture":
			if i + 1 < len(args) {
				make_fixture(args[i + 1])
				fmt.println("fixture home:", args[i + 1])
				os.exit(0)
			}
		}
	}
	real_home, _ := os.lookup_env("HOME", context.allocator)
	home := len(home_override) > 0 ? home_override : real_home
	home = strings.trim_right(home, "/")

	if dry {
		os.exit(dry_run_main(home))
	}

	app_setup(home)
	if replay do _ = result_load(g.ob_dir, &g.choices)

	if len(render_dir) > 0 {
		os.exit(render_main(render_dir))
	}

	g.reduce = dob_reduce_motion()
	g.intro_on = !replay
	start_scan()
	diri.diri_os_run("Diri Onboarding", 1180, 780, frame)
}

app_setup :: proc(home: string) {
	g.home = strings.clone(home)
	g.ob_dir = fmt.aprintf("%s/.diri-onboarding", g.home)
	g.choices = choices_default()
	g.pressed = -1
	g.hover_id = -1
	g.fade_t = 10
	g.dapp = new(diri.App_State)
	g.dapp.tint_surfaces = true
	g.dapp.locale = .EN
	sandbox_home()
}

// The shared platform layer keeps a little state of its own under $HOME/.diri-odin (window
// frame, attachments). Point HOME at a folder inside ~/.diri-onboarding so none of it can land
// in Diri Odin's real data folder. Files to import were located from the real home above.
sandbox_home :: proc() {
	if len(g.ob_dir) == 0 do return
	diri.diri_posix_mkdir_0700(strings.clone_to_cstring(g.ob_dir, context.temp_allocator))
	sb := fmt.tprintf("%s/sandbox", g.ob_dir)
	diri.diri_posix_mkdir_0700(strings.clone_to_cstring(sb, context.temp_allocator))
	os.set_env("HOME", sb)
}

// ── Background scan ──────────────────────────────────────────────────────────

@(private = "file")
g_scan_result: ^Plan

start_scan :: proc() {
	diri.diri_os_dispatch_async_bg(scan_work, scan_done, nil)
}

@(private = "file")
scan_work :: proc "c" (_: rawptr) {
	context = g_ctx
	p := new(Plan)
	p^ = plan_scan(g.home)
	g_scan_result = p
	free_all(context.temp_allocator)
}

@(private = "file")
scan_done :: proc "c" (_: rawptr) {
	context = g_ctx
	if g_scan_result != nil {
		g.plan = g_scan_result^
		free(g_scan_result)
		g_scan_result = nil
	}
	g.plan_ready = true
	diri.diri_os_request_render()
}

// ── Theme ────────────────────────────────────────────────────────────────────

resolved_dark :: proc(mode: diri.Theme_Mode) -> bool {
	switch mode {
	case .Light: return false
	case .Dark:  return true
	case .Auto:  return g.headless ? true : diri.diri_os_system_is_dark()
	}
	return true
}

// Mirrors the choices into Odin's theme store, which the editor reads and writes.
sync_theme_store :: proc() {
	st := &diri.g_themes
	st.count = g.choices.custom_count
	if g.choices.custom_count > 0 do st.items[0] = g.choices.custom_theme
	st.selected = g.choices.custom && g.choices.custom_count > 0 ? 0 : -1
	st.builtin_auto = !g.choices.custom && g.choices.mode == .Auto
	g.dapp.theme_preset = g.choices.preset
	g.dapp.dark_mode = resolved_dark(g.choices.mode)
	g.dapp.locale = g.choices.locale
}

// Either a preset or your own theme, never a mix: the editor's live preview only shows while
// "Your theme" is the choice.
current_theme :: proc() -> diri.Theme {
	if g.choices.custom && diri.theme_editor_is_open() {
		return diri.theme_current(g.dapp) // the editor's live preview, sliders and all
	}
	if g.choices.custom && g.choices.custom_count > 0 {
		seed := g.choices.custom_theme.seed
		return diri.theme_derive(seed, resolved_dark(seed.mode))
	}
	return diri.theme_build(g.choices.preset, resolved_dark(g.choices.mode), true)
}

// The editor only ever edits your theme. It opens on it when it exists; the first time, it starts
// from the last preset picked, with the sliders at their defaults. Presets are never changed.
look_editor_open :: proc() {
	c := &g.choices
	sync_theme_store()
	if c.custom_count > 0 {
		diri.g_themes.selected = 0
		diri.theme_editor_open(g.dapp, 0)
	} else {
		diri.g_themes.selected = -1
		diri.theme_editor_open(g.dapp, -1)
		diri.g_te.seed = diri.theme_preset_seed(int(c.preset), c.mode)
		look_slider_defaults(&diri.g_te.seed)
	}
	diri.g_themes.preview = diri.g_te.seed
}

// Where the three sliders start for a new theme, so none of them opens looking empty: the colour
// visibly tints the window, the grain shows, and a little of the desktop comes through. Presets
// whose seed already asks for more colour keep theirs.
LOOK_INTENSITY_MIN :: f32(0.55)
LOOK_GRAIN :: f32(0.3)
LOOK_CLEAR :: f32(0.3)

look_slider_defaults :: proc(s: ^diri.Theme_Seed) {
	s.intensity = max(s.intensity, LOOK_INTENSITY_MIN)
	if s.grain <= 0 do s.grain = LOOK_GRAIN
	s.clear = LOOK_CLEAR
}

// "Your theme" picked: create it on first pick (from the last preset), then edit it.
look_pick_custom :: proc() {
	c := &g.choices
	if c.custom do return
	look_editor_close()
	look_editor_open()
	c.custom = true
	c.mode = diri.g_te.seed.mode
	if c.custom_count == 0 {
		c.custom_theme.seed = diri.g_te.seed
		finalize_custom()
	}
}

// A preset picked: the editor goes away; your theme is kept for later but not used.
look_pick_preset :: proc(p: diri.Theme_Preset) {
	c := &g.choices
	if c.custom do finalize_custom()
	c.custom = false
	c.preset = p
}

look_editor_reopen :: proc() {
	if !diri.theme_editor_is_open() do return
	look_editor_close()
	look_editor_open()
}

look_editor_close :: proc() {
	if !diri.theme_editor_is_open() do return
	diri.g_te.open = false
	diri.g_te.drag_pt = -1
	diri.g_te.slider_drag = 0
	diri.g_themes.preview_on = false
	if g.choices.custom do finalize_custom()
}

// Every frame in Look while your theme is chosen: what the editor shows is your theme, and its
// appearance toggle is the appearance.
look_editor_sync :: proc() {
	te := &diri.g_te
	c := &g.choices
	if !te.open || !c.custom do return
	c.mode = te.seed.mode
	c.custom_theme.seed = te.seed
}

// Gives the custom theme its id and generated name, exactly as Odin's theme store would.
finalize_custom :: proc() {
	c := &g.choices
	st := new(diri.Theme_Store, context.temp_allocator)
	idx := -1
	if c.custom_count > 0 {
		st.items[0] = c.custom_theme
		st.count = 1
		idx = 0
	}
	seed := diri.theme_editor_is_open() ? diri.g_te.seed : c.custom_theme.seed
	nb: [48]u8
	name := diri.theme_auto_name(seed, nb[:])
	if diri.themes_upsert(st, idx, name, seed, true) >= 0 {
		c.custom_theme = st.items[0]
		c.custom_count = 1
	}
}

// ── Frame ────────────────────────────────────────────────────────────────────

frame :: proc "c" (
	events: [^]diri.Event,
	event_count: i32,
	width, height, dt: f32,
	out_quads: [^]diri.Quad,
	max_quads: i32,
	out_quad_count: ^i32,
	out_bg_rgba: ^[4]f32,
	out_dark_chrome: ^bool,
	out_ime_rect: ^[4]f32,
) -> bool {
	context = g_ctx
	defer free_all(context.temp_allocator)
	dl := diri.Draw_List{quads = out_quads, cap = max_quads}
	anim := app_frame(&dl, events[:event_count], width, height, min(dt, 0.05), out_ime_rect)
	out_quad_count^ = dl.count
	th := current_theme()
	out_bg_rgba^ = th.surfaces[0]
	out_dark_chrome^ = th.dark
	if g.done {
		// Let the closing chord ring before the window goes.
		g.quit_in -= min(dt, 0.05)
		if g.quit_in <= 0 {
			dob_quit()
			return false
		}
		return true
	}
	return anim
}

app_frame :: proc(dl: ^diri.Draw_List, events: []diri.Event, w, h, dt: f32, ime: ^[4]f32) -> bool {
	g.elapsed += dt
	g.dt = dt
	g.view_h = h
	in_look := g.section == .Look && !g.intro_on
	if in_look && !diri.theme_editor_is_open() do look_editor_open()
	if !in_look && diri.theme_editor_is_open() do look_editor_close()
	if !diri.theme_editor_is_open() do sync_theme_store()
	for ev in events do handle_event(ev, w, h)
	look_editor_sync()

	th := current_theme()
	anim := false
	anim |= step_clock(dt)
	anim |= step_springs(dt)
	anim |= step_intro(dt)

	g.hit_n = 0
	if g.intro_on && g.intro_t < intro_reveal_at() {
		g.hover_id = -1
	} else {
		anim |= draw_page(dl, &th, w, h)
	}
	if g.intro_on {
		intro_draw(dl, &th, w, h, g.intro_t)
		a := 1 - ease_out((g.intro_t - intro_reveal_at()) / 0.4)
		if a > 0 {
			hit_add(ID_MUTE, intro_mute_rect(w, h))
			intro_draw_mute(dl, &th, w, h, a)
		}
		anim = true
	}
	set_cursor()
	return anim
}

// Starts the sound with the first intro frame, fades it when the intro is skipped or ends.
step_intro :: proc(dt: f32) -> bool {
	if !g.intro_on {
		if g.audio_on {
			dob_audio_stop()
			g.audio_on = false
		}
		return false
	}
	if !g.audio_on && g.intro_t == 0 && !g.headless {
		samples := synth_intro(context.temp_allocator)
		g.audio_vol = g.muted ? 0 : 1
		g.audio_on = dob_audio_play(raw_data(samples), i32(len(samples) / 2), SYNTH_RATE, g.audio_vol)
	}
	g.intro_t += dt
	if g.audio_on && g.audio_fade {
		g.audio_vol = max(0, g.audio_vol - dt / 0.6)
		dob_audio_set_volume(g.audio_vol)
	}
	if g.intro_t >= intro_len() {
		g.intro_on = false
		g.ch_t = 10
	}
	return true
}

toggle_mute :: proc() {
	g.muted = !g.muted
	if !g.muted do sfx(.Toggle)
	if g.audio_on {
		g.audio_vol = g.muted ? 0 : (g.audio_fade ? g.audio_vol : 1)
		dob_audio_set_volume(g.audio_vol)
	}
}

set_cursor :: proc() {
	diri.diri_os_set_cursor(i32(g.hover_id >= 0 ? diri.Cursor_Kind.Pointer : diri.Cursor_Kind.Arrow))
}

// Scene clock: loops animated demos, steps stills under Reduce Motion, runs the crossfade.
step_clock :: proc(dt: f32) -> bool {
	anim := false
	if g.fade_t < FADE_OUT + FADE_IN {
		g.fade_t += dt
		anim = true
	}
	if g.ch_t < CH_OUT + CH_IN {
		g.ch_t += dt
		anim = true
	}
	sc := scene_for(g.section)
	l := SCENE_LEN[sc]
	if l <= 0 {
		// Static scenes still play their entrance once (the import rows arriving).
		if g.scene_t < 3 {
			g.scene_t += dt
			anim = true
		}
		return anim
	}
	if g.reduce {
		g.key_clock += dt
		if g.key_clock >= 2.6 {
			g.key_clock = 0
			g.key_i = (g.key_i + 1) % 4
			g.prev_scene, g.prev_t = sc, scene_time(sc)
			g.fade_t = 0
		}
		g.scene_t = SCENE_KEYS[sc][g.key_i]
		diri.diri_os_request_render_after(f64(max(0.05, 2.6 - g.key_clock)) * 1000)
		return anim
	}
	before := g.scene_t
	g.scene_t += dt
	// A soft tick when the demo lands its moment, once per visit (loops stay quiet).
	if tk := SCENE_TICK[sc]; !g.ticked && tk > 0 && before < tk && g.scene_t >= tk && !g.intro_on {
		g.ticked = true
		sfx(.Tick)
	}
	if g.scene_t > l + SCENE_HOLD {
		g.prev_scene, g.prev_t = sc, l + SCENE_HOLD
		g.scene_t = 0
		g.fade_t = 0
	}
	return true
}

scene_time :: proc(sc: Scene) -> f32 {
	return g.scene_t
}

restart_scene :: proc() {
	sc := scene_for(g.section)
	g.prev_scene, g.prev_t = sc, g.scene_t
	g.scene_t = 0
	g.key_i = 0
	g.key_clock = 0
	g.fade_t = 0
}

set_section :: proc(s: Section) {
	if s == g.section do return
	old := scene_for(g.section)
	g.prev_scene, g.prev_t = old, g.scene_t
	g.ch_dir = int(s) > int(g.section) ? 1 : -1
	g.ch_prev = g.section
	g.ch_t = 0
	g.section = s
	g.ticked = false
	if scene_for(s) != old || s == .Import {
		g.fade_t = scene_for(s) != old ? 0 : 10
		g.scene_t = 0
		g.key_i = 0
		g.key_clock = 0
	}
}

go_to :: proc(s: Section) {
	if s == g.section do return
	sfx(int(s) > int(g.section) ? .Next : .Back, int(s))
	set_section(s)
}

go_chapter :: proc(dir: int) {
	i := int(g.section) + dir
	if i < 0 || i >= len(Section) do return
	go_to(Section(i))
}

// ── Events ───────────────────────────────────────────────────────────────────

hit_at :: proc(x, y: f32) -> int {
	for i := g.hit_n - 1; i >= 0; i -= 1 {
		if diri.rect_contains(g.hits[i].r, x, y) do return g.hits[i].id
	}
	return -1
}

hit_add :: proc(id: int, r: diri.Rect) {
	if g.hit_n >= len(g.hits) do return
	g.hits[g.hit_n] = Hit{id, r}
	g.hit_n += 1
	if diri.rect_contains(r, g.mx, g.my) do g.hover_id = id
}

handle_event :: proc(ev: diri.Event, w, h: f32) {
	if g.intro_on {
		#partial switch ev.kind {
		case .Mouse_Move:
			g.mx, g.my = ev.x, ev.y
		case .Mouse_Down:
			if diri.rect_contains(intro_mute_rect(w, h), ev.x, ev.y) {
				toggle_mute()
			} else {
				intro_skip()
			}
		case .Key_Down:
			intro_skip()
		}
		return
	}

	// The inline theme editor gets pointer events over itself, and all of them mid-drag.
	te := &diri.g_te
	if diri.theme_editor_is_open() && g.choices.custom {
		dragging := te.drag_pt >= 0 || te.slider_drag > 0
		over := diri.rect_contains(g.editor_vis, ev.x, ev.y)
		fwd := false
		#partial switch ev.kind {
		case .Mouse_Move, .Mouse_Up: fwd = true
		case .Mouse_Down:            fwd = over
		}
		if fwd {
			ew, eh := editor_space()
			e := ev
			e.y -= g.editor_dy
			_ = diri.theme_editor_event(g.dapp, e, ew, eh)
			if (ev.kind == .Mouse_Down && over) || dragging do return
		}
	}

	#partial switch ev.kind {
	case .Mouse_Move:
		g.mx, g.my = ev.x, ev.y
		g.hover_id = hit_at(ev.x, ev.y)
	case .Mouse_Down:
		g.mx, g.my = ev.x, ev.y
		g.pressed = hit_at(ev.x, ev.y)
	case .Mouse_Up:
		id := hit_at(ev.x, ev.y)
		if id >= 0 && id == g.pressed do activate(id)
		g.pressed = -1
	case .Scroll:
		// Scroll pages through chapters: one gesture, one chapter.
		g.wheel_quiet = 0
		if g.wheel_locked do return
		g.wheel += ev.dy
		if abs(g.wheel) > 50 {
			go_chapter(g.wheel < 0 ? 1 : -1)
			g.wheel = 0
			g.wheel_locked = true
		}
	case .Key_Down:
		shift := (ev.mods & diri.MOD_SHIFT) != 0
		#partial switch ev.key {
		case .Right, .Down:
			go_chapter(1)
		case .Space:
			go_chapter(shift ? -1 : 1)
		case .Left, .Up:
			go_chapter(-1)
		case .Enter:
			activate(ID_CONTINUE)
		case .Home:
			go_to(.Import)
		case .End:
			go_to(.More)
		}
	}
}

step_springs :: proc(dt: f32) -> bool {
	anim := false
	// The editor's reveal: 0.2 s either way.
	lt := f32(g.choices.custom ? 1 : 0)
	if g.look_t != lt {
		g.look_t = lt > g.look_t ? min(lt, g.look_t + dt / 0.2) : max(lt, g.look_t - dt / 0.2)
		anim = true
	}
	g.wheel_quiet += dt
	if g.wheel_locked && g.wheel_quiet > 0.25 {
		g.wheel_locked = false
		g.wheel = 0
	}
	for s in Seg {
		target := f32(seg_value(s))
		if g.seg[s].target != target do g.seg[s].target = target
		if g.reduce {
			g.seg[s] = diri.spring_init(target)
		} else if diri.spring_step(&g.seg[s], dt, 0.16) {
			anim = true
		}
	}
	return anim
}

done :: proc() {
	if g.done do return
	sfx(.Done)
	g.quit_in = g.muted ? 0 : 0.7
	look_editor_close()
	_ = result_write(g.ob_dir, &g.choices, &g.plan, true)
	g.done = true
}
