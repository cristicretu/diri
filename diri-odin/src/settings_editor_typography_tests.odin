package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(test)
test_preferred_editor_prefs_and_options :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved := strings.clone(preferred_editor_id())
	defer {
		preferred_editor_set(saved)
		delete(saved)
	}

	testing.expect_value(t, preferred_editor_normalize("Cursor"), "cursor")
	testing.expect_value(t, preferred_editor_normalize("auto"), "")
	testing.expect_value(t, preferred_editor_normalize("Automatic"), "")
	testing.expect_value(t, preferred_editor_normalize("not-an-editor"), "")

	p := store_prefs_default()
	defer store_prefs_destroy(&p)
	p.preferred_editor = strings.clone("zed")
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	json_write_prefs(&sb, &p)
	raw := strings.to_string(sb)
	testing.expect(t, strings.contains(raw, `"preferred_editor":"zed"`))

	v, err := json.parse_string(raw)
	testing.expect(t, err == .None)
	defer json.destroy_value(v)
	q := store_prefs_default()
	defer store_prefs_destroy(&q)
	store_prefs_from_json(v.(json.Object), &q)
	testing.expect_value(t, q.preferred_editor, "zed")

	// Preserves a saved editor choice even if it isn't installed in this environment.
	preferred_editor_set("rustrover")
	opts: [SETTINGS_SELECT_MAX]string
	n, cur := preferred_editor_select_options(.EN, &opts)
	testing.expect(t, n >= 2, "at least Automatic + saved editor")
	testing.expect_value(t, opts[0], "Automatic")
	testing.expect(t, cur > 0 && cur < n, "saved editor selected")
	testing.expect_value(t, opts[cur], "RustRover")

	// Choosing index 0 restores Automatic.
	preferred_editor_apply_index(0)
	testing.expect_value(t, preferred_editor_id(), "")
}

@(test)
test_code_font_and_chat_text_size_prefs_and_metrics :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	saved_code := strings.clone(code_font_family())
	saved_term := strings.clone(term_font_family())
	saved_sz := g_chat_text_size
	defer {
		code_font_set_family(saved_code)
		term_font_set_family(saved_term)
		chat_text_size_set(saved_sz)
		tfp_reset_catalog()
		delete(saved_code)
		delete(saved_term)
	}

	// Store_Prefs JSON roundtrip for code_font_family + chat_text_size.
	p := store_prefs_default()
	defer store_prefs_destroy(&p)
	p.code_font_family = strings.clone("JetBrains Mono")
	p.chat_text_size = .Large
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	json_write_prefs(&sb, &p)
	raw := strings.to_string(sb)
	testing.expect(t, strings.contains(raw, `"code_font_family":"JetBrains Mono"`))
	testing.expect(t, strings.contains(raw, `"chat_text_size":"large"`))

	v, err := json.parse_string(raw)
	testing.expect(t, err == .None)
	defer json.destroy_value(v)
	q := store_prefs_default()
	defer store_prefs_destroy(&q)
	store_prefs_from_json(v.(json.Object), &q)
	testing.expect_value(t, q.code_font_family, "JetBrains Mono")
	testing.expect_value(t, q.chat_text_size, Chat_Text_Size.Large)

	// Independent chat metrics scale body & code without changing base UI size_metrics.
	base := size_metrics(.Default)
	sm_s := size_metrics_chat(.Default, .Small)
	sm_d := size_metrics_chat(.Default, .Default)
	sm_l := size_metrics_chat(.Default, .Large)
	sm_x := size_metrics_chat(.Default, .Extra_Large)
	testing.expect_value(t, sm_d.body_pt, base.body_pt)
	testing.expect(t, sm_s.body_pt < sm_d.body_pt && sm_d.body_pt < sm_l.body_pt && sm_l.body_pt < sm_x.body_pt)
	testing.expect(t, sm_s.code_pt < sm_l.code_pt && sm_l.code_pt < sm_x.code_pt)
	testing.expect_value(t, sm_x.control_h, base.control_h)

	// Changing Code font invalidates chat height cache key and stays independent of Terminal font.
	m := Store_Message{text = "```odin\nfmt.println(1)\n```"}
	k0 := chat_msg_height_key(&m, 640, sm_d.body_pt, false, false)
	app := new(App_State)
	defer free(app)
	term_font_set_family("Menlo")
	code_font_set_family("")
	tfp_reset_catalog()
	tfp_set_test_catalog("M\tJetBrains Mono\nM\tMenlo\nP\tHelvetica\n")
	g_tfp.target = .Code
	tfp_build(.EN)
	tfp_confirm(app, 1) // JetBrains Mono (index 0 is System)
	testing.expect_value(t, code_font_family(), "JetBrains Mono")
	testing.expect_value(t, term_font_family(), "Menlo")
	k1 := chat_msg_height_key(&m, 640, sm_d.body_pt, false, false)
	testing.expect(t, k1 != k0, "code font change invalidates chat height cache")
	k2 := chat_msg_height_key(&m, 640, sm_l.body_pt, false, false)
	testing.expect(t, k2 != k1, "chat text size change invalidates chat height cache")
}

// Opt-in Retina visual snapshot test for visual PR review:
// DIRI_EDITOR_TYPO_PNG=<dir> renders dark + light PNGs of Settings › General (Preferred editor)
// and Settings › Appearance (Chat text size, Code font, Terminal font).
@(test)
test_settings_editor_typography_visual_png :: proc(t: ^testing.T) {
	png, has_png := os.lookup_env("DIRI_EDITOR_TYPO_PNG", context.allocator)
	if !has_png do return
	defer delete(png)

	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved_home := test_home_save()
	defer test_home_restore(saved_home)
	saved_code := strings.clone(code_font_family())
	saved_term := strings.clone(term_font_family())
	saved_ed := strings.clone(preferred_editor_id())
	saved_sz := g_chat_text_size
	defer {
		code_font_set_family(saved_code)
		term_font_set_family(saved_term)
		preferred_editor_set(saved_ed)
		chat_text_size_set(saved_sz)
		delete(saved_code)
		delete(saved_term)
		delete(saved_ed)
		tfp_reset_catalog()
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
	}

	home := fmt.aprintf("%s/../build/test-homes/editor-typo-png-%d", #directory, os.get_pid())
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
	preferred_editor_set("cursor")
	chat_text_size_set(.Large)
	code_font_set_family("JetBrains Mono")
	term_font_set_family("MesloLGS NF")
	tfp_reset_catalog()

	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})

	// 1 & 2: Settings › General (Preferred editor) in Dark + Light
	g_app.settings_tab = .General
	g_app.settings_scroll.offset = 0
	g_app.dark_mode = true
	settle(&f)
	bg := f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/01-general-editor-dark.png", png), f.qc, f.w, f.h, &bg[0])

	g_app.dark_mode = false
	settle(&f)
	bg = f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/02-general-editor-light.png", png), f.qc, f.w, f.h, &bg[0])

	// 3 & 4: Settings › Appearance (Chat text size, Code font, Terminal font) in Dark + Light
	g_app.settings_tab = .Appearance
	g_app.settings_scroll.offset = 0
	g_app.dark_mode = true
	settle(&f)
	bg = f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/03-appearance-typography-dark.png", png), f.qc, f.w, f.h, &bg[0])

	g_app.dark_mode = false
	settle(&f)
	bg = f.bg; bg[3] = 1
	_ = diri_os_headless_render_png(fmt.ctprintf("%s/04-appearance-typography-light.png", png), f.qc, f.w, f.h, &bg[0])
}
