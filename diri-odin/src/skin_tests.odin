package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(test)
test_skin_specs_complete :: proc(t: ^testing.T) {
	for id in Skin_Id {
		if id == .Plugin do continue // plugin skins resolve dynamically via skin_plugin.odin
		sp := skin_spec(id)
		testing.expect_value(t, sp.id, id)
		testing.expect(t, len(sp.name) > 0, "every built-in Skin_Id must have a display name")
	}

	def := skin_spec(.Default)
	testing.expect_value(t, def.opaque_window, false)
	testing.expect_value(t, def.flush_sheet, false)
	testing.expect_value(t, def.ui_font, "")

	aqua := skin_spec(.Mac_OS_X_Aqua)
	testing.expect_value(t, aqua.opaque_window, true)
	testing.expect_value(t, aqua.flush_sheet, true)
	testing.expect_value(t, aqua.always_scrollbars, true)
	testing.expect_value(t, aqua.etched_chrome_text, true)
	testing.expect_value(t, aqua.pulse_primary_btn, true)
	testing.expect_value(t, aqua.ui_font, "Lucida Grande")
	testing.expect_value(t, aqua.chrome_material, Skin_Surface_Material.Aqua_Pinstripe)
	testing.expect_value(t, aqua.button_style, Skin_Button_Style.Aqua_Gel)
	testing.expect_value(t, aqua.input_style, Skin_Input_Style.Inset_Bevel)
	testing.expect_value(t, aqua.scrollbar_style, Skin_Scrollbar_Style.Aqua_Gel_Track)
	testing.expect_value(t, aqua.progress_style, Skin_Progress_Style.Aqua_Barber_Pole)
	testing.expect_value(t, aqua.selection_style, Skin_Selection_Style.Full_Row_Gloss)
	testing.expect_value(t, aqua.traffic_style, Skin_Traffic_Style.Aqua_Orb)

	th := theme_light()
	skin_apply_theme(&th, .Mac_OS_X_Aqua)
	testing.expect_value(t, th.skin, Skin_Id.Mac_OS_X_Aqua)
	testing.expect_value(t, th.dark, false)
	testing.expect_value(t, th.surfaces[1], rgba_hex(0xFFFFFF, 1.0))
	testing.expect_value(t, th.text, rgba_hex(0x000000))
	testing.expect_value(t, th.tok[.Selection], aqua.text_sel_bg)

	// Verify generalized surface/widget geometry helpers across Default vs Aqua
	th_def := theme_light()
	testing.expect_value(t, skin_surface_radius(&th_def, 4, 12.0), f32(12.0))
	testing.expect_value(t, skin_input_radius(&th_def, 16.0), f32(16.0))
	testing.expect_value(t, skin_group_radius(&th_def, 16.0), f32(16.0))
	testing.expect_value(t, skin_pane_radius(&th_def, 12.0), f32(12.0))
	testing.expect_value(t, skin_tooltip_radius(&th_def, 7.0), f32(7.0))

	testing.expect_value(t, skin_surface_radius(&th, 1, 14.0), f32(0.0))
	testing.expect_value(t, skin_surface_radius(&th, 4, 14.0), aqua.menu_radius)
	testing.expect_value(t, skin_surface_radius(&th, 5, 16.0), aqua.dialog_radius)
	testing.expect_value(t, skin_input_radius(&th, 16.0), aqua.input_radius)
	testing.expect_value(t, skin_row_radius(&th, 16.0), aqua.row_radius)
	testing.expect_value(t, skin_group_radius(&th, 16.0), aqua.group_radius)
	testing.expect_value(t, skin_pane_radius(&th, 12.0), aqua.pane_radius)
	testing.expect_value(t, skin_tooltip_radius(&th, 7.0), aqua.tooltip_radius)

	// Windows 7 Aero declarative spec & palette checks
	aero := skin_spec(.Windows_7_Aero)
	testing.expect_value(t, aero.opaque_window, false)
	testing.expect_value(t, aero.owns_palette, true)
	testing.expect_value(t, aero.flush_sheet, false)
	testing.expect_value(t, aero.always_scrollbars, true)
	testing.expect_value(t, aero.titlebar_halo, true)
	testing.expect_value(t, aero.pulse_primary_btn, true)
	testing.expect_value(t, aero.ui_font, "Segoe UI")
	testing.expect_value(t, aero.chrome_material, Skin_Surface_Material.Aero_Glass)
	testing.expect_value(t, aero.button_style, Skin_Button_Style.Aero_Split)
	testing.expect_value(t, aero.input_style, Skin_Input_Style.Aero_Box)
	testing.expect_value(t, aero.scrollbar_style, Skin_Scrollbar_Style.Aero_Track)
	testing.expect_value(t, aero.progress_style, Skin_Progress_Style.Aero_Green_Sweep)
	testing.expect_value(t, aero.selection_style, Skin_Selection_Style.Aero_Glass_Row)
	testing.expect_value(t, aero.traffic_style, Skin_Traffic_Style.Aero_Caption)
	testing.expect_value(t, aero.selection_fg, Color{0, 0, 0, 1})

	th_aero := theme_light()
	skin_apply_theme(&th_aero, .Windows_7_Aero)
	testing.expect_value(t, th_aero.skin, Skin_Id.Windows_7_Aero)
	testing.expect_value(t, th_aero.dark, false)
	when ODIN_OS == .Darwin {
		testing.expect(t, th_aero.surfaces[0][3] > 0.0 && th_aero.surfaces[0][3] <= 0.25, "Win7 Aero uses low-alpha real behind-window glass tint on macOS")
	}
	testing.expect_value(t, th_aero.surfaces[1], rgba_hex(0xFFFFFF, 0.96))
	testing.expect_value(t, th_aero.text, rgba_hex(0x000000))
	testing.expect(t, skin_has_classic_selection(&th_aero))
	testing.expect(t, !skin_selection_is_dark_bg(&th_aero), "Win7 Aero icy-blue selection uses dark ink, not white")
	testing.expect(t, skin_has_progress_bar(&th_aero))
	testing.expect_value(t, skin_selection_fg(&th_aero, true, th_aero.text_muted), aero.selection_fg)
	testing.expect_value(t, skin_input_radius(&th_aero, 16.0), aero.input_radius)
	testing.expect_value(t, skin_surface_radius(&th_aero, 5, 16.0), aero.dialog_radius)
	// Every built-in skin display name must be strictly trademark-safe (zero third-party OS/brand names).
	banned := [?]string{"mac os", "aqua", "jaguar", "windows", "aero", "ios", "apple", "xbox", "microsoft", "teenage", "op-1", "op-xy"}
	for id in SKIN_BUILTIN_ORDER {
		sp := skin_spec(id)
		low := strings.to_lower(sp.name, context.temp_allocator)
		for b in banned {
			testing.expectf(t, !strings.contains(low, b), "built-in skin name %q must not contain trademark %q", sp.name, b)
		}
	}

	c95 := skin_spec(.Classic_95)
	testing.expect_value(t, c95.name, "Classic 95")
	testing.expect_value(t, c95.chrome_material, Skin_Surface_Material.Classic_Bevel)
	testing.expect_value(t, c95.caption_bar_h, f32(26.0))
	th_c95 := theme_light()
	skin_apply_theme(&th_c95, .Classic_95)
	testing.expect_value(t, th_c95.surfaces[0], rgba_hex(0xC0C0C0))
	testing.expect_value(t, th_c95.primary_bg, rgba_hex(0x000080))

	l06 := skin_spec(.Linen_06)
	testing.expect_value(t, l06.name, "Linen 06")
	testing.expect_value(t, l06.chrome_material, Skin_Surface_Material.IOS6_Linen)
	testing.expect_value(t, l06.bubble_style, Skin_Bubble_Style.Balloon)
	testing.expect_value(t, l06.list_style, Skin_List_Style.Ruled)
	testing.expect(t, l06.centered_titles)
	th_l06 := theme_light()
	skin_apply_theme(&th_l06, .Linen_06)
	testing.expect_value(t, th_l06.surfaces[1], rgba_hex(0xD5D9E4))

	b05 := skin_spec(.Blades_05)
	testing.expect_value(t, b05.name, "Blades 05")
	testing.expect_value(t, b05.chrome_material, Skin_Surface_Material.Blades)
	testing.expect_value(t, b05.frame_left, f32(130.0))
	testing.expect_value(t, b05.footer_band, f32(43.0))
	testing.expect_value(t, b05.ui_font, "Monda, Trebuchet MS")
	th_b05 := theme_light()
	skin_apply_theme(&th_b05, .Blades_05)
	testing.expect(t, !b05.dark)
	testing.expect(t, !th_b05.dark)
	testing.expect_value(t, th_b05.surfaces[1], rgba_hex(0x46993B))
	testing.expect_value(t, th_b05.text, rgba_hex(0x001500))
	p_b05 := blades_panel_theme(&th_b05)
	testing.expect_value(t, p_b05.text, rgba_hex(0xFFFFFF))

	c01 := skin_spec(.Cobalt_01)
	testing.expect_value(t, c01.name, "Cobalt 01")
	testing.expect_value(t, c01.chrome_material, Skin_Surface_Material.Luna)
	testing.expect_value(t, c01.button_style, Skin_Button_Style.Luna_Push)
	testing.expect_value(t, c01.input_style, Skin_Input_Style.Luna_Box)
	testing.expect_value(t, c01.scrollbar_style, Skin_Scrollbar_Style.Luna_Track)
	testing.expect_value(t, c01.progress_style, Skin_Progress_Style.Luna_Blocks)
	testing.expect_value(t, c01.traffic_style, Skin_Traffic_Style.Luna_Caption)
	testing.expect_value(t, c01.caption_bar_h, f32(30.0))
	th_c01 := theme_dark()
	skin_apply_theme(&th_c01, .Cobalt_01)
	testing.expect(t, !th_c01.dark)
	testing.expect_value(t, th_c01.surfaces[0], rgba_hex(0xECE9D8))
	testing.expect(t, skin_is_opaque(&th_c01))
	testing.expect(t, skin_has_progress_bar(&th_c01))
}

