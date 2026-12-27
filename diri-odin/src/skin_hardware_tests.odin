package diri

import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
HW_JSON :: `{
	"dark": false, "owns_palette": true, "flush_sheet": true,
	"materials": {"chrome": "classic_bevel", "button": "flat", "input": "classic_sunken", "selection": "classic_solid"},
	"colors": {"chrome_bg": "#D8D8D8", "canvas_bg": "#F9FAF8", "text": "#231F20", "primary_bg": "#E13C03"},
	"hardware": {"frame": 10, "frame_hi": "#CDCDCD", "frame_lo": "#A3A3A3", "grain": 0.18, "tile": "#DEDAD8", "canvas": "#EAE7E5", "cap": "#E7E3E1", "gap": "#0B0F13", "key": "#1A1A1B", "key_ink": "#E6E5DA", "speaker": true},
	"display": {"bg": "#000000", "text": "#E6E5DA", "accent": "#EF3E23", "good": "#5E9A8C", "kw": "#F05123"}
}`

@(private = "file")
hw_parse :: proc(s: string) -> (Skin_Spec, Skin_Plugin_Palette, bool, string) {
	return skin_plugin_parse("hw-test", "Hardware", transmute([]u8)s)
}

@(test)
test_skin_hardware_parses_and_replaces_materials :: proc(t: ^testing.T) {
	spec, pal, ok, err := hw_parse(HW_JSON)
	if !testing.expect(t, ok, err) do return
	testing.expect_value(t, spec.chrome_material, Skin_Surface_Material.Machined)
	testing.expect_value(t, spec.button_style, Skin_Button_Style.Raised_Cap)
	testing.expect_value(t, spec.selection_style, Skin_Selection_Style.Dark_Key)
	testing.expect_value(t, spec.progress_style, Skin_Progress_Style.Tape_Reels)
	testing.expect_value(t, spec.window_frame_px, f32(10))
	testing.expect_value(t, spec.hw.gap, rgba_hex(0x0B0F13))
	testing.expect(t, spec.hw.speaker && spec.display.on, "the speaker and the display are on")
	testing.expect_value(t, pal.surfaces[1], rgba_hex(0xEAE7E5)) // the hardware's canvas wins over colors.canvas_bg
	testing.expect_value(t, spec.display.tok[.Kw], rgba_hex(0xF05123))
}

// The same file without the two objects is what a Diri from before them reads.
@(test)
test_skin_without_hardware_keeps_its_materials :: proc(t: ^testing.T) {
	full := string(HW_JSON)
	end := strings.index(full, `,
	"hardware"`)
	old := strings.concatenate({full[:end], "}"})
	defer delete(old)
	spec, pal, ok, err := hw_parse(old)
	if !testing.expect(t, ok, err) do return
	testing.expect_value(t, spec.chrome_material, Skin_Surface_Material.Classic_Bevel)
	testing.expect_value(t, spec.button_style, Skin_Button_Style.Flat)
	testing.expect_value(t, spec.window_frame_px, f32(0))
	testing.expect(t, !spec.display.on, "no display")
	testing.expect_value(t, pal.surfaces[1], rgba_hex(0xF9FAF8))
}

@(test)
test_skin_hardware_rejects_bad_values :: proc(t: ^testing.T) {
	bad := [?]string{
		`{"hardware": 3}`,
		`{"display": []}`,
		`{"hardware": {"tile": "beige"}}`,
		`{"display": {"text": 7}}`,
		`{"display": {"term_ansi": ["#000000"]}}`,
	}
	for s in bad {
		_, _, ok, err := hw_parse(s)
		testing.expectf(t, !ok && len(err) > 0, "%s is refused", s)
	}
	spec, _, ok, _ := hw_parse(`{"hardware": {"frame": 900, "grain": 9}}`)
	testing.expect(t, ok, "sizes are clamped, not refused")
	testing.expect_value(t, spec.window_frame_px, f32(24))
	testing.expect_value(t, spec.hw.grain, f32(0.3))
}

// What is on the display has the display's colors and no raised controls; every other skin gets the
// theme back as it was. Off macOS the window's buttons stay inside the frame.
@(test)
test_skin_hardware_display_and_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_skin, saved_slot, saved_len, saved_chrome := g_app.skin, g_app.skin_plugin_slot, g_app.skin_plugin_len, g_chrome
	skin_plugins_clear()
	defer {
		g_app.skin, g_app.skin_plugin_slot, g_app.skin_plugin_len, g_chrome = saved_skin, saved_slot, saved_len, saved_chrome
		skin_plugins_clear()
		themes_bump()
	}

	for id in ([?]Skin_Id{.Default, .Mac_OS_X_Aqua, .Windows_7_Aero}) {
		g_app.skin = id
		themes_bump()
		th := theme_current(&g_app)
		d := skin_display_theme(&th)
		testing.expectf(t, d.text == th.text && !d.on_display, "%v has no display", id)
		testing.expectf(t, !skin_is_hardware(&th) && hw_frame() == 0, "%v has no metal frame", id)
	}

	slot, ok, err := skin_plugin_register_mem("hw-test", "Hardware", transmute([]u8)string(HW_JSON))
	if !testing.expect(t, ok, err) do return
	g_app.skin, g_app.skin_plugin_slot = .Plugin, slot
	g_app.skin_plugin_len = copy(g_app.skin_plugin_buf[:], "hw-test")
	themes_bump()
	th := theme_current(&g_app)
	testing.expect(t, skin_is_hardware(&th), "the skin is on")
	d := skin_display_theme(&th)
	testing.expect_value(t, d.text, rgba_hex(0xE6E5DA))
	testing.expect_value(t, d.status_active, rgba_hex(0x5E9A8C))
	testing.expect(t, d.dark && !skin_is_hardware(&d), "nothing on the display is raised")
	testing.expect_value(t, skin_display_theme(&d).text, d.text)

	for kind in ([?]Chrome_Style{.Windows, .Linux}) {
		g_chrome = chrome_default(kind)
		rects, n := chrome_button_rects(1200)
		testing.expect(t, n > 0, "the window has buttons")
		for r in rects[:n] do testing.expectf(t, r.x >= 10 && r.y >= 10 && r.x + r.w <= 1190.01, "%v: %v is inside the frame", kind, r)
		sheet := Rect{260, 10, 930, 780}
		testing.expect_value(t, sheet_drawn_rect(sheet, 1200, 800), sheet)
	}
}
