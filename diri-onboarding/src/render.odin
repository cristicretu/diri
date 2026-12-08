package onboarding

import "core:fmt"
import "core:os"
import "core:strings"
import diri "../../diri-odin/src"

// Headless renders, no window: every section in dark and light, a few setup variants, a still
// strip of each demo, and numbered frames of each demo (12.5 fps) for GIFs. Reads files from
// --home (use a fixture home); writes PNGs only into `out`.

RENDER_W :: f32(1180)
RENDER_H :: f32(780)

@(private = "file")
R :: struct {
	quads: [^]diri.Quad,
	cap:   i32,
	out:   string,
}

@(private = "file")
r_png :: proc(r: ^R, dl: ^diri.Draw_List, name: string, w, h: f32, th: ^diri.Theme) {
	bg := [4]f32{th.surfaces[0][0], th.surfaces[0][1], th.surfaces[0][2], 1}
	path := fmt.tprintf("%s/%s.png", r.out, name)
	if !diri.diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, w, h, &bg[0]) {
		fmt.eprintln("render failed:", path)
	}
}

@(private = "file")
r_page :: proc(r: ^R, w, h: f32) -> (diri.Draw_List, diri.Theme) {
	dl := diri.Draw_List{quads = r.quads, cap = r.cap}
	th := current_theme()
	g.hit_n = 0
	_ = draw_page(&dl, &th, w, h)
	if diri.theme_editor_is_open() {
		ime: [4]f32
		_ = diri.theme_editor_draw(&dl, g.dapp, &th, editor_w(w), h, 1, &ime)
	}
	return dl, th
}

// Scrolls `s` to the reading line, settles the scene at `tt`, renders.
@(private = "file")
r_section :: proc(r: ^R, s: Section, tt: f32, name: string) {
	g.view_h = RENDER_H
	_, _ = r_page(r, RENDER_W, RENDER_H) // layout
	g.scroll = clamp(section_scroll_for(s), 0, max_scroll())
	_, _ = r_page(r, RENDER_W, RENDER_H)
	set_section(s)
	g.scene_t = tt
	g.fade_t = 10
	for sg in Seg do g.seg[sg] = diri.spring_init(f32(seg_value(sg)))
	dl, th := r_page(r, RENDER_W, RENDER_H)
	r_png(r, &dl, name, RENDER_W, RENDER_H, &th)
	free_all(context.temp_allocator)
}

MOCK_W :: f32(600)
MOCK_H :: f32(396)

@(private = "file")
r_mock :: proc(dl: ^diri.Draw_List, th: ^diri.Theme, sc: Scene, tt: f32, x, y: f32) {
	m := mock_make(dl, th, diri.Rect{x, y, MOCK_W, MOCK_H}, g.elapsed)
	g_alpha = 1
	draw_scene(&m, sc, tt)
}

render_main :: proc(out: string) -> int {
	g.headless = true
	if !diri.diri_os_headless_init(2.0, 1.0) {
		fmt.eprintln("render: Metal unavailable")
		return 1
	}
	os.make_directory(out)
	r: R
	r.quads = diri.diri_os_headless_quad_buf(&r.cap)
	r.out = out
	g.plan = plan_scan(g.home)
	g.plan_ready = true

	// Every section, dark and light.
	for mode in ([2]diri.Theme_Mode{.Dark, .Light}) {
		g.choices.mode = mode
		mn := mode == .Dark ? "dark" : "light"
		for s in Section {
			sc := scene_for(s)
			tt := SCENE_LEN[sc] > 0 ? SCENE_KEYS[sc][2] : 0
			r_section(&r, s, tt, fmt.tprintf("section-%s-%s", SECTION_NAME[s], mn))
		}
	}

	// Variants of the setup choices.
	g.choices.mode = .Dark
	g.choices.preset = .Tokyo_Night
	g.choices.sidebar_right = true
	g.choices.compact = true
	r_section(&r, .Look, 0, "variant-look-tokyo-right-compact-dark")
	g.choices = choices_default()
	g.choices.mode = .Light
	g.choices.locale = .ES
	r_section(&r, .Look, 0, "variant-look-es-light")
	g.choices.locale = .ZH
	g.choices.mode = .Dark
	r_section(&r, .Tag, SCENE_KEYS[.Tag][3], "variant-tag-zh-dark")
	g.choices = choices_default()
	g.choices.mode = .Dark
	g.choices.start_in = .Terminal
	r_section(&r, .Start, 0, "variant-start-terminal-dark")
	g.choices.start_in = .Chat
	g.choices.computer_use = .Set_Up
	r_section(&r, .Computer_Use, SCENE_KEYS[.Computer_Use][2], "variant-cu-set-up-dark")
	g.choices.computer_use = .Unset

	// The theme editor open over the page, previewing live.
	open_theme_editor()
	r_section(&r, .Look, 0, "variant-theme-editor-dark")
	diri.g_te.open = false
	diri.g_themes.preview_on = false
	g.editor_open = false

	// Still strips and frames of each demo.
	strip_w := 4 * (MOCK_W + 24) + 24
	strip_h := MOCK_H + 48 + 24
	for mode in ([2]diri.Theme_Mode{.Dark, .Light}) {
		g.choices.mode = mode
		mn := mode == .Dark ? "dark" : "light"
		th := current_theme()
		for sc in Scene {
			if SCENE_LEN[sc] <= 0 do continue
			dl := diri.Draw_List{quads = r.quads, cap = r.cap}
			for k in 0 ..< 4 {
				x := 24 + f32(k) * (MOCK_W + 24)
				tt := SCENE_KEYS[sc][k]
				r_mock(&dl, &th, sc, tt, x, 24)
				diri.draw_text(&dl, fmt.tprintf("%.1f s", tt), x, 24 + MOCK_H + 30, 13, th.text_muted)
			}
			r_png(&r, &dl, fmt.tprintf("strip-%v-%s", sc, mn), strip_w, strip_h, &th)
			free_all(context.temp_allocator)
		}
	}
	g.choices.mode = .Dark
	th := current_theme()
	for sc in Scene {
		l := SCENE_LEN[sc]
		if l <= 0 do continue
		dir := fmt.aprintf("%s/frames-%v", out, sc)
		defer delete(dir)
		os.make_directory(dir)
		n := int((l + SCENE_HOLD) * 12.5)
		for i in 0 ..< n {
			tt := f32(i) / 12.5
			g.elapsed = tt
			dl := diri.Draw_List{quads = r.quads, cap = r.cap}
			r_mock(&dl, &th, sc, tt, 12, 12)
			bg := [4]f32{th.surfaces[0][0], th.surfaces[0][1], th.surfaces[0][2], 1}
			path := fmt.tprintf("%s/f%03d.png", dir, i)
			_ = diri.diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), dl.count, MOCK_W + 24, MOCK_H + 24, &bg[0])
			free_all(context.temp_allocator)
		}
	}
	fmt.println("rendered into", out)
	return 0
}
