package diri

// Declarative OS Skin Plugins (`manifest.json` -> `"skin": "skin.json"`).
//
// A skin plugin requires zero permissions and spawns no JavaScript process: Diri reads and
// validates its `skin.json` once when `lock.json` changes, turns it into a `Skin_Spec` +
// `Skin_Plugin_Palette`, and renders every surface natively at full GPU frame rate.
// Third-party GitHub/folder skin plugins (`diri --plugin add owner/repo`) flow through this
// registry and share the exact same declarative `skin.json` format as Diri's built-in skins.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

SKIN_PLUGIN_MAX            :: 32
SKIN_PLUGIN_SCHEMA_VERSION :: 1

Skin_Plugin_Palette :: struct {
	dark:           bool,
	surfaces:       [8]Color,
	border:         Color,
	border_strong:  Color,
	hover_fill:     Color,
	active_fill:    Color,
	pressed_fill:   Color,
	text:           Color,
	text_secondary: Color,
	text_muted:     Color,
	primary_bg:     Color,
	primary_fg:     Color,
	tooltip_bg:     Color,
	tooltip_fg:     Color,
	status_active:  Color,
	status_waiting: Color,
	status_ready:   Color,
	tok:            [Theme_Tok]Color,
	term_ansi:      [16]u32,
	has_term_ansi:  bool,
}

Skin_Plugin_Entry :: struct {
	plugin_id: string,
	spec:      Skin_Spec,
	palette:   Skin_Plugin_Palette,
}

Skin_Plugin_Registry :: struct {
	entries: [dynamic]Skin_Plugin_Entry,
	stamp:   Plugin_Lock_Stamp,
	loaded:  bool,
	rev:     u32,
}

g_skin_plugins: Skin_Plugin_Registry

SKIN_PLUGIN_FONTS :: 4

// The font files a skin brings along: `"fonts": ["fonts/Name-Regular.ttf", ...]` in skin.json.
@(private = "file")
skin_json_fonts :: proc(obj: json.Object) -> (out: [SKIN_PLUGIN_FONTS]string, n: int, ok: bool) {
	v, has := obj["fonts"]
	if !has do return out, 0, true
	arr, is_arr := v.(json.Array)
	if !is_arr || len(arr) > SKIN_PLUGIN_FONTS do return
	for item in arr {
		s, is_s := item.(json.String)
		if !is_s || !plugin_validate_rel_path(s) do return
		if !strings.has_suffix(s, ".ttf") && !strings.has_suffix(s, ".otf") do return
		out[n] = s
		n += 1
	}
	return out, n, true
}

// Hands the platform the fonts of a skin whose files were just checked against lock.json.
@(private = "file")
skin_plugin_add_fonts :: proc(files: []Plugin_File, data: []u8) {
	when !ODIN_TEST {
		val, _ := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
		obj, is_obj := val.(json.Object)
		if !is_obj do return
		fonts, n, _ := skin_json_fonts(obj)
		for rel in fonts[:n] {
			if font, has := plugin_file(files, rel); has && len(font) > 0 do _ = diri_os_add_ui_font(raw_data(font), i32(len(font)))
		}
	}
}

@(private = "file")
skin_plugin_entry_destroy :: proc(e: ^Skin_Plugin_Entry) {
	alloc := runtime.heap_allocator()
	delete(e.plugin_id, alloc)
	delete(e.spec.name, alloc)
	delete(e.spec.ui_font, alloc)
	e^ = {}
}

skin_plugins_clear :: proc() {
	for &e in g_skin_plugins.entries do skin_plugin_entry_destroy(&e)
	clear(&g_skin_plugins.entries)
	g_skin_plugins.loaded = false
	g_skin_plugins.stamp = {}
	g_skin_plugins.rev += 1
}

