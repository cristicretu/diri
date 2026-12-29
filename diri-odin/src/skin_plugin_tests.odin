package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
TEST_CLASSIC_PLUGIN_MANIFEST :: `{
	"schema_version": 1,
	"id": "retro-bevel-sample",
	"name": "Retro Bevel Sample",
	"version": "1.0.0",
	"description": "Declarative sample skin plugin for audit and lifecycle tests.",
	"icon": "laptop",
	"skin": "skin.json",
	"permissions": []
}`

@(private = "file")
TEST_CLASSIC_PLUGIN_SKIN :: `{
	"schema_version": 1,
	"name": "Retro Bevel Sample",
	"dark": false,
	"owns_palette": true,
	"opaque_window": true,
	"flush_sheet": true,
	"always_scrollbars": true,
	"ui_font": "Tahoma",
	"screensaver": "win95_mystify",
	"materials": {
		"chrome": "classic_bevel",
		"button": "classic_3d_bevel",
		"input": "classic_sunken",
		"scrollbar": "classic_3d_track",
		"progress": "classic_blocks",
		"selection": "classic_solid",
		"traffic": "classic_win95"
	},
	"radii": { "sheet": 0, "dialog": 0, "menu": 0, "popover": 0, "card": 0, "tooltip": 0, "input": 0, "control": 0, "row": 0, "group": 0, "pane": 0 },
	"metrics": { "traffic_orb_diam": 16, "idle_logo_alpha": 1.0, "caption_bar_height": 26 },
	"colors": {
		"chrome_bg": "#C0C0C0", "canvas_bg": "#FFFFFF", "well_bg": "#F4F4F4",
		"surface_card": "#C0C0C0", "surface_menu": "#C0C0C0", "surface_dialog": "#C0C0C0",
		"titlebar_left": "#000080", "titlebar_right": "#000080", "titlebar_fg": "#FFFFFF",
		"bevel_hi": "#FFFFFF", "bevel_hi_inner": "#DFDFDF", "bevel_lo_inner": "#808080", "bevel_lo": "#000000",
		"progress_fill": "#000080", "border": "#808080", "border_strong": "#000000", "divider": "#808080",
		"text": "#000000", "text_secondary": "#1A1A1A", "text_muted": "#4B4B4B",
		"primary_bg": "#000080", "primary_fg": "#FFFFFF",
		"selection_top": "#000080", "selection_bot": "#000080", "selection_fg": "#FFFFFF",
		"tooltip_bg": "#FFFFE1", "tooltip_fg": "#000000"
	}
}`

@(test)
test_skin_plugin_windows95_manifest_and_audit :: proc(t: ^testing.T) {
	files := [?]Plugin_File{
		{"manifest.json", transmute([]u8)string(TEST_CLASSIC_PLUGIN_MANIFEST)},
		{"skin.json", transmute([]u8)string(TEST_CLASSIC_PLUGIN_SKIN)},
	}
	m, ok, merr := plugin_files_manifest(files[:])
	testing.expect(t, ok, merr)
	defer plugin_manifest_destroy(&m)
	testing.expect_value(t, m.id, "retro-bevel-sample")
	testing.expect_value(t, m.name, "Retro Bevel Sample")
	testing.expect_value(t, m.skin, "skin.json")
	testing.expect_value(t, m.entry, "")
	testing.expect_value(t, m.icon, UI_Icon.Laptop)
	testing.expect_value(t, len(m.perms.raw), 0)

	audit := plugin_audit(files[:], &m)
	defer plugin_audit_report_destroy(&audit)
	testing.expect_value(t, audit.level, Plugin_Risk_Level.Low)
	testing.expect_value(t, len(audit.findings), 0)

	spec, pal, pok, perr := skin_plugin_parse(m.id, m.name, files[1].data)
	testing.expect(t, pok, perr)
	testing.expect_value(t, spec.id, Skin_Id.Plugin)
	testing.expect_value(t, spec.name, "Retro Bevel Sample")
	testing.expect_value(t, spec.ui_font, "Tahoma")
	testing.expect_value(t, spec.owns_palette, true)
	testing.expect_value(t, spec.opaque_window, true)
	testing.expect_value(t, spec.flush_sheet, true)
	testing.expect_value(t, spec.always_scrollbars, true)
	testing.expect_value(t, spec.chrome_material, Skin_Surface_Material.Classic_Bevel)
	testing.expect_value(t, spec.button_style, Skin_Button_Style.Classic_3D_Bevel)
	testing.expect_value(t, spec.input_style, Skin_Input_Style.Classic_Sunken)
	testing.expect_value(t, spec.scrollbar_style, Skin_Scrollbar_Style.Classic_3D_Track)
	testing.expect_value(t, spec.progress_style, Skin_Progress_Style.Classic_Blocks)
	testing.expect_value(t, spec.selection_style, Skin_Selection_Style.Classic_Solid)
	testing.expect_value(t, spec.traffic_style, Skin_Traffic_Style.Classic_Win95)
	testing.expect_value(t, spec.screensaver, Skin_Screensaver_Style.Win95_Mystify)
	testing.expect_value(t, skin_spec(.Mac_OS_X_Aqua).screensaver, Skin_Screensaver_Style.Aqua_Flurry)
	testing.expect_value(t, skin_spec(.Default).screensaver, Skin_Screensaver_Style.Diri_Ribbon)
	testing.expect_value(t, spec.sheet_radius, f32(0))
	testing.expect_value(t, spec.dialog_radius, f32(0))
	testing.expect_value(t, pal.surfaces[0], rgba_hex(0xC0C0C0))
	testing.expect_value(t, pal.surfaces[1], rgba_hex(0xFFFFFF))
	testing.expect_value(t, spec.titlebar_left, rgba_hex(0x000080))
	testing.expect_value(t, spec.titlebar_right, rgba_hex(0x000080))
	testing.expect_value(t, spec.titlebar_fg, rgba_hex(0xFFFFFF))
	testing.expect_value(t, spec.caption_bar_h, f32(26.0))
	testing.expect_value(t, pal.tooltip_bg, rgba_hex(0xFFFFE1))

	// Invalid skin.json must be blocked at audit time before installation.
	bad_files := [?]Plugin_File{
		{"manifest.json", transmute([]u8)string(TEST_CLASSIC_PLUGIN_MANIFEST)},
		{"skin.json", transmute([]u8)string(`{"materials":{"button":"nope"}}`)},
	}
	bad_audit := plugin_audit(bad_files[:], &m)
	defer plugin_audit_report_destroy(&bad_audit)
	testing.expect_value(t, bad_audit.level, Plugin_Risk_Level.Blocked)
}

