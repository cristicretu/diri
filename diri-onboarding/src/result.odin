package onboarding

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import diri "../../diri-odin/src"

// The onboarding's only output: ~/.diri-onboarding/result.json. Contract in
// ../RESULT_CONTRACT.md. Diri Odin reads it on its next launch; this program never writes
// anywhere else.

RESULT_VERSION :: 1

Start_In :: enum u8 {
	Chat,
	Terminal,
}

Cu_Choice :: enum u8 {
	Unset,
	Set_Up,
	Not_Now,
}

Choices :: struct {
	preset:        diri.Theme_Preset,
	mode:          diri.Theme_Mode,
	custom:        bool,              // a theme made in the editor is selected
	custom_theme:  diri.Custom_Theme, // valid when custom_count > 0
	custom_count:  int,
	sidebar_right: bool,
	compact:       bool,
	locale:        diri.Locale,
	start_in:      Start_In,
	computer_use:  Cu_Choice,
	import_on:     [Source]bool,
}

choices_default :: proc() -> Choices {
	c := Choices{mode = .Auto, import_on = {.Diri1 = true, .History = true, .Herdr = true}}
	return c
}

@(private = "file")
mode_key :: proc(m: diri.Theme_Mode) -> string {
	switch m {
	case .Auto:  return "auto"
	case .Light: return "light"
	case .Dark:  return "dark"
	}
	return "auto"
}

// The custom theme as one entry of Diri Odin's themes.json, written by Odin's own writer.
@(private = "file")
custom_theme_json :: proc(sb: ^strings.Builder, ct: ^diri.Custom_Theme) {
	st := new(diri.Theme_Store, context.temp_allocator)
	st.items[0] = ct^
	st.count = 1
	st.selected = 0
	inner := strings.builder_make(context.temp_allocator)
	diri.themes_write_json(&inner, st)
	s := strings.to_string(inner)
	// {"version":1,"selected":"..","auto":..,"themes":[ENTRY]}\n  ->  ENTRY
	a := strings.index(s, `"themes":[`)
	b := strings.last_index(s, "]}")
	if a < 0 || b < 0 {
		strings.write_string(sb, "null")
		return
	}
	strings.write_string(sb, s[a + len(`"themes":[`):b])
}

result_json :: proc(c: ^Choices, plan: ^Plan, completed: bool, now_unix: i64, allocator := context.allocator) -> string {
	sb := strings.builder_make(allocator)
	w := &sb
	fmt.sbprintf(w, `{{"version":%d,"written_at":%d,"completed":%s,`, RESULT_VERSION, now_unix, completed ? "true" : "false")

	// prefs: the same keys and value ranges as Diri Odin's Store_Prefs JSON (state_store.odin).
	dark := c.mode == .Dark
	fmt.sbprintf(w, `"prefs":{{"theme_preset":%d,"theme_auto":%s,"dark_mode":%s,"theme_id":`,
		int(c.preset), (!c.custom && c.mode == .Auto) ? "true" : "false", dark ? "true" : "false")
	if c.custom && c.custom_count > 0 {
		diri.json_write_str(w, string(c.custom_theme.id[:c.custom_theme.id_len]))
	} else {
		strings.write_string(w, `""`)
	}
	fmt.sbprintf(w, `,"sidebar_side":%d,"size_tier":%d,"locale":%d}},`, c.sidebar_right ? 1 : 0, c.compact ? 1 : 0, int(c.locale))
	fmt.sbprintf(w, `"appearance":"%s",`, mode_key(c.mode))

	strings.write_string(w, `"custom_theme":`)
	if c.custom_count > 0 {
		custom_theme_json(w, &c.custom_theme)
	} else {
		strings.write_string(w, "null")
	}
	fmt.sbprintf(w, `,"start_in":"%s"`, c.start_in == .Terminal ? "terminal" : "chat")
	cu := ""
	switch c.computer_use {
	case .Unset:   cu = ""
	case .Set_Up:  cu = "set_up"
	case .Not_Now: cu = "not_now"
	}
	fmt.sbprintf(w, `,"computer_use":"%s"`, cu)
	strings.write_string(w, `,"import":`)
	plan_json(w, plan, c.import_on)
	strings.write_string(w, "}\n")
	return strings.to_string(sb)
}

