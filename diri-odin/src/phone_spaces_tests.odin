package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
obj :: proc(s: string) -> json.Object {
	v, _ := json.parse(transmute([]u8)s, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
SPACES_FILE :: `{"version":1,"open":1,"spaces":[{"id":"aaaaaaaa","name":"Personal","color":"blue","projects":["/w/notes"]},` +
	`{"id":"bbbbbbbb","name":"Acme","color":"red","icon":"cart","theme":"nord","projects":["/w/api/","/w/web"]},` +
	`{"id":"cccccccc","name":"Lab","color":"green","skin":"blades-05","projects":["/w/lab"]}]}`

@(test)
test_phone_space_chat_target :: proc(t: ^testing.T) {
	dir := os.make_directory_temp("", "space-phone-*", context.allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer {os.remove_all(dir); delete(dir)}
	testing.expect_value(t, phone_space_chat_id(dir, "implicit"), SPACE_PERSONAL)
	path := fmt.tprintf("%s/spaces.json", dir)
	_ = os.write_entire_file(path, SPACES_FILE)
	testing.expect_value(t, phone_space_chat_id(dir, "implicit"), "")
	testing.expect_value(t, phone_space_chat_id(dir, "bbbbbbbb"), "bbbbbbbb")
	testing.expect_value(t, phone_space_chat_id(dir, "cccccccd"), "")
	testing.expect_value(t, phone_space_chat_id(dir, "../other"), "")
	_ = os.write_entire_file(path, `{"spaces":[],"implicit_id":"bbbbbbbb"}`)
	testing.expect_value(t, phone_space_chat_id(dir, "implicit"), "bbbbbbbb")
}

// Whatever a space looks like on the Mac can be read on the phone's plain grounds.
@(test)
test_phone_space_colours_can_be_read :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, th: ^Theme, name: string) {
		c := phone_theme_inks(th)
		for ground in ([4]Phone_Ink{.side, .page, .card, .raised}) {
			for ink in Phone_Ink {
				least := f32(0)
				#partial switch ink {
				case .text: least = 7
				case .secondary, .muted, .waiting, .failed, .keyword, .str, .number, .type, .function, .link: least = 4.5
				case .running, .asks: least = 1.8
				}
				got := contrast_ratio(c[ink], c[ground])
				testing.expectf(t, got >= least - 0.05, "%s: %v on %v is %.2f", name, ink, ground, got)
			}
		}
		testing.expectf(t, contrast_ratio(c[.on_primary], c[.primary]) >= 3, "%s: the button", name)
		for soft in ([5]Phone_Ink{.border, .border_strong, .hover, .active, .tile}) do testing.expectf(t, c[soft][3] > 0.02 && c[soft][3] <= 0.3, "%s: %v is a veil", name, soft)
	}
	for p in Theme_Preset do for dark in ([2]bool{false, true}) {
		th := theme_build(p, dark, true)
		check(t, &th, fmt.tprintf("%v %v", p, dark))
	}
	for id in Skin_Id do if id != .Plugin && id != .Default {
		th := theme_build(.Neutral, false, true)
		skin_apply_theme(&th, id)
		check(t, &th, skin_name(id))
	}
	for hue in 0 ..< 12 do for dark in ([2]bool{false, true}) {
		s := seed_default()
		s.count, s.pts[0], s.intensity = 1, {f32(hue) / 12, 0.1}, 1
		th := theme_derive(s, dark)
		check(t, &th, fmt.tprintf("made %d %v", hue, dark))
	}
}