// Parses "#RGB", "#RRGGBB", or "#RRGGBBAA" into a normalized RGBA Color.
skin_parse_hex_color :: proc(raw: string) -> (c: Color, ok: bool) {
	s := strings.trim_space(raw)
	if !strings.has_prefix(s, "#") do return {}, false
	hex := s[1:]
	switch len(hex) {
	case 3:
		r, rok := strconv.parse_u64(hex[0:1], 16)
		g, gok := strconv.parse_u64(hex[1:2], 16)
		b, bok := strconv.parse_u64(hex[2:3], 16)
		if !rok || !gok || !bok do return {}, false
		return Color{f32(r * 17) / 255.0, f32(g * 17) / 255.0, f32(b * 17) / 255.0, 1.0}, true
	case 6:
		v, vok := strconv.parse_u64(hex, 16)
		if !vok do return {}, false
		return rgba_hex(u32(v), 1.0), true
	case 8:
		v, vok := strconv.parse_u64(hex, 16)
		if !vok do return {}, false
		rgb := u32(v >> 8)
		a := f32(v & 0xFF) / 255.0
		return rgba_hex(rgb, a), true
	}
	return {}, false
}

@(private = "file")
skin_json_color :: proc(obj: json.Object, key: string, fallback: Color) -> (Color, bool) {
	v, has := obj[key]
	if !has do return fallback, true
	s, is_s := v.(json.String)
	if !is_s do return fallback, false
	c, ok := skin_parse_hex_color(s)
	if !ok do return fallback, false
	return c, true
}

@(private = "file")
skin_parse_surface_material :: proc(s: string) -> (Skin_Surface_Material, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "flat":           return .Flat, true
	case "aqua_pinstripe":     return .Aqua_Pinstripe, true
	case "classic_bevel":      return .Classic_Bevel, true
	case "aero_glass":         return .Aero_Glass, true
	case "ios6_linen":         return .IOS6_Linen, true
	case "blades":             return .Blades, true
	case "luna":               return .Luna, true
	}
	return .Flat, false
}

@(private = "file")
skin_parse_button_style :: proc(s: string) -> (Skin_Button_Style, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "flat":           return .Flat, true
	case "aqua_gel":           return .Aqua_Gel, true
	case "classic_3d_bevel":   return .Classic_3D_Bevel, true
	case "aero_split":         return .Aero_Split, true
	case "ios6_bezel":         return .IOS6_Bezel, true
	case "blades_gloss":       return .Blades_Gloss, true
	case "luna_push":          return .Luna_Push, true
	}
	return .Flat, false
}

@(private = "file")
skin_parse_input_style :: proc(s: string) -> (Skin_Input_Style, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "flat":           return .Flat, true
	case "inset_bevel":        return .Inset_Bevel, true
	case "classic_sunken":     return .Classic_Sunken, true
	case "aero_box":           return .Aero_Box, true
	case "ios6_field":         return .IOS6_Field, true
	case "blades_field":       return .Blades_Field, true
	case "luna_box":           return .Luna_Box, true
	}
	return .Flat, false
}

@(private = "file")
skin_parse_scrollbar_style :: proc(s: string) -> (Skin_Scrollbar_Style, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "overlay":        return .Overlay, true
	case "aqua_gel_track":     return .Aqua_Gel_Track, true
	case "classic_3d_track":   return .Classic_3D_Track, true
	case "aero_track":         return .Aero_Track, true
	case "luna_track":         return .Luna_Track, true
	}
	return .Overlay, false
}

@(private = "file")
skin_parse_progress_style :: proc(s: string) -> (Skin_Progress_Style, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "matrix_dots":    return .Matrix_Dots, true
	case "aqua_barber_pole":   return .Aqua_Barber_Pole, true
	case "classic_blocks":     return .Classic_Blocks, true
	case "aero_green_sweep":   return .Aero_Green_Sweep, true
	case "blades_tube":        return .Blades_Tube, true
	case "luna_blocks":        return .Luna_Blocks, true
	}
	return .Matrix_Dots, false
}