// The three buttons stand in the caption with close outermost: at the left on a Mac, at the right elsewhere.
@(test)
test_cobalt_caption_buttons_side :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_app.skin
	defer {g_app.skin = saved; themes_bump()}
	g_app.skin = .Cobalt_01
	themes_bump()
	for w in ([]f32{700, 1280, 2560}) {
		mini, maxi, close := skin_caption_btn_rects(w)
		if chrome_mac() {
			testing.expect(t, close.x >= 0 && close.x + close.w <= mini.x && mini.x + mini.w <= maxi.x && maxi.x + maxi.w < w * 0.5)
		} else {
			testing.expect(t, mini.x > w * 0.5 && mini.x + mini.w <= maxi.x && maxi.x + maxi.w <= close.x && close.x + close.w <= w)
		}
		for r in ([]Rect{mini, maxi, close}) do testing.expect(t, r.w == r.h && r.y >= 0 && r.y + r.h <= skin_caption_bar_h())
	}
}

// The New row spans what the boxes under it do: New, the clock and the filter, 4 pt apart, the last
// one ending at the boxes' edge with its icon still over the chevrons.
@(test)
test_cobalt_new_row_ends_with_the_boxes :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_app.skin
	defer {g_app.skin = saved; themes_bump()}
	row := Rect{15, 111.5, 220, 28}
	usual := Rect{row.x + row.w - SBG_SLOT_DOT_INSET - SBG_SCOPE_BTN * 0.5, 113.5, SBG_SCOPE_BTN, SBG_SCOPE_BTN}
	g_app.skin = .Default
	themes_bump()
	testing.expect_value(t, skin_sidebar_filter_rect(usual), usual)

	g_app.skin = .Cobalt_01
	themes_bump()
	th := theme_dark()
	skin_apply_theme(&th, .Cobalt_01)
	box := skin_sidebar_control_rect(row, &th)
	filter := skin_sidebar_filter_rect(usual)
	testing.expect_value(t, filter.x + filter.w, box.x + box.w)
	testing.expect_value(t, filter.x + filter.w * 0.5, usual.x + usual.w * 0.5)
	clock := sched_button_rect_for(filter, true)
	testing.expect_value(t, clock.x + clock.w + 4, filter.x)
	for next in ([]Rect{filter, clock}) {
		new_btn := skin_sidebar_control_rect(Rect{row.x, usual.y, next.x - row.x - 4, usual.h}, &th, last = false)
		testing.expect_value(t, new_btn.x, box.x)
		testing.expect(t, next.x - (new_btn.x + new_btn.w) >= 4 && next.x - (new_btn.x + new_btn.w) <= 5)
		testing.expect_value(t, new_btn.y, next.y)
	}
}

// A card over the footer stands clear of it, as wide as the boxes; other skins keep it on the footer.
@(test)
test_cobalt_footer_card_is_a_box :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := g_app.skin
	defer {g_app.skin = saved; themes_bump()}
	at := Rect{16, 600, 236, 60}
	g_app.skin = .Default
	themes_bump()
	testing.expect_value(t, skin_sidebar_note_rect(at), at)
	testing.expect_value(t, skin_sidebar_note_gap(), f32(0))

	g_app.skin = .Cobalt_01
	themes_bump()
	th := theme_dark()
	skin_apply_theme(&th, .Cobalt_01)
	card, box := skin_sidebar_note_rect(at), skin_sidebar_control_rect(at, &th)
	testing.expect(t, card.x == box.x && card.w == box.w)
	testing.expect_value(t, card.y + card.h + skin_sidebar_note_gap(), at.y + at.h)
	testing.expect(t, skin_sidebar_note_gap() >= 10)

	// The page's name in a search window's field is inside the field's edge, level with the words.
	words := skin_palette_input_rect(Rect{0, 0, 480, 300})
	testing.expect_value(t, words.y + words.h * 0.5, f32(12 + 26 * 0.5)) // the field: main.odin, ID_CMD_MENU
}

