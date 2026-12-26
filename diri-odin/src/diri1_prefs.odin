package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:testing"

// Diri 1.0 settings that have an Odin equivalent, read once at the welcome's Done when Diri 1.0 is
// ticked. Read-only on the 1.0 side. The GUI keeps its settings in
// ~/Library/Application Support/diri/prefs.json; older installs only have the Engine's copy in
// the state folder (…/Dirijor/prefs.json), which has the same keys.
//
// Only settings the welcome does not ask about come over: notifications, sounds and the sidebar
// width. Language and theme are chosen in the welcome itself. The launch import
// (diri1_import_rest.odin) also reads the terminal theme, window frame, collapsed projects and
// project order and terminal font size from here. The font family needs no mapping: Odin draws
// terminal text in the system monospace face only, the nearest to any 1.0 family. Settings with
// no Odin counterpart (cursor shape and blink, line height, window material, attention routes per
// event, open at login) stay behind; see docs/cutover.md.

Diri1_Prefs :: struct {
	found:         bool,
	has_alerts:    bool,
	alerts_on:     bool,
	has_sounds:    bool,
	sounds_on:     bool,
	has_sidebar_w: bool,
	sidebar_width: f32,
	// Read for the launch import (diri1_import_rest.odin). Id lists live in the temp allocator.
	has_theme:     bool,
	theme:         Theme_Preset,
	theme_dark:    bool,
	has_window:    bool,
	window_mode:   u8,     // 0 normal, 1 maximized, 2 full screen
	window:        [4]f32, // x, y (top-left of the main display, y down), w, h
	collapsed_ids: [dynamic]string, // 1.0 project ids
	order_ids:     [dynamic]string, // 1.0 project ids, top first
	has_font_pt:     bool,
	font_pt:         f32, // terminal text size
	has_font_family: bool,
	font_family_buf: [256]u8, // copied here so it survives bg_temp_release
	font_family_len: int,
	has_locale:      bool, // diri1_auto.odin, when the welcome is skipped
	locale:        Locale,
	pinned_sessions: [dynamic]string, // pinned from the sidebar: 1.0 keeps these here, not in state.json
	pinned_projects: [dynamic]string, // 1.0 project ids
}

// 1.0's terminal theme names (diri-term themes.rs) that have an Odin preset. Others stay behind.
diri1_theme_map :: proc(name: string) -> (p: Theme_Preset, dark: bool, ok: bool) {
	switch name {
	case "dirijor-dark":     return .Neutral, true, true
	case "dirijor-light":    return .Neutral, false, true
	case "rose-pine":        return .Rose_Pine, true, true
	case "catppuccin-mocha": return .Catppuccin, true, true
	case "catppuccin-latte": return .Catppuccin, false, true
	case "tokyo-night":      return .Tokyo_Night, true, true
	case "nord":             return .Nord, true, true
	case "gruvbox-dark":     return .Gruvbox, true, true
	case "gruvbox-light":    return .Gruvbox, false, true
	}
	return
}

@(private = "file")
d1p_f32 :: proc(o: json.Object, key: string) -> (f32, bool) {
	#partial switch v in o[key] {
	case json.Float:   return f32(v), true
	case json.Integer: return f32(v), true
	}
	return 0, false
}

@(private = "file")
d1p_ids :: proc(o: json.Object, key: string, out: ^[dynamic]string) {
	arr, ok := o[key].(json.Array)
	if !ok do return
	out^ = make([dynamic]string, 0, len(arr), context.temp_allocator)
	for v in arr do if str, is_s := v.(json.String); is_s && len(str) > 0 && len(str) < 128 do append(out, string(str))
}

DIRI1_PREFS_MAX_BYTES :: 4 << 20