@(private = "file")
skin_parse_selection_style :: proc(s: string) -> (Skin_Selection_Style, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "pill":           return .Pill, true
	case "full_row_gloss":     return .Full_Row_Gloss, true
	case "classic_solid":      return .Classic_Solid, true
	case "aero_glass_row":     return .Aero_Glass_Row, true
	case "blades_light":       return .Blades_Light, true
	}
	return .Pill, false
}

@(private = "file")
skin_parse_traffic_style :: proc(s: string) -> (Skin_Traffic_Style, bool) {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "", "native_os":      return .Native_OS, true
	case "aqua_orb":           return .Aqua_Orb, true
	case "classic_win95":      return .Classic_Win95, true
	case "aero_caption":       return .Aero_Caption, true
	case "blades_orb":         return .Blades_Orb, true
	case "luna_caption":       return .Luna_Caption, true
	}
	return .Native_OS, false
}

// Parses a plugin's `skin.json` into a declarative `Skin_Spec` + `Skin_Plugin_Palette`.
// Returns temp-allocated strings in `spec.name`/`spec.ui_font` unless caller clones them.
skin_plugin_parse :: proc(plugin_id, fallback_name: string, data: []u8) -> (spec: Skin_Spec, pal: Skin_Plugin_Palette, ok: bool, err: string) {
	if len(data) == 0 || len(data) > 64 << 10 do return {}, {}, false, "skin.json is empty or larger than 64 KB"
	val, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	obj, is_obj := val.(json.Object)
	if perr != .None || !is_obj do return {}, {}, false, "skin.json must be a JSON object"

	if sv_val, has_ver := obj["schema_version"]; has_ver {
		ver: i64
		#partial switch v in sv_val {
		case json.Integer: ver = v
		case json.Float:   ver = i64(v)
		case: return {}, {}, false, "skin.json: \"schema_version\" must be an integer"
		}
		if ver < 1 do return {}, {}, false, "skin.json: invalid schema_version"
		if ver > SKIN_PLUGIN_SCHEMA_VERSION {
			return {}, {}, false, fmt.tprintf("skin.json: schema_version %d requires a newer version of Diri", ver)
		}
	}

	// Start from Default geometry & safe light palette defaults so partial JSON stays valid.
	spec = SKIN_SPECS[.Default]
	spec.id = .Plugin
	name := plugin_clean_text(json_obj_str(obj, "name"), 48)
	if len(name) == 0 do name = plugin_clean_text(fallback_name, 48)
	if len(name) == 0 do name = plugin_id
	spec.name = name
	spec.ui_font = plugin_clean_text(json_obj_str(obj, "ui_font"), 64)
	spec.title_font = plugin_clean_text(json_obj_str(obj, "title_font"), 64)
	if _, _, fonts_ok := skin_json_fonts(obj); !fonts_ok do return {}, {}, false, "skin.json: \"fonts\" must list up to 4 .ttf or .otf files in the plugin's folder"
	if sv, has_sv := obj["screensaver"]; has_sv {
		s, is_s := sv.(json.String)
		if !is_s do return {}, {}, false, "skin.json: \"screensaver\" must be a string"
		switch strings.to_lower(s, context.temp_allocator) {
		case "", "default", "diri_ribbon": spec.screensaver = .Diri_Ribbon
		case "aqua_flurry", "flurry":      spec.screensaver = .Aqua_Flurry
		case "win95_mystify", "mystify":   spec.screensaver = .Win95_Mystify
		case "win95_starfield", "starfield": spec.screensaver = .Win95_Starfield
		case "win7_bubbles", "bubbles":    spec.screensaver = .Win7_Bubbles
		case: return {}, {}, false, fmt.tprintf("skin.json: unknown screensaver \"%s\"", s)
		}
	}
	spec.opaque_window = json_obj_bool(obj, "opaque_window", true)
	spec.owns_palette = json_obj_bool(obj, "owns_palette", true)
	spec.flush_sheet = json_obj_bool(obj, "flush_sheet", true)
	spec.always_scrollbars = json_obj_bool(obj, "always_scrollbars", false)
	spec.etched_chrome_text = json_obj_bool(obj, "etched_chrome_text", false)
	spec.pulse_primary_btn = json_obj_bool(obj, "pulse_primary_btn", false)
	spec.centered_titles = json_obj_bool(obj, "centered_titles", false)

	if mats, has := obj["materials"]; has {
		mo, is_mo := mats.(json.Object)
		if !is_mo do return {}, {}, false, "skin.json: \"materials\" must be an object"
		mok: bool
		if s := json_obj_str(mo, "chrome"); len(s) > 0 {
			spec.chrome_material, mok = skin_parse_surface_material(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown chrome material \"%s\"", s)
		}
		if s := json_obj_str(mo, "button"); len(s) > 0 {
			spec.button_style, mok = skin_parse_button_style(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown button style \"%s\"", s)
		}
		if s := json_obj_str(mo, "input"); len(s) > 0 {
			spec.input_style, mok = skin_parse_input_style(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown input style \"%s\"", s)
		}
		if s := json_obj_str(mo, "scrollbar"); len(s) > 0 {
			spec.scrollbar_style, mok = skin_parse_scrollbar_style(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown scrollbar style \"%s\"", s)
		}
		if s := json_obj_str(mo, "progress"); len(s) > 0 {
			spec.progress_style, mok = skin_parse_progress_style(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown progress style \"%s\"", s)
		}
		if s := json_obj_str(mo, "selection"); len(s) > 0 {
			spec.selection_style, mok = skin_parse_selection_style(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown selection style \"%s\"", s)
		}
		if s := json_obj_str(mo, "bubble"); len(s) > 0 {
			switch strings.to_lower(s, context.temp_allocator) {
			case "flat":    spec.bubble_style = .Flat
			case "balloon": spec.bubble_style = .Balloon
			case: return {}, {}, false, fmt.tprintf("skin.json: unknown bubble style \"%s\"", s)
			}
		}
		if s := json_obj_str(mo, "list"); len(s) > 0 {
			switch strings.to_lower(s, context.temp_allocator) {
			case "inset": spec.list_style = .Inset
			case "ruled": spec.list_style = .Ruled
			case: return {}, {}, false, fmt.tprintf("skin.json: unknown list style \"%s\"", s)
			}
		}
		if s := json_obj_str(mo, "traffic"); len(s) > 0 {
			spec.traffic_style, mok = skin_parse_traffic_style(s)
			if !mok do return {}, {}, false, fmt.tprintf("skin.json: unknown traffic style \"%s\"", s)
		}
	}

	if radii, has := obj["radii"]; has {
		ro, is_ro := radii.(json.Object)
		if !is_ro do return {}, {}, false, "skin.json: \"radii\" must be an object"
		spec.sheet_radius = clamp(json_obj_f32(ro, "sheet", spec.sheet_radius), 0, 24)
		spec.dialog_radius = clamp(json_obj_f32(ro, "dialog", spec.dialog_radius), 0, 24)
		spec.menu_radius = clamp(json_obj_f32(ro, "menu", spec.menu_radius), 0, 24)
		spec.popover_radius = clamp(json_obj_f32(ro, "popover", spec.popover_radius), 0, 24)
		spec.card_radius = clamp(json_obj_f32(ro, "card", spec.card_radius), 0, 24)
		spec.tooltip_radius = clamp(json_obj_f32(ro, "tooltip", spec.tooltip_radius), 0, 24)
		spec.input_radius = clamp(json_obj_f32(ro, "input", spec.input_radius), 0, 24)
		spec.control_radius = clamp(json_obj_f32(ro, "control", spec.control_radius), 0, 24)
		spec.row_radius = clamp(json_obj_f32(ro, "row", spec.row_radius), -1, 24)
		spec.group_radius = clamp(json_obj_f32(ro, "group", spec.group_radius), 0, 24)
		spec.pane_radius = clamp(json_obj_f32(ro, "pane", spec.pane_radius), 0, 24)
	}

	if met, has := obj["metrics"]; has {
		mo, is_mo := met.(json.Object)
		if !is_mo do return {}, {}, false, "skin.json: \"metrics\" must be an object"
		spec.traffic_orb_diam = clamp(json_obj_f32(mo, "traffic_orb_diam", spec.traffic_orb_diam), 10, 22)
		spec.idle_logo_alpha = clamp(json_obj_f32(mo, "idle_logo_alpha", spec.idle_logo_alpha), 0.25, 1.0)
		spec.caption_bar_h = clamp(json_obj_f32(mo, "caption_bar_height", spec.caption_bar_h), 0, 36)
		spec.frame_left = clamp(json_obj_f32(mo, "frame_left", spec.frame_left), 0, 200)
		spec.frame_right = clamp(json_obj_f32(mo, "frame_right", spec.frame_right), 0, 80)
		spec.footer_band = clamp(json_obj_f32(mo, "footer_band", spec.footer_band), 0, 80)
	}

	// Sensible default palette derived from `dark` flag before applying explicit `colors`.
	pal.dark = json_obj_bool(obj, "dark", false)
	base_th := theme_build(.Neutral, pal.dark, false)
	pal.surfaces = base_th.surfaces
	for i in 0 ..< len(pal.surfaces) do pal.surfaces[i][3] = 1.0
	pal.border = base_th.border
	pal.border_strong = base_th.border_strong
	pal.hover_fill = base_th.hover_fill
	pal.active_fill = base_th.active_fill
	pal.pressed_fill = base_th.pressed_fill
	pal.text = base_th.text
	pal.text_secondary = base_th.text_secondary
	pal.text_muted = base_th.text_muted
	pal.primary_bg = base_th.primary_bg
	pal.primary_fg = base_th.primary_fg
	pal.tooltip_bg = base_th.tooltip_bg
	pal.tooltip_fg = base_th.tooltip_fg
	pal.status_active = base_th.status_active
	pal.status_waiting = base_th.status_waiting
	pal.status_ready = base_th.status_ready
	pal.tok = {
		.Selection      = rgba_hex(0xB5D5FF, 0.85),
		.Term_Selection = rgba_hex(0xB5D5FF, 0.85),
		.Link           = rgba_hex(0x1655B8),
		.Kw             = rgba_hex(0x7C218C),
		.Str            = rgba_hex(0xA31515),
		.Num            = rgba_hex(0x1C00CF),
		.Typ            = rgba_hex(0x1B5E8A),
		.Fn             = rgba_hex(0x2E5D2B),
		.Tag            = rgba_hex(0x881280),
	}
	spec.chrome_bg = pal.surfaces[0]
	spec.bevel_hi = rgba_hex(0xFFFFFF)
	spec.bevel_hi_inner = rgba_hex(0xDFDFDF)
	spec.bevel_lo_inner = rgba_hex(0x808080)
	spec.bevel_lo = rgba_hex(0x000000)
	spec.titlebar_left = rgba_hex(0x000080)
	spec.titlebar_right = rgba_hex(0x1084D0)
	spec.progress_fill = rgba_hex(0x000080)
	spec.selection_top = pal.primary_bg
	spec.selection_bot = pal.primary_bg
	spec.selection_fg = rgba_hex(0xFFFFFF)
	spec.divider = pal.border
	spec.focus_halo = pal.primary_bg
	spec.text_sel_bg = pal.tok[.Selection]
	spec.user_bubble_bg = pal.surfaces[2]
	spec.user_bubble_border = pal.border
	spec.reply_bubble_bg = pal.surfaces[3]
	spec.reply_bubble_border = pal.border_strong
	spec.section_top = pal.surfaces[2]
	spec.section_bot = pal.surfaces[2]
	spec.pinstripe_hi = pal.surfaces[0]
	spec.pinstripe_lo = pal.surfaces[0]

	if cols, has := obj["colors"]; has {
		co, is_co := cols.(json.Object)
		if !is_co do return {}, {}, false, "skin.json: \"colors\" must be an object"
		read_col :: proc(co: json.Object, key: string, dst: ^Color) -> (ok: bool, err: string) {
			c, cok := skin_json_color(co, key, dst^)
			if !cok do return false, fmt.tprintf("skin.json: invalid hex color for \"%s\"", key)
			dst^ = c
			return true, ""
		}
		cok: bool
		cerr: string
		if cok, cerr = read_col(co, "chrome_bg", &pal.surfaces[0]); !cok do return {}, {}, false, cerr
		spec.chrome_bg = pal.surfaces[0]
		if cok, cerr = read_col(co, "canvas_bg", &pal.surfaces[1]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "well_bg", &pal.surfaces[2]); !cok do return {}, {}, false, cerr
		pal.surfaces[3] = pal.surfaces[1]
		pal.surfaces[4] = pal.surfaces[1]
		pal.surfaces[5] = pal.surfaces[0]
		pal.surfaces[6] = pal.surfaces[1]
		pal.surfaces[7] = pal.surfaces[1]
		if cok, cerr = read_col(co, "surface_card", &pal.surfaces[3]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "surface_menu", &pal.surfaces[4]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "surface_dialog", &pal.surfaces[5]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "border", &pal.border); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "border_strong", &pal.border_strong); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "divider", &spec.divider); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "text", &pal.text); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "text_secondary", &pal.text_secondary); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "text_muted", &pal.text_muted); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "primary_bg", &pal.primary_bg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "primary_fg", &pal.primary_fg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "selection_top", &spec.selection_top); !cok do return {}, {}, false, cerr
		spec.selection_bot = spec.selection_top
		if cok, cerr = read_col(co, "selection_bot", &spec.selection_bot); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "selection_fg", &spec.selection_fg); !cok do return {}, {}, false, cerr
		pal.active_fill = spec.selection_bot
		if cok, cerr = read_col(co, "active_fill", &pal.active_fill); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "danger", &spec.danger); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "hover_fill", &pal.hover_fill); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "pressed_fill", &pal.pressed_fill); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "text_selection", &spec.text_sel_bg); !cok do return {}, {}, false, cerr
		pal.tok[.Selection] = spec.text_sel_bg
		pal.tok[.Term_Selection] = spec.text_sel_bg
		if cok, cerr = read_col(co, "focus_halo", &spec.focus_halo); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "tooltip_bg", &pal.tooltip_bg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "tooltip_fg", &pal.tooltip_fg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "user_bubble_bg", &spec.user_bubble_bg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "user_bubble_border", &spec.user_bubble_border); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "reply_bubble_bg", &spec.reply_bubble_bg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "reply_bubble_border", &spec.reply_bubble_border); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "section_top", &spec.section_top); !cok do return {}, {}, false, cerr
		spec.section_bot = spec.section_top
		if cok, cerr = read_col(co, "section_bot", &spec.section_bot); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "title_fg", &spec.title_fg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "pinstripe_hi", &spec.pinstripe_hi); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "pinstripe_lo", &spec.pinstripe_lo); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "titlebar_left", &spec.titlebar_left); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "titlebar_right", &spec.titlebar_right); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "titlebar_fg", &spec.titlebar_fg); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "bevel_hi", &spec.bevel_hi); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "bevel_hi_inner", &spec.bevel_hi_inner); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "bevel_lo_inner", &spec.bevel_lo_inner); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "bevel_lo", &spec.bevel_lo); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "progress_fill", &spec.progress_fill); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "status_active", &pal.status_active); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "status_waiting", &pal.status_waiting); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "status_ready", &pal.status_ready); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "link", &pal.tok[.Link]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "kw", &pal.tok[.Kw]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "str", &pal.tok[.Str]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "num", &pal.tok[.Num]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "typ", &pal.tok[.Typ]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "fn", &pal.tok[.Fn]); !cok do return {}, {}, false, cerr
		if cok, cerr = read_col(co, "tag", &pal.tok[.Tag]); !cok do return {}, {}, false, cerr

		if ansi, has_ansi := co["term_ansi"]; has_ansi {
			arr, is_arr := ansi.(json.Array)
			if !is_arr || len(arr) != 16 do return {}, {}, false, "skin.json: \"term_ansi\" must be an array of 16 hex colors"
			for item, ai in arr {
				s, is_s := item.(json.String)
				if !is_s do return {}, {}, false, "skin.json: every term_ansi entry must be a hex string"
				c, ok_c := skin_parse_hex_color(s)
				if !ok_c do return {}, {}, false, fmt.tprintf("skin.json: invalid term_ansi[%d] color", ai)
				pal.term_ansi[ai] = (u32(c[0] * 255.0 + 0.5) << 16) | (u32(c[1] * 255.0 + 0.5) << 8) | u32(c[2] * 255.0 + 0.5)
			}
			pal.has_term_ansi = true
		}
	}

	spec.selection_sub_fg = Color{spec.selection_fg[0], spec.selection_fg[1], spec.selection_fg[2], 0.82}
	spec.hover_top = Color{spec.selection_top[0], spec.selection_top[1], spec.selection_top[2], 0.14}
	spec.hover_bot = spec.hover_top
	spec.hover_border = Color{spec.selection_top[0], spec.selection_top[1], spec.selection_top[2], 0.38}
	spec.primary_btn_fg = spec.button_style == .Classic_3D_Bevel ? pal.text : pal.primary_fg

	spec.panel_bg = pal.surfaces[1]
	return spec, pal, true, ""
}