@(test)
test_skin_parse_name :: proc(t: ^testing.T) {
	id, ok := skin_parse_name("pinstripe-02")
	testing.expect(t, ok && id == .Mac_OS_X_Aqua)
	id2, ok2 := skin_parse_name("aqua")
	testing.expect(t, ok2 && id2 == .Mac_OS_X_Aqua)
	id3, ok3 := skin_parse_name("classic-95")
	testing.expect(t, ok3 && id3 == .Classic_95)
	id3b, ok3b := skin_parse_name("windows-95-classic")
	testing.expect(t, ok3b && id3b == .Classic_95)
	id4, ok4 := skin_parse_name("default")
	testing.expect(t, ok4 && id4 == .Default)
	id5, ok5 := skin_parse_name("glass-09")
	testing.expect(t, ok5 && id5 == .Windows_7_Aero)
	id6, ok6 := skin_parse_name("win7")
	testing.expect(t, ok6 && id6 == .Windows_7_Aero)
	id7, ok7 := skin_parse_name("linen-06")
	testing.expect(t, ok7 && id7 == .Linen_06)
	id8, ok8 := skin_parse_name("blades-05")
	testing.expect(t, ok8 && id8 == .Blades_05)
	for name in ([]string{"cobalt-01", "cobalt", "xp", "luna"}) {
		got, known := skin_parse_name(name)
		testing.expectf(t, known && got == .Cobalt_01, "%s", name)
	}
	_, ok9 := skin_parse_name("nonexistent-skin")
	testing.expect(t, !ok9)
}

@(test)
test_skin_prefs_json_roundtrip_and_compat :: proc(t: ^testing.T) {
	// 1. The default skin is written too: a save leaves a missing key as it was (prefs_back_tests.odin).
	def := store_prefs_default()
	defer store_prefs_destroy(&def)
	sb0 := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb0, &def)
	s0 := strings.to_string(sb0)
	testing.expect(t, strings.contains(s0, `"skin"`), "the default skin is saved too, or the last one comes back")

	// 2. Mac OS X Aqua round-trips through store_prefs_from_json.
	aqua := store_prefs_default()
	defer store_prefs_destroy(&aqua)
	aqua.skin = .Mac_OS_X_Aqua
	sb1 := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb1, &aqua)
	s1 := strings.to_string(sb1)
	testing.expect(t, strings.contains(s1, `"skin":1`), "non-default skin must serialize")

	val, err := json.parse(transmute([]u8)s1, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	parsed := store_prefs_default()
	defer store_prefs_destroy(&parsed)
	store_prefs_from_json(val.(json.Object), &parsed)
	testing.expect_value(t, parsed.skin, Skin_Id.Mac_OS_X_Aqua)

	// 3. Windows 7 Aero round-trips cleanly through store_prefs_from_json.
	aero := store_prefs_default()
	defer store_prefs_destroy(&aero)
	aero.skin = .Windows_7_Aero
	sb2 := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb2, &aero)
	s2 := strings.to_string(sb2)
	testing.expect(t, strings.contains(s2, `"skin":2`), "Windows 7 Aero skin must serialize")
	val2, err2 := json.parse(transmute([]u8)s2, allocator = context.temp_allocator)
	testing.expect(t, err2 == .None)
	parsed2 := store_prefs_default()
	defer store_prefs_destroy(&parsed2)
	store_prefs_from_json(val2.(json.Object), &parsed2)
	testing.expect_value(t, parsed2.skin, Skin_Id.Windows_7_Aero)

	// 4. Legacy prefs JSON without "skin" defaults cleanly to .Default.
	leg_s := `{"onboarding_completed":true,"theme_preset":0}`
	val_leg, err_leg := json.parse(transmute([]u8)leg_s, allocator = context.temp_allocator)
	testing.expect(t, err_leg == .None)
	legacy := store_prefs_default()
	defer store_prefs_destroy(&legacy)
	store_prefs_from_json(val_leg.(json.Object), &legacy)
	testing.expect_value(t, legacy.skin, Skin_Id.Default)
}

