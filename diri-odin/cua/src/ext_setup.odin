package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// BROWSER SETUP (`diri-cua browser-setup`, `diri-cua browser-status`)
//
// Setup, run by Diri when the person clicks Set up:
//   1. finds the installed Chromium-family browsers;
//   2. copies the extension to ~/Library/Application Support/Diri Odin/browser-extension
//      (a path that survives moving or updating the app);
//   3. writes the native host manifest (dev.diri.odin.json, pointing at this diri-cua) into
//      each browser's user-level NativeMessagingHosts folder. User files only: no sudo,
//      nothing outside the person's Library;
//   4. with --open, opens the extensions page of the preferred browser (the default
//      browser when it is one of them) and shows the extension folder in Finder, so
//      loading it is one drag.
// It prints one JSON object. Everything is idempotent.
//
// DIRI_CUA_SETUP_HOME replaces HOME and DIRI_CUA_APPS_DIRS (":"-separated) replaces the
// application folders, so tests never touch the person's real browsers.
// ═════════════════════════════════════════════════════════════════════════════

// Chrome Web Store extension ID once published (or DIRI_CUA_CWS_ID for staging/tests).
// Native Messaging manifests allow both the bundled unpacked ID and the store ID.
EXT_CWS_ID           :: ""

ext_cws_id :: proc(allocator := context.temp_allocator) -> string {
	if env := strings.trim_space(os.get_env("DIRI_CUA_CWS_ID", allocator)); len(env) > 0 do return env
	return EXT_CWS_ID
}

ext_cws_url :: proc(allocator := context.temp_allocator) -> string {
	id := ext_cws_id(context.temp_allocator)
	if len(id) == 0 do return ""
	return fmt.aprintf("https://chromewebstore.google.com/detail/diri/%s", id, allocator = allocator)
}

ext_is_allowed_origin :: proc(origin: string, cws_override := "") -> bool {
	if origin == EXT_ORIGIN do return true
	cws := len(cws_override) > 0 ? cws_override : ext_cws_id(context.temp_allocator)
	if len(cws) > 0 {
		if origin == fmt.tprintf("chrome-extension://%s/", cws) do return true
	}
	return false
}

Ext_Browser :: struct {
	name:    string, // shown to the person
	app:     string, // bundle name in /Applications (macOS), relative exe path (Windows), or primary binary (Linux)
	support: string, // under ~/Library/Application Support (macOS), %LOCALAPPDATA% (Windows), or ~/.config (Linux)
}

when ODIN_OS == .Windows {
	@(rodata) EXT_BROWSERS := [?]Ext_Browser{
		{"Google Chrome", "Google\\Chrome\\Application\\chrome.exe", "Google/Chrome/User Data"},
		{"Microsoft Edge", "Microsoft\\Edge\\Application\\msedge.exe", "Microsoft/Edge/User Data"},
		{"Brave", "BraveSoftware\\Brave-Browser\\Application\\brave.exe", "BraveSoftware/Brave-Browser/User Data"},
		{"Chromium", "Chromium\\Application\\chrome.exe", "Chromium/User Data"},
		{"Vivaldi", "Vivaldi\\Application\\vivaldi.exe", "Vivaldi/User Data"},
	}
} else when ODIN_OS == .Darwin {
	@(rodata) EXT_BROWSERS := [?]Ext_Browser{
		{"Google Chrome", "Google Chrome.app", "Google/Chrome"},
		{"Helium", "Helium.app", "net.imput.helium"},
		{"Arc", "Arc.app", "Arc/User Data"},
		{"Brave", "Brave Browser.app", "BraveSoftware/Brave-Browser"},
		{"Microsoft Edge", "Microsoft Edge.app", "Microsoft Edge"},
		{"Chromium", "Chromium.app", "Chromium"},
		{"Vivaldi", "Vivaldi.app", "Vivaldi"},
		{"Chrome Canary", "Google Chrome Canary.app", "Google/Chrome Canary"},
		{"Chrome Beta", "Google Chrome Beta.app", "Google/Chrome Beta"},
	}
} else {
	@(rodata) EXT_BROWSERS := [?]Ext_Browser{
		{"Google Chrome", "google-chrome", "google-chrome"},
		{"Helium", "helium", "net.imput.helium"},
		{"Chromium", "chromium", "chromium"},
		{"Brave", "brave-browser", "BraveSoftware/Brave-Browser"},
		{"Microsoft Edge", "microsoft-edge", "microsoft-edge"},
		{"Vivaldi", "vivaldi", "vivaldi"},
	}
}

ext_browser_ext_url :: proc(name: string) -> string {
	switch name {
	case "Arc": return "arc://extensions"
	case "Brave": return "brave://extensions"
	case "Microsoft Edge": return "edge://extensions"
	case "Vivaldi": return "vivaldi://extensions"
	}
	return "chrome://extensions"
}

