package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(test)
test_term_font_normalize_and_prefs_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	testing.expect_value(t, term_font_normalize_family("  JetBrainsMono Nerd Font  "), "JetBrainsMono Nerd Font")
	testing.expect_value(t, term_font_normalize_family("System"), "")
	testing.expect_value(t, term_font_normalize_family("system"), "")
	testing.expect_value(t, term_font_normalize_family("   "), "")
	testing.expect_value(t, term_font_normalize_family("Bad\nFont"), "")

	p := store_prefs_default()
	defer store_prefs_destroy(&p)
	p.term_font_pt = 15
	p.term_font_family = strings.clone("MesloLGS NF")

	sb := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb, &p)
	raw := strings.to_string(sb)
	testing.expect(t, strings.contains(raw, `"term_font_family":"MesloLGS NF"`))
	testing.expect(t, strings.contains(raw, `"term_font_pt":15.0`))

	q := store_prefs_default()
	defer store_prefs_destroy(&q)
	v, err := json.parse(sb.buf[:], allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	store_prefs_from_json(v.(json.Object), &q)
	testing.expect_value(t, q.term_font_family, "MesloLGS NF")
	testing.expect_value(t, q.term_font_pt, f32(15))
}

@(test)
test_term_font_picker_filtering_and_selection :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
		tfp_reset_catalog()
	}

	term_font_set_family("")
	term_font_set(14)
	tfp_set_test_catalog("P\tHelvetica\nM\tJetBrainsMono Nerd Font\nM\tMenlo\nM\tMesloLGS NF\nP\tZapfino\n")

	// Empty query lists System + monospace/Nerd Fonts only (no proportional clutter).
	field_clear(&g_tfp.field)
	tfp_build(.EN)
	testing.expect_value(t, g_tfp.row_count, 4)
	testing.expect(t, g_tfp.rows[0].is_system)
	testing.expect_value(t, g_tfp.fonts[g_tfp.rows[1].font_idx].name, "JetBrainsMono Nerd Font")
	testing.expect_value(t, g_tfp.fonts[g_tfp.rows[2].font_idx].name, "Menlo")
	testing.expect_value(t, g_tfp.fonts[g_tfp.rows[3].font_idx].name, "MesloLGS NF")

	// Searching finds Nerd Fonts by substring (case-insensitive) and ranks prefix first.
	field_clear(&g_tfp.field)
	field_append_text(&g_tfp.field, "meslo")
	tfp_build(.EN)
	testing.expect_value(t, g_tfp.row_count, 1)
	testing.expect_value(t, g_tfp.fonts[g_tfp.rows[0].font_idx].name, "MesloLGS NF")

	// Searching also reaches non-monospace installed fonts if someone asks for one.
	field_clear(&g_tfp.field)
	field_append_text(&g_tfp.field, "helv")
	tfp_build(.EN)
	testing.expect_value(t, g_tfp.row_count, 1)
	testing.expect_value(t, g_tfp.fonts[g_tfp.rows[0].font_idx].name, "Helvetica")

	// Selecting a font updates the active terminal font family.
	app := new(App_State)
	defer free(app)
	field_clear(&g_tfp.field)
	field_append_text(&g_tfp.field, "nerd")
	tfp_build(.EN)
	testing.expect_value(t, g_tfp.row_count, 1)
	tfp_confirm(app, 0)
	testing.expect_value(t, term_font_family(), "JetBrainsMono Nerd Font")

	// Size stepper increments and decrements within bounds.
	sr := Rect{500, 500, 172, 34}
	_, minus_r, plus_r := tfp_stepper_rects(sr)
	testing.expect(t, tfp_row_click(app, sr, plus_r.x + 10, plus_r.y + 10, 1100, 760))
	testing.expect_value(t, g_term_font_pt, f32(15))
	testing.expect(t, tfp_row_click(app, sr, minus_r.x + 10, minus_r.y + 10, 1100, 760))
	testing.expect_value(t, g_term_font_pt, f32(14))
}

@(test)
test_term_font_os_list_and_live_metrics :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
	}

	buf := make([]u8, 65536, context.temp_allocator)
	n := diri_os_list_fonts(raw_data(buf), i32(len(buf)))
	testing.expect(t, n > 0, "system should report installed fonts")
	raw := string(buf[:n])
	testing.expect(t, strings.contains(raw, "M\t"), "system should report at least one monospace font")

	when ODIN_OS == .Darwin {
		testing.expect(t, strings.contains(raw, "M\tMenlo\n"), "Menlo should be listed as monospace on macOS")
		term_font_set(14)
		term_font_set_family("")
		w_sys := measure_text("M", 14, .Terminal)
		term_font_set_family("Monaco")
		w_monaco := measure_text("M", 14, .Terminal)
		h_monaco := diri_os_line_height(14, i32(Font_Style.Terminal))
		testing.expect(t, w_sys > 5 && w_monaco > 5 && h_monaco > 10)
		// Unknown font falls back cleanly without crashing or returning zero width.
		term_font_set_family("DefinitelyNotInstalledFontXYZ")
		w_fb := measure_text("M", 14, .Terminal)
		testing.expect(t, w_fb > 5)
	}
}