@(test)
test_skin_settings_appearance_select :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_skin := g_app.skin
	defer {
		g_app.skin = saved_skin
		themes_bump()
	}

	g_app.skin = .Default
	g_app.skin_plugin_slot = 0
	g_app.skin_plugin_len = 0
	opts: [SETTINGS_SELECT_MAX]string
	n, cur := settings_select_options(.Skin, .EN, &opts)
	testing.expect(t, n >= 7, "must list all 7 built-in skins")
	testing.expect_value(t, cur, 0)
	testing.expect_value(t, opts[0], "Default")
	testing.expect_value(t, opts[1], "Pinstripe 02")
	testing.expect_value(t, opts[2], "Classic 95")
	testing.expect_value(t, opts[3], "Cobalt 01")
	testing.expect_value(t, opts[4], "Glass 09")
	testing.expect_value(t, opts[5], "Linen 06")
	testing.expect_value(t, opts[6], "Blades 05")

	apply_settings_select(&g_app, .Skin, 1) // Pinstripe 02
	testing.expect_value(t, g_app.skin, Skin_Id.Mac_OS_X_Aqua)
	th := theme_current(&g_app)
	testing.expect_value(t, th.skin, Skin_Id.Mac_OS_X_Aqua)
	testing.expect(t, skin_is_opaque(&th))

	apply_settings_select(&g_app, .Skin, 2) // Classic 95
	testing.expect_value(t, g_app.skin, Skin_Id.Classic_95)
	th_c95 := theme_current(&g_app)
	testing.expect_value(t, th_c95.skin, Skin_Id.Classic_95)
	testing.expect(t, skin_is_opaque(&th_c95))

	// Switching live to Glass 09 keeps real translucent glass alive.
	apply_settings_select(&g_app, .Skin, 4) // Glass 09
	testing.expect_value(t, g_app.skin, Skin_Id.Windows_7_Aero)
	th_aero := theme_current(&g_app)
	testing.expect_value(t, th_aero.skin, Skin_Id.Windows_7_Aero)
	testing.expect(t, !skin_is_opaque(&th_aero))

	apply_settings_select(&g_app, .Skin, 5) // Linen 06
	testing.expect_value(t, g_app.skin, Skin_Id.Linen_06)
	th_l06 := theme_current(&g_app)
	testing.expect_value(t, th_l06.skin, Skin_Id.Linen_06)
	testing.expect(t, skin_is_opaque(&th_l06))

	apply_settings_select(&g_app, .Skin, 6) // Blades 05
	testing.expect_value(t, g_app.skin, Skin_Id.Blades_05)
	th_b05 := theme_current(&g_app)
	testing.expect_value(t, th_b05.skin, Skin_Id.Blades_05)
	testing.expect(t, skin_is_opaque(&th_b05))

	apply_settings_select(&g_app, .Skin, 3) // Cobalt 01
	testing.expect_value(t, g_app.skin, Skin_Id.Cobalt_01)
	th_c01 := theme_current(&g_app)
	testing.expect_value(t, th_c01.skin, Skin_Id.Cobalt_01)

	// Switching back to Default must always stick and restore Default theme/skin.
	apply_settings_select(&g_app, .Skin, 0)
	testing.expect_value(t, g_app.skin, Skin_Id.Default)
	th_back := theme_current(&g_app)
	testing.expect_value(t, th_back.skin, Skin_Id.Default)
	testing.expect(t, !skin_is_opaque(&th_back))

	app := new(App_State)
	defer free(app)
	app.settings_tab = .Appearance
	app.skin = .Default
	sg_def := compute_settings_geom(app, 1280, 800)
	found_skin, found_theme, found_palette, found_tint := false, false, false, false
	for i in 0 ..< sg_def.row_count {
		#partial switch sg_def.row_kinds[i] {
		case .Skin:         found_skin = true
		case .Theme:        found_theme = true
		case .Palette:      found_palette = true
		case .Surface_Tint: found_tint = true
		}
	}
	testing.expect(t, found_skin && found_theme && found_palette && found_tint, "Default skin must show Skin + Mode/Palette/Tint")

	// When a full-palette OS skin (owns_palette = true) is active, Mode/Palette/Tint hide cleanly.
	app.skin = .Mac_OS_X_Aqua
	sg_aqua := compute_settings_geom(app, 1280, 800)
	a_skin, a_theme, a_palette, a_tint := false, false, false, false
	for i in 0 ..< sg_aqua.row_count {
		#partial switch sg_aqua.row_kinds[i] {
		case .Skin:         a_skin = true
		case .Theme:        a_theme = true
		case .Palette:      a_palette = true
		case .Surface_Tint: a_tint = true
		}
	}
	testing.expect(t, a_skin && !a_theme && !a_palette && !a_tint, "owns_palette skin must hide conflicting Mode/Palette/Tint controls")

	app.skin = .Windows_7_Aero
	sg_win7 := compute_settings_geom(app, 1280, 800)
	w_skin, w_theme, w_palette, w_tint := false, false, false, false
	for i in 0 ..< sg_win7.row_count {
		#partial switch sg_win7.row_kinds[i] {
		case .Skin:         w_skin = true
		case .Theme:        w_theme = true
		case .Palette:      w_palette = true
		case .Surface_Tint: w_tint = true
		}
	}
	testing.expect(t, w_skin && !w_theme && !w_palette && !w_tint, "Windows 7 Aero owns_palette hides Mode/Palette/Tint")
}