// Human-readable name of a browser path (e.g. "/.../Safari.app" -> "Safari", "C:\...\msedge.exe" -> "Microsoft Edge").
ext_default_browser_name :: proc(default_app: string) -> string {
	p := strings.trim_right(default_app, "/\\")
	if len(p) == 0 do return ""
	when ODIN_OS == .Windows {
		pn, _ := strings.replace_all(strings.to_lower(p, context.temp_allocator), "/", "\\", context.temp_allocator)
		for b in EXT_BROWSERS {
			bn := strings.to_lower(b.app, context.temp_allocator)
			if strings.has_suffix(pn, bn) do return b.name
		}
		if s := max(strings.last_index_byte(p, '/'), strings.last_index_byte(p, '\\')); s >= 0 do p = p[s + 1:]
		if strings.has_suffix(strings.to_lower(p, context.temp_allocator), ".exe") do p = p[:len(p) - 4]
		return p
	} else {
		for b in EXT_BROWSERS do if strings.has_suffix(p, b.app) do return b.name
		if s := strings.last_index_byte(p, '/'); s >= 0 do p = p[s + 1:]
		if strings.has_suffix(p, ".app") do p = p[:len(p) - 4]
		return p
	}
}

@(private = "file")
ext_same_app_path :: proc(a, b: string) -> bool {
	if len(a) == 0 || len(b) == 0 do return false
	when ODIN_OS == .Windows {
		na, _ := strings.replace_all(strings.trim_right(a, "/\\"), "/", "\\", context.temp_allocator)
		nb, _ := strings.replace_all(strings.trim_right(b, "/\\"), "/", "\\", context.temp_allocator)
		return strings.equal_fold(na, nb)
	} else {
		return strings.trim_right(a, "/") == strings.trim_right(b, "/")
	}
}

ext_setup_home :: proc() -> string {
	if h := os.get_env("DIRI_CUA_SETUP_HOME", context.temp_allocator); len(h) > 0 do return h
	return cua_home_dir()
}

when ODIN_OS == .Windows {
	ext_win_local_appdata :: proc() -> string {
		if h := os.get_env("DIRI_CUA_SETUP_HOME", context.temp_allocator); len(h) > 0 {
			return fmt.tprintf("%s/AppData/Local", strings.trim_right(h, "\\/"))
		}
		return cua_local_appdata_dir()
	}

	ext_win_reg_subkey :: proc(b: Ext_Browser) -> string {
		switch b.name {
		case "Google Chrome":  return "Software\\Google\\Chrome\\NativeMessagingHosts\\" + EXT_HOST_NAME
		case "Microsoft Edge": return "Software\\Microsoft\\Edge\\NativeMessagingHosts\\" + EXT_HOST_NAME
		case "Brave":          return "Software\\BraveSoftware\\Brave-Browser\\NativeMessagingHosts\\" + EXT_HOST_NAME
		case "Chromium":       return "Software\\Chromium\\NativeMessagingHosts\\" + EXT_HOST_NAME
		case "Vivaldi":        return "Software\\Vivaldi\\NativeMessagingHosts\\" + EXT_HOST_NAME
		}
		return ""
	}
}

ext_linux_config_home :: proc() -> string {
	if h := os.get_env("DIRI_CUA_SETUP_HOME", context.temp_allocator); len(h) > 0 {
		return fmt.tprintf("%s/.config", strings.trim_right(h, "/"))
	}
	if xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator); len(xdg) > 0 {
		return strings.trim_right(xdg, "/")
	}
	return fmt.tprintf("%s/.config", strings.trim_right(ext_setup_home(), "/"))
}

ext_app_dirs :: proc() -> []string {
	if d := os.get_env("DIRI_CUA_APPS_DIRS", context.temp_allocator); len(d) > 0 {
		when ODIN_OS == .Windows {
			return strings.split(d, ";", context.temp_allocator)
		} else {
			return strings.split(d, ":", context.temp_allocator)
		}
	}
	when ODIN_OS == .Windows {
		dirs := make([dynamic]string, 0, 4, context.temp_allocator)
		for k in ([3]string{"ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"}) {
			if v := os.get_env(k, context.temp_allocator); len(v) > 0 do append(&dirs, strings.trim_right(v, "\\/"))
		}
		return dirs[:]
	} else when ODIN_OS == .Darwin {
		out := make([]string, 2, context.temp_allocator)
		out[0] = "/Applications"
		out[1] = fmt.tprintf("%s/Applications", ext_setup_home())
		return out
	} else {
		dirs := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&dirs, "/usr/bin", "/usr/local/bin", "/opt/google/chrome")
		if p := os.get_env("PATH", context.temp_allocator); len(p) > 0 {
			for seg in strings.split(p, ":", context.temp_allocator) {
				if len(seg) == 0 do continue
				dup := false
				for ex in dirs do if ex == seg { dup = true; break }
				if !dup do append(&dirs, seg)
			}
		}
		return dirs[:]
	}
}