// Proves that the declarative `skin.json` format is expressive enough to represent the entire
// built-in Mac OS X Aqua skin (materials, metrics, radii, font, and palette) without Odin code.
@(test)
test_skin_plugin_expresses_full_aqua :: proc(t: ^testing.T) {
	aqua_json := `{
		"name": "Mac OS X Aqua (Plugin)",
		"dark": false,
		"owns_palette": true,
		"opaque_window": true,
		"flush_sheet": true,
		"always_scrollbars": true,
		"etched_chrome_text": true,
		"pulse_primary_btn": true,
		"ui_font": "Lucida Grande",
		"materials": {
			"chrome": "aqua_pinstripe",
			"button": "aqua_gel",
			"input": "inset_bevel",
			"scrollbar": "aqua_gel_track",
			"progress": "aqua_barber_pole",
			"selection": "full_row_gloss",
			"traffic": "aqua_orb"
		},
		"radii": {
			"sheet": 0, "dialog": 6, "menu": 3, "popover": 6, "card": 6,
			"tooltip": 3, "input": 4, "control": 10, "row": 2, "group": 4, "pane": 0
		},
		"metrics": { "traffic_orb_diam": 15.5, "idle_logo_alpha": 1.0 },
		"colors": {
			"chrome_bg": "#EFEFEF", "canvas_bg": "#FFFFFF", "well_bg": "#F5F7FA",
			"border": "#B8B8B8", "border_strong": "#888888", "divider": "#A1A1A1",
			"text": "#000000", "text_secondary": "#2B2B2B", "text_muted": "#5E5E5E",
			"primary_bg": "#2B72D6", "primary_fg": "#FFFFFF",
			"selection_top": "#5290E3", "selection_bot": "#3875D7", "selection_fg": "#FFFFFF",
			"focus_halo": "#6CA6EBE6", "text_selection": "#B5D5FFD9",
			"user_bubble_bg": "#EDF4FC", "user_bubble_border": "#BDD2E8",
			"pinstripe_hi": "#FBFBFB", "pinstripe_lo": "#EFEFF1",
			"tooltip_bg": "#FFFFD8", "tooltip_fg": "#000000"
		}
	}`
	spec, pal, ok, err := skin_plugin_parse("aqua-plugin", "Aqua", transmute([]u8)aqua_json)
	testing.expect(t, ok, err)

	ref := skin_spec(.Mac_OS_X_Aqua)
	testing.expect_value(t, spec.owns_palette, ref.owns_palette)
	testing.expect_value(t, spec.opaque_window, ref.opaque_window)
	testing.expect_value(t, spec.flush_sheet, ref.flush_sheet)
	testing.expect_value(t, spec.always_scrollbars, ref.always_scrollbars)
	testing.expect_value(t, spec.etched_chrome_text, ref.etched_chrome_text)
	testing.expect_value(t, spec.pulse_primary_btn, ref.pulse_primary_btn)
	testing.expect_value(t, spec.ui_font, ref.ui_font)
	testing.expect_value(t, spec.chrome_material, ref.chrome_material)
	testing.expect_value(t, spec.button_style, ref.button_style)
	testing.expect_value(t, spec.input_style, ref.input_style)
	testing.expect_value(t, spec.scrollbar_style, ref.scrollbar_style)
	testing.expect_value(t, spec.progress_style, ref.progress_style)
	testing.expect_value(t, spec.selection_style, ref.selection_style)
	testing.expect_value(t, spec.traffic_style, ref.traffic_style)
	testing.expect_value(t, spec.dialog_radius, ref.dialog_radius)
	testing.expect_value(t, spec.menu_radius, ref.menu_radius)
	testing.expect_value(t, spec.row_radius, ref.row_radius)
	testing.expect_value(t, spec.traffic_orb_diam, ref.traffic_orb_diam)
	testing.expect_value(t, pal.surfaces[1], rgba_hex(0xFFFFFF))
	testing.expect_value(t, pal.tooltip_bg, rgba_hex(0xFFFFD8))
}