// Headless high-resolution visual verification harness (opt-in via DIRI_SKIN_PNG=<dir>).
// Renders before (Default Light), Aqua Chat (with Barber-Pole working bar, code block, scrollbar,
// recessed focus composer, pulsing Aqua gel Send button, Lucida Grande), and Aqua Settings dialog.
@(test)
test_skin_aqua_visual_captures :: proc(t: ^testing.T) {
	png_dir, has_dir := os.lookup_env("DIRI_SKIN_PNG", context.allocator)
	defer if has_dir do delete(png_dir)
	if !has_dir || len(png_dir) == 0 do return
	when ODIN_OS != .Darwin do return

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	_ = os.make_directory_all(png_dir)
	saved_app := new(App_State)
	defer free(saved_app)
	saved_app^ = g_app
	defer {
		diri_os_set_ui_font("")
		store_state_destroy(&g_app.client.state)
		g_app = saved_app^
		themes_bump()
	}

	// DIRI_SKIN=<name> draws the same screens in another skin, DIRI_SKIN_1X=1 a pixel to the point.
	skin, other := skin_from_env()
	if !other do skin = .Mac_OS_X_Aqua
	one_x := os.get_env("DIRI_SKIN_1X", context.temp_allocator) == "1"
	testing.expect(t, diri_os_headless_init(one_x ? 1.0 : 2.0, 1.0), "headless Metal init")
	g_app.onboarding_completed = true
	g_app.onboarding.active = false
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1.0)
	g_app.send_btn_scale = spring_init(1.0)
	g_app.overlay_scale = spring_init(1.0)
	g_app.sidebar_width = 248.0
	g_app.dark_mode = false
	g_app.theme_preset = .Neutral
	g_app.elapsed_sec = 4.2

	// Set up realistic git branch metadata for the Aqua toolbar pill
	g_app.ws_inspect.is_git_repo = true
	copy(g_app.ws_inspect.branch_buf[:], "feat/os-skins-aqua")
	g_app.ws_inspect.branch_len = len("feat/os-skins-aqua")
	g_app.ws_inspect.additions = 412
	g_app.ws_inspect.deletions = 28

	now := diri_now_unix()
	// Live store state with rich conversation + running agent (triggers Aqua Barber-Pole + Scrollbar!)
	st := &g_app.client.state
	store_state_destroy(st)
	st^ = {}
	st.prefs = store_prefs_default()
	st.prefs.onboarding_completed = true
	append(&st.groups, Store_Group{name = strings.clone("diri-odin"), path = strings.clone("/tmp/diri-odin")})
	append(&st.groups, Store_Group{name = strings.clone("quartz-compositor"), path = strings.clone("/tmp/quartz-compositor")})

	th_live := Store_Thread{
		id            = strings.clone("t-aqua-main"),
		group_idx     = 0,
		title         = strings.clone("Mac OS X Aqua Skin & Metal Shaders"),
		cwd           = strings.clone("/tmp/diri-odin"),
		model_id      = strings.clone("claude-opus-4-6"),
		last_provider = .Claude,
		running       = true,
		updated_at    = now - 8,
	}
	append(&th_live.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Architect a clean extensible OS Skin system in diri-odin and build a 1-to-1 authentic Mac OS X 10.2 Jaguar Aqua skin with pinstripes, gel pill buttons, barber-pole progress bar, inset focus halo, and Lucida Grande typography."),
	})
	append(&th_live.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("I implemented a declarative `Skin_Spec` architecture in `src/skin.odin` backed by four procedural Metal/GLES/HLSL shader materials (Kinds 33–36), so adding **Windows XP Luna**, **Macintosh System 1**, or **NeXTSTEP** later is a clean data addition with zero scattered conditionals.\n\n### Authentic 2001 Jaguar Optical Primitives\n- **Pinstripes (Kind 33):** Screen-aligned 4pt harmonic wave between `#FDFDFD` and `#EAEAEA` across titlebar, sidebar, composer tray, and Settings.\n- **Aqua Gel Capsules (Kind 34):** Cobalt side meniscus, sharp inset white top specular reflection cap, mid-gel refractive waist, and `#B8EEFF` luminous bottom internal caustic glow.\n- **Barber-Pole Progress Tube (Kind 35):** Recessed cylindrical glass capsule with animated 45° diagonal blue-and-white stripes.\n\n```odin\nskin_draw_button :: proc(dl: ^Draw_List, r: Rect, rad: f32, th: ^Theme, kind: Skin_Button_Kind) -> bool {\n    sp := theme_skin(th)\n    if sp.button_style == .Flat do return false\n    draw_shadow(dl, r, rad, 2.5, 1.0, Color{0, 0, 0, kind == .Primary ? 0.24 : 0.14})\n    draw_push(dl, Quad{x = r.x, y = r.y, w = r.w, h = r.h, corner_radius = rad, kind = QUAD_SKIN_GEL})\n    return true\n}\n```\n\nThe reading canvas stays pure crisp `#FFFFFF` with Lucida Grande chrome and high-contrast syntax coloring."),
	})
	append(&th_live.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Verify the gel button specular cap, recessed search pill, Aqua scrollbar thumb, and barber-pole indicator against the real 10.2 Jaguar captures."),
	})
	append(&st.threads, th_live)
	append(&st.threads, Store_Thread{id = strings.clone("t-aqua-fonts"), group_idx = 0, title = strings.clone("CoreText Lucida Grande metrics"), cwd = strings.clone("/tmp/diri-odin"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 600})
	append(&st.threads, Store_Thread{id = strings.clone("t-aqua-scroll"), group_idx = 0, title = strings.clone("Glossy Aqua scrollbar capsule"), cwd = strings.clone("/tmp/diri-odin"), model_id = strings.clone("claude-opus-4-6"), last_provider = .Claude, updated_at = now - 2400})
	append(&st.threads, Store_Thread{id = strings.clone("t-quartz-pin"), group_idx = 1, title = strings.clone("Pinstripe subpixel alignment"), cwd = strings.clone("/tmp/quartz-compositor"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 5400})
	append(&st.threads, Store_Thread{id = strings.clone("t-quartz-barber"), group_idx = 1, title = strings.clone("Barber-pole tube shader"), cwd = strings.clone("/tmp/quartz-compositor"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 10800})
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-aqua-main" do select_agent(&g_app, ai)

	// Focus composer with realistic draft text so the Aqua blue focus halo + pulsing blue Send orb both show!
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, "Now add Windows XP Luna on top of Skin_Spec", true)

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	W, H :: f32(1280.0), f32(820.0)

	render_to :: proc(t: ^testing.T, dir, name: string, quads: [^]Quad, qcap: i32, mx, my: f32) {
		ev := Event{kind = .Mouse_Move, x = mx, y = my}
		qn: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		for _ in 0 ..< 24 {
			diri_os_headless_frame_tick()
			_ = app_frame(&ev, 1, W, H, 1.0 / 60.0, quads, qcap, &qn, &bg, &dark, &ime)
		}
		b := bg
		if g_app.skin == .Windows_7_Aero {
			// Headless compositor preview: simulate NSVisualEffectMaterialSidebar light frosted backdrop blended under our 16% Aero sky tint.
			vev := Color{0.84, 0.88, 0.92, 1.0}
			a := bg[3]
			b = Color{bg[0] * a + vev[0] * (1.0 - a), bg[1] * a + vev[1] * (1.0 - a), bg[2] * a + vev[2] * (1.0 - a), 1.0}
		} else {
			b[3] = 1.0
		}
		path := fmt.aprintf("%s/%s", dir, name)
		defer delete(path)
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		testing.expect(t, diri_os_headless_render_png(cpath, qn, W, H, &b[0]), path)
	}

	// 1. Before: Modern Default Light theme
	g_app.skin = .Default
	diri_os_set_ui_font("")
	themes_bump()
	render_to(t, png_dir, "before_default_chat.png", quads, qcap, 120, 248)

	// 2. After: Mac OS X Aqua active working chat (with sidebar row hover at y=248!)
	g_app.skin = skin
	if skin == .Blades_05 do skin_ensure_blades_fonts()
	diri_os_set_ui_font(strings.clone_to_cstring(skin_font_families(skin_spec(skin)), context.temp_allocator))
	themes_bump()
	render_to(t, png_dir, "aqua_chat_working.png", quads, qcap, 120, 248)

	// 2b. Mac OS X Aqua with "Waiting for 2 sessions · 3m" docked above the composer (must not be clipped by pinstripe tray!)
	if g_app.agent_count >= 3 {
		saved_r1, saved_r2 := st.threads[1].running, st.threads[2].running
		saved_p1, saved_p2 := st.threads[1].parent_id, st.threads[2].parent_id
		saved_u1, saved_u2 := st.threads[1].updated_at, st.threads[2].updated_at
		st.threads[1].running, st.threads[2].running = true, true
		st.threads[1].parent_id, st.threads[2].parent_id = "t-aqua-main", "t-aqua-main"
		st.threads[1].updated_at, st.threads[2].updated_at = now - 185, now - 120
		sync_app_from_daemon(&g_app)
		render_to(t, png_dir, "aqua_waiting_line.png", quads, qcap, 120, 248)
		st.threads[1].running, st.threads[2].running = saved_r1, saved_r2
		st.threads[1].parent_id, st.threads[2].parent_id = saved_p1, saved_p2
		st.threads[1].updated_at, st.threads[2].updated_at = saved_u1, saved_u2
		sync_app_from_daemon(&g_app)
	}

	// 3. Mac OS X Aqua Settings › Appearance dialog + open Skin dropdown (Images 5 & 6)
	g_app.settings_tab = .Appearance
	set_g := compute_settings_geom(&g_app, W, H)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal, bounds = set_g.dlg_r})
	render_to(t, png_dir, "aqua_settings_appearance.png", quads, qcap, 500, 300)
	g_app.settings_select = .Skin
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown, trigger_bounds = set_g.row_sel_r[0], roving_count = i32(len(Skin_Id)), roving_index = 0})
	render_to(t, png_dir, "aqua_settings_dropdown.png", quads, qcap, 500, 300)
	_, _ = behavior_dismiss_top(&g_app.beh)
	_, _ = behavior_dismiss_top(&g_app.beh)

	// 4. Mac OS X Aqua Feature Tip + Voice Dictation Bar (Images 1 & 8)
	saved_ft := g_ftips
	saved_cv := g_cvoice
	g_ftips = {}
	feature_tips_show(&g_ftips, .Sidebar_Swipe, now, false)
	g_ftips.vis = spring_init(1.0)
	g_ftips.anim_playing = false
	g_ftips.anim_phase = ft_rest_phase(.Sidebar_Swipe)
	g_cvoice.sim = true
	g_cvoice.swap = 1.0
	dict_begin(&g_cvoice.dict, field_str(&g_app.composer_field))
	dict_on_listening(&g_cvoice.dict, g_app.elapsed_sec - 3.2)
	for wi in 0 ..< DICT_WAVE_BARS do g_cvoice.dict.wave[wi] = 0.25 + 0.55 * f32((wi * 7) % 11) / 10.0
	g_cvoice.rim.phase = .Live
	g_cvoice.rim.show = 1.0
	render_to(t, png_dir, "aqua_tip_and_voice.png", quads, qcap, 600, 420)
	g_cvoice = saved_cv
	g_ftips = saved_ft

	// 5. Mac OS X Aqua Split Panes + Sidebar Split Group + Divider Hover (Image 7)
	if g_app.agent_count >= 2 {
		_ = split_put(&g_app, 1, 0, .Right)
		render_to(t, png_dir, "aqua_split_panes.png", quads, qcap, 764, 410)
		// Dissolve split cleanly before home/notes captures
		split_pane_close(&g_app, 0, 1)
	}

	// 6. Mac OS X Aqua Home Launchpad + Project Picker Popover (Image 3)
	g_app.active_agent = -1
	app_set_active_thread_id(&g_app, "")
	field_clear(&g_app.composer_field)
	render_to(t, png_dir, "aqua_home_launchpad.png", quads, qcap, 600, 420)
	pp_open(&g_app, Rect{580, 180, 110, 26}, W, H)
	render_to(t, png_dir, "aqua_project_picker.png", quads, qcap, 600, 420)
	_, _ = behavior_dismiss_top(&g_app.beh)

	// 7. Mac OS X Aqua Notes Slash Menu (Image 4)
	ni := create_note_session(&g_app, 0)
	if ni >= 0 {
		select_agent(&g_app, ni)
		if ed := app_note_for_agent(&g_app, ni); ed != nil {
			ed.slash.open = true
			ed.slash.anchor_x = 340
			ed.slash.anchor_y = 220
			ed.slash.selected = 0
			ed.slash.filtered_count = len(NOTE_SLASH_ITEMS)
			for si in 0 ..< len(NOTE_SLASH_ITEMS) do ed.slash.filtered[si] = si
		}
		render_to(t, png_dir, "aqua_notes_slash.png", quads, qcap, 500, 300)
	}
}

