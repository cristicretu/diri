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
		dob_reduce_motion :: proc() -> bool ---
		dob_quit          :: proc() ---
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

	scroll:       f32,
	content_h:    f32,
	view_h:       f32,
	jump:         diri.Spring, // keyboard section jumps
	jumping:      bool,

	mx, my:       f32,
	pressed:      int,
	hits:         [96]Hit,
	hit_n:        int,
	hover_id:     int,

	section:      Section,
	section_top:  [Section]f32,
	scene_t:      f32,
	key_i:        int, // reduce motion: which still
	key_clock:    f32,
	prev_scene:   Scene,
	prev_t:       f32,
	fade_t:       f32, // 0..FADE_LEN after a scene change
	elapsed:      f32,

	seg:          [Seg]diri.Spring,
	editor_open:  bool,
	done:         bool,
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

current_theme :: proc() -> diri.Theme {
	if diri.theme_editor_is_open() {
		return diri.theme_current(g.dapp) // the editor's live preview
	}
	if g.choices.custom && g.choices.custom_count > 0 {
		seed := g.choices.custom_theme.seed
		return diri.theme_derive(seed, resolved_dark(seed.mode))
	}
	return diri.theme_build(g.choices.preset, resolved_dark(g.choices.mode), true)
}

open_theme_editor :: proc() {
	sync_theme_store()
	diri.theme_editor_open(g.dapp, g.choices.custom_count > 0 && g.choices.custom ? 0 : -1)
	g.editor_open = true
}

// The editor closed: Done keeps what it made (Odin's te_commit selected it), Cancel keeps none.
editor_closed :: proc() {
	g.editor_open = false
	st := &diri.g_themes
	if st.selected >= 0 && st.selected < st.count {
		g.choices.custom_theme = st.items[st.selected]
		g.choices.custom_count = 1
		g.choices.custom = true
		g.choices.mode = g.choices.custom_theme.seed.mode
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
		dob_quit()
		return false
	}
	return anim
}

app_frame :: proc(dl: ^diri.Draw_List, events: []diri.Event, w, h, dt: f32, ime: ^[4]f32) -> bool {
	g.elapsed += dt
	g.view_h = h
	if !g.editor_open do sync_theme_store()
	for ev in events do handle_event(ev, w, h)
	if g.editor_open && !diri.theme_editor_is_open() do editor_closed()

	th := current_theme()
	anim := false
	anim |= step_clock(dt)
	anim |= step_springs(dt)

	g.hit_n = 0
	anim |= draw_page(dl, &th, w, h)
	if diri.theme_editor_is_open() {
		anim |= diri.theme_editor_draw(dl, g.dapp, &th, editor_w(w), h, dt, ime)
	} else {
		set_cursor()
	}
	return anim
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
	sc := scene_for(g.section)
	l := SCENE_LEN[sc]
	if l <= 0 do return anim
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
	g.scene_t += dt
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
	g.section = s
	if scene_for(s) != old {
		g.fade_t = 0
		g.scene_t = 0
		g.key_i = 0
		g.key_clock = 0
	}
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

max_scroll :: proc() -> f32 {
	return max(0, g.content_h - g.view_h)
}

handle_event :: proc(ev: diri.Event, w, h: f32) {
	if diri.theme_editor_is_open() {
		_ = diri.theme_editor_event(g.dapp, ev, editor_w(w), h)
		return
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
		g.jumping = false
		g.scroll = clamp(g.scroll - ev.dy, 0, max_scroll())
	case .Key_Down:
		#partial switch ev.key {
		case .Down, .Space:
			if (ev.mods & diri.MOD_SHIFT) != 0 && ev.key == .Space {
				jump_section(-1)
			} else {
				jump_section(1)
			}
		case .Up:
			jump_section(-1)
		case .Home:
			jump_to(0)
		case .End:
			jump_to(max_scroll())
		case .Escape:
			// nothing to dismiss on the page itself
		}
	}
}

jump_to :: proc(y: f32) {
	g.jump = diri.spring_init(g.scroll)
	g.jump.target = clamp(y, 0, max_scroll())
	g.jumping = true
}

// Brings the next/previous section to the reading line.
jump_section :: proc(dir: int) {
	i := clamp(int(g.section) + dir, 0, len(Section) - 1)
	jump_to(section_scroll_for(Section(i)))
}

section_scroll_for :: proc(s: Section) -> f32 {
	return g.section_top[s] - 64
}

step_springs :: proc(dt: f32) -> bool {
	anim := false
	if g.jumping {
		moving := diri.spring_step(&g.jump, dt, g.reduce ? 0.05 : 0.32)
		g.scroll = clamp(g.jump.value, 0, max_scroll())
		if !moving do g.jumping = false
		anim = true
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
	_ = result_write(g.ob_dir, &g.choices, &g.plan, true)
	g.done = true
}