diri1_prefs_read :: proc(home: string, diri1_dir: string) -> (p: Diri1_Prefs) {
	cands := [2]string{fmt.tprintf("%s/Library/Application Support/diri/prefs.json", home), ""}
	if len(diri1_dir) > 0 do cands[1] = fmt.tprintf("%s/prefs.json", diri1_dir)
	for c in cands {
		if len(c) == 0 do continue
		fi, serr := os.lstat(c, context.temp_allocator) // never follows a symlink out of 1.0's folder
		if serr != nil || fi.type != .Regular || fi.size > DIRI1_PREFS_MAX_BYTES do continue
		data, err := os.read_entire_file_from_path(c, context.temp_allocator)
		if err != nil do continue
		v, jerr := json.parse(data, allocator = context.temp_allocator)
		if jerr != nil do continue
		obj, ok := v.(json.Object)
		if !ok do continue
		p.found = true
		if b, bok := obj["statusNotifications"].(json.Boolean); bok {
			p.has_alerts = true
			p.alerts_on = b
		}
		if b, bok := obj["statusSounds"].(json.Boolean); bok {
			p.has_sounds = true
			p.sounds_on = b
		}
		#partial switch w in obj["sidebarWidth"] {
		case json.Float:
			if w > 0 && w < 10000 do p.has_sidebar_w, p.sidebar_width = true, clamp(f32(w), 192.0, 360.0)
		case json.Integer:
			if w > 0 && w < 10000 do p.has_sidebar_w, p.sidebar_width = true, clamp(f32(w), 192.0, 360.0)
		}
		tname := json_obj_str(obj, "terminalTheme", "")
		if json_obj_bool(obj, "followSystemTheme", false) do tname = json_obj_str(obj, "terminalThemeDark", tname)
		if tp, dark, tok := diri1_theme_map(tname); tok do p.has_theme, p.theme, p.theme_dark = true, tp, dark
		if wp, wok := obj["windowPlacement"].(json.Object); wok {
			x, xok := d1p_f32(wp, "x")
			y, yok := d1p_f32(wp, "y")
			w, wwok := d1p_f32(wp, "width")
			h, hok := d1p_f32(wp, "height")
			if xok && yok && wwok && hok && w >= 200 && h >= 200 && w <= 16384 && h <= 16384 && abs(x) < 100000 && abs(y) < 100000 {
				p.has_window, p.window = true, {x, y, w, h}
				switch json_obj_str(wp, "mode", "") {
				case "maximized":  p.window_mode = 1
				case "fullscreen", "fullScreen": p.window_mode = 2
				}
			}
		}
		if fs, fok := d1p_f32(obj, "terminalFontSize"); fok && term_font_clamp(fs) > 0 do p.has_font_pt, p.font_pt = true, term_font_clamp(fs)
		if ff := term_font_normalize_family(json_obj_str(obj, "terminalFontFamily", "")); len(ff) > 0 {
			p.font_family_len = copy(p.font_family_buf[:len(p.font_family_buf) - 1], ff)
			p.font_family_buf[p.font_family_len] = 0
			p.has_font_family = true
		}
		switch json_obj_str(obj, "uiLanguage", "") { // "system" stays with Odin's default
		case "en":          p.has_locale, p.locale = true, .EN
		case "es":          p.has_locale, p.locale = true, .ES
		case "zh-Hans":     p.has_locale, p.locale = true, .ZH
		case "ja", "ja-JP": p.has_locale, p.locale = true, .JA
		case "ko", "ko-KR": p.has_locale, p.locale = true, .KO
		}
		d1p_ids(obj, "sidebarPinnedSessions", &p.pinned_sessions)
		d1p_ids(obj, "sidebarPinnedProjects", &p.pinned_projects)
		d1p_ids(obj, "sidebarCollapsedProjects", &p.collapsed_ids)
		d1p_ids(obj, "sidebarProjectOrder", &p.order_ids)
		return
	}
	return
}

// Applies what was found. Returns how many settings changed.
diri1_prefs_apply :: proc(app: ^App_State, p: Diri1_Prefs) -> int {
	n := 0
	if p.has_alerts && app.alerts_on != p.alerts_on {
		app.alerts_on = p.alerts_on
		n += 1
	}
	if p.has_sounds && app.sounds_on != p.sounds_on {
		app.sounds_on = p.sounds_on
		app.notify.sounds = notify_sounds_decode("", p.sounds_on)
		n += 1
	}
	if p.has_sidebar_w && app.sidebar_width != p.sidebar_width {
		app.sidebar_width = p.sidebar_width
		n += 1
	}
	return n
}