// Headless high-resolution visual verification harness for Windows 7 Aero (opt-in via DIRI_SKIN_PNG=<dir>).
// Captures Before (Default), Win7 Aero Chat (working green progress sweep, scrollbar, DWM Aero glass titlebar,
// joined Aero caption buttons, icy-blue Explorer selection + hover, pulsing Send button, recessed search/input),
// Win7 Aero Caption Hover (Windows-layout right-aligned caption hover), Win7 Settings + Skin dropdown,
// Win7 Split Panes, and Win7 Home Launchpad + Project Picker.
@(test)
test_skin_win7_aero_visual_captures :: proc(t: ^testing.T) {
	png_dir, has_dir := os.lookup_env("DIRI_SKIN_PNG", context.allocator)
	defer if has_dir do delete(png_dir)
	if !has_dir || len(png_dir) == 0 do return
	when ODIN_OS != .Darwin do return

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	_ = os.make_directory_all(png_dir)
	saved_app := new(App_State)
	defer free(saved_app)
	saved_app^ = g_app
	saved_chrome := g_chrome
	defer {
		diri_os_set_ui_font("")
		store_state_destroy(&g_app.client.state)
		g_app = saved_app^
		g_chrome = saved_chrome
		themes_bump()
	}

	testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless Metal init")
	g_app.onboarding_completed = true
	g_app.onboarding.active = false
	g_app.sidebar_open = true
	g_app.sidebar_open_sp = spring_init(1.0)
	g_app.send_btn_scale = spring_init(1.0)
	g_app.overlay_scale = spring_init(1.0)
	g_app.sidebar_width = 248.0
	g_app.dark_mode = false
	g_app.theme_preset = .Neutral
	g_app.elapsed_sec = 3.65 // positions glowing green marquee mid-trough in the Aero progress bar!

	g_app.ws_inspect.is_git_repo = true
	copy(g_app.ws_inspect.branch_buf[:], "feat/os-skins-win7-aero")
	g_app.ws_inspect.branch_len = len("feat/os-skins-win7-aero")
	g_app.ws_inspect.additions = 640
	g_app.ws_inspect.deletions = 42

	now := diri_now_unix()
	st := &g_app.client.state
	store_state_destroy(st)
	st^ = {}
	st.prefs = store_prefs_default()
	st.prefs.onboarding_completed = true
	append(&st.groups, Store_Group{name = strings.clone("diri-odin"), path = strings.clone("/tmp/diri-odin")})
	append(&st.groups, Store_Group{name = strings.clone("dwm-compositor"), path = strings.clone("/tmp/dwm-compositor")})

	th_live := Store_Thread{
		id            = strings.clone("t-win7-main"),
		group_idx     = 0,
		title         = strings.clone("Windows 7 Aero Glass & DWM Shaders"),
		cwd           = strings.clone("/tmp/diri-odin"),
		model_id      = strings.clone("claude-opus-4-6"),
		last_provider = .Claude,
		running       = true,
		updated_at    = now - 12,
	}
	append(&th_live.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Build an authentic Windows 7 Aero skin on top of Skin_Spec with DWM frosted glass titlebars, joined Aero caption buttons, split-horizon glossy push buttons, icy-blue Explorer list selection with dark ink, emerald green progress sweep, and recessed inputs."),
	})
	append(&th_live.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Added `.Windows_7_Aero` cleanly inside `src/skin.odin` with full shader parity in both `src/shader.metal` and `src/plat/quad.shader`.\n\n### Authentic Windows 7 Aero Materials\n- **DWM Glass Titlebar:** Frosted sky-blue glass (`#B9D1EA` / `#D6E5F5`) with continuous 54° diagonal white glass reflection streaks and soft white title halo.\n- **Joined Caption Capsule:** Minimize (`_`), Maximize (`□`), and glossy Ruby-Red Close (`×`) with cyan hover glow and radiant ruby hover bloom.\n- **Split-Horizon Push Buttons:** Crisp 2-half gloss (`#F2F2F2 -> #EBEBEB` / `#DDDDDD -> #CFCFCF`, `#707070` border) shifting icy cyan on hover and pulsing cyan-blue on the primary Send action.\n- **Explorer Selection & Progress:** Translucent icy-blue pill (`#DCEBFC -> #C1DBFC`, `#7DA2CE` border) with `#000000` ink, paired with the emerald-green (`#06B025` / `#28D444`) sweeping progress bar.\n\n```odin\nSKIN_SPECS[.Windows_7_Aero] = {\n    chrome_material = .Aero_Glass,\n    button_style    = .Aero_Split,\n    progress_style  = .Aero_Green_Sweep,\n    selection_style = .Aero_Glass_Row,\n    selection_fg    = rgba_hex(0x000000),\n}\n```\n\nThe chat and code reading canvas remains pure `#FFFFFF` so prose and diffs stay razor-sharp."),
	})
	append(&th_live.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Compare every capture side-by-side against genuine 2009 Windows 7 Explorer and DWM Aero screenshots."),
	})
	append(&st.threads, th_live)
	append(&st.threads, Store_Thread{id = strings.clone("t-win7-dwm"), group_idx = 0, title = strings.clone("DWM glass reflection streaks"), cwd = strings.clone("/tmp/diri-odin"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 420})
	append(&st.threads, Store_Thread{id = strings.clone("t-win7-scroll"), group_idx = 0, title = strings.clone("Aero scrollbar grip & cyan hover"), cwd = strings.clone("/tmp/diri-odin"), model_id = strings.clone("claude-opus-4-6"), last_provider = .Claude, updated_at = now - 1900})
	append(&st.threads, Store_Thread{id = strings.clone("t-win7-btns"), group_idx = 1, title = strings.clone("Split-horizon button pulse glow"), cwd = strings.clone("/tmp/dwm-compositor"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 4800})
	append(&st.threads, Store_Thread{id = strings.clone("t-win7-prog"), group_idx = 1, title = strings.clone("Emerald progress sheen sweep"), cwd = strings.clone("/tmp/dwm-compositor"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 9600})
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-win7-dwm" do select_agent(&g_app, ai)
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-win7-main" do select_agent(&g_app, ai)

	g_app.beh.focused_id = ID_COMPOSER_INPUT
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, "Verify Aero caption hover glow and green progress sheen", true)

	qcap: i32
	quads := diri_os_headless_quad_buf(&qcap)
	W, H :: f32(1280.0), f32(820.0)

	render_to :: proc(t: ^testing.T, dir, name: string, quads: [^]Quad, qcap: i32, mx, my: f32) {
		ev := Event{kind = .Mouse_Move, x = mx, y = my}
		qn: i32
		bg: [4]f32
		dark: bool
		ime: [4]f32
		for _ in 0 ..< 24 {
			diri_os_headless_frame_tick()
			_ = app_frame(&ev, 1, W, H, 1.0 / 60.0, quads, qcap, &qn, &bg, &dark, &ime)
		}
		b := bg
		if g_app.skin == .Windows_7_Aero {
			// Headless compositor preview: simulate NSVisualEffectMaterialSidebar light frosted backdrop blended under our 16% Aero sky tint.
			vev := Color{0.84, 0.88, 0.92, 1.0}
			a := bg[3]
			b = Color{bg[0] * a + vev[0] * (1.0 - a), bg[1] * a + vev[1] * (1.0 - a), bg[2] * a + vev[2] * (1.0 - a), 1.0}
		} else {
			b[3] = 1.0
		}
		path := fmt.aprintf("%s/%s", dir, name)
		defer delete(path)
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		testing.expect(t, diri_os_headless_render_png(cpath, qn, W, H, &b[0]), path)
	}

	// 1. Before: Modern Default Light theme
	g_app.skin = .Default
	diri_os_set_ui_font("")
	themes_bump()
	render_to(t, png_dir, "win7_before_default.png", quads, qcap, 120, 248)

	// 2. Win7 Aero Active Chat on macOS layout (with sidebar row hover at y=248 + pulsing Send + green progress sweep + Aero scrollbar!)
	g_app.skin = .Windows_7_Aero
	diri_os_set_ui_font("Segoe UI")
	themes_bump()
	render_to(t, png_dir, "win7_chat_working.png", quads, qcap, 120, 248)

	// 2b. Chat message hover check (proves translucent hover pill never obscures message text)
	render_to(t, png_dir, "win7_chat_hover.png", quads, qcap, 560, 210)
	render_to(t, png_dir, "win7_chat_hover.png", quads, qcap, 560, 210)

	// 3. Win7 Aero Windows-native right-anchored joined caption buttons with Close Ruby-Red hover glow!
	g_chrome = chrome_default(.Windows)
	g_chrome.hover = .Close
	render_to(t, png_dir, "win7_windows_caption_close_hover.png", quads, qcap, 1250, 10)
	g_chrome.hover = .Maximize
	render_to(t, png_dir, "win7_windows_caption_max_hover.png", quads, qcap, 1210, 10)
	g_chrome = saved_chrome

	// 4. Win7 Aero Settings › Appearance dialog + open Skin dropdown + General tab
	g_app.settings_tab = .Appearance
	set_g := compute_settings_geom(&g_app, W, H)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal, bounds = set_g.dlg_r})
	render_to(t, png_dir, "win7_settings_appearance.png", quads, qcap, 500, 300)
	g_app.settings_tab = .General
	render_to(t, png_dir, "win7_settings_general.png", quads, qcap, 500, 300)
	g_app.settings_tab = .Appearance
	g_app.settings_select = .Skin
	g_app.settings_select_r = set_g.row_sel_r[0]
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown, trigger_bounds = set_g.row_sel_r[0], roving_count = i32(len(Skin_Id)), roving_index = 2})
	render_to(t, png_dir, "win7_settings_dropdown.png", quads, qcap, 500, 300)
	_, _ = behavior_dismiss_top(&g_app.beh)
	_, _ = behavior_dismiss_top(&g_app.beh)

	// 4b. Win7 Aero Command Palette (⌘K) + compact 0-results Folders palette (⌘P)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, roving_index = 0})
	g_app.beh.focused_id = ID_CMD_INPUT
	render_to(t, png_dir, "win7_cmd_palette.png", quads, qcap, 500, 300)
	_ = field_append_text(&g_app.cmd_field, "zzzznomatch", true)
	render_to(t, png_dir, "win7_cmd_empty.png", quads, qcap, 500, 300)
	field_clear(&g_app.cmd_field)
	_, _ = behavior_dismiss_top(&g_app.beh)
	g_app.beh.focused_id = ID_COMPOSER_INPUT

	// 4c. Win7 Aero What's New dialog
	saved_wn := g_wn
	g_wn.open = true
	g_wn.tried = true
	g_wn.busy = false
	g_wn.failed = false
	g_wn.reduce = true
	g_wn.scale = spring_init(1.0)
	wn_rel := [1]Wn_Release{{version = "2.1.0", date = "2026-12-27", body = "### Windows 7 Aero & Extensible OS Skins\n- Real behind-window Aero Glass over `NSVisualEffectView`.\n- Explorer circular glass Back/Forward orbs, scrollbar arrow caps, and 7.css controls.\n- Full macOS Metal, Linux GLES 3, and Windows D3D11 shader parity."}}
	g_wn.releases = wn_rel[:]
	defer g_wn.releases = saved_wn.releases
	render_to(t, png_dir, "win7_whats_new.png", quads, qcap, 500, 300)
	delete(g_wn.tops)
	delete(g_wn.heights)
	g_wn = saved_wn

	// 4d. Win7 Aero Task Dialog (Close Confirm: white body, #003399 instruction, recessed #F0F0F0 footer)
	saved_sbc := g_app.sbc
	g_app.sbc.ids_n = 1
	g_app.sbc.run_n = 1
	g_app.sbc.run_len = copy(g_app.sbc.run_buf[:], "Claude Code")
	if g_app.agent_count > 0 {
		id_s := agent_id(&g_app.agents[0])
		g_app.sbc.ids[0].n = copy(g_app.sbc.ids[0].buf[:], id_s)
	}
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CLOSE_CONFIRM, kind = .Modal, initial_focus_id = ID_CLOSE_CONFIRM})
	render_to(t, png_dir, "win7_close_confirm.png", quads, qcap, 500, 300)
	_, _ = behavior_dismiss_top(&g_app.beh)
	g_app.sbc = saved_sbc

	// 5. Win7 Aero Split Panes + Divider Hover
	if g_app.agent_count >= 2 {
		_ = split_put(&g_app, 1, 0, .Right)
		render_to(t, png_dir, "win7_split_panes.png", quads, qcap, 764, 410)
		split_pane_close(&g_app, 0, 1)
	}

	// 6. Win7 Aero Home Launchpad + Project Picker Popover
	g_app.active_agent = -1
	app_set_active_thread_id(&g_app, "")
	field_clear(&g_app.composer_field)
	render_to(t, png_dir, "win7_home_launchpad.png", quads, qcap, 600, 420)
	pp_open(&g_app, Rect{580, 180, 110, 26}, W, H)
	render_to(t, png_dir, "win7_project_picker.png", quads, qcap, 600, 420)
	_, _ = behavior_dismiss_top(&g_app.beh)
}