@(private = "file")
ext_linux_alt_bin :: proc(app: string) -> string {
	switch app {
	case "google-chrome":  return "google-chrome-stable"
	case "chromium":       return "chromium-browser"
	case "brave-browser":  return "brave"
	case "microsoft-edge": return "microsoft-edge-stable"
	case "vivaldi":        return "vivaldi-stable"
	case "helium":         return "helium-browser"
	}
	return ""
}

// The desktop entry that opens web links ("helium.desktop"), from the mimeapps.list files in the
// order the desktop reads them; "" when none says. Read directly: status is asked every second
// while setup waits, too often to start xdg-mime.
@(private = "file")
ext_linux_default_entry :: proc() -> string {
	dirs := make([dynamic]string, 0, 16, context.temp_allocator)
	append(&dirs, ext_linux_config_home())
	if len(os.get_env("DIRI_CUA_SETUP_HOME", context.temp_allocator)) == 0 { // tests stay in their folder
		conf := os.get_env("XDG_CONFIG_DIRS", context.temp_allocator)
		for d in strings.split(len(conf) > 0 ? conf : "/etc/xdg", ":", context.temp_allocator) do append(&dirs, d)
		own := os.get_env("XDG_DATA_HOME", context.temp_allocator)
		if len(own) == 0 do own = fmt.tprintf("%s/.local/share", strings.trim_right(ext_setup_home(), "/"))
		append(&dirs, fmt.tprintf("%s/applications", own))
		data := os.get_env("XDG_DATA_DIRS", context.temp_allocator)
		for d in strings.split(len(data) > 0 ? data : "/usr/local/share:/usr/share", ":", context.temp_allocator) {
			append(&dirs, fmt.tprintf("%s/applications", d))
		}
	}
	files := make([dynamic]string, 0, 32, context.temp_allocator)
	desktops := strings.split(strings.to_lower(os.get_env("XDG_CURRENT_DESKTOP", context.temp_allocator), context.temp_allocator), ":", context.temp_allocator)
	for d in dirs {
		if !strings.has_prefix(d, "/") do continue
		for desk in desktops {
			if len(desk) == 0 do continue
			if text, err := os.read_entire_file_from_path(fmt.tprintf("%s/%s-mimeapps.list", d, desk), context.temp_allocator); err == nil do append(&files, string(text))
		}
		if text, err := os.read_entire_file_from_path(fmt.tprintf("%s/mimeapps.list", d), context.temp_allocator); err == nil do append(&files, string(text))
	}
	for kind in ([3]string{"x-scheme-handler/https", "x-scheme-handler/http", "text/html"}) {
		for text in files {
			if entry := ext_mimeapps_default(text, kind); len(entry) > 0 do return entry
		}
	}
	return ""
}

// The first app under [Default Applications] for one type in a mimeapps.list.
ext_mimeapps_default :: proc(text, kind: string) -> string {
	rest := text
	inside := false
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if strings.has_prefix(line, "[") {
			inside = line == "[Default Applications]"
			continue
		}
		eq := strings.index_byte(line, '=')
		if !inside || eq < 0 || strings.trim_space(line[:eq]) != kind do continue
		value := line[eq + 1:]
		for app in strings.split_iterator(&value, ";") {
			if a := strings.trim_space(app); len(a) > 0 do return a
		}
	}
	return ""
}

// The person's default browser: its path as `ext_browser_app_path` gives it ("" when Diri doesn't
// support it) and its name to show ("" when not known).
ext_default_browser :: proc() -> (app, name: string) {
	when ODIN_OS == .Linux {
		if entry := ext_linux_default_entry(); len(entry) > 0 {
			id := strings.trim_suffix(entry, ".desktop")
			switch id { // Flatpak and Snap name them their own way
			case "com.google.Chrome":                          id = "google-chrome"
			case "org.chromium.Chromium", "chromium_chromium": id = "chromium"
			case "com.brave.Browser", "brave_brave":           id = "brave-browser"
			case "com.microsoft.Edge":                         id = "microsoft-edge"
			case "com.vivaldi.Vivaldi":                        id = "vivaldi"
			case "firefox_firefox", "firefox-esr":             id = "firefox"
			}
			for b in EXT_BROWSERS {
				if id == b.app || id == ext_linux_alt_bin(b.app) || id == b.support do return ext_browser_app_path(b), b.name
			}
			if s := strings.last_index_byte(id, '.'); s >= 0 do id = id[s + 1:] // org.mozilla.firefox
			if len(id) == 0 do return "", ""
			return "", fmt.tprintf("%s%s", strings.to_upper(id[:1], context.temp_allocator), id[1:])
		}
	}
	buf: [2048]u8
	if n := cua_hal_default_browser_path(&buf[0], i32(len(buf))); n > 0 do app = strings.clone(string(buf[:n]), context.temp_allocator)
	return app, ext_default_browser_name(app)
}

