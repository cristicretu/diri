package diri

import "core:encoding/json"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:strings"

// Spaces on the phone (spaces.odin). The list the phone gets has them, each with its projects and, when it
// has a look of its own, that look's colours: the phone draws its own shapes and takes only those. A skin
// gives its colours and not its bevels.
//
//   in GET /api/sessions   "spaces":[{"id","name","color","icon"?,"look"?,"projects":[…],"light"?:{…},"dark"?:{…}}]
//   GET  /api/spaces       {"looks":[{"id","name","skin","light"?:{…},"dark"?:{…}}]}: what a space can look like
//   POST /api/spaces       {"do":"edit","id","name"?,"color"?,"icon"?,"look"?}
//                          {"do":"place","id","to"}   {"do":"merge","id"}   {"do":"move","id","project"}
//                          {"do":"new","project"} → {"ok":true,"id"}
//
// A look with only "light" or only "dark" is always that. The running app makes the change; with it closed
// the daemon writes spaces.json. Which space is open is not shared.

Phone_Spaces :: struct {
	json: string,
	ids:  []string,
	implicit: string,
	implicit_json: string,
}

PHONE_SPACES_FULL :: "There is no room for another space."

phone_spaces_read :: proc(dir: string, al: mem.Allocator) -> (out: Phone_Spaces) {
	data := phone_spaces_file(dir)
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return
	root, _ := v.(json.Object)
	list, _ := root["spaces"].(json.Array)
	if len(list) < 2 {
		sp: Space
		sp_implicit(&sp, root, list)
		out.implicit = strings.clone(string(sp.id[:]), al)
		b := strings.builder_make(al)
		sp_write_implicit(&b, &sp)
		out.implicit_json = strings.to_string(b)
		return
	}
	st := new(Theme_Store, context.temp_allocator)
	themes, _ := os.read_entire_file_from_path(fmt.tprintf("%s/themes.json", dir), context.temp_allocator)
	_ = themes_parse(themes, st)
	ids := make([dynamic]string, 0, len(list), al)
	sb := strings.builder_make(al)
	strings.write_byte(&sb, '[')
	for item in list {
		o, _ := item.(json.Object)
		id, name := json_obj_str(o, "id"), json_obj_str(o, "name")
		if len(id) == 0 || len(name) == 0 || len(ids) >= SPACES_MAX do continue
		if len(ids) > 0 do strings.write_byte(&sb, ',')
		append(&ids, strings.clone(id, al))
		strings.write_string(&sb, `{"id":`)
		phone_json_str(&sb, id)
		phone_row_str(&sb, "name", name)
		phone_row_str(&sb, "color", json_obj_str(o, "color"))
		if icon := json_obj_str(o, "icon"); len(icon) > 0 do phone_row_str(&sb, "icon", icon)
		look := ""
		for kind in ([?][2]string{{"theme", "theme"}, {"theme_id", "made"}, {"skin", "skin"}, {"skin_plugin", "plugin"}}) {
			if of := json_obj_str(o, kind[0]); len(of) > 0 do look = fmt.tprintf("%s:%s", kind[1], of)
		}
		if len(look) > 0 {
			phone_row_str(&sb, "look", look)
			phone_look_write(&sb, look, st)
		}
		strings.write_string(&sb, `,"projects":[`)
		projects, _ := o["projects"].(json.Array)
		for p, i in projects {
			if i > 0 do strings.write_byte(&sb, ',')
			key, _ := p.(json.String)
			phone_json_str(&sb, strings.trim_right(key, "/"))
		}
		strings.write_string(&sb, "]}")
	}
	strings.write_byte(&sb, ']')
	if len(ids) < 2 do return
	return {json = strings.to_string(sb), ids = ids[:]}
}