// Switching OS skins swaps the UI font (e.g. SF Pro -> Lucida Grande). The background width/run
// warmer's thread-local CTFontRef cache, g_run_cache, g_width_cache, and g_ahead queue must all
// reset so SF Pro CGGlyph IDs are never rasterized through Lucida Grande (which produces garbled
// Arabic/diacritic glyphs).
@(test)
test_skin_ui_font_switch_preserves_shaped_glyphs :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		if !diri_os_headless_init(2.0, 1.0) do return
		defer diri_os_set_ui_font("")

		// 1. Warm words under Default (SF Pro) so width_warm caches SF Pro CTFontRef in thread-local storage.
		diri_os_set_ui_font("")
		words := [?]string{"rebased", "finishing", "benchmarks", "https://github.com/cristicretu/diri/pull/1748"}
		for w in words {
			_ = diri_os_width_warm(raw_data(w), i32(len(w)), 14.0, i32(Font_Style.Regular), true)
		}
		testing.expect(t, diri_os_glyphs_ahead_count() > 0, "glyphs_ahead populated under SF Pro")

		// 2. Switch to Aqua's Lucida Grande: stale SF Pro ahead queue must clear immediately.
		diri_os_set_ui_font("Lucida Grande")
		testing.expect_value(t, diri_os_glyphs_ahead_count(), i32(0))

		// 3. Warm words again under Lucida Grande, then shape via the run_cache fast path.
		warm_n: [len(words)]i32
		warm_w: [len(words)]f32
		warm_g: [len(words)][64]Shaped_Glyph
		for w, wi in words {
			_ = diri_os_width_warm(raw_data(w), i32(len(w)), 14.0, i32(Font_Style.Regular), true)
			warm_n[wi] = diri_os_shape_text(raw_data(w), i32(len(w)), 14.0, i32(Font_Style.Regular), 0, raw_data(warm_g[wi][:]), len(warm_g[wi]), &warm_w[wi])
			testing.expect(t, warm_n[wi] > 0, "shaped glyphs non-empty")
		}

		// 4. Flush caches and shape directly with Lucida Grande (no width_warm), then assert 1:1 parity.
		diri_os_set_ui_font("")
		diri_os_set_ui_font("Lucida Grande")
		for w, wi in words {
			cold_w: f32
			cold_g: [64]Shaped_Glyph
			cold_n := diri_os_shape_text(raw_data(w), i32(len(w)), 14.0, i32(Font_Style.Regular), 0, raw_data(cold_g[:]), len(cold_g), &cold_w)
			testing.expect_value(t, warm_n[wi], cold_n)
			testing.expectf(t, abs(warm_w[wi] - cold_w) < 0.05, "%q width mismatch: warm=%.3f cold=%.3f", w, warm_w[wi], cold_w)
			for gi in 0 ..< min(warm_n[wi], cold_n) {
				a, b := warm_g[wi][gi], cold_g[gi]
				testing.expectf(t,
					abs(a.x - b.x) < 0.05 && abs(a.y - b.y) < 0.05 && abs(a.w - b.w) < 0.05 && abs(a.h - b.h) < 0.05,
					"%q glyph %d mismatch (stale font glyph ID!): warm=(%.2f,%.2f %.2fx%.2f) cold=(%.2f,%.2f %.2fx%.2f)",
					w, gi, a.x, a.y, a.w, a.h, b.x, b.y, b.w, b.h,
				)
			}
		}
	}
}

// The home page's three chips (project, machine, branch) are one kind of button under every skin.
@(test)
test_machine_chip_is_the_skins_button :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	app := new(App_State)
	defer free(app)
	diri_os_headless_init(2.0, 1.0) // its words need a font
	chip, plain: [256]Quad
	r := Rect{100, 40, 92, 24}
	for id in SKIN_BUILTIN_ORDER {
		th := theme_light()
		skin_apply_theme(&th, id)
		th.skin = id
		a, b := Draw_List{quads = raw_data(chip[:]), cap = 256}, Draw_List{quads = raw_data(plain[:]), cap = 256}
		remote_machine_chip_draw(&a, app, r, false, &th)
		if !skin_draw_button(&b, r, r.h * 0.5, &th, .Secondary) do continue
		if !testing.expectf(t, a.count > b.count, "%v: a button with its words on it", id) do continue
		for i in 0 ..< b.count do testing.expectf(t, chip[i] == plain[i], "%v: quad %d is the skin's button's", id, i)
	}
}