// A browser from a Snap can't start a program outside of it, so the extension would never reach
// Diri. Ubuntu's /usr/bin/chromium-browser is a script that starts the Snap.
@(private = "file")
ext_linux_is_snap :: proc(path: string) -> bool {
	if strings.has_prefix(path, "/snap/") do return true
	if to, lerr := os.read_link(path, context.temp_allocator); lerr == nil && (strings.has_prefix(to, "/snap/") || to == "/usr/bin/snap") do return true
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil || fi.size > 16 * 1024 do return false
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	text := string(data)
	return rerr == nil && strings.has_prefix(text, "#!") && (strings.contains(text, "/snap/bin/") || strings.contains(text, "snap run "))
}

// Path of the browser's .app (macOS), exe (Windows), or executable (Linux), or "" when not installed.
ext_browser_app_path :: proc(b: Ext_Browser) -> string {
	for d in ext_app_dirs() {
		when ODIN_OS == .Windows {
			p := fmt.tprintf("%s\\%s", strings.trim_right(d, "/\\"), b.app)
			if os.exists(p) do return p
		} else when ODIN_OS == .Linux {
			p := fmt.tprintf("%s/%s", d, b.app)
			if os.exists(p) && !ext_linux_is_snap(p) do return p
			if alt := ext_linux_alt_bin(b.app); len(alt) > 0 {
				p2 := fmt.tprintf("%s/%s", d, alt)
				if os.exists(p2) && !ext_linux_is_snap(p2) do return p2
			}
		} else {
			p := fmt.tprintf("%s/%s", d, b.app)
			if os.exists(p) do return p
		}
	}
	return ""
}

ext_host_manifest_dir :: proc(b: Ext_Browser) -> string {
	when ODIN_OS == .Windows {
		return fmt.tprintf("%s/Diri Odin/NativeMessagingHosts/%s", ext_win_local_appdata(), ext_tag(b.name))
	} else when ODIN_OS == .Darwin {
		return fmt.tprintf("%s/Library/Application Support/%s/NativeMessagingHosts", ext_setup_home(), b.support)
	} else {
		return fmt.tprintf("%s/%s/NativeMessagingHosts", ext_linux_config_home(), b.support)
	}
}

ext_host_manifest_json :: proc(host_bin: string, allocator := context.temp_allocator, cws_override := "") -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"name":"` + EXT_HOST_NAME + `","description":"Diri computer use","path":`)
	write_json_string(&sb, host_bin)
	strings.write_string(&sb, `,"type":"stdio","allowed_origins":["` + EXT_ORIGIN + `"`)
	cws := len(cws_override) > 0 ? cws_override : ext_cws_id(context.temp_allocator)
	if len(cws) > 0 {
		strings.write_string(&sb, `,"chrome-extension://`)
		strings.write_string(&sb, cws)
		strings.write_string(&sb, `/"`)
	}
	strings.write_string(&sb, `]}`)
	strings.write_byte(&sb, '\n')
	return strings.to_string(sb)
}

ext_installed_extension_dir :: proc() -> string {
	when ODIN_OS == .Windows {
		la, _ := strings.replace_all(strings.trim_right(ext_win_local_appdata(), "\\/"), "/", "\\", context.temp_allocator)
		return fmt.tprintf("%s\\Diri Odin\\browser-extension", la)
	} else when ODIN_OS == .Darwin {
		return fmt.tprintf("%s/Library/Application Support/Diri Odin/browser-extension", ext_setup_home())
	} else {
		return fmt.tprintf("%s/.local/share/diri-odin/browser-extension", strings.trim_right(ext_setup_home(), "/"))
	}
}

// The extension shipped next to this binary (build/cua/browser-extension).
ext_bundled_extension_dir :: proc() -> string {
	exe := os.args[0]
	if p, err := os.get_executable_path(context.temp_allocator); err == nil do exe = p
	dir := exe
	s := max(strings.last_index_byte(dir, '/'), strings.last_index_byte(dir, '\\'))
	if s >= 0 do dir = dir[:s]
	return fmt.tprintf("%s/browser-extension", dir)
}