// Syncs loaded skin plugins whenever `lock.json` changes (cheap stat when unchanged).
skin_plugins_sync :: proc(force: bool = false) {
	when !ODIN_TEST {
		if !g_skin_plugins.loaded {
			plugins_ensure_builtins()
		}
	}
	stamp := plugin_lock_stamp()
	if !force && g_skin_plugins.loaded && stamp == g_skin_plugins.stamp do return
	g_skin_plugins.loaded = true
	g_skin_plugins.stamp = stamp

	for &e in g_skin_plugins.entries do skin_plugin_entry_destroy(&e)
	clear(&g_skin_plugins.entries)

	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	for &le in lf.entries {
		if len(g_skin_plugins.entries) >= SKIN_PLUGIN_MAX do break
		if !le.approved || !le.enabled || !le.has_skin do continue
		files, m, why := plugin_files_verified(&le)
		if len(why) > 0 do continue
		defer plugin_manifest_destroy(&m)
		if len(m.skin) == 0 do continue
		sdata, has := plugin_file(files, m.skin)
		if !has do continue
		spec, pal, ok, _ := skin_plugin_parse(m.id, m.name, sdata)
		if !ok do continue
		skin_plugin_add_fonts(files, sdata)
		spec.name = strings.clone(spec.name, runtime.heap_allocator())
		spec.ui_font = strings.clone(spec.ui_font, runtime.heap_allocator())
		if g_skin_plugins.entries == nil {
			g_skin_plugins.entries = make([dynamic]Skin_Plugin_Entry, 0, 8, runtime.heap_allocator())
		}
		append(&g_skin_plugins.entries, Skin_Plugin_Entry{
			plugin_id = strings.clone(m.id, runtime.heap_allocator()),
			spec      = spec,
			palette   = pal,
		})
	}
	slice.sort_by(g_skin_plugins.entries[:], proc(a, b: Skin_Plugin_Entry) -> bool {
		return a.plugin_id < b.plugin_id
	})
	g_skin_plugins.rev += 1
	themes_bump()
}