@(private = "file")
d1p_write :: proc(path, content: string) -> bool {
	return os.write_entire_file(path, transmute([]u8)content) == nil
}

@(private = "file")
d1p_mkdir :: proc(path: string) {
	_ = os.make_directory_all(path)
}

@(private = "file")
d1p_rm :: proc(dir: string) {
	_ = os.remove_all(dir)
}

@(test)
test_diri1_prefs_read_and_apply :: proc(t: ^testing.T) {
	home := fmt.tprintf(TEST_TMP + "/diri1-prefs-test-%d", os.get_pid())
	d1p_rm(home)
	defer d1p_rm(home)
	state := fmt.tprintf("%s/Library/Application Support/Dirijor", home)
	gui := fmt.tprintf("%s/Library/Application Support/diri", home)
	d1p_mkdir(state)

	// Nothing there: nothing found, nothing applied.
	none := diri1_prefs_read(home, state)
	testing.expect(t, !none.found)

	// Only the Engine's copy: it is used.
	testing.expect(t, d1p_write(fmt.tprintf("%s/prefs.json", state), `{"statusNotifications":false,"statusSounds":true,"sidebarWidth":300}`))
	p := diri1_prefs_read(home, state)
	testing.expect(t, p.found && p.has_alerts && !p.alerts_on && p.has_sounds && p.sounds_on)
	testing.expect_value(t, p.sidebar_width, f32(300))

	// The GUI's copy wins, and out-of-range widths are clamped.
	d1p_mkdir(gui)
	gui_prefs := `{"statusNotifications":true,"statusSounds":false,"sidebarWidth":900.5,"uiLanguage":"es"}`
	testing.expect(t, d1p_write(fmt.tprintf("%s/prefs.json", gui), gui_prefs))
	p = diri1_prefs_read(home, state)
	testing.expect(t, p.alerts_on && !p.sounds_on)
	testing.expect_value(t, p.sidebar_width, f32(360))

	// Read-only: the 1.0 file is byte-for-byte unchanged.
	after, _ := os.read_entire_file_from_path(fmt.tprintf("%s/prefs.json", gui), context.temp_allocator)
	testing.expect_value(t, string(after), gui_prefs)

	// Applying twice changes nothing the second time.
	app := new(App_State)
	defer free(app)
	app.alerts_on, app.sounds_on, app.sidebar_width = true, true, 244
	app.notify.sounds = NOTIFY_DEFAULT_SOUNDS
	testing.expect_value(t, diri1_prefs_apply(app, p), 2)
	testing.expect(t, !app.sounds_on && app.notify.sounds == [NOTIFY_EVENT_COUNT]u8{})
	testing.expect_value(t, app.sidebar_width, f32(360))
	testing.expect_value(t, diri1_prefs_apply(app, p), 0)

	// A missing key leaves the Odin setting alone.
	testing.expect(t, d1p_write(fmt.tprintf("%s/prefs.json", gui), `{"uiLanguage":"en"}`))
	p = diri1_prefs_read(home, state)
	testing.expect(t, p.found && !p.has_alerts && !p.has_sounds && !p.has_sidebar_w)
	testing.expect_value(t, diri1_prefs_apply(app, p), 0)

	// Japanese and Korean language codes map cleanly.
	for tc in ([?][2]string{{"ja", "ja"}, {"ja-JP", "ja"}, {"ko", "ko"}, {"ko-KR", "ko"}}) {
		testing.expect(t, d1p_write(fmt.tprintf("%s/prefs.json", gui), fmt.tprintf(`{{"uiLanguage":"%s"}}`, tc[0])))
		lp := diri1_prefs_read(home, state)
		testing.expect(t, lp.found && lp.has_locale)
		testing.expect_value(t, lp.locale, tc[1] == "ja" ? Locale.JA : Locale.KO)
	}
}