@(test)
test_skin_plugin_ios6_materials :: proc(t: ^testing.T) {
	src := `{
		"name": "Phone", "dark": false, "owns_palette": true, "centered_titles": true,
		"materials": { "chrome": "ios6_linen", "button": "ios6_bezel", "input": "ios6_field", "bubble": "balloon", "list": "ruled" },
		"colors": {
			"text": "#000000", "text_secondary": "#333333", "text_muted": "#606670",
			"selection_bot": "#3262E2", "active_fill": "#4F8AF238",
			"reply_bubble_bg": "#E9EAEE", "reply_bubble_border": "#A9ACB4",
			"section_top": "#909FAA", "section_bot": "#B8C1C8", "title_fg": "#6B727C"
		}
	}`
	spec, pal, ok, err := skin_plugin_parse("phone", "Phone", transmute([]u8)src)
	testing.expect(t, ok, err)
	testing.expect_value(t, spec.chrome_material, Skin_Surface_Material.IOS6_Linen)
	testing.expect_value(t, spec.button_style, Skin_Button_Style.IOS6_Bezel)
	testing.expect_value(t, spec.input_style, Skin_Input_Style.IOS6_Field)
	testing.expect_value(t, spec.bubble_style, Skin_Bubble_Style.Balloon)
	testing.expect_value(t, spec.list_style, Skin_List_Style.Ruled)
	testing.expect(t, spec.centered_titles)
	testing.expect_value(t, spec.reply_bubble_bg, rgba_hex(0xE9EAEE))
	testing.expect_value(t, spec.section_bot, rgba_hex(0xB8C1C8))
	testing.expect_value(t, spec.title_fg, rgba_hex(0x6B727C))
	testing.expect(t, abs(pal.active_fill[3] - f32(0x38) / 255.0) < 0.001)

	// A skin that names none of them keeps flat bubbles, inset lists and its titles on the left.
	plain, _, pok, perr := skin_plugin_parse("plain", "Plain", transmute([]u8)string(`{"name":"Plain"}`))
	testing.expect(t, pok, perr)
	testing.expect_value(t, plain.bubble_style, Skin_Bubble_Style.Flat)
	testing.expect_value(t, plain.list_style, Skin_List_Style.Inset)
	testing.expect(t, !plain.centered_titles)

	_, _, bad, _ := skin_plugin_parse("bad", "Bad", transmute([]u8)string(`{"name":"Bad","materials":{"bubble":"square"}}`))
	testing.expect(t, !bad)
}

@(test)
test_skin_reply_balloon_room :: proc(t: ^testing.T) {
	for id in ([3]Skin_Id{.Default, .Mac_OS_X_Aqua, .Windows_7_Aero}) {
		th := Theme{skin = id}
		top, bot := skin_reply_pad(&th)
		testing.expect_value(t, top + bot, f32(0)) // chats stay as tall as they were
		testing.expect(t, !skin_has_balloons(&th) && !skin_has_ruled_lists(&th))
		testing.expect_value(t, skin_reply_words_w("Done.", 600, 14, &th), f32(600))
		r := Rect{12, 40, 200, 30}
		testing.expect_value(t, skin_list_row_rect(&th, r, 12), r)
	}
}