// Read without touching GUI globals. Only the current implicit space or
// an id still present on this Mac is a valid target for a phone send.
phone_space_chat_id :: proc(dir, requested: string) -> string {
	data := phone_spaces_file(dir)
	if len(data) == 0 {
		if requested == "implicit" && !os.exists(fmt.tprintf("%s/spaces.json", dir)) do return SPACE_PERSONAL
		return ""
	}
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != nil do return ""
	root, _ := v.(json.Object)
	list, ok := root["spaces"].(json.Array)
	if !ok do return ""
	if len(list) < 2 && requested == "implicit" {
		id := json_obj_str(root, "implicit_id", SPACE_PERSONAL)
		if len(list) == 1 {
			o, _ := list[0].(json.Object)
			id = json_obj_str(o, "id", id)
		}
		return space_id_valid(id) ? id : ""
	}
	if len(list) < 2 || !space_id_valid(requested) do return ""
	for item in list {
		o, _ := item.(json.Object)
		if json_obj_str(o, "id") == requested do return requested
	}
	return ""
}

@(private = "file")
phone_spaces_file :: proc(dir: string) -> []u8 {
	path := fmt.tprintf("%s/spaces.json", dir)
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 1 << 20 do return nil
	data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	return data
}

// ── Colours ─────────────────────────────────────────────────────────────────

// `,"light":{…},"dark":{…}`: both, unless the look is always one of them. Nothing for the app's own look
// and for one that isn't there any more. Under phone_files' lock: skins from plugins are read here.
@(private = "file")
phone_look_write :: proc(sb: ^strings.Builder, look: string, st: ^Theme_Store) {
	l, ok := space_look_parse(look)
	if !ok || l.theme == 0 || l.theme == 1 + u8(Theme_Preset.Neutral) do return
	slot: u16
	made := -1
	if l.theme == SPACE_THEME_MADE {
		for i in 0 ..< st.count do if string(st.items[i].id[:st.items[i].id_len]) == l.id do made = i
		if made < 0 do return
	} else if l.skin == .Plugin {
		phone_skins_sync()
		slot, ok = skin_plugin_find(l.id)
		if !ok do return
	}
	for dark in ([2]bool{false, true}) {
		th: Theme
		if made >= 0 {
			mode := st.items[made].seed.mode
			if mode == (dark ? Theme_Mode.Light : .Dark) do continue
			th = theme_derive(st.items[made].seed, dark)
		} else if l.theme == SPACE_THEME_SKIN {
			spec := themes_skin_spec(l.skin, slot)
			if !spec.owns_palette do return
			th = theme_build(.Neutral, dark, true)
			if l.skin == .Plugin do skin_plugin_apply_theme(&th, slot)
			else do skin_apply_theme(&th, l.skin)
			if th.dark != dark do continue
		} else {
			th = theme_build(Theme_Preset(l.theme - 1), dark, true)
		}
		strings.write_string(sb, dark ? `,"dark":` : `,"light":`)
		phone_theme_write(sb, &th)
	}
}

// The app installs the skins that come with it; here they are only read.
@(private = "file")
phone_skins_sync :: proc() {
	when !ODIN_TEST {
		fresh := !g_skin_plugins.loaded
		g_skin_plugins.loaded = true
		skin_plugins_sync(force = fresh)
	}
}

Phone_Ink :: enum u8 {
	side, page, card, raised, field, border, border_strong, hover, active, tile,
	text, secondary, muted, primary, on_primary, running, waiting, asks, failed,
	keyword, str, number, type, function, link,
}