@(private = "file")
ext_copy_tree :: proc(src, dst: string) -> bool {
	if os.make_directory_all(dst, {.Read_User, .Write_User, .Execute_User}) != nil && !os.exists(dst) do return false
	entries, err := os.read_all_directory_by_path(src, context.temp_allocator)
	if err != nil do return false
	for fi in entries {
		to := fmt.tprintf("%s/%s", dst, fi.name)
		if fi.type == .Directory {
			if !ext_copy_tree(fi.fullpath, to) do return false
			continue
		}
		data, rerr := os.read_entire_file_from_path(fi.fullpath, context.temp_allocator)
		if rerr != nil do return false
		if os.write_entire_file(to, data) != nil do return false
	}
	return true
}

@(private = "file")
ext_write_if_changed :: proc(path, content: string) -> bool {
	if old, err := os.read_entire_file_from_path(path, context.temp_allocator); err == nil && string(old) == content do return true
	tmp := fmt.tprintf("%s.%d.tmp", path, time.time_to_unix_nano(time.now()))
	if os.write_entire_file(tmp, transmute([]u8)content) != nil do return false
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

Ext_Setup_Result :: struct {
	browsers:  [dynamic]string, // installed, host written
	failed:    [dynamic]string,
	preferred: string,
	ext_dir:   string,
	error:     string,
}

// `default_app` is the default browser's .app path ("" when unknown).
ext_setup :: proc(host_bin, bundled_ext, default_app: string) -> Ext_Setup_Result {
	r: Ext_Setup_Result
	r.browsers = make([dynamic]string, context.temp_allocator)
	r.failed = make([dynamic]string, context.temp_allocator)
	r.ext_dir = ext_installed_extension_dir()
	if !os.exists(fmt.tprintf("%s/manifest.json", bundled_ext)) {
		r.error = "the extension is missing from this copy of Diri"
		return r
	}
	if !ext_copy_tree(bundled_ext, r.ext_dir) {
		r.error = "could not copy the extension"
		return r
	}
	manifest := ext_host_manifest_json(host_bin)
	for b in EXT_BROWSERS {
		app := ext_browser_app_path(b)
		if len(app) == 0 do continue
		dir := ext_host_manifest_dir(b)
		if os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) != nil && !os.exists(dir) {
			append(&r.failed, b.name)
			continue
		}
		manifest_path := fmt.tprintf("%s/%s.json", dir, EXT_HOST_NAME)
		if !ext_write_if_changed(manifest_path, manifest) {
			append(&r.failed, b.name)
			continue
		}
		when ODIN_OS == .Windows {
			// Register in HKCU unless running in isolated test mode (DIRI_CUA_SETUP_HOME set).
			if len(os.get_env("DIRI_CUA_SETUP_HOME", context.temp_allocator)) == 0 {
				if subkey := ext_win_reg_subkey(b); len(subkey) > 0 {
					win_path, _ := strings.replace_all(manifest_path, "/", "\\", context.temp_allocator)
					_ = cua_win_reg_set_nmh(
						strings.clone_to_cstring(subkey, context.temp_allocator),
						strings.clone_to_cstring(win_path, context.temp_allocator),
					)
				}
			}
		}
		append(&r.browsers, b.name)
		if len(r.preferred) == 0 do r.preferred = b.name
		if ext_same_app_path(default_app, app) do r.preferred = b.name
	}
	if len(r.browsers) == 0 && len(r.error) == 0 do r.error = ODIN_OS == .Darwin ? "no supported browser found (Chrome, Helium, Arc, Brave, Edge, Chromium or Vivaldi)" : ODIN_OS == .Windows ? "no supported browser found (Chrome, Edge, Brave, Chromium or Vivaldi)" : "no supported browser found (Chrome, Helium, Brave, Edge, Chromium or Vivaldi)"
	return r
}