@(test)
test_phone_spaces_in_the_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-ph-spaces-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	os.remove_all(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	testing.expect_value(t, phone_spaces_read(dir, context.temp_allocator).json, "") // none: nothing says so
	_ = os.write_entire_file(fmt.tprintf("%s/spaces.json", dir), transmute([]u8)string(SPACES_FILE))
	got := phone_spaces_read(dir, context.temp_allocator)
	testing.expect_value(t, len(got.ids), 3)
	v, err := json.parse(transmute([]u8)got.json, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	list, _ := v.(json.Array)
	if !testing.expect_value(t, len(list), 3) do return
	first, acme, lab := list[0].(json.Object), list[1].(json.Object), list[2].(json.Object)
	testing.expect(t, !("light" in first) && !("look" in first), "the app's own look has no colours to send")
	testing.expect_value(t, json_obj_str(acme, "look"), "theme:nord")
	testing.expect(t, "light" in acme && "dark" in acme)
	dark, _ := acme["dark"].(json.Object)
	testing.expect_value(t, json_obj_str(dark, "page"), "242934FF")
	testing.expect_value(t, len(dark), len(Phone_Ink))
	keys, _ := acme["projects"].(json.Array)
	testing.expect_value(t, string(keys[0].(json.String)), "/w/api") // as the phone's project ids are
	testing.expect_value(t, json_obj_str(lab, "look"), "skin:blades-05")
	testing.expect(t, ("light" in lab) != ("dark" in lab), "a skin is always one of them")
}

// With the app closed the daemon changes the file; the rest of it stays.
@(test)
test_phone_changes_spaces :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_spaces
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	keys := []string{"/w/notes", "/w/api/", "/w/web", "/w/lab"}
	labels := []string{"notes", "api", "web", "lab"}
	run :: proc(change: string, keys, labels: []string, file: string = SPACES_FILE) -> (list: json.Array, text: string) {
		text = spaces_change_text(transmute([]u8)file, obj(change), keys, labels)
		list, _ = obj(text)["spaces"].(json.Array)
		return
	}
	at :: proc(list: json.Array, i: int, key: string) -> string {
		if i >= len(list) do return "-"
		o, _ := list[i].(json.Object)
		return json_obj_str(o, key, "-")
	}
	of :: proc(list: json.Array, i: int) -> string {
		if i >= len(list) do return "-"
		o, _ := list[i].(json.Object)
		ps, _ := o["projects"].(json.Array)
		out := make([dynamic]string, context.temp_allocator)
		for p in ps do append(&out, string(p.(json.String)))
		return strings.join(out[:], " ", context.temp_allocator)
	}
	l, _ := run(`{"do":"edit","id":"bbbbbbbb","name":"Acme Inc","color":"teal","icon":"","look":"skin:cobalt-01"}`, keys, labels)
	testing.expect_value(t, at(l, 1, "name"), "Acme Inc")
	testing.expect_value(t, at(l, 1, "color"), "teal")
	testing.expect_value(t, at(l, 1, "icon"), "-")
	testing.expect_value(t, at(l, 1, "theme"), "-")
	testing.expect_value(t, at(l, 1, "skin"), "cobalt-01")
	testing.expect_value(t, of(l, 1), "/w/api/ /w/web")
	l, _ = run(`{"do":"edit","id":"bbbbbbbb","color":"pink"}`, keys, labels)
	testing.expect(t, at(l, 1, "name") == "Acme" && at(l, 1, "icon") == "cart" && at(l, 1, "theme") == "nord", "only what was named changes")
	l, _ = run(`{"do":"place","id":"aaaaaaaa","to":2}`, keys, labels)
	testing.expect(t, at(l, 0, "id") == "bbbbbbbb" && at(l, 1, "id") == "cccccccc" && at(l, 2, "id") == "aaaaaaaa")
	testing.expect_value(t, of(l, 2), "/w/notes")
	l, _ = run(`{"do":"merge","id":"cccccccc"}`, keys, labels)
	testing.expect_value(t, len(l), 2)
	testing.expect_value(t, of(l, 1), "/w/api/ /w/lab /w/web")
	l, _ = run(`{"do":"move","id":"aaaaaaaa","project":"/w/api"}`, keys, labels)
	testing.expect_value(t, of(l, 0), "/w/api/ /w/notes")
	l, _ = run(`{"do":"move","id":"aaaaaaaa","project":"/w/lab"}`, keys, labels) // its last one: the space is gone
	testing.expect_value(t, len(l), 2)
	l, _ = run(`{"do":"new","project":"/w/web","new_id":"dddddddd"}`, keys, labels)
	testing.expect(t, len(l) == 4 && at(l, 3, "id") == "dddddddd" && at(l, 3, "name") == "Web" && of(l, 3) == "/w/web")
	l, _ = run(`{"do":"new","project":"/w/web","new_id":"dddddddd"}`, keys, labels, "") // the first
	testing.expect(t, len(l) == 2 && at(l, 0, "name") == "Diri" && at(l, 0, "icon") == "diri" && at(l, 1, "id") == "dddddddd")
	for bad in ([?]string{`{"do":"edit","id":"zzzzzzzz","name":"x"}`, `{"do":"move","id":"aaaaaaaa","project":"/gone"}`, `{"do":"place","id":"aaaaaaaa","to":9}`, `{"do":"no"}`, `{}`}) {
		_, text := run(bad, keys, labels)
		testing.expect_value(t, text, "")
	}
	testing.expect_value(t, g_spaces.n, 0)
}