// A theme as the phone's own names. The Mac draws some of it on glass or on a bar the phone hasn't got, so
// what can't be read on the phone's plain grounds is moved until it can.
phone_theme_inks :: proc(th: ^Theme) -> (out: [Phone_Ink]Color) {
	flat :: proc(c: Color) -> Color {return {c[0], c[1], c[2], 1}}
	fit :: proc(c: Color, on: []Color, least: f32, dark: bool) -> Color {
		ok := true
		for bg in on do ok &&= contrast_ratio(c, bg) >= least
		if ok do return flat(c)
		h, chroma, l := color_hue_chroma(c)
		got, _ := contrast_fit(l, chroma, h, on, least, dark)
		return got
	}
	page := flat(surface_color(th, 1))
	card, raised := flat(surface_color(th, 2)), flat(surface_color(th, 3))
	side := flat(surface_color(th, 0))
	// The phone writes on the sidebar and the page themselves, where a skin may have a bar or panels.
	for _ in 0 ..< 10 {
		if contrast_ratio(th.text, page) >= 7 do break
		page = mix_rgb(page, card, 0.25, 1)
	}
	for _ in 0 ..< 10 {
		if contrast_ratio(th.text, side) >= 7 do break
		side = mix_rgb(side, page, 0.25, 1)
	}
	grounds := [4]Color{side, page, card, raised}
	on := grounds[:]
	ink := fit(th.text, on, 7, th.dark)
	veil :: proc(c: Color, a: f32) -> Color {return {c[0], c[1], c[2], a}}
	soft :: proc(c, ink: Color, a: f32) -> Color {return c[3] > 0.3 || c[3] < 0.01 ? {ink[0], ink[1], ink[2], a} : c} // a skin's is a bar of colour with white words
	out = {
		.side = side, .page = page, .card = card, .raised = raised,
		.field = th.dark ? card : raised,
		.border = soft(th.border, ink, 0.12), .border_strong = soft(th.border_strong, ink, 0.22),
		.hover = soft(th.hover_fill, ink, 0.06), .active = soft(th.active_fill, ink, 0.11),
		.tile = veil(ink, th.dark ? 0.10 : 0.08),
		.text = ink,
		.secondary = fit(th.text_secondary, on, 4.5, th.dark),
		.muted = fit(th.text_muted, on, 4.5, th.dark),
		.primary = flat(th.primary_bg),
		.on_primary = {},
		.running = fit(th.status_active, on, 1.8, th.dark),
		.waiting = fit(th.status_waiting, on, 4.5, th.dark),
		.asks = fit(th.status_waiting, on, 1.8, th.dark),
		.failed = fit(th.dark ? rgba_hex(0xF87171) : rgba_hex(0xDC2626), on, 4.5, th.dark),
		.keyword = fit(theme_tok(th, .Kw), on, 4.5, th.dark),
		.str = fit(theme_tok(th, .Str), on, 4.5, th.dark),
		.number = fit(theme_tok(th, .Num), on, 4.5, th.dark),
		.type = fit(theme_tok(th, .Typ), on, 4.5, th.dark),
		.function = fit(theme_tok(th, .Fn), on, 4.5, th.dark),
		.link = fit(theme_tok(th, .Link), on, 4.5, th.dark),
	}
	key := [1]Color{out[.primary]}
	light := contrast_ratio(Color{1, 1, 1, 1}, key[0])
	out[.on_primary] = contrast_ratio(th.primary_fg, key[0]) >= 3 ? flat(th.primary_fg) : light >= 4.5 ? Color{1, 1, 1, 1} : Color{0.06, 0.06, 0.07, 1}
	return
}

@(private = "file")
phone_theme_write :: proc(sb: ^strings.Builder, th: ^Theme) {
	strings.write_byte(sb, '{')
	for c, ink in phone_theme_inks(th) {
		hex: u32
		for v in c do hex = hex << 8 | u32(clamp(v, 0, 1) * 255 + 0.5)
		fmt.sbprintf(sb, `%s"%s":"%08X"`, ink == .side ? "" : ",", ink, hex)
	}
	strings.write_byte(sb, '}')
}