// Optional visual snapshot test: DIRI_TERM_FONT_PNG=<dir> writes PNGs of Appearance, open font picker,
// and a terminal rendered in a custom font so we can inspect rendered pixels.
@(test)
test_term_font_visual_png :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_TERM_FONT_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	saved_fam := strings.clone(term_font_family())
	saved_pt := g_term_font_pt
	defer {
		term_font_set_family(saved_fam)
		delete(saved_fam)
		term_font_set(saved_pt)
		tfp_reset_catalog()
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
	}

	home := fmt.aprintf("%s/../build/test-homes/term-font-png-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(png)
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) {for _ in 0 ..< 40 do _ = frame(f)}

	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	term_font_set(14)
	term_font_set_family("")
	tfp_reset_catalog()

	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
	g_app.settings_tab = .Appearance
	g_set_more.appearance = true // the fonts wait under More
	settle(&f)
	bg := f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/01-appearance.png", png), f.qc, f.w, f.h, &bg[0])

	// Open the Terminal font picker popover.
	sg := compute_settings_geom(&g_app, f.w, f.h)
	trig: Rect
	for ri in 0 ..< sg.row_count {
		if sg.row_kinds[ri] == .Terminal_Font { trig = sg.row_sel_r[ri]; break }
	}
	_ = frame(&f, Event{kind = .Mouse_Down, x = trig.x + 20, y = trig.y + 15, key = Key_Code(1)})
	_ = frame(&f, Event{kind = .Mouse_Up, x = trig.x + 20, y = trig.y + 15})
	settle(&f)
	testing.expect(t, tfp_is_open(&g_app), "font picker popover should open")
	bg = f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/02-font-picker-open.png", png), f.qc, f.w, f.h, &bg[0])

	// Type a filter query ("jet") to verify live filtering visual.
	txt_ev := Event{kind = .Text, text_len = 3}
	copy(txt_ev.text[:], "jet")
	_ = frame(&f, txt_ev)
	settle(&f)
	bg = f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/03-font-picker-filtered.png", png), f.qc, f.w, f.h, &bg[0])

	// Render live terminal frames in System (14pt) vs a custom font (JetBrains Mono / Menlo 15pt).
	ts := term_session_create(68, 8, true)
	defer term_session_destroy(ts)
	sample := "\x1b[1;38;2;255;149;0m\x1b[48;2;45;42;38m dirijor \x1b[0m\x1b[38;2;130;190;255m ~/code/diri \x1b[38;2;134;239;172mmain\x1b[0m\r\n" +
		"$ git status --short\r\n" +
		"\x1b[32m M\x1b[0m src/term_font.odin\r\n" +
		"\x1b[32m A\x1b[0m src/term_font_picker.odin\r\n" +
		"\x1b[90m0123456789 != === -> => <= >=\x1b[0m\r\n"
	term_feed(ts, transmute([]u8)sample)

	tw, th_h := f32(600), f32(190)
	th := theme_build(.Neutral, true, false)
	tbg := surface_color(&th, 1); tbg[3] = 1

	term_font_set(14)
	term_font_set_family("")
	dl1 := Draw_List{quads = f.quads, cap = f.cap, count = 0}
	draw_rect(&dl1, Rect{0, 0, tw, th_h}, tbg, 0)
	_ = draw_terminal_pane(&dl1, ts, Rect{8, 8, tw - 16, th_h - 16}, true, &th, 0)
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/04-terminal-system.png", png), dl1.count, tw, th_h, &tbg[0])

	custom := "Menlo"
	for fnt in g_tfp.fonts {
		if strings.equal_fold(fnt.name, "JetBrains Mono") { custom = "JetBrains Mono"; break }
	}
	term_font_set(15)
	term_font_set_family(custom)
	dl2 := Draw_List{quads = f.quads, cap = f.cap, count = 0}
	draw_rect(&dl2, Rect{0, 0, tw, th_h}, tbg, 0)
	_ = draw_terminal_pane(&dl2, ts, Rect{8, 8, tw - 16, th_h - 16}, true, &th, 0)
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/05-terminal-custom-font.png", png), dl2.count, tw, th_h, &tbg[0])
}