// With the app running it is the app that does it, and what is open there stays open.
@(test)
test_phone_changes_spaces_in_the_app :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	app := new(App_State)
	defer free(app)
	defer spaces_reset()
	for name, i in ([3]string{"notes", "api", "web"}) {
		g := &app.groups[i]
		g.name_len = copy(g.name_buf[:], name)
		g.path_len = copy(g.path_buf[:], fmt.tprintf("/w/%s", name))
	}
	app.group_count = 3
	app.agents[0].group = 1
	app.agents[0].id_len = copy(app.agents[0].id_buf[:], "t-1")
	app.agent_count, app.active_agent, app.new_chat_group = 1, 0, -1
	say :: proc(app: ^App_State, change: string) {
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"ev":"phone_row","action":"space","change":`)
		phone_json_str(&sb, change)
		strings.write_byte(&sb, '}')
		append(&app.client.phone_rows, strings.clone(strings.to_string(sb)))
		phone_app_tick(app)
	}
	say(app, `{"do":"new","project":"/w/web","new_id":"dddddddd"}`)
	testing.expect_value(t, g_spaces.n, 2)
	testing.expect_value(t, g_spaces.cur, 0) // made on the phone: the Mac stays where it is
	testing.expect_value(t, spaces_name(1), "Web")
	testing.expect_value(t, string(g_spaces.list[0].last[:g_spaces.list[0].last_n]), "t-1")
	say(app, `{"do":"edit","id":"dddddddd","name":"Site","look":"theme:nord"}`)
	testing.expect_value(t, spaces_name(1), "Site")
	testing.expect_value(t, spaces_theme_of(1).preset, Theme_Preset.Nord)
	g_spaces.dir, g_spaces.off.value = 1, -0.4 // in the middle of a slide: when it is over
	say(app, `{"do":"merge","id":"dddddddd"}`)
	testing.expect_value(t, g_spaces.n, 2)
	g_spaces.dir, g_spaces.off = 0, {}
	_ = spaces_frame(app, 200, 1.0 / 60, true)
	testing.expect_value(t, g_spaces.n, 0)
}

when ODIN_OS != .Windows {

// The same over the phone's own requests, with the app closed.
@(test)
test_phone_spaces_requests :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	sync.mutex_guard(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	dir := fmt.aprintf("%s/diri-ph-spreq-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), os.get_pid())
	defer delete(dir)
	os.remove_all(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	g_phone_data_dir = dir
	defer {
		g_phone_data_dir = ""
		phone_files_reset()
	}
	d: Daemon
	d.state_path = fmt.tprintf("%s/state.json", dir)
	defer store_state_destroy(&d.state)
	for p in ([3]string{"notes", "api", "web"}) do append(&d.state.groups, Store_Group{name = strings.clone(p), path = fmt.aprintf("/w/%s", p)})
	pump := test_pump_start(&d)
	defer test_pump_stop(pump)
	call :: proc(t: ^testing.T, method, body: string, want := 200, loc := #caller_location) -> json.Object {
		res := phone_test_dispatch(method, "/api/spaces", body)
		testing.expect_value(t, res.status, want, loc)
		return obj(string(res.body[:]))
	}
	list :: proc() -> json.Array {
		res := phone_test_dispatch("GET", "/api/sessions")
		l, _ := obj(string(res.body[:]))["spaces"].(json.Array)
		return l
	}
	testing.expect_value(t, len(list()), 0)
	looks, _ := call(t, "GET", "")["looks"].(json.Array)
	testing.expect(t, len(looks) >= 12)
	id := strings.clone(json_obj_str(call(t, "POST", `{"do":"new","project":"/w/web"}`), "id"), context.temp_allocator)
	testing.expect_value(t, len(id), 8)
	l := list()
	if !testing.expect_value(t, len(l), 2) do return
	made, _ := l[1].(json.Object)
	testing.expect_value(t, json_obj_str(made, "id"), id)
	call(t, "POST", fmt.tprintf(`{{"do":"edit","id":"%s","name":"  Sité  ","look":"skin:classic-95"}}`, id))
	made, _ = list()[1].(json.Object)
	testing.expect_value(t, json_obj_str(made, "name"), "Sité")
	testing.expect(t, "light" in made && !("dark" in made))
	call(t, "POST", fmt.tprintf(`{{"do":"edit","id":"%s","name":" "}}`, id), 400)
	call(t, "POST", fmt.tprintf(`{{"do":"edit","id":"%s","look":"theme:nope"}}`, id), 400)
	call(t, "POST", `{"do":"merge","id":"gone"}`, 409)
	call(t, "POST", `{"do":"new","project":"/w/gone"}`, 409)
	call(t, "POST", `{"do":"paint"}`, 400)
	call(t, "POST", `[]`, 400)
	call(t, "POST", fmt.tprintf(`{{"do":"merge","id":"%s"}}`, id))
	testing.expect_value(t, len(list()), 0)
	res := phone_test_dispatch("GET", "/api/sessions")
	implicit, _ := obj(string(res.body[:]))["implicitSpace"].(json.Object)
	testing.expect_value(t, json_obj_str(implicit, "id"), SPACE_PERSONAL)
	testing.expect_value(t, json_obj_str(implicit, "name"), "Diri")
	testing.expect_value(t, json_obj_str(implicit, "icon"), "diri")
}

}

@(test)
test_space_chat_survives_merge_and_restart :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu)
	dir := os.make_directory_temp("", "space-merge-*", context.allocator) or_else ""
	if !testing.expect(t, len(dir) > 0) do return
	defer {os.remove_all(dir); delete(dir)}
	was := g_test_data_dir
	g_test_data_dir = dir
	defer g_test_data_dir = was
	spaces_reset()
	defer spaces_reset()
	testing.expect(t, !space_chat_prepare("../other"))
	keys := []string{"/w/notes", "/w/api"}
	names := []string{"Notes", "API"}
	state := spaces_change_text(nil, obj(`{"do":"new","project":"/w/api","new_id":"bbbbbbbb"}`), keys, names)
	spaces_parse(transmute([]u8)state)
	testing.expect_value(t, space_chat_id(0), SPACE_PERSONAL)
	testing.expect_value(t, space_chat_id(1), "bbbbbbbb")
	testing.expect(t, space_chat_prepare(SPACE_PERSONAL) && space_chat_prepare("bbbbbbbb"))
	a := fmt.tprintf("%s/MEMORY.md", space_chat_path(SPACE_PERSONAL))
	b := fmt.tprintf("%s/MEMORY.md", space_chat_path("bbbbbbbb"))
	_ = os.write_entire_file(a, "first")
	_ = os.write_entire_file(b, "second")
	state = spaces_change_text(transmute([]u8)state, obj(`{"do":"edit","id":"bbbbbbbb","name":"Personal","icon":"rocket"}`), keys, names)
	state = spaces_change_text(transmute([]u8)state, obj(`{"do":"place","id":"bbbbbbbb","to":0}`), keys, names)
	state = spaces_change_text(transmute([]u8)state, obj(`{"do":"merge","id":"00000000"}`), keys, names)
	spaces_parse(transmute([]u8)state)
	testing.expect(t, !spaces_on())
	testing.expect_value(t, space_chat_id(0), "bbbbbbbb")
	testing.expect_value(t, spaces_name(0), "Personal")
	testing.expect_value(t, g_spaces.list[0].icon, project_style_glyph_id("rocket"))
	testing.expect(t, space_chat_prepare(space_chat_id(0)))
	one, _ := os.read_entire_file(a, context.temp_allocator)
	two, _ := os.read_entire_file(b, context.temp_allocator)
	testing.expect_value(t, string(one), "first")
	testing.expect_value(t, string(two), "second")
	state = spaces_change_text(transmute([]u8)state, obj(`{"do":"new","project":"/w/api","new_id":"00000000"}`), keys, names)
	spaces_parse(transmute([]u8)state)
	testing.expect_value(t, space_chat_id(0), "bbbbbbbb")
	testing.expect_value(t, spaces_name(0), "Personal")
	testing.expect_value(t, g_spaces.list[0].icon, project_style_glyph_id("rocket"))
	testing.expect(t, spaces_on() && space_chat_id(1) != SPACE_PERSONAL && space_chat_id(1) != "bbbbbbbb")
}

@(test)
test_space_identity_upgrade :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_dterm_test_mu)
	defer spaces_reset()
	for input in ([?]string{`{"spaces":[]}`, `{"implicit_id":"00000000","spaces":[]}`}) {
		spaces_parse(transmute([]u8)input)
		testing.expect(t, !spaces_on() && space_chat_id(0) == SPACE_PERSONAL)
		testing.expect_value(t, spaces_name(0), "Diri")
		testing.expect_value(t, g_spaces.list[0].icon, SPACE_DIRI_ICON)
	}
	// A name and mark chosen before the first split also survive the last merge.
	sp_rename(0, "Work")
	g_spaces.list[0].icon = project_style_glyph_id("star")
	state := spaces_json()
	keys, labels := []string{"/w/notes", "/w/api"}, []string{"Notes", "API"}
	for change in ([?]string{
		`{"do":"new","project":"/w/api","new_id":"eeeeeeee"}`,
		`{"do":"merge","id":"eeeeeeee"}`,
	}) {
		state = spaces_change_text(transmute([]u8)state, obj(change), keys, labels)
		spaces_parse(transmute([]u8)state)
		testing.expect_value(t, spaces_name(0), "Work")
		testing.expect_value(t, space_chat_id(0), SPACE_PERSONAL)
		testing.expect_value(t, g_spaces.list[0].icon, project_style_glyph_id("star"))
	}
	testing.expect(t, !spaces_on())
	for input in ([?]string{
		`{"spaces":[{"id":"00000000","name":"Personal","icon":"rocket"}]}`,
		`{"spaces":[{"id":"00000000","name":"Personal","icon":"rocket"},{"id":"bbbbbbbb","name":"Diri"}]}`,
	}) {
		spaces_parse(transmute([]u8)input)
		if spaces_on() do testing.expect_value(t, g_spaces.list[1].icon, 0)
		state := spaces_json()
		spaces_parse(transmute([]u8)state)
		testing.expect_value(t, spaces_name(0), "Personal")
		testing.expect_value(t, space_chat_id(0), SPACE_PERSONAL)
		testing.expect_value(t, g_spaces.list[0].icon, project_style_glyph_id("rocket"))
	}
}