phone_space_looks :: proc(res: ^Phone_Response) {
	f := phone_files()
	defer phone_files_done(f)
	st := new(Theme_Store, context.temp_allocator)
	data, _ := os.read_entire_file_from_path(fmt.tprintf("%s/themes.json", phone_data_dir()), context.temp_allocator)
	_ = themes_parse(data, st)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"looks":[`)
	n := 0
	put :: proc(sb: ^strings.Builder, n: ^int, id, name: string, skin: bool, st: ^Theme_Store) {
		if n^ > 0 do strings.write_byte(sb, ',')
		n^ += 1
		strings.write_string(sb, `{"id":`)
		phone_json_str(sb, id)
		phone_row_str(sb, "name", name)
		fmt.sbprintf(sb, `,"skin":%v`, skin)
		phone_look_write(sb, id, st)
		strings.write_byte(sb, '}')
	}
	for p in Theme_Preset do put(&sb, &n, space_look_theme_id(p), tr(.EN, THEME_PRESET_NAMES[int(p)]), false, st)
	for i in 0 ..< st.count do put(&sb, &n, fmt.tprintf("made:%s", string(st.items[i].id[:st.items[i].id_len])), custom_theme_name(&st.items[i]), false, st)
	for id in Skin_Id do if id != .Default && id != .Plugin do put(&sb, &n, space_look_skin_id(id), skin_name(id), true, st)
	phone_skins_sync()
	for &e in g_skin_plugins.entries do if e.spec.owns_palette do put(&sb, &n, fmt.tprintf("plugin:%s", e.plugin_id), e.spec.name, true, st)
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

// ── Changes ─────────────────────────────────────────────────────────────────

@(private = "file")
Space_Change :: struct {
	o:       json.Object,
	text:    string,
	project: string,
	found:   bool, // its project is one of the Mac's
	ok:      bool,
}

phone_space_change :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	do_, id := json_obj_str(o, "do"), json_obj_str(o, "id")
	c := Space_Change{project = strings.trim_right(json_obj_str(o, "project"), "/")}
	at, n := -1, 0
	{
		f := phone_files()
		defer phone_files_done(f)
		n = len(f.spaces.ids)
		for known, i in f.spaces.ids do if known == id do at = i
	}
	switch do_ {
	case "edit", "place", "merge", "move", "new":
	case:
		phone_error(res, 400, "do must be edit, place, merge, move or new")
		return
	}
	if do_ != "new" && at < 0 {
		phone_error(res, 409, "That space isn’t on your Mac any more.")
		return
	}
	if (do_ == "new" || do_ == "move") && len(c.project) == 0 {
		phone_error(res, 400, "missing project")
		return
	}
	if do_ == "new" && n >= SPACES_MAX {
		phone_error(res, 409, PHONE_SPACES_FULL)
		return
	}
	out := make(json.Object, 8, context.temp_allocator) // only what is known, and nothing longer than its place
	out["do"] = json.String(do_)
	if len(id) > 0 && do_ != "new" do out["id"] = json.String(id)
	if len(c.project) > 0 do out["project"] = json.String(c.project)
	switch do_ {
	case "edit":
		if name, has := o["name"].(json.String); has {
			clean := phone_clip(strings.trim_space(name), len(Space{}.name))
			if len(clean) == 0 {
				phone_error(res, 400, "name must not be empty")
				return
			}
			out["name"] = json.String(clean)
		}
		if color := json_obj_str(o, "color"); project_style_color_id(color) > 0 do out["color"] = json.String(color)
		if icon, has := o["icon"].(json.String); has && (len(icon) == 0 || space_icon_id(icon) > 0) do out["icon"] = icon
		if look, has := o["look"].(json.String); has {
			if _, known := space_look_parse(look); !known {
				phone_error(res, 400, "no such look")
				return
			}
			out["look"] = look
		}
	case "place":
		to := json_obj_int(o, "to", -1)
		if to < 0 || to >= n {
			phone_error(res, 400, "to is out of range")
			return
		}
		out["to"] = json.Integer(to)
	case "new":
		id = fmt.tprintf("%08x", rand.uint32())
		out["new_id"] = json.String(id)
	}
	sb := strings.builder_make(context.temp_allocator)
	phone_write_value(&sb, out)
	c.o, c.text = out, strings.to_string(sb)
	reached := phone_on_main(&c, proc(d: ^Daemon, c: ^Space_Change) {
		keys, labels := make([]string, len(d.state.groups), context.temp_allocator), make([]string, len(d.state.groups), context.temp_allocator)
		for &g, i in d.state.groups {
			keys[i], labels[i] = len(g.path) > 0 ? g.path : g.name, g.name
			c.found ||= phone_group_id(&g) == c.project
		}
		if len(c.project) > 0 && !c.found do return
		if phone_tell_app(d, "space", "change", c.text) {
			c.ok = true
			return
		}
		dir := phone_data_dir()
		text := spaces_change_text(phone_spaces_file(dir), c.o, keys, labels)
		c.ok = len(text) > 0 && diri_atomic_write_file(strings.clone_to_cstring(fmt.tprintf("%s/spaces.json", dir), context.temp_allocator), raw_data(text), i32(len(text))) == 0
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	if len(c.project) > 0 && !c.found do phone_error(res, 409, "That project isn’t on your Mac any more.")
	else if !c.ok do phone_error(res, 500, "Your Mac couldn’t save that.")
	else {
		phone_list_changed()
		if do_ == "new" do phone_ok(res, fmt.tprintf(`{{"ok":true,"id":"%s"}}`, id))
		else do phone_ok(res)
	}
}