// Registers a skin plugin directly in memory (for tests and visual captures).
skin_plugin_register_mem :: proc(plugin_id, fallback_name: string, data: []u8) -> (slot: u16, ok: bool, err: string) {
	spec, pal, pok, perr := skin_plugin_parse(plugin_id, fallback_name, data)
	if !pok do return 0, false, perr
	spec.name = strings.clone(spec.name, runtime.heap_allocator())
	spec.ui_font = strings.clone(spec.ui_font, runtime.heap_allocator())
	for &e, i in g_skin_plugins.entries {
		if e.plugin_id == plugin_id {
			skin_plugin_entry_destroy(&e)
			e = Skin_Plugin_Entry{
				plugin_id = strings.clone(plugin_id, runtime.heap_allocator()),
				spec      = spec,
				palette   = pal,
			}
			g_skin_plugins.loaded = true
			g_skin_plugins.rev += 1
			themes_bump()
			return u16(i + 1), true, ""
		}
	}
	if g_skin_plugins.entries == nil {
		g_skin_plugins.entries = make([dynamic]Skin_Plugin_Entry, 0, 8, runtime.heap_allocator())
	}
	append(&g_skin_plugins.entries, Skin_Plugin_Entry{
		plugin_id = strings.clone(plugin_id, runtime.heap_allocator()),
		spec      = spec,
		palette   = pal,
	})
	g_skin_plugins.loaded = true
	g_skin_plugins.rev += 1
	themes_bump()
	return u16(len(g_skin_plugins.entries)), true, ""
}