@(test)
test_skin_plugin_parses_blades_frame_and_fonts :: proc(t: ^testing.T) {
	src := `{
		"ui_font": "Monda, Trebuchet MS",
		"fonts": ["fonts/Monda-Regular.ttf", "fonts/Monda-Bold.ttf"],
		"materials": {
			"chrome": "blades", "button": "blades_gloss", "input": "blades_field", "progress": "blades_tube",
			"selection": "blades_light", "traffic": "blades_orb"
		},
		"metrics": { "frame_left": 130, "frame_right": 9000, "footer_band": -4 },
		"colors": { "canvas_bg": "#5BB14E", "danger": "#A11218" }
	}`
	spec, pal, ok, err := skin_plugin_parse("blades", "Blades", transmute([]u8)src)
	testing.expect(t, ok, err)
	testing.expect_value(t, spec.chrome_material, Skin_Surface_Material.Blades)
	testing.expect_value(t, spec.button_style, Skin_Button_Style.Blades_Gloss)
	testing.expect_value(t, spec.input_style, Skin_Input_Style.Blades_Field)
	testing.expect_value(t, spec.progress_style, Skin_Progress_Style.Blades_Tube)
	testing.expect_value(t, spec.selection_style, Skin_Selection_Style.Blades_Light)
	testing.expect_value(t, spec.traffic_style, Skin_Traffic_Style.Blades_Orb)
	testing.expect_value(t, spec.ui_font, "Monda, Trebuchet MS")
	testing.expect_value(t, spec.frame_left, 130)
	testing.expect_value(t, spec.frame_right, 80) // held to its range
	testing.expect_value(t, spec.footer_band, 0)
	testing.expect_value(t, spec.danger, rgba_hex(0xA11218))
	testing.expect_value(t, spec.panel_bg, pal.surfaces[1])

	// Without them nothing has a frame, a footer band or a red of its own.
	plain, plain_pal, plain_ok, _ := skin_plugin_parse("plain", "Plain", transmute([]u8)string(`{}`))
	testing.expect(t, plain_ok)
	testing.expect_value(t, plain.frame_left + plain.frame_right + plain.footer_band, 0)
	testing.expect_value(t, plain.danger[3], 0)
	testing.expect_value(t, plain.panel_bg, plain_pal.surfaces[1])

	// Font files stay inside the plugin's folder, are fonts by name, and are few.
	bad := [?]string{
		`{"fonts":"a.ttf"}`, `{"fonts":[1]}`, `{"fonts":["../a.ttf"]}`, `{"fonts":["/a.ttf"]}`, `{"fonts":["a.js"]}`,
		`{"fonts":["a.ttf","b.ttf","c.ttf","d.ttf","e.ttf"]}`,
	}
	for s in bad {
		_, _, bad_ok, _ := skin_plugin_parse("bad", "Bad", transmute([]u8)s)
		testing.expect(t, !bad_ok, s)
	}
}

@(test)
test_skin_plugin_prefs_roundtrip_and_compat :: proc(t: ^testing.T) {
	// 1. Plugin skin serializes both skin=3 and skin_plugin id.
	p := store_prefs_default()
	defer store_prefs_destroy(&p)
	p.skin = .Plugin
	p.skin_plugin = strings.clone("windows-95-classic")
	sb := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb, &p)
	s := strings.to_string(sb)
	testing.expect(t, strings.contains(s, `"skin":3`), "plugin skin enum must serialize")
	testing.expect(t, strings.contains(s, `"skin_plugin":"windows-95-classic"`), "plugin skin id must serialize")

	val, err := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
	testing.expect(t, err == .None)
	parsed := store_prefs_default()
	defer store_prefs_destroy(&parsed)
	store_prefs_from_json(val.(json.Object), &parsed)
	testing.expect_value(t, parsed.skin, Skin_Id.Plugin)
	testing.expect_value(t, parsed.skin_plugin, "windows-95-classic")

	// 2. Non-plugin skins omit skin_plugin so older formats stay clean.
	a := store_prefs_default()
	defer store_prefs_destroy(&a)
	a.skin = .Mac_OS_X_Aqua
	sb2 := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb2, &a)
	testing.expect(t, !strings.contains(strings.to_string(sb2), `"skin_plugin"`))
}