ext_setup_json :: proc(r: Ext_Setup_Result, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"ok":`)
	strings.write_string(&sb, len(r.error) == 0 ? "true" : "false")
	strings.write_string(&sb, `,"browsers":[`)
	for b, i in r.browsers {
		if i > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, b)
	}
	strings.write_string(&sb, `],"preferred":`)
	write_json_string(&sb, r.preferred)
	strings.write_string(&sb, `,"ext_url":`)
	write_json_string(&sb, ext_browser_ext_url(r.preferred))
	strings.write_string(&sb, `,"extension_dir":`)
	write_json_string(&sb, r.ext_dir)
	strings.write_string(&sb, `,"extension_id":"` + EXT_ID + `"`)
	if cws := ext_cws_url(context.temp_allocator); len(cws) > 0 {
		strings.write_string(&sb, `,"cws_url":`)
		write_json_string(&sb, cws)
	}
	if len(r.error) > 0 {
		strings.write_string(&sb, `,"error":`)
		write_json_string(&sb, r.error)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Whether setup ran for any installed browser (a host manifest exists).
ext_setup_done :: proc() -> bool {
	for b in EXT_BROWSERS {
		if len(ext_browser_app_path(b)) == 0 do continue
		if os.exists(fmt.tprintf("%s/%s.json", ext_host_manifest_dir(b), EXT_HOST_NAME)) do return true
	}
	return false
}

ext_any_browser_installed :: proc() -> bool {
	for b in EXT_BROWSERS do if len(ext_browser_app_path(b)) > 0 do return true
	return false
}

// "Not now" on the setup card: web tasks stop asking until setup runs from Settings.
ext_declined_path :: proc() -> string {
	return fmt.tprintf("%s/declined", ext_bridge_dir())
}

// Opens the browser's extensions page (or Chrome Web Store once published) and highlights the
// extension *folder* itself in Finder (never manifest.json, which Chrome rejects on drop).
ext_open_install_page :: proc(r: Ext_Setup_Result) {
	app := ""
	url := "chrome://extensions"
	for b in EXT_BROWSERS {
		if b.name == r.preferred {
			app = ext_browser_app_path(b)
			url = ext_browser_ext_url(b.name)
			break
		}
	}
	cws := ext_cws_url(context.temp_allocator)
	if len(cws) > 0 do url = cws
	when ODIN_OS == .Windows {
		if len(app) > 0 do _ = ext_start({app, url})
		else if len(cws) > 0 do _ = ext_start({"explorer.exe", cws})
		if len(cws) == 0 {
			win_dir, _ := strings.replace_all(r.ext_dir, "/", "\\", context.temp_allocator)
			_ = ext_start({"explorer.exe", win_dir})
		}
	} else when ODIN_OS == .Darwin {
		if len(app) > 0 do _ = ext_run({"/usr/bin/open", "-a", app, url})
		else if len(cws) > 0 do _ = ext_run({"/usr/bin/open", cws})
		if len(cws) == 0 do _ = ext_run({"/usr/bin/open", "-R", r.ext_dir})
	} else {
		if len(app) > 0 do _ = ext_start({app, url})
		else if len(cws) > 0 do _ = ext_start({"xdg-open", cws})
		if len(cws) == 0 do _ = ext_start({"xdg-open", r.ext_dir})
	}
}

// Starts it and goes on. A browser that wasn't running stays in the foreground on Linux and
// Windows for as long as it is open, where macOS's `open` returns at once.
ext_start :: proc(argv: []string) -> bool {
	when ODIN_OS == .Linux {
		c := make([dynamic]cstring, 0, len(argv) + 1, context.temp_allocator)
		for a in argv do append(&c, strings.clone_to_cstring(a, context.temp_allocator))
		append(&c, nil)
		return cua_linux_start(raw_data(c))
	} else when ODIN_OS == .Windows {
		devnull, _ := os.open(cua_devnull_path(), {.Read, .Write})
		defer if devnull != nil do os.close(devnull)
		p, err := os.process_start(os.Process_Desc{command = argv, stdin = devnull, stdout = devnull, stderr = devnull})
		if err != nil do return false
		cua_win_close_process_handle(p.handle)
		return true
	} else do return ext_run(argv)
}

ext_run :: proc(argv: []string) -> bool {
	devnull, _ := os.open(cua_devnull_path(), {.Read, .Write})
	defer if devnull != nil do os.close(devnull)
	p, err := os.process_start(os.Process_Desc{command = argv, stdin = devnull, stdout = devnull, stderr = devnull})
	if err != nil do return false
	st, _ := os.process_wait(p, 10 * time.Second)
	return st.exited && st.exit_code == 0
}

// Status for Settings, Computer Use onboarding, & diagnostics.
ext_status_json :: proc(allocator := context.temp_allocator) -> string {
	connected := ext_connect()
	prof, prof_dir := ext_connected_profile()
	def_app, def_name := ext_default_browser()
	preferred := ""
	installed := make([dynamic]string, 0, len(EXT_BROWSERS), context.temp_allocator)
	for b in EXT_BROWSERS {
		app := ext_browser_app_path(b)
		if len(app) == 0 do continue
		append(&installed, b.name)
		if len(preferred) == 0 do preferred = b.name
		if ext_same_app_path(def_app, app) do preferred = b.name
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	fmt.sbprintf(&sb, `{{"connected":%s,"set_up":%s,"browser":`, connected ? "true" : "false", ext_setup_done() ? "true" : "false")
	write_json_string(&sb, connected ? ext_connected_browser() : "")
	strings.write_string(&sb, `,"preferred":`)
	write_json_string(&sb, preferred)
	strings.write_string(&sb, `,"default_browser":`)
	write_json_string(&sb, def_name)
	strings.write_string(&sb, `,"ext_url":`)
	write_json_string(&sb, ext_browser_ext_url(preferred))
	strings.write_string(&sb, `,"extension_dir":`)
	write_json_string(&sb, ext_installed_extension_dir())
	strings.write_string(&sb, `,"cws_url":`)
	write_json_string(&sb, ext_cws_url(context.temp_allocator))
	strings.write_string(&sb, `,"browsers":[`)
	for b, i in installed {
		if i > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, b)
	}
	strings.write_string(&sb, `],"profile":`)
	write_json_string(&sb, prof)
	strings.write_string(&sb, `,"profile_dir":`)
	write_json_string(&sb, prof_dir)
	strings.write_string(&sb, `,"profiles":[`)
	emitted := 0
	for &c in g_ext_pool.conns {
		if !c.open do continue
		if emitted > 0 do strings.write_byte(&sb, ',')
		emitted += 1
		strings.write_string(&sb, `{"browser":`)
		write_json_string(&sb, c.browser)
		strings.write_string(&sb, `,"profile":`)
		write_json_string(&sb, c.profile)
		strings.write_string(&sb, `,"profile_dir":`)
		write_json_string(&sb, c.profile_dir)
		strings.write_string(&sb, `,"version":`)
		write_json_string(&sb, c.version)
		strings.write_string(&sb, `,"outdated":`)
		strings.write_string(&sb, c.outdated ? "true" : "false")
		strings.write_string(&sb, `,"host_stale":`)
		strings.write_string(&sb, c.host_stale ? "true" : "false")
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `],"expected_ext_version":"` + EXT_EXPECTED_VERSION + `"}`)
	return strings.to_string(sb)
}

// Called by cua_open when a web task finds no extension. Asks once per chat whether to set
// up the person's browser; on yes, Diri runs setup and this waits (up to 5 minutes) for the
// extension to connect, then the task continues there. Returns true when it connected.
@(private = "file")
g_setup_asked: bool

ext_offer_setup :: proc() -> bool {
	if g_setup_asked || ext_setup_done() || !ext_any_browser_installed() || os.exists(ext_declined_path()) do return false
	if len(cua_ask_thread()) == 0 do return false
	g_setup_asked = true
	trace_scope(.Ask)
	allow, why := cua_ask("setup", "", "")
	if !allow {
		if len(why) == 0 && ext_ensure_dir(ext_bridge_dir()) do _ = os.write_entire_file(ext_declined_path(), transmute([]u8)string("1\n"))
		return false
	}
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 300 {
		if ext_connect() do return true
		time.sleep(500 * time.Millisecond) // only while a web task waits on the person
	}
	return false
}

// Setup wrote this binary's path into the browsers' files. When that copy of Diri is gone (an old
// "Diri Odin.app" deleted after the app became diri.app), point them here. Files that still lead
// to a copy that exists, and browsers that were never set up, are left alone. The extension
// folder setup copied is brought up to the one this copy ships. Returns how many files changed.
ext_repair :: proc() -> int {
	host := os.args[0]
	if p, err := os.get_executable_path(context.temp_allocator); err == nil do host = p
	return ext_repair_to(host, ext_bundled_extension_dir())
}

ext_versioned_copy :: proc(path: string) -> bool {
	when ODIN_OS == .Linux {
		return strings.has_prefix(path, "/nix/store/") || strings.contains(path, "/diri-odin/appimage/")
	} else when ODIN_OS == .Windows {
		low := strings.to_lower(path, context.temp_allocator)
		return strings.contains(low, "\\diri\\versions\\") || strings.contains(low, "/diri/versions/")
	} else {
		return false
	}
}

ext_repair_to :: proc(host_bin: string, bundled_ext := "") -> (n: int) {
	if len(bundled_ext) > 0 && ext_refresh_installed(bundled_ext, ext_installed_extension_dir()) do n += 1
	for b in EXT_BROWSERS {
		path := fmt.tprintf("%s/%s.json", ext_host_manifest_dir(b), EXT_HOST_NAME)
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil do continue
		v, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do continue
		o := v.(json.Object) or_continue
		target := o["path"].(json.String) or_continue
		// Nix and the AppImage keep every version in a folder of its own and delete it later: the
		// old one is still there today, and would leave the browser without a host then.
		if target == host_bin || (os.exists(target) && !(ext_versioned_copy(target) && ext_versioned_copy(host_bin))) do continue
		if ext_write_if_changed(path, ext_host_manifest_json(host_bin)) do n += 1
	}
	return
}

@(private = "file")
ext_tree_differs :: proc(src, dst: string) -> bool {
	entries, err := os.read_all_directory_by_path(src, context.temp_allocator)
	if err != nil do return false
	for fi in entries {
		to := fmt.tprintf("%s/%s", dst, fi.name)
		if fi.type == .Directory {
			if ext_tree_differs(fi.fullpath, to) do return true
			continue
		}
		a, aerr := os.read_entire_file_from_path(fi.fullpath, context.temp_allocator)
		if aerr != nil do continue
		b, berr := os.read_entire_file_from_path(to, context.temp_allocator)
		if berr != nil || string(a) != string(b) do return true
	}
	return false
}

// Brings the extension folder setup copied up to the one this copy of Diri ships, so an
// unpacked extension picks up the new files on its next reload. Only Diri's own folder is
// written, and only after setup made it. Returns true when files changed.
ext_refresh_installed :: proc(bundled, installed: string) -> bool {
	if !os.exists(fmt.tprintf("%s/manifest.json", bundled)) || !os.exists(fmt.tprintf("%s/manifest.json", installed)) do return false
	if ext_version_older(ext_manifest_version(bundled), ext_manifest_version(installed)) do return false // an older copy of Diri
	if !ext_tree_differs(bundled, installed) do return false
	return ext_copy_tree(bundled, installed)
}

ext_manifest_version :: proc(dir: string) -> string {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/manifest.json", dir), context.temp_allocator)
	if err != nil do return ""
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return ""
	o, _ := v.(json.Object)
	return ext_obj_str(o, "version")
}

// The browser a native host reported ("Helium", "Google Chrome", "Brave Browser").
ext_browser_by_name :: proc(app: string) -> (Ext_Browser, bool) {
	if len(app) == 0 do return {}, false
	for b in EXT_BROWSERS {
		if strings.equal_fold(b.name, app) || strings.equal_fold(strings.trim_suffix(b.app, ".app"), app) {
			return b, true
		}
	}
	low := strings.to_lower(app, context.temp_allocator)
	for b in EXT_BROWSERS {
		if strings.contains(low, strings.to_lower(b.name, context.temp_allocator)) {
			return b, true
		}
	}
	return {}, false
}

Ext_Profile_Info :: struct {
	browser: string,
	dir:     string, // "Default", "Profile 1"
	name:    string, // "Work"
}

// The profiles in `<user_dir>/Local State` (`profile.info_cache`), in temp memory.
ext_local_state_profiles :: proc(user_dir, browser: string) -> []Ext_Profile_Info {
	profs := make([dynamic]Ext_Profile_Info, 0, 8, context.temp_allocator)
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/Local State", user_dir), context.temp_allocator)
	if err != nil do return profs[:]
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return profs[:]
	o, _ := v.(json.Object)
	po, _ := o["profile"].(json.Object)
	cache, _ := po["info_cache"].(json.Object)
	for dir, info_v in cache {
		name := dir
		if io, ok := info_v.(json.Object); ok {
			if n := ext_obj_str(io, "name"); len(n) > 0 do name = n
			else if n2 := ext_obj_str(io, "gaia_name"); len(n2) > 0 do name = n2
			else if n3 := ext_obj_str(io, "user_name"); len(n3) > 0 do name = n3
		}
		append(&profs, Ext_Profile_Info{browser = browser, dir = dir, name = name})
	}
	return profs[:]
}

// Tests replace the launch so no real browser opens.
@(thread_local) g_ext_test_launch: proc(browser, profile_dir: string) -> bool

// Opens a window for one profile of a browser that is already running: Chromium hands the
// command line to the running browser, which opens that profile. The browser may come to the
// front; callers put the person's app back.
ext_launch_profile :: proc(browser, profile_dir: string) -> bool {
	if g_ext_test_launch != nil do return g_ext_test_launch(browser, profile_dir)
	b, found := ext_browser_by_name(browser)
	if !found do return false
	app := ext_browser_app_path(b)
	if len(app) == 0 do return false
	arg := fmt.tprintf("--profile-directory=%s", profile_dir)
	when ODIN_OS == .Darwin {
		return ext_run({"/usr/bin/open", "-n", "-g", "-a", app, "--args", arg})
	} else {
		return ext_start({app, arg})
	}
}

// `diri-cua browser-setup [--open] [--browser <name>]`
ext_setup_main :: proc(open_page: bool, browser_override := "") -> int {
	host := os.args[0]
	if p, err := os.get_executable_path(context.temp_allocator); err == nil do host = p
	default_app, _ := ext_default_browser()
	r := ext_setup(host, ext_bundled_extension_dir(), default_app)
	if len(browser_override) > 0 {
		for b in r.browsers {
			if b == browser_override {
				r.preferred = b
				break
			}
		}
	}
	if len(r.error) == 0 {
		_ = os.remove(ext_declined_path())
		if open_page do ext_open_install_page(r)
	}
	fmt.println(ext_setup_json(r))
	return len(r.error) == 0 ? 0 : 1
}
