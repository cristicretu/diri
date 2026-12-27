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
}

@(test)
test_skin_parse_name :: proc(t: ^testing.T) {
	id, ok := skin_parse_name("aqua")
	testing.expect(t, ok && id == .Mac_OS_X_Aqua)
	id2, ok2 := skin_parse_name("Mac_OS_X_Aqua")
	testing.expect(t, ok2 && id2 == .Mac_OS_X_Aqua)
	id3, ok3 := skin_parse_name("jaguar")
	testing.expect(t, ok3 && id3 == .Mac_OS_X_Aqua)
	id4, ok4 := skin_parse_name("default")
	testing.expect(t, ok4 && id4 == .Default)
	_, ok5 := skin_parse_name("nonexistent-skin")
	testing.expect(t, !ok5)
}

@(test)
test_skin_prefs_json_roundtrip_and_compat :: proc(t: ^testing.T) {
	// 1. Default skin omits "skin" key (additive backwards-compatible format).
	def := store_prefs_default()
	defer store_prefs_destroy(&def)
	sb0 := strings.builder_make(context.temp_allocator)
	json_write_prefs(&sb0, &def)
	s0 := strings.to_string(sb0)
	testing.expect(t, !strings.contains(s0, `"skin"`), "default skin should not bloat older prefs JSON")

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

	// 3. Legacy prefs JSON without "skin" defaults cleanly to .Default.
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
	testing.expect(t, n >= 2, "must list at least Default and Mac OS X Aqua")
	testing.expect_value(t, cur, 0)
	testing.expect_value(t, opts[0], "Default")
	testing.expect_value(t, opts[1], "Mac OS X Aqua")

	apply_settings_select(&g_app, .Skin, int(Skin_Id.Mac_OS_X_Aqua))
	testing.expect_value(t, g_app.skin, Skin_Id.Mac_OS_X_Aqua)
	th := theme_current(&g_app)
	testing.expect_value(t, th.skin, Skin_Id.Mac_OS_X_Aqua)
	testing.expect(t, skin_is_opaque(&th))

	// Switching back to Default must always stick and restore Default theme/skin.
	apply_settings_select(&g_app, .Skin, int(Skin_Id.Default))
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
		b[3] = 1.0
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
	g_app.skin = .Mac_OS_X_Aqua
	diri_os_set_ui_font("Lucida Grande")
	themes_bump()
	render_to(t, png_dir, "aqua_chat_working.png", quads, qcap, 120, 248)

	// 3. Mac OS X Aqua Settings › Appearance dialog + open Skin dropdown (Images 5 & 6)
	g_app.settings_tab = .Appearance
	set_g := compute_settings_geom(&g_app, W, H)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal, bounds = set_g.dlg_r})
	render_to(t, png_dir, "aqua_settings_appearance.png", quads, qcap, 500, 300)
	g_app.settings_select = .Skin
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_SELECT_MENU, kind = .Dropdown, trigger_bounds = set_g.row_sel_r[0], roving_count = 2, roving_index = 0})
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