@(test)
test_skin_plugin_lifecycle_install_disable_fallback :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	old_home, old_data := test_home_save(), g_test_data_dir
	tmp := fmt.aprintf("%s/../build/test-homes/skin-plugin-%d", #directory, os.get_pid())
	_ = os.remove_all(tmp)
	data_dir := strings.concatenate({tmp, "/.diri-odin"})
	_ = os.make_directory_all(data_dir)
	os.set_env("HOME", tmp)
	g_test_data_dir = data_dir
	saved_skin := g_app.skin
	saved_slot := g_app.skin_plugin_slot
	saved_len := g_app.skin_plugin_len
	saved_buf := g_app.skin_plugin_buf
	defer {
		test_home_restore(old_home)
		g_test_data_dir = old_data
		_ = os.remove_all(tmp)
		delete(tmp)
		delete(data_dir)
		g_app.skin = saved_skin
		g_app.skin_plugin_slot = saved_slot
		g_app.skin_plugin_len = saved_len
		g_app.skin_plugin_buf = saved_buf
		skin_plugins_clear()
		themes_bump()
	}

	skin_plugins_clear()
	sample_files := []Plugin_File{
		{"manifest.json", transmute([]u8)string(TEST_CLASSIC_PLUGIN_MANIFEST)},
		{"skin.json", transmute([]u8)string(TEST_CLASSIC_PLUGIN_SKIN)},
	}
	inst := plugin_install_files(sample_files, {source = PLUGIN_FROM_GITHUB, source_url = "https://github.com/acme/retro-bevel-sample"})
	defer plugin_install_result_destroy(&inst)
	testing.expect(t, inst.ok, inst.err)
	aok, aerr := plugin_approve("retro-bevel-sample", inst.entry.tree_sha256)
	testing.expect(t, aok, aerr)
	skin_plugins_sync(force = true)

	// Installed third-party skin plugin is verified, enabled, and discovered alongside the 7 built-ins.
	slot, found := skin_plugin_find("retro-bevel-sample")
	testing.expect(t, found && slot > 0, "installed skin plugin must load")

	// Settings › Appearance › Skin lists all 7 built-ins + the installed skin plugin.
	g_app.skin = .Default
	g_app.skin_plugin_slot = 0
	g_app.skin_plugin_len = 0
	opts: [SETTINGS_SELECT_MAX]string
	n, cur := settings_select_options(.Skin, .EN, &opts)
	testing.expect_value(t, n, 8)
	testing.expect_value(t, cur, 0)
	testing.expect_value(t, opts[4], "Glass 09")
	testing.expect_value(t, opts[7], "Retro Bevel Sample")

	// Select the third-party skin plugin via Settings dropdown.
	apply_settings_select(&g_app, .Skin, 7)
	testing.expect_value(t, g_app.skin, Skin_Id.Plugin)
	testing.expect_value(t, g_app.skin_plugin_slot, slot)
	testing.expect_value(t, string(g_app.skin_plugin_buf[:g_app.skin_plugin_len]), "retro-bevel-sample")

	th := theme_current(&g_app)
	testing.expect_value(t, th.skin, Skin_Id.Plugin)
	testing.expect_value(t, th.surfaces[0], rgba_hex(0xC0C0C0))
	testing.expect_value(t, th.primary_bg, rgba_hex(0x000080))
	testing.expect_value(t, theme_skin(&th).button_style, Skin_Button_Style.Classic_3D_Bevel)

	// Disabling the plugin in Settings › Plugins cleanly falls back to Default without crashing.
	testing.expect(t, plugin_set_enabled("retro-bevel-sample", false))
	skin_plugins_sync(force = true)
	testing.expect_value(t, skin_plugins_count(), 0)
	th_after := theme_current(&g_app)
	testing.expect_value(t, th_after.skin, Skin_Id.Default)
	testing.expect(t, !skin_is_opaque(&th_after))

	// Legacy saved prefs referencing the retired "windows-95-classic" plugin migrate seamlessly to Classic 95.
	g_app.skin = .Plugin
	g_app.skin_plugin_slot = 0
	g_app.skin_plugin_len = copy(g_app.skin_plugin_buf[:], "windows-95-classic")
	th_mig := theme_current(&g_app)
	testing.expect_value(t, th_mig.skin, Skin_Id.Classic_95)
	testing.expect_value(t, g_app.skin, Skin_Id.Classic_95)
}

