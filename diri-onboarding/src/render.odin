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

// One real frame of the app, through the same app_frame the window runs.
@(private = "file")
r_frame :: proc(r: ^R, events: []diri.Event, dt: f32) -> (diri.Draw_List, diri.Theme) {
	dl := diri.Draw_List{quads = r.quads, cap = r.cap}
	ime: [4]f32
	_ = app_frame(&dl, events, RENDER_W, RENDER_H, dt, &ime)
	return dl, current_theme()
}

// Lets transitions and springs finish.
@(private = "file")
r_settle :: proc(r: ^R) {
	for _ in 0 ..< 40 do _, _ = r_frame(r, nil, 1.0 / 60)
	free_all(context.temp_allocator)
}

// Goes to chapter `s`, settles, holds the scene at `tt`, renders.
@(private = "file")
r_section :: proc(r: ^R, s: Section, tt: f32, name_tmp: string) {
	name := strings.clone(name_tmp)
	defer delete(name)
	set_section(s)
	r_settle(r)
	g.scene_t = tt
	g.fade_t = 10
	dl, th := r_frame(r, nil, 0.0001)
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
	g.reduce = false

	g.intro_on = false
	g.view_h = RENDER_H

	// The intro, frame by frame at 25 fps, plus its sound.
	{
		g.choices.mode = .Dark
		dir := fmt.aprintf("%s/frames-Intro", out)
		defer delete(dir)
		os.make_directory(dir)
		set_section(.Import)
		g.ch_prev = .Import
		g.intro_on = true
		g.intro_t = 0
		i := 0
		for g.intro_on {
			dl, th := r_frame(&r, nil, i == 0 ? 0 : 1.0 / 25)
			r_png(&r, &dl, fmt.tprintf("frames-Intro/f%03d", i), RENDER_W, RENDER_H, &th)
			free_all(context.temp_allocator)
			i += 1
		}
		samples := synth_intro()
		_ = write_wav(fmt.tprintf("%s/intro.wav", out), samples, SYNTH_RATE)
		delete(samples)
	}

	// The settled mark in small windows, and light mode, to check it still reads.
	for sz, k in ([3][2]f32{{720, 480}, {560, 420}, {1180, 780}}) {
		g.choices.mode = k == 2 ? .Light : .Dark
		g.intro_on = true
		g.intro_t = INTRO_LOCK + 0.9
		dl := diri.Draw_List{quads = r.quads, cap = r.cap}
		ime: [4]f32
		_ = app_frame(&dl, nil, sz[0], sz[1], 0, &ime)
		th := current_theme()
		r_png(&r, &dl, fmt.tprintf("intro-settled-%dx%d-%s", int(sz[0]), int(sz[1]), k == 2 ? "light" : "dark"), sz[0], sz[1], &th)
		free_all(context.temp_allocator)
	}
	g.intro_on = false
	g.choices.mode = .Dark

	// The UI sounds, one after another with a little air, for listening.
	{
		rate := f32(SYNTH_RATE)
		all := make([dynamic]f32)
		defer delete(all)
		for k in Sfx {
			snd := synth_sfx(k, 2, 1)
			for v in snd do append(&all, v * SFX_VOL[k])
			delete(snd)
			for _ in 0 ..< int(0.45 * rate) * 2 do append(&all, 0)
		}
		_ = write_wav(fmt.tprintf("%s/ui-sounds.wav", out), all[:], SYNTH_RATE)
	}

	// Every chapter, dark and light.
	for mode in ([2]diri.Theme_Mode{.Dark, .Light}) {
		g.choices.mode = mode
		mn := mode == .Dark ? "dark" : "light"
		for s in Section {
			sc := scene_for(s)
			tt := SCENE_LEN[sc] > 0 ? SCENE_KEYS[sc][2] : 3
			r_section(&r, s, tt, fmt.tprintf("chapter-%02d-%s-%s", int(s) + 1, SECTION_NAME[s], mn))
			if s == .Look do set_section(.Layout) // leave Look so its editor reopens in the new mode
		}
		set_section(.Import)
		r_settle(&r)
	}

	// A theme made in the inline editor: drag the main colour across the canvas.
	g.choices = choices_default()
	g.choices.mode = .Dark
	set_section(.Look)
	r_settle(&r)
	activate(ID_SWATCH_CUSTOM)
	r_settle(&r)
	{
		v := g.editor_vis
		x0 := v.x + 12 + diri.g_te.seed.pts[0][0] * (v.w - 24)
		y0 := v.y + 10 + (1 - diri.g_te.seed.pts[0][1]) * diri.TE_CANVAS_H
		evs := [?]diri.Event{
			{kind = .Mouse_Move, x = x0, y = y0},
			{kind = .Mouse_Down, x = x0, y = y0},
			{kind = .Mouse_Move, x = v.x + v.w * 0.18, y = v.y + 70},
			{kind = .Mouse_Up, x = v.x + v.w * 0.18, y = v.y + 70},
		}
		for e in evs do _, _ = r_frame(&r, {e}, 1.0 / 60)
		r_settle(&r)
		dl, th := r_frame(&r, nil, 0.0001)
		r_png(&r, &dl, "variant-look-own-theme-dark", RENDER_W, RENDER_H, &th)
		free_all(context.temp_allocator)
	}
	set_section(.Layout)
	r_settle(&r)

	// Look: a preset (no editor), then "Your theme" (the editor, starting from that preset).
	for mode in ([2]diri.Theme_Mode{.Dark, .Light}) {
		mn := mode == .Dark ? "dark" : "light"
		g.choices = choices_default()
		g.choices.mode = mode
		g.choices.preset = .Rose_Pine
		r_section(&r, .Look, 0, fmt.tprintf("variant-look-preset-rose-pine-%s", mn))
		activate(ID_SWATCH_CUSTOM)
		for k in 0 ..< 3 {
			dl, th := r_frame(&r, nil, k == 0 ? 0.0001 : 0.05)
			r_png(&r, &dl, fmt.tprintf("variant-look-reveal-%d-%s", k, mn), RENDER_W, RENDER_H, &th)
			free_all(context.temp_allocator)
		}
		r_settle(&r)
		dl, th := r_frame(&r, nil, 0.0001)
		r_png(&r, &dl, fmt.tprintf("variant-look-your-theme-%s", mn), RENDER_W, RENDER_H, &th)
		free_all(context.temp_allocator)
		set_section(.Layout)
		r_settle(&r)
	}

	// Every sound from the first chapter to Done, as someone moving through would hear it.
	{
		rate := f32(SYNTH_RATE)
		all := make([dynamic]f32)
		defer delete(all)
		put :: proc(all: ^[dynamic]f32, kind: Sfx, index: int, gap: f32) {
			snd := synth_sfx(kind, index, 1)
			for v in snd do append(all, v * SFX_VOL[kind])
			delete(snd)
			for _ in 0 ..< int(gap * f32(SYNTH_RATE)) * 2 do append(all, 0)
		}
		for k in 1 ..< len(Section) {
			put(&all, .Next, k, 0.55)
			if k == 2 do put(&all, .Back, 1, 0.55)
			if k == 2 do put(&all, .Next, 2, 0.55)
		}
		put(&all, .Done, 0, 0.3)
		_ = rate
		_ = write_wav(fmt.tprintf("%s/sounds-chapters-to-done.wav", out), all[:], SYNTH_RATE)
	}

	// Other choices, seen where they matter.
	g.choices = choices_default()
	g.choices.mode = .Dark
	g.choices.preset = .Tokyo_Night
	g.choices.sidebar_right = true
	g.choices.compact = true
	r_section(&r, .Layout, 0, "variant-layout-tokyo-right-compact-dark")
	g.choices = choices_default()
	g.choices.mode = .Light
	g.choices.locale = .ES
	r_section(&r, .Layout, 0, "variant-layout-es-light")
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

	// A chapter change caught mid-way.
	set_section(.Tag)
	r_settle(&r)
	go_chapter(1)
	for k in 0 ..< 5 {
		dl, th := r_frame(&r, nil, k == 0 ? 0.0001 : 0.05)
		r_png(&r, &dl, fmt.tprintf("transition-%d", k), RENDER_W, RENDER_H, &th)
		free_all(context.temp_allocator)
	}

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
