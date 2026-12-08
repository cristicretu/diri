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
// width. Language and theme are chosen in the welcome itself. Settings with no Odin counterpart
// (terminal font, window material, attention routes per event, open at login) stay behind; see
// docs/cutover.md.

Diri1_Prefs :: struct {
	found:         bool,
	has_alerts:    bool,
	alerts_on:     bool,
	has_sounds:    bool,
	sounds_on:     bool,
	has_sidebar_w: bool,
	sidebar_width: f32,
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
	home := fmt.tprintf("/private/tmp/diri1-prefs-test-%d", os.get_pid())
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
}