@(test)
test_skin_plugin_update_preserves_selection_and_reloads :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	old_home, old_data := test_home_save(), g_test_data_dir
	tmp := fmt.aprintf("%s/../build/test-homes/skin-update-%d", #directory, os.get_pid())
	_ = os.remove_all(tmp)
	data_dir := strings.concatenate({tmp, "/.diri-odin"})
	_ = os.make_directory_all(data_dir)
	os.set_env("HOME", tmp)
	g_test_data_dir = data_dir
	saved_skin := g_app.skin
	saved_slot := g_app.skin_plugin_slot
	saved_len := g_app.skin_plugin_len
	saved_buf := g_app.skin_plugin_buf
	defer {
		test_home_restore(old_home)
		g_test_data_dir = old_data
		_ = os.remove_all(tmp)
		delete(tmp)
		delete(data_dir)
		g_app.skin = saved_skin
		g_app.skin_plugin_slot = saved_slot
		g_app.skin_plugin_len = saved_len
		g_app.skin_plugin_buf = saved_buf
		skin_plugins_clear()
		themes_bump()
	}

	skin_plugins_clear()
	as := Plugin_Lock_Entry{source = PLUGIN_FROM_GITHUB, source_url = "https://github.com/acme/retro-skin"}

	// 1. Install v1, approve, and activate it.
	v1_manifest := `{"schema_version":1,"id":"acme-retro","name":"Acme Retro","version":"1.0.0","skin":"skin.json","permissions":[]}`
	v1_skin := `{"schema_version":1,"name":"Acme Retro","ui_font":"Tahoma","screensaver":"win95_mystify","materials":{"chrome":"classic_bevel","button":"classic_3d_bevel"},"colors":{"chrome_bg":"#C0C0C0","primary_bg":"#000080"}}`
	v1_files := []Plugin_File{
		{"manifest.json", transmute([]u8)v1_manifest},
		{"skin.json", transmute([]u8)v1_skin},
	}
	res1 := plugin_install_files(v1_files, as)
	defer plugin_install_result_destroy(&res1)
	testing.expect(t, res1.ok, res1.err)
	aok1, aerr1 := plugin_approve("acme-retro", res1.entry.tree_sha256)
	testing.expect(t, aok1, aerr1)

	skin_plugins_sync(force = true)
	slot1, ok1 := skin_plugin_find("acme-retro")
	testing.expect(t, ok1 && slot1 > 0)
	g_app.skin = .Plugin
	g_app.skin_plugin_slot = slot1
	g_app.skin_plugin_len = copy(g_app.skin_plugin_buf[:], "acme-retro")
	th1 := theme_current(&g_app)
	testing.expect_value(t, th1.skin, Skin_Id.Plugin)
	testing.expect_value(t, th1.primary_bg, rgba_hex(0x000080))
	testing.expect_value(t, theme_skin(&th1).screensaver, Skin_Screensaver_Style.Win95_Mystify)

	// 2. A broken or future-schema update is rejected BEFORE clobbering the working v1 install.
	bad_manifest := `{"schema_version":1,"id":"acme-retro","name":"Acme Retro","version":"2.0.0","skin":"skin.json","permissions":[]}`
	bad_skin := `{"schema_version":99,"name":"Acme Retro Future"}`
	bad_files := []Plugin_File{
		{"manifest.json", transmute([]u8)bad_manifest},
		{"skin.json", transmute([]u8)bad_skin},
	}
	res_bad := plugin_install_files(bad_files, as)
	defer plugin_install_result_destroy(&res_bad)
	testing.expect(t, !res_bad.ok, "future schema_version must be rejected before overwriting")
	testing.expect(t, strings.contains(res_bad.err, "newer version of Diri"), res_bad.err)
	skin_plugins_sync(force = true)
	th_still_v1 := theme_current(&g_app)
	testing.expect_value(t, th_still_v1.skin, Skin_Id.Plugin)
	testing.expect_value(t, th_still_v1.primary_bg, rgba_hex(0x000080))

	// 3. Re-installing identical v1 keeps approval active (no flicker).
	res_same := plugin_install_files(v1_files, as)
	defer plugin_install_result_destroy(&res_same)
	testing.expect(t, res_same.ok && res_same.entry.approved && res_same.entry.enabled)

	// 4. Valid v2 update temporarily falls back to Default until re-approved without wiping
	// the user's selected skin_plugin id, then hot-reloads v2 live upon approval.
	v2_manifest := `{"schema_version":1,"id":"acme-retro","name":"Acme Retro","version":"1.1.0","skin":"skin.json","permissions":[]}`
	v2_skin := `{"schema_version":1,"name":"Acme Retro v2","ui_font":"Geneva","screensaver":"win95_starfield","materials":{"chrome":"classic_bevel","button":"classic_3d_bevel"},"colors":{"chrome_bg":"#D4D0C8","primary_bg":"#123456"}}`
	v2_files := []Plugin_File{
		{"manifest.json", transmute([]u8)v2_manifest},
		{"skin.json", transmute([]u8)v2_skin},
	}
	res2 := plugin_install_files(v2_files, as)
	defer plugin_install_result_destroy(&res2)
	testing.expect(t, res2.ok && !res2.entry.approved, "changed digest must require re-approval")
	skin_plugins_sync(force = true)
	th_pending := theme_current(&g_app)
	testing.expect_value(t, th_pending.skin, Skin_Id.Default)
	testing.expect_value(t, g_app.skin, Skin_Id.Plugin)
	testing.expect_value(t, string(g_app.skin_plugin_buf[:g_app.skin_plugin_len]), "acme-retro")

	aok2, aerr2 := plugin_approve("acme-retro", res2.entry.tree_sha256)
	testing.expect(t, aok2, aerr2)
	skin_plugins_sync(force = true)
	th2 := theme_current(&g_app)
	testing.expect_value(t, th2.skin, Skin_Id.Plugin)
	testing.expect_value(t, th2.surfaces[0], rgba_hex(0xD4D0C8))
	testing.expect_value(t, th2.primary_bg, rgba_hex(0x123456))
	testing.expect_value(t, theme_skin(&th2).ui_font, "Geneva")
	testing.expect_value(t, theme_skin(&th2).screensaver, Skin_Screensaver_Style.Win95_Starfield)
}