// Writes result.json under `ob_dir` (0700 dir, atomic tmp + rename). Never anywhere else.
result_write :: proc(ob_dir: string, c: ^Choices, plan: ^Plan, completed: bool) -> bool {
	if len(ob_dir) == 0 do return false
	cdir := strings.clone_to_cstring(ob_dir, context.temp_allocator)
	diri.diri_posix_mkdir_0700(cdir)
	body := result_json(c, plan, completed, diri.diri_now_unix(), context.temp_allocator)
	cpath := strings.clone_to_cstring(fmt.tprintf("%s/result.json", ob_dir), context.temp_allocator)
	return diri.diri_atomic_write_file(cpath, raw_data(body), i32(len(body))) == 0
}

// Reads choices back (replay starts from the last answers). Imports are not restored: a replay
// looks at the Mac again.
result_parse :: proc(data: []u8, c: ^Choices) -> bool {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return false
	root, ok := val.(json.Object)
	if !ok do return false
	if diri.json_obj_int(root, "version", 0) != RESULT_VERSION do return false
	prefs, pok := root["prefs"].(json.Object)
	if !pok do return false
	c.preset = diri.Theme_Preset(clamp(diri.json_obj_int(prefs, "theme_preset", 0), 0, 5))
	c.sidebar_right = diri.json_obj_int(prefs, "sidebar_side", 0) == 1
	c.compact = diri.json_obj_int(prefs, "size_tier", 0) == 1
	c.locale = diri.Locale(clamp(diri.json_obj_int(prefs, "locale", 0), 0, 2))
	switch diri.json_obj_str(root, "appearance", "auto") {
	case "light": c.mode = .Light
	case "dark":  c.mode = .Dark
	case:         c.mode = .Auto
	}
	c.start_in = diri.json_obj_str(root, "start_in", "chat") == "terminal" ? .Terminal : .Chat
	switch diri.json_obj_str(root, "computer_use", "") {
	case "set_up":  c.computer_use = .Set_Up
	case "not_now": c.computer_use = .Not_Now
	case:           c.computer_use = .Unset
	}
	c.custom = false
	c.custom_count = 0
	if _, has := root["custom_theme"].(json.Object); has {
		// Reuse Odin's own parser: wrap the raw entry as a one-theme themes.json.
		if raw, rok := raw_object_after(string(data), `"custom_theme":`); rok {
			st := new(diri.Theme_Store, context.temp_allocator)
			wrapped := fmt.tprintf(`{{"version":1,"selected":"","themes":[%s]}}`, raw)
			if diri.themes_parse(transmute([]u8)wrapped, st) && st.count == 1 {
				c.custom_theme = st.items[0]
				c.custom_count = 1
				c.custom = len(diri.json_obj_str(prefs, "theme_id", "")) > 0
			}
		}
	}
	return true
}

result_load :: proc(ob_dir: string, c: ^Choices) -> bool {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/result.json", ob_dir), context.temp_allocator)
	if err != nil do return false
	return result_parse(data, c)
}

// The text of the JSON object that follows `key` (balanced braces, strings respected).
raw_object_after :: proc(text, key: string) -> (string, bool) {
	k := strings.index(text, key)
	if k < 0 do return "", false
	i := k + len(key)
	for i < len(text) && (text[i] == ' ' || text[i] == '\n') do i += 1
	if i >= len(text) || text[i] != '{' do return "", false
	depth := 0
	in_str := false
	for j in i ..< len(text) {
		ch := text[j]
		if in_str {
			if ch == '\\' do continue
			if ch == '"' && text[j - 1] != '\\' do in_str = false
			continue
		}
		switch ch {
		case '"': in_str = true
		case '{': depth += 1
		case '}':
			depth -= 1
			if depth == 0 do return text[i:j + 1], true
		}
	}
	return "", false
}