skin_plugins_count :: proc() -> int {
	return len(g_skin_plugins.entries)
}

skin_plugin_at :: proc(slot: u16) -> ^Skin_Plugin_Entry {
	if slot == 0 do return nil
	idx := int(slot) - 1
	if idx < 0 || idx >= len(g_skin_plugins.entries) do return nil
	return &g_skin_plugins.entries[idx]
}

skin_plugin_find :: proc(raw_id: string) -> (slot: u16, ok: bool) {
	id := strings.to_lower(strings.trim_space(raw_id), context.temp_allocator)
	if len(id) == 0 do return 0, false
	for &e, i in g_skin_plugins.entries {
		if strings.equal_fold(e.plugin_id, id) || strings.equal_fold(e.spec.name, id) {
			return u16(i + 1), true
		}
	}
	return 0, false
}

skin_plugin_apply_theme :: proc(th: ^Theme, slot: u16) {
	e := skin_plugin_at(slot)
	if e == nil do return
	th.skin = .Plugin
	th.skin_plugin_slot = slot
	if !e.spec.owns_palette do return
	p := &e.palette
	th.dark = p.dark
	th.custom = true
	th.grain = 0
	th.surfaces = p.surfaces
	th.border = p.border
	th.border_strong = p.border_strong
	th.hover_fill = p.hover_fill
	th.active_fill = p.active_fill
	th.pressed_fill = p.pressed_fill
	th.text = p.text
	th.text_secondary = p.text_secondary
	th.text_muted = p.text_muted
	th.primary_bg = p.primary_bg
	th.primary_fg = p.primary_fg
	th.focus_ring = e.spec.focus_halo
	th.backdrop = Color{0, 0, 0, 0.28}
	th.tooltip_bg = p.tooltip_bg
	th.tooltip_fg = p.tooltip_fg
	th.status_active = p.status_active
	th.status_waiting = p.status_waiting
	th.status_ready = p.status_ready
	th.tok = p.tok
	if p.has_term_ansi {
		th.term_ansi = p.term_ansi
	} else {
		th.term_ansi = {
			0x000000, 0x800000, 0x008000, 0x808000, 0x000080, 0x800080, 0x008080, 0xC0C0C0,
			0x808080, 0xFF0000, 0x00FF00, 0xFFFF00, 0x0000FF, 0xFF00FF, 0x00FFFF, 0xFFFFFF,
		}
	}
}