// Headless high-resolution visual capture harness for the Windows 95 Classic skin plugin
// (opt-in via DIRI_SKIN_PNG=<dir>).
@(test)
test_skin_plugin_win95_visual_captures :: proc(t: ^testing.T) {
	png_dir, has_dir := os.lookup_env("DIRI_SKIN_PNG", context.allocator)
	defer if has_dir do delete(png_dir)
	if !has_dir || len(png_dir) == 0 do return
	when ODIN_OS != .Darwin do return

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)

	_ = os.make_directory_all(png_dir)
	old_home, old_data := test_home_save(), g_test_data_dir
	tmp := fmt.aprintf("%s/../build/test-homes/skin-win95-vis-%d", #directory, os.get_pid())
	_ = os.remove_all(tmp)
	data_dir := strings.concatenate({tmp, "/.diri-odin"})
	_ = os.make_directory_all(data_dir)
	os.set_env("HOME", tmp)
	g_test_data_dir = data_dir

	saved_app := new(App_State)
	defer free(saved_app)
	saved_app^ = g_app
	defer {
		diri_os_set_ui_font("")
		store_state_destroy(&g_app.client.state)
		g_app = saved_app^
		test_home_restore(old_home)
		g_test_data_dir = old_data
		_ = os.remove_all(tmp)
		delete(tmp)
		delete(data_dir)
		{
			context = runtime.default_context()
			for &e in g_plugin_set.entries do plugin_lock_entry_destroy(&e)
			delete(g_plugin_set.entries)
			g_plugin_set.entries = nil
			g_plugin_set.loaded = false
			g_plugin_set.drawn = false
		}
		skin_plugins_clear()
		themes_bump()
	}

	skin_plugins_clear()
	plugins_ensure_builtins()
	skin_plugins_sync(force = true)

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
	g_app.elapsed_sec = 4.95

	g_app.ws_inspect.is_git_repo = true
	copy(g_app.ws_inspect.branch_buf[:], "feat/skin-plugins")
	g_app.ws_inspect.branch_len = len("feat/skin-plugins")
	g_app.ws_inspect.additions = 620
	g_app.ws_inspect.deletions = 18

	now := diri_now_unix()
	st := &g_app.client.state
	store_state_destroy(st)
	st^ = {}
	st.prefs = store_prefs_default()
	st.prefs.onboarding_completed = true
	append(&st.groups, Store_Group{name = strings.clone("diri-odin"), path = strings.clone("/tmp/diri-odin")})
	append(&st.groups, Store_Group{name = strings.clone("win95-skin-plugin"), path = strings.clone("/tmp/win95-skin-plugin")})

	th_live := Store_Thread{
		id            = strings.clone("t-win95-main"),
		group_idx     = 0,
		title         = strings.clone("Declarative Skin Plugins (Windows 95 Classic)"),
		cwd           = strings.clone("/tmp/diri-odin"),
		model_id      = strings.clone("claude-opus-4-6"),
		last_provider = .Claude,
		running       = true,
		updated_at    = now - 6,
	}
	append(&th_live.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Make OS skins installable as zero-permission declarative plugins via manifest.json, and ship a Windows 95 / 98 Classic plugin to prove it."),
	})
	append(&th_live.messages, Store_Message{
		from_user = false,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Done! Any plugin can now declare `\"skin\": \"skin.json\"` in `manifest.json` with **zero permissions** and **no QuickJS process**. Diri verifies its SHA-256 tree digest through `lock.json`, audits `skin.json`, and renders every surface natively on Metal, OpenGL, and Direct3D 11.\n\n### Windows 95 Classic Plugin (`plugins/windows-95-classic`)\n- **3D Chiseled Bevels:** `#FFFFFF / #DFDFDF / #808080 / #000000` outer+inner raised buttons, sunken edit wells, recessed scroll trough, and crisp 0px square geometry.\n- **Classic Titlebar:** Smooth `#000080 -> #1084D0` horizontal gradient with square raised `[×] [—] [□]` window buttons.\n- **Marching Blocks Progress:** Sunken trough with animated `#000080` blocks whenever an agent is running.\n\n```json\n{\n  \"schema_version\": 1,\n  \"id\": \"windows-95-classic\",\n  \"name\": \"Windows 95 Classic\",\n  \"skin\": \"skin.json\",\n  \"permissions\": []\n}\n```"),
	})
	append(&th_live.messages, Store_Message{
		from_user = true,
		model_id  = strings.clone("claude-opus-4-6"),
		text      = strings.clone("Check Settings > Appearance > Skin, Settings > Plugins, split panes, and hover states."),
	})
	append(&st.threads, th_live)
	append(&st.threads, Store_Thread{id = strings.clone("t-win95-audit"), group_idx = 0, title = strings.clone("Plugin manifest & SHA-256 audit"), cwd = strings.clone("/tmp/diri-odin"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 420})
	append(&st.threads, Store_Thread{id = strings.clone("t-win95-bevel"), group_idx = 0, title = strings.clone("3D bevel buttons & scrollbars"), cwd = strings.clone("/tmp/diri-odin"), model_id = strings.clone("claude-opus-4-6"), last_provider = .Claude, updated_at = now - 1800})
	append(&st.threads, Store_Thread{id = strings.clone("t-win95-json"), group_idx = 1, title = strings.clone("skin.json palette & tokens"), cwd = strings.clone("/tmp/win95-skin-plugin"), model_id = strings.clone("claude-sonnet-4-6"), last_provider = .Claude, updated_at = now - 4200})
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-win95-main" do select_agent(&g_app, ai)

	g_app.skin = .Classic_95
	g_app.skin_plugin_slot = 0
	g_app.skin_plugin_len = 0
	diri_os_set_ui_font("Tahoma")
	themes_bump()

	g_app.beh.focused_id = ID_COMPOSER_INPUT
	field_clear(&g_app.composer_field)
	_ = field_append_text(&g_app.composer_field, "Install a NeXTSTEP or Windows XP Luna skin plugin next", true)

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
		b[3] = 1.0
		path := fmt.aprintf("%s/%s", dir, name)
		defer delete(path)
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		testing.expect(t, diri_os_headless_render_png(cpath, qn, W, H, &b[0]), path)
	}

	// 1. Windows 95 Classic active working chat (navy-to-sky titlebar, square window controls, marching blocks, 3D scrollbar)
	render_to(t, png_dir, "win95_chat_working.png", quads, qcap, 120, 248)

	// 2. Windows 95 Classic Split Panes
	if g_app.agent_count >= 2 {
		_ = split_put(&g_app, 1, 0, .Right)
		render_to(t, png_dir, "win95_split_panes.png", quads, qcap, 764, 410)
		split_pane_close(&g_app, 0, 1)
	}

	// 3. Classic 95 Settings › Appearance + Skin Dropdown showing all 6 built-in skins!
	g_app.settings_tab = .Appearance
	set_g := compute_settings_geom(&g_app, W, H)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal, bounds = set_g.dlg_r})
	g_app.settings_select = .Skin
	g_app.settings_select_r = set_g.row_sel_r[0]
	pr := anchor_popup(set_g.row_sel_r[0], set_g.row_sel_r[0].w, 6 * 32 + 12, W, H)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown, bounds = pr, trigger_bounds = set_g.row_sel_r[0], roving_count = 6, roving_index = 2})
	render_to(t, png_dir, "win95_settings_skin_dropdown.png", quads, qcap, 500, 300)
	_, _ = behavior_dismiss_top(&g_app.beh)
	_, _ = behavior_dismiss_top(&g_app.beh)

	// 4. Built-in Linen 06 & Blades 05 active chat captures
	g_app.skin = .Linen_06
	diri_os_set_ui_font("Helvetica Neue")
	themes_bump()
	render_to(t, png_dir, "linen_06_chat.png", quads, qcap, 120, 248)

	g_app.skin = .Blades_05
	skin_ensure_blades_fonts()
	diri_os_set_ui_font("Monda, Trebuchet MS")
	themes_bump()
	render_to(t, png_dir, "blades_05_chat.png", quads, qcap, 120, 248)

	g_app.skin = .Classic_95
	diri_os_set_ui_font("Tahoma")
	themes_bump()

	// 5. Skin-specific screensavers: Windows 95 Mystify & Mac OS X Aqua Flurry!
	{
		saved_ss := g_ss
		defer g_ss = saved_ss
		g_ss.fake_clock = true
		g_ss.fake_now = 100.0
		ss_start(&g_ss, 100.0, W, H)
		g_ss.since = 95.0 // fully faded in
		render_ss :: proc(t: ^testing.T, dir, name: string, quads: [^]Quad, qcap: i32) {
			qn: i32
			bg: [4]f32
			dark: bool
			ime: [4]f32
			for _ in 0 ..< 45 {
				g_ss.fake_now += 1.0 / 60.0
				diri_os_headless_frame_tick()
				_ = app_frame(nil, 0, W, H, 1.0 / 60.0, quads, qcap, &qn, &bg, &dark, &ime)
			}
			b := [4]f32{0, 0, 0, 1}
			path := fmt.aprintf("%s/%s", dir, name)
			defer delete(path)
			cpath := strings.clone_to_cstring(path, context.temp_allocator)
			testing.expect(t, diri_os_headless_render_png(cpath, qn, W, H, &b[0]), path)
		}
		render_ss(t, png_dir, "win95_screensaver_mystify.png", quads, qcap)

		// Aqua Flurry screensaver
		g_app.skin = .Mac_OS_X_Aqua
		themes_bump()
		g_ss.fake_now = 200.0
		ss_start(&g_ss, 200.0, W, H)
		g_ss.since = 195.0
		render_ss(t, png_dir, "aqua_screensaver_flurry.png", quads, qcap)
		ss_stop(&g_ss, 210.0)
	}
}

// The words on a palette's chosen row are the highlight's own: white only where the highlight is dark.
@(test)
test_palette_row_words_match_the_highlight :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	quads: [64]Quad
	for id in ([3]Skin_Id{.Default, .Mac_OS_X_Aqua, .Windows_7_Aero}) {
		dl := Draw_List{quads = raw_data(quads[:]), cap = i32(len(quads))}
		th := Theme{skin = id, text = {0, 0, 0, 1}, text_muted = {0.4, 0.4, 0.4, 1}}
		r := Rect{8, 60, 400, 32}
		testing.expect(t, skin_palette_row(&dl, r, 8, false, &th) == &th, "other rows keep the theme")
		on := skin_palette_row(&dl, r, 8, true, &th)
		if id == .Mac_OS_X_Aqua {
			testing.expect_value(t, on.text, skin_spec(id).selection_fg)
			testing.expect(t, on.text_muted[0] > 0.7, "the small words are light too")
			testing.expect_value(t, dl.count, 1)
		} else {
			testing.expect(t, on == &th, "a pale highlight keeps dark words")
			testing.expect_value(t, dl.count, 0)
		}
	}
}
