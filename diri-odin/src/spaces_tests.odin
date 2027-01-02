package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Spaces (spaces.odin) through the real app_frame (headless Metal): two people's projects in a scratch HOME.
// DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file") SPT_PROJECTS :: [6][2]string{
	{"garden", "git@github.com:mara/garden.git"},
	{"dotfiles", ""},
	{"acme-web", "https://github.com/Acme/web.git"},
	{"acme-api", "git@github.com:acme/api.git"},
	{"northwind-shop", "git@github.com:northwind/shop.git"},
	{"acme-mobile", "git@github.com:acme/mobile.git"},
}

// Takes project `grp` by its header and carries it to (tx, ty) in `n` steps.
@(private = "file")
spt_carry :: proc(grp: int, tx, ty: f32, n: int, film := "") {
	x, y := spt_header(grp)
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	for k in 1 ..= n {
		t := f32(k) / f32(n)
		t = t * t * (3 - 2 * t)
		sc_frame(Event{kind = .Mouse_Move, x = x + (tx - x) * t, y = y + (ty - y) * t})
		if len(film) > 0 do sc_shot(fmt.tprintf("%s-%02d", film, k))
	}
}

@(private = "file")
sc_click_at :: proc(x, y: f32) {
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	sc_settle(3)
}

@(private = "file")
spt_let_go :: proc(x, y: f32, film := "") {
	sc_frame(Event{kind = .Mouse_Up, x = x, y = y})
	for k in 0 ..< 20 {
		sc_frame()
		if len(film) > 0 do sc_shot(fmt.tprintf("%s-%02d", film, k))
	}
	sc_settle(60)
}

// The projects, first letters after the dash or whole: their order.
@(private = "file")
spt_order :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for g in 0 ..< g_app.group_count {
		if g > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, group_label(&g_app.groups[g], .EN))
	}
	return strings.to_string(b)
}

@(private = "file")
spt_load :: proc(t: ^testing.T, home: string) -> bool {
	spaces_reset()
	talk := "[]"
	if g_spt_talk do talk = `[{"from_user":true,"text":"Two sign-ins at once leave one of them logged out. Can you find out why?"},{"text":"Both requests refresh the same token. The second one arrives after the first has replaced it, so the server rejects it and the client signs out.\n\n- The refresh runs once per request, with nothing shared between them\n- The server accepts each refresh token a single time\n\n    const token = await refresh(session)\n\nI would keep one refresh in flight and let the other requests wait for its answer."}]`
	titles := [12]string{"Watering schedule", "Seed inventory", "Fish prompt", "Checkout redesign", "Fix the login race on refresh", "Cache product images", "Rate limit the public API", "Invoice webhooks", "Stock sync", "Gift cards", "Push tokens", "Offline cart"}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"},"groups":[`)
	for p, i in SPT_PROJECTS {
		dir := fmt.tprintf("%s/%s", home, p[0])
		_ = os.make_directory_all(fmt.tprintf("%s/.git/objects", dir))
		_ = os.write_entire_file(fmt.tprintf("%s/.git/HEAD", dir), "ref: refs/heads/main\n")
		if len(p[1]) > 0 do _ = os.write_entire_file(fmt.tprintf("%s/.git/config", dir), fmt.tprintf("[core]\n\tbare = false\n[remote \"origin\"]\n\turl = %s\n", p[1]))
		fmt.sbprintf(&b, `%s{{"name":"%s","path":`, i > 0 ? "," : "", p[0])
		json_write_str(&b, dir)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"threads":[`)
	now := diri_now_unix()
	for ti, i in titles {
		fmt.sbprintf(&b, `%s{{"id":"s-%c","group_idx":%d,"title":"%s","cwd":`, i > 0 ? "," : "", rune('a' + i), i / 2, ti)
		json_write_str(&b, home)
		fmt.sbprintf(&b, `,"model_id":"claude-opus-5-5","running":false,"updated_at":%d,"messages":%s}}`, now - i64(i) * 600, i % 2 == 0 ? talk : "[]")
	}
	strings.write_string(&b, "]}")
	if !sc_load(t, home, strings.to_string(b), "s-a") do return false
	g_app.sbg, g_app.sidebar_scroll = {}, {}
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	sc_settle(20)
	return true
}

@(private = "file")
spt_header :: proc(grp: int) -> (x, y: f32) {
	sg := sc_geom()
	r := sg.group_hdr_r[grp]
	return r.x + 60, r.y + r.h * 0.5
}

@(private = "file")
spt_menu :: proc(grp: int, act: Ctx_Action, arg: int) -> bool {
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = grp}
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := build_ctx_menu_items(&g_app, &items)
	for it in items[:n] do if it.action == act && it.arg == arg {
		execute_ctx_action(&g_app, act, arg)
		return true
	}
	return false
}

// ⌘K with `query` typed: the rows about spaces, "label|side" each.
@(private = "file")
spt_cmd :: proc(query: string, shot := "") -> string {
	g_app.beh.overlay_count = 0
	field_clear(&g_app.cmd_field)
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_CMD_MENU, kind = .Modal, initial_focus_id = ID_CMD_INPUT, roving_count = 1})
	if len(query) > 0 {
		ev := Event{kind = .Text, text_len = i32(len(query))}
		copy(ev.text[:], query)
		sc_frame(ev)
	}
	sc_settle(20)
	if len(shot) > 0 do sc_shot(shot)
	out: [48]Cmd_Entry
	b := strings.builder_make(context.temp_allocator)
	for e in out[:build_command_entries(&g_app, query, &out)] do if e.kind == .Space {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, '\n')
		fmt.sbprintf(&b, "%s|%s", e.label, e.shortcut)
	}
	return strings.to_string(b)
}

@(private = "file") g_spt_ts: f64
@(private = "file") g_spt_talk: bool

@(private = "file")
spt_swipe :: proc(x, y, dx, dy: f32, n: int, film := "", lift := true) {
	g_spt_ts = max(g_spt_ts, g_frame_now) + 1
	for k in 0 ..< n {
		g_spt_ts += 1.0 / 60
		ph := k == 0 ? Scroll_Phase.Began : .Changed
		sc_frame(Event{kind = .Scroll, x = x, y = y, dx = dx, dy = dy, phase = i32(ph), timestamp_s = g_spt_ts})
		if len(film) > 0 do sc_shot(fmt.tprintf("%s-%02d", film, k))
	}
	if lift do sc_frame(Event{kind = .Scroll, x = x, y = y, phase = i32(Scroll_Phase.Ended), timestamp_s = g_spt_ts + 0.001})
}

// The fingers come to rest, then leave.
@(private = "file")
spt_lift :: proc(x, y: f32) {
	g_spt_ts += 0.2
	sc_frame(Event{kind = .Scroll, x = x, y = y, phase = i32(Scroll_Phase.Ended), timestamp_s = g_spt_ts})
}

@(private = "file")
spt_more :: proc(x, y, dx: f32, n: int) {
	for _ in 0 ..< n {
		g_spt_ts += 1.0 / 60
		sc_frame(Event{kind = .Scroll, x = x, y = y, dx = dx, phase = i32(Scroll_Phase.Changed), timestamp_s = g_spt_ts})
	}
}

@(test)
test_spaces_owner_of_a_remote :: proc(t: ^testing.T) {
	cfg :: proc(url: string) -> string {return fmt.tprintf("[core]\n\turl = no\n[remote \"up\"]\n\turl = git@github.com:other/x.git\n[remote \"origin\"]\n\turl = %s\n\tfetch = +refs/*\n", url)}
	testing.expect_value(t, spaces_owner_in(cfg("git@github.com:Acme/web.git")), "github.com/acme")
	testing.expect_value(t, spaces_owner_in(cfg("https://github.com/acme/api")), "github.com/acme")
	testing.expect_value(t, spaces_owner_in(cfg("git@gitlab.corp.example:acme/sub/api.git")), "gitlab.corp.example/acme")
	testing.expect_value(t, spaces_owner_in(cfg("/srv/git/web.git")), "")
	testing.expect_value(t, spaces_owner_in("[core]\n"), "")
}

@(test)
test_spaces_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/spaces-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		spaces_reset()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbg, g_app.sidebar_scroll = {}, {}
		g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	}

	// A long test: no feature tip may come up under the list while it runs.
	tips_were := g_ftips.dismissed
	for id in Feature_Tip_Id do g_ftips.dismissed += {id}
	defer g_ftips.dismissed = tips_were

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_frame_test_dt = 1.0 / 60
	defer g_frame_test_dt = 0

	// None: nothing of it on screen, and a sideways swipe does nothing.
	if !spt_load(t, home) do return
	testing.expect_value(t, sc_rows(), "abcdefghijkl")
	sg := sc_geom()
	full := sg.list_vp_r.h
	testing.expect_value(t, sg.spaces_r.w, 0)
	x, y := spt_header(0)
	spt_swipe(x, y, -30, 0, 6)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdefghijkl")
	sc_shot("1-none")

	// The menu: what cannot be missed is last, in red, and nothing after it.
	g_app.ctx_menu = Ctx_Menu_State{target_kind = .Group, target_idx = 2}
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	red := false
	for it in items[:build_ctx_menu_items(&g_app, &items)] {
		testing.expect(t, it.destructive || !red, it.label)
		red ||= it.destructive
	}
	testing.expect(t, red)

	// ⌘K offers one for the project you are in, and finds the others. One owner's projects are one space.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-g"))
	sc_settle(5)
	testing.expect_value(t, spt_cmd(""), "New space: Acme|acme-web +2")
	testing.expect_value(t, spt_cmd("space", "0-cmd-space"), "Edit space|Diri\nEdit space instructions|Diri\nEdit space memory|Diri\nNew space: Acme|acme-web +2\nNew space: Mara|garden\nNew space: Dotfiles|\nNew space: Northwind|northwind-shop")
	testing.expect_value(t, spt_cmd("new space: a"), "New space: Acme|acme-web +2")
	sc_key(.Enter)
	sc_settle(60)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect_value(t, sc_open(), "g") // the chat you made it from stays
	testing.expect_value(t, spt_cmd("", "0-cmd-go"), fmt.tprintf("Go to Diri|%s", keys_label(.Space_1)))
	testing.expect_value(t, spt_cmd("new space"), "New space: Acme-api|\nNew space: Acme-web|\nNew space: Acme-mobile|") // Diri's stay out of sight
	testing.expect_value(t, spt_cmd("move acme"), "Move acme-api to Diri|")
	testing.expect_value(t, spt_cmd("go to"), fmt.tprintf("Go to Diri|%s", keys_label(.Space_1)))
	sc_key(.Enter)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect_value(t, spt_cmd("go to"), fmt.tprintf("Go to Acme|%s", keys_label(.Space_2)))
	privacy_mode_set(true)
	testing.expect_value(t, spt_cmd("space"), "")
	privacy_mode_set(false)
	g_app.beh.overlay_count = 0
	if !spt_load(t, home) do return

	// A new space takes the project, its owner's others, and the person there.
	testing.expect(t, !spt_menu(2, .Move_To_Space, 0), "there is nowhere else to move it yet")
	testing.expect(t, spt_menu(2, .Move_To_Space, -1))
	for k in 0 ..< 24 {
		sc_frame()
		sc_shot(fmt.tprintf("2-new-%02d", k))
	}
	sc_settle(60)
	testing.expect_value(t, spaces_name(0), "Diri")
	testing.expect_value(t, spaces_name(1), "Acme")
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect_value(t, sc_open(), "e")
	testing.expect(t, !spaces_moving())
	sg = sc_geom()
	testing.expect_value(t, sg.list_vp_r.h, full) // they are in the footer
	sc_shot("3-acme")

	// The fingers: a short slow pull goes back, a long one goes there, and so does a flick.
	sc_click("s-f")
	testing.expect_value(t, sc_open(), "f")
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	x, y = spt_header(2)
	spt_swipe(x, y, 4, 0, 12)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect_value(t, sc_open(), "f")
	spt_swipe(x, y, 12, 0, 16, "4-pull")
	for k in 0 ..< 16 {
		sc_frame()
		sc_shot(fmt.tprintf("5-land-%02d", k))
	}
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect_value(t, sc_open(), "a")
	x, y = spt_header(0)
	spt_swipe(x, y, -25, 0, 3)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect_value(t, sc_open(), "f")

	// Past the last one it gives a little and comes back.
	x, y = spt_header(2)
	spt_swipe(x, y, -14, 0, 14, lift = false)
	sc_shot("6-end")
	testing.expect(t, g_spaces.off.value < 0 && g_spaces.off.value > -0.3)
	spt_swipe(x, y, 0, 0, 1)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect(t, !spaces_moving())

	// A row keeps its own swipe.
	rx, ry := sc_at("s-e")
	spt_swipe(rx, ry, -5, 0, 5, lift = false)
	testing.expect(t, !spaces_moving())
	testing.expect_value(t, g_app.sb_swipe.mode, Sb_Swipe_Mode.Swiping)
	sc_frame(Event{kind = .Scroll, x = rx, y = ry, phase = i32(Scroll_Phase.Cancelled), timestamp_s = g_spt_ts + 0.1})
	sc_settle(60)

	// On a chat: part way is about the chat, further is the space, and so is a flick. Acme is the last one.
	row :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}
	unread :: proc(id: string) -> bool {return g_app.agents[row(id)].unread != .No}
	sw := &g_app.sb_swipe
	g_app.agents[row("s-g")].status_completed_at = diri_now_unix()
	g_app.agents[row("s-g")].unread = .No
	rx, ry = sc_at("s-g")
	spt_swipe(rx, ry, 4, 0, 20, lift = false) // 80 points, held there
	sc_shot("9-chat-stop")
	stop := sw.stop_r
	testing.expect(t, stop >= SB_SWIPE_MIN && stop < 80, "a word's room")
	testing.expect_value(t, sw.stop_l, stop)
	testing.expect(t, sw.armed && !spaces_moving())
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect(t, unread("s-g"), "let go at the stop: the chat's")
	testing.expect_value(t, sc_rows(), "efghkl")

	spt_swipe(rx, ry, 5, 0, 16) // 80 points at 300 a second, let go on the move: still the chat's
	sc_settle(60)
	testing.expect(t, !unread("s-g"))
	testing.expect_value(t, sc_rows(), "efghkl")
	spt_swipe(rx, ry, 2, 0, 18) // half way there, slowly: nothing
	sc_settle(60)
	testing.expect(t, !unread("s-g"))
	testing.expect_value(t, sw.shown_idx, -1)

	// Further: the list comes in under the row, which waits for it. Neither ever outruns the fingers by much,
	// and all of it goes back the way it came.
	testing.expect_value(t, sw.off.value, f32(0))
	testing.expect_value(t, g_spaces.off.value, f32(0))
	spt_swipe(rx, ry, 1, 0, 1, lift = false)
	seen: [88]f32
	before := f32(0)
	for k in 0 ..< 88 {
		spt_more(rx, ry, 3, 1)
		at := g_spaces.off.value * g_spaces.page_w + sw.off.value
		testing.expectf(t, at >= before - 0.01 && at - before < 3 * SB_SWIPE_GAIN + 0.01 + (k < 4 ? 9 : 0), "step %d: %v to %v", k, before, at)
		seen[k], before = at, at
		if k % 4 == 0 do sc_shot(fmt.tprintf("9-out-%02d", k / 4))
		if k == 45 do testing.expect(t, sw.over && g_spaces.dir != 0 && !sw.armed, "the space's now")
	}
	testing.expect_value(t, sw.off.value, f32(0)) // it is in its place on the page
	for k := 86; k >= 5; k -= 1 {
		spt_more(rx, ry, -3, 1)
		at := g_spaces.off.value * g_spaces.page_w + sw.off.value
		testing.expectf(t, abs(at - seen[k]) < 3 * SB_SWIPE_GAIN + 0.1, "back at %d: %v, was %v", k, at, seen[k])
		if k == 26 { // 82 points: the chat's again, with its word
			testing.expect(t, !sw.over && sw.armed && g_spaces.dir == 0, "back to the chat")
			testing.expect_value(t, sc_rows(), "efghkl")
			sc_shot("9-back")
		}
	}
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect(t, !unread("s-g") && !spaces_moving(), "all the way back: nothing")

	spt_swipe(rx, ry, 5, 0, 25, lift = false) // 125, and pulled back to the word: let go in the same moment
	testing.expect(t, sw.over)
	spt_more(rx, ry, -20, 2)
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect(t, unread("s-g"))
	testing.expect_value(t, sc_rows(), "efghkl")

	spt_swipe(rx, ry, 5, 0, 25, lift = false) // and let go there: the space
	spt_lift(rx, ry)
	for k in 0 ..< 14 {
		sc_frame()
		sc_shot(fmt.tprintf("9-land-%02d", k))
	}
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect(t, unread("s-g"), "and the chat was left alone")

	rx, ry = sc_at("s-c")
	spt_swipe(rx, ry, -16, 0, 4) // a flick, well short of the word
	for k in 0 ..< 14 {
		sc_frame()
		sc_shot(fmt.tprintf("9-flick-%02d", k))
	}
	// Its last points take a while: a chat of the space it is already in answers.
	for _ in 0 ..< 60 do if abs(g_spaces.off.target - g_spaces.off.value) * g_spaces.page_w > 10 do sc_frame()
	testing.expect(t, spaces_moving())
	spt_swipe(rx, ry, -4, 0, 5, lift = false)
	testing.expect_value(t, sw.mode, Sb_Swipe_Mode.Swiping)
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect(t, !sbg_closed_now(&g_app, row("s-c")), "a flick never closes a chat")

	// The last space. Going on past it, by a flick or a long pull, gives a little and closes nothing.
	for f in ([][3]f32{{-16, 4, 0}, {-30, 4, 0}, {-60, 3, 0}, {-20, 14, 1}, {-6, 30, 1}}) {
		rx, ry = sc_at("s-g")
		spt_swipe(rx, ry, f[0], 0, int(f[1]), lift = f[2] == 0)
		if f[2] == 1 {
			testing.expect(t, sw.over && g_spaces.off.value < 0 && g_spaces.off.value > -0.2)
			sc_shot("9-last")
			spt_lift(rx, ry)
		}
		sc_frame()
		testing.expect(t, spaces_moving(), "it gives")
		sc_settle(60)
		testing.expect(t, !sbg_closed_now(&g_app, row("s-g")), "and the chat is still there")
		testing.expect_value(t, sc_rows(), "efghkl")
		testing.expect(t, !spaces_moving())
	}
	spt_swipe(rx, ry, -4, 0, 20, lift = false) // while its own swipe still closes one, and it can be taken back
	testing.expect(t, sw.armed && sw.left == .Close)
	spt_more(rx, ry, 4, 20)
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect(t, !sbg_closed_now(&g_app, row("s-g")))

	// Fast: the whole list goes along from the first points, and the chat's word never shows on the way.
	Fast :: struct {name, id, lands: string, dx: []f32}
	for f in ([]Fast{
		{"flick", "s-g", "abcdij", {1, 4, 12, 22, 28, 26}},
		{"short", "s-g", "abcdij", {2, 6, 12, 16, 16, 12}},
		{"swipe", "s-g", "abcdij", {1, 3, 7, 11, 14, 16, 17, 17, 16, 14, 11, 8, 5, 3, 1}},
		{"medium", "s-g", "abcdij", {1, 2, 4, 6, 8, 9, 10, 10, 11, 11, 11, 10, 10, 9, 8, 7, 5, 4, 2, 1}},
		{"back", "s-c", "efghkl", {-1, -4, -12, -22, -28, -26}},
		{"last", "s-g", "efghkl", {-1, -4, -12, -22, -28, -26}},
		{"last-long", "s-g", "efghkl", {-1, -3, -7, -11, -14, -16, -17, -17, -16, -14, -11, -8, -5, -3, -1}},
	}) {
		spaces_go(&g_app, f.id == "s-c" ? 0 : 1)
		sc_settle(60)
		g_app.agents[row(f.id)].status_completed_at, g_app.agents[row(f.id)].unread = diri_now_unix(), .No
		rx, ry = sc_at(f.id)
		word, gap: f32
		look :: proc(word, gap: ^f32) {
			o := abs(g_app.sb_swipe.off.value)
			gap^ = max(gap^, o)
			if o > SB_SWIPE_PAD do word^ = max(word^, g_app.sb_swipe.word.value)
		}
		g_spt_ts = max(g_spt_ts, g_frame_now) + 1
		for dx, k in f.dx {
			g_spt_ts += 1.0 / 60
			sc_frame(Event{kind = .Scroll, x = rx, y = ry, dx = dx, phase = i32(k == 0 ? Scroll_Phase.Began : Scroll_Phase.Changed), timestamp_s = g_spt_ts})
			look(&word, &gap)
			sc_shot(fmt.tprintf("a-%s-%02d", f.name, k))
		}
		sc_frame(Event{kind = .Scroll, x = rx, y = ry, phase = i32(Scroll_Phase.Ended), timestamp_s = g_spt_ts + 0.004})
		for k in 0 ..< 16 {
			look(&word, &gap)
			sc_shot(fmt.tprintf("a-%s-%02d", f.name, len(f.dx) + k))
			sc_frame()
		}
		sc_settle(60)
		testing.expectf(t, word < 0.12 && gap < 34, "%s: word %v, gap %v", f.name, word, gap)
		testing.expect_value(t, sc_rows(), f.lands)
		testing.expect(t, !sbg_closed_now(&g_app, row(f.id)) && g_app.agents[row(f.id)].unread == .No, f.name)
		testing.expect(t, !spaces_moving() && sw.off.value == 0)
	}

	// A fast start that comes to rest at the chat is the chat's: the list goes home, the word comes up and runs.
	// The row gets to its word without a jump, in the last space and beside another.
	for id, n in ([]string{"s-c", "s-g"}) {
		spaces_go(&g_app, n)
		sc_settle(60)
		rx, ry = sc_at(id)
		stands :: proc() -> f32 {return g_app.sb_swipe.off.value + g_spaces.off.value * g_spaces.page_w}
		spt_swipe(rx, ry, -12, 0, 7, lift = false)
		testing.expect(t, sw.quick && sw.word.value < 0.1)
		sc_shot(fmt.tprintf("b-%d-fast", n))
		from, most := stands(), f32(0)
		lit, lost := 0, false // frames the word really is on the screen, at the row's right end; it stays once it is
		for k in 0 ..< 24 {
			sc_frame()
			most = max(most, abs(stands() - from))
			from = stands()
			letters := 0
			for q in g_sc.quads[:g_sc.qc] do if q.kind == 1 && q.a > 0.9 && abs(q.y + q.h * 0.5 - ry) < 9 && q.x > rx + 110 && q.x < rx + 170 do letters += 1
			if letters >= 5 do lit += 1
			else if lit > 0 do lost = true
			sc_shot(fmt.tprintf("b-%d-rest-%02d", n, k))
		}
		testing.expectf(t, lit > 8 && !lost && g_spaces.dir == 0, "%s: its word is there for %d frames, lost %v", id, lit, lost)
		testing.expectf(t, most < 22, "%s jumps %v", id, most)
		testing.expect(t, sw.armed && !sw.quick && sw.word.value > 0.95 && abs(g_spaces.off.value) < 0.01)
		if n == 0 { // not this one
			spt_more(rx, ry, 4, 21)
			spt_lift(rx, ry)
			sc_settle(60)
			testing.expect(t, !sbg_closed_now(&g_app, row(id)))
			testing.expect_value(t, sc_rows(), "abcdij")
		}
	}
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect(t, sbg_closed_now(&g_app, row("s-g")), "stopped at the word, it closes")
	sbg_reopen(&g_app, row("s-g"))
	select_agent(&g_app, row("s-f"))
	sc_settle(60)

	// A fast swipe taken back goes home with the fingers, and nothing comes of it.
	rx, ry = sc_at("s-g")
	spt_swipe(rx, ry, 14, 0, 12, lift = false)
	testing.expect(t, sw.quick && sw.over && g_spaces.dir != 0)
	spt_more(rx, ry, -6, 24)
	testing.expect(t, sw.word.value < 0.05)
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect(t, !sbg_closed_now(&g_app, row("s-g")) && g_app.agents[row("s-g")].unread == .No)

	// A chat with nothing to mark: that way it is the page's from the start, and takes as much as beside a chat.
	g_app.agents[row("s-h")].status_completed_at, g_app.agents[row("s-h")].unread = 0, .No
	rx, ry = sc_at("s-h")
	spt_swipe(rx, ry, 4, 0, 20, lift = false)
	testing.expect(t, g_spaces.hand == .Swiping && !g_spaces.led)
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	spt_swipe(rx, ry, 5, 0, 30, lift = false)
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")

	spt_swipe(rx, ry, 60, 0, 3) // the first space, thrown at: nothing beyond it
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	rx, ry = sc_at("s-c")
	spt_swipe(rx, ry, -5, 0, 25, lift = false) // the gesture is taken away half way
	sc_frame(Event{kind = .Scroll, x = rx, y = ry, phase = i32(Scroll_Phase.Cancelled), timestamp_s = g_spt_ts + 0.1})
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	spt_swipe(rx, ry, -5, 0, 25, lift = false) // or never ends
	spt_swipe(rx, ry, 0, 4, 3)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect(t, !spaces_moving())
	spt_swipe(rx, ry, -4, 0, 20, lift = false)
	sc_shot("9-close-stop")
	spt_lift(rx, ry)
	sc_settle(60)
	testing.expect(t, sbg_closed_now(&g_app, row("s-c")), "part way closes")
	testing.expect_value(t, g_spaces.cur, 0)
	sbg_reopen(&g_app, row("s-c"))
	select_agent(&g_app, row("s-f"))
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")

	// Opening a session from elsewhere goes to its space; the icons go too, and are caught mid-way.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-i"))
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect_value(t, sc_open(), "i")
	sg = sc_geom()
	r := spaces_item_rects(&sg)[1]
	sc_frame(Event{kind = .Mouse_Move, x = r.x + 14, y = r.y + 10})
	sc_shot("7-point")
	sc_frame(Event{kind = .Mouse_Down, x = r.x + 14, y = r.y + 10, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = r.x + 14, y = r.y + 10})
	sc_settle(6)
	testing.expect(t, spaces_moving())
	at := g_spaces.off.value + f32(g_spaces.dir)
	spaces_step(&g_app, -1)
	sc_settle(2)
	testing.expect(t, abs(g_spaces.off.value - at) < 0.35, "turns round from where it is")
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect_value(t, sc_open(), "i")

	// Closing never leaves the space, whatever was open last, and nor does closing the last one there.
	for id in ([?]string{"s-g", "s-a", "s-e"}) {
		select_agent(&g_app, find_agent_idx_by_id(&g_app, id))
		sc_settle(60)
	}
	testing.expect_value(t, sc_rows(), "efghkl")
	sc_shot("8-close-0")
	for want, k in ([?]string{"g", "f", "h", "k", "l", ""}) {
		sbc_close_one(&g_app, g_app.active_agent)
		sc_settle(60)
		testing.expect_value(t, g_spaces.cur, 1)
		testing.expect_value(t, sc_open(), want)
		sc_shot(fmt.tprintf("8-close-%d", k + 1))
	}
	testing.expect_value(t, spaces_of_group(g_app.new_chat_group), 1)
	for _ in 0 ..< 6 do testing.expect(t, undo_close_session(&g_app))
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	sc_click("s-f")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-i"))
	sc_settle(60)

	// Kept across a relaunch.
	file := strings.clone(spaces_json())
	defer delete(file)
	spaces_parse(transmute([]u8)file)
	sc_settle(5)
	testing.expect_value(t, sc_rows(), "abcdij")
	spaces_go(&g_app, 1)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect_value(t, sc_open(), "f")

	// A third one, for Northwind; then its project goes home and it is gone.
	testing.expect(t, spt_menu(4, .Move_To_Space, -1))
	sc_settle(60)
	testing.expect_value(t, spaces_name(2), "Northwind")
	testing.expect_value(t, sc_rows(), "ij")
	g_app.agents[find_agent_idx_by_id(&g_app, "s-c")].needs_attention = true
	sc_settle(3)
	sc_shot("8-three")
	testing.expect(t, !spt_menu(4, .Move_To_Space, -1), "it has a space of its own already")
	testing.expect(t, spt_menu(4, .Move_To_Space, 0))
	sc_settle(80)
	testing.expect_value(t, g_spaces.n, 2)
	testing.expect_value(t, sc_rows(), "abcdij")

	// Privacy mode: no sign of the others.
	privacy_mode_set(true)
	sc_settle(3)
	sg = sc_geom()
	testing.expect_value(t, sg.spaces_r.w, 0)
	privacy_mode_set(false)

	// Everything moved back: as if there never were any.
	for g in ([3]int{2, 3, 5}) do testing.expect(t, spt_menu(g, .Move_To_Space, 0))
	sc_settle(80)
	testing.expect(t, !spaces_on())
	testing.expect_value(t, sc_rows(), "abcdefghijkl")
	sg = sc_geom()
	testing.expect_value(t, sg.list_vp_r.h, full)

	// ── By hand ──
	ORDER :: "garden dotfiles acme-web acme-api northwind-shop acme-mobile"
	if !spt_load(t, home) do return
	sg = sc_geom()
	row_y := sg.footer_r.y + 23
	// The row comes up while a project is in hand, and goes with it.
	spt_carry(1, 100, 300, 10, "d1-lift")
	sc_settle(20)
	sc_shot("d1-lifted")
	sg = sc_geom()
	testing.expect_value(t, sg.spaces_r.w > 0, true)
	testing.expect_value(t, sg.list_vp_r.h, full) // they are in the footer
	spt_let_go(100, 300)
	sg = sc_geom()
	testing.expect_value(t, sg.spaces_r.w, 0)
	testing.expect(t, !spaces_on())

	// Dropped there it makes one, with its owner's others.
	if !spt_load(t, home) do return
	spt_carry(3, 80, row_y, 20, "d2-new")
	testing.expect_value(t, g_spaces.aim, SPACES_NEW)
	sc_settle(20)
	sc_shot("d2-new-over")
	testing.expect(t, spaces_block_alpha() < 0.02)
	spt_let_go(80, row_y, "d3-made")
	testing.expect_value(t, spaces_name(1), "Acme")
	testing.expect_value(t, sc_rows(), "efghkl")
	testing.expect_value(t, spt_order(), ORDER)
	testing.expect_value(t, g_app.sb_drag.phase, nil)

	// Onto a space that is there: it goes, and you stay.
	spaces_go(&g_app, 0)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	spt_carry(1, 100, 260, 6)
	sc_settle(20)
	sg = sc_geom()
	to := spaces_item_rects(&sg)[1]
	spt_let_go(100, 260)
	spt_carry(0, to.x + 14, row_y, 20)
	sc_settle(20)
	sc_shot("d4-over")
	testing.expect_value(t, g_spaces.aim, 2)
	for k in 0 ..< 3 do sc_frame()
	testing.expect_value(t, g_spaces.aim, 2) // names came up on the way, not under the pointer
	g_app.dark_mode = false
	sc_settle(3)
	sc_shot("d4-light")
	skin := g_app.skin
	for sk, i in ([6]Skin_Id{.Mac_OS_X_Aqua, .Classic_95, .Cobalt_01, .Windows_7_Aero, .Linen_06, .Blades_05}) {
		g_app.skin = sk
		sc_settle(5)
		sc_shot(fmt.tprintf("d4-skin-%d", i))
	}
	g_app.skin, g_app.dark_mode = skin, true
	sc_settle(5)
	spt_let_go(to.x + 14, row_y, "d5-in") // with your chat in it, so you go along
	testing.expect_value(t, sc_open(), "a")
	testing.expect_value(t, sc_rows(), "abefghkl")
	spaces_go(&g_app, 0)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "cdij")
	sc_click("s-c")
	spt_carry(4, to.x + 14, row_y, 12)
	spt_let_go(to.x + 14, row_y, "d6-stay")
	testing.expect_value(t, sc_open(), "c")
	testing.expect_value(t, sc_rows(), "cd")
	testing.expect(t, spaces_on() && g_spaces.fly_to == 0 && g_spaces.tray.value == 0)

	// On the open one, or let go elsewhere in the row's air: nothing changes space.
	n0 := g_spaces.n
	was := strings.clone(sc_rows(), context.allocator)
	defer delete(was)
	sg = sc_geom()
	at0 := spaces_item_rects(&sg)[g_spaces.cur]
	first := -1
	for g in 0 ..< g_app.group_count do if spaces_lists(g) && first < 0 do first = g
	spt_carry(first, at0.x + 14, row_y, 12)
	testing.expect_value(t, g_spaces.aim, 0)
	spt_let_go(at0.x + 14, row_y)
	testing.expect_value(t, g_spaces.n, n0)
	testing.expect_value(t, len(sc_rows()), len(was))

	// "Move down" in the menu goes past projects of other spaces.
	testing.expect_value(t, spaces_neighbour(&g_app, first, -1), -1)

	// The whole foot of it: Closed is the open space's and goes with its list, the footer is one row.
	if !spt_load(t, home) do return
	testing.expect(t, spt_menu(2, .Move_To_Space, -1))
	sc_settle(60)
	sbc_close_one(&g_app, find_agent_idx_by_id(&g_app, "s-l"))
	sc_settle(90)
	sc_shot("e1-acme")
	sg = sc_geom()
	testing.expect_value(t, sg.sbg.closed_n, 1)
	testing.expect(t, sg.usage_r.w > 0 && sg.spaces_r.y > sg.footer_r.y)
	sc_click_at(sg.usage_r.x + 10, sg.usage_r.y + 14)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_USAGE_POPOVER), "the cost still opens usage")
	sc_settle(20)
	sc_shot("e2-usage")
	g_app.beh.overlay_count = 0
	spaces_go(&g_app, 0)
	sc_settle(8)
	sc_shot("e3-slide")
	sc_settle(60)
	sg = sc_geom()
	testing.expect_value(t, sg.sbg.closed_n, 0)
	testing.expect(t, spt_menu(4, .Move_To_Space, -1))
	sc_settle(60)
	sc_shot("e4-three")
	g_app.sidebar_width = 192
	sc_settle(30)
	sc_shot("e5-narrow")
	g_app.sidebar_width = 260

	// ── Its name, colour, icon and theme ──
	if !spt_load(t, home) do return
	sc_key(.Num_1, MOD_CTRL) // no spaces: not a key of ours
	testing.expect(t, spt_menu(2, .Move_To_Space, -1))
	sc_settle(60)

	// The keys, for real.
	sp_mods := u32(ODIN_OS == .Darwin ? MOD_CTRL : MOD_CMD | MOD_ALT)
	mac := ODIN_OS == .Darwin
	for spaced in ([2]bool{true, false}) { // off the Mac, in a terminal: the program's until there are spaces
		n := g_spaces.n
		if !spaced do g_spaces.n = 0
		for mods in ([2]u32{MOD_CTRL | MOD_ALT, MOD_CTRL}) {
			ev := [1]Event{{kind = .Key_Down, key = .Page_Up, mods = mods}}
			platform_keys_map(ev[:], true)
			testing.expect_value(t, ev[0].mods, spaced && mods != MOD_CTRL ? MOD_CMD | MOD_ALT : mods)
		}
		g_spaces.n = n
	}
	sc_key(mac ? .Left : .Page_Up, mac ? MOD_CTRL | MOD_CMD : MOD_CTRL | MOD_ALT)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	sc_key(mac ? .Right : .Page_Down, mac ? MOD_CTRL | MOD_CMD : MOD_CTRL | MOD_ALT)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")
	sc_key(.Num_1, sp_mods)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "abcdij")
	sc_key(.Num_4, sp_mods)
	sc_settle(5)
	testing.expect_value(t, g_spaces.cur, 0)
	sc_key(.Num_2, sp_mods)
	sc_settle(60)
	testing.expect_value(t, sc_rows(), "efghkl")

	editing :: proc() -> bool {return behavior_is_open(&g_app.beh, ID_SPACE_EDIT)}
	press_open :: proc(k: int) {
		sg := sc_geom()
		r := spaces_item_rects(&sg)[k]
		sc_click_at(r.x + 14, r.y + 10)
		sc_settle(30)
	}
	press_open(1)
	testing.expect(t, editing(), "a click on the open space")
	sc_shot("f1-edit")
	press_open(1)
	testing.expect(t, !editing(), "and again closes it")
	press_open(1)
	ev := Event{kind = .Text, text_len = 5}
	copy(ev.text[:], "Rocket"[:5])
	sc_frame(ev)
	testing.expect_value(t, spaces_name(1), "Rocke") // it was selected
	sc_key(.Escape)
	testing.expect(t, !editing())
	testing.expect_value(t, spaces_name(1), "Acme")
	press_open(1)
	copy(ev.text[:], "Shops"[:5])
	sc_frame(ev)
	sc_key(.Enter)
	testing.expect_value(t, spaces_name(1), "Shops")
	press_open(1)
	sc_key(.Backspace)
	testing.expect_value(t, spaces_name(1), "")
	sc_key(.Enter)
	testing.expect_value(t, spaces_name(1), "Shops") // never without one
	testing.expect_value(t, g_app.beh.focused_id != ID_SPACE_EDIT, true)

	// The arrows: down to the colours, on to the icons, to the themes.
	was_color := g_spaces.list[1].color
	press_open(1)
	sc_key(.Down)
	sc_key(.Right)
	sc_shot("f2-color")
	testing.expect_value(t, g_spaces.list[1].color, was_color) // only shown
	sc_key(.Enter)
	testing.expect_value(t, PS_COLORS[g_spaces.list[1].color - 1].name, "red")
	sc_key(.Down)
	sc_key(.Down)
	sc_key(.Enter)
	testing.expect(t, g_spaces.list[1].icon > 0)
	testing.expect(t, editing())
	sc_key(.Tab)
	sc_key(.Right)
	sc_key(.Right)
	sc_key(.Right)
	testing.expect_value(t, g_spaces.list[1].theme, 0)
	sc_key(.Enter)
	testing.expect_value(t, spaces_theme_of(1), Theme_Pick{own = true, preset = .Catppuccin, custom = -1})
	sc_settle(2)
	testing.expect(t, g_themes.fade > 0, "it fades in")
	sc_settle(30)
	sc_shot("f3-theme")
	testing.expect_value(t, theme_current(&g_app).surfaces[0], theme_build(.Catppuccin, true, true).surfaces[0])
	testing.expect_value(t, g_app.theme_preset, Theme_Preset.Neutral) // the app's is as it was
	sc_key(.Escape)

	// With a click, also where the app's own themes leave the window gray ("Tint surfaces" off).
	g_app.tint_surfaces = false
	press_open(1)
	plain := theme_current(&g_app).surfaces[0]
	for p in ([]Theme_Preset{.Nord, .Gruvbox}) {
		r := spaces_edit_theme_rect(1 + int(p))
		sc_click_at(r.x + r.w * 0.5, r.y + r.h * 0.5)
		sc_settle(30)
		testing.expect(t, editing())
		testing.expect_value(t, spaces_theme_of(1).preset, p)
		testing.expect_value(t, theme_current(&g_app).surfaces[0], theme_build(p, true, true).surfaces[0])
		sc_shot(fmt.tprintf("f8-%v", p))
	}
	testing.expect(t, theme_current(&g_app).surfaces[0] != plain)
	sc_key(.Escape)
	spaces_go(&g_app, 0)
	sc_settle(60)
	testing.expect_value(t, theme_current(&g_app).surfaces[0], theme_build(.Neutral, true, false).surfaces[0])
	spaces_go(&g_app, 1)
	sc_settle(60)
	g_app.tint_surfaces = true

	// A light one the person made, against the app's dark: the slide carries the window over and back.
	seed := seed_default()
	seed.mode = .Light
	saved_themes := g_themes
	defer {g_themes = saved_themes; themes_bump()}
	made := themes_upsert(&g_themes, -1, "Paper", seed)
	spaces_theme_set(1, {own = true, custom = made})
	sc_settle(30)
	testing.expect(t, !g_app.dark_mode)
	testing.expect(t, app_build_prefs_snapshot(&g_app).dark_mode, "the app stays dark in the file")
	press_open(1)
	sc_shot("f4-light")
	sc_key(.Escape)
	spaces_go(&g_app, 0)
	light := theme_current(&g_app)
	seen_mixed := 0
	for k in 0 ..< 26 {
		sc_frame()
		sc_shot(fmt.tprintf("g1-%02d", k))
		th := theme_current(&g_app)
		seen_mixed += int(th.mixed)
		testing.expect(t, g_themes.fade == 0, "the slide itself carries it")
	}
	sc_settle(40)
	testing.expect(t, seen_mixed > 4)
	dark := theme_current(&g_app)
	testing.expect(t, dark.dark && !dark.mixed && !light.dark && g_app.dark_mode)
	testing.expect_value(t, dark.text, theme_build(.Neutral, true, g_app.tint_surfaces).text)

	// Under the fingers it waits for them, and goes back with them.
	x, y = spt_header(0)
	spt_swipe(x, y, -14, 0, 8, lift = false)
	sc_shot("g2-held")
	held := theme_current(&g_app)
	sc_settle(10)
	testing.expect(t, held.mixed && theme_current(&g_app).surfaces == held.surfaces)
	sc_frame(Event{kind = .Scroll, x = x, y = y, phase = i32(Scroll_Phase.Cancelled), timestamp_s = g_spt_ts + 1})
	sc_settle(60)
	testing.expect_value(t, theme_current(&g_app).surfaces, dark.surfaces)

	// The same from a chat: a flick lands in the light one, a long pull comes back to the dark one.
	x, y = sc_at(fmt.tprintf("s-%s", sc_rows()[:1]))
	spt_swipe(x, y, -30, 0, 6)
	sc_settle(60)
	testing.expect_value(t, g_spaces.shown, 1)
	testing.expect(t, !g_app.dark_mode && !theme_current(&g_app).mixed && g_app.sb_swipe.mode == .Idle)
	x, y = sc_at(fmt.tprintf("s-%s", sc_rows()[:1]))
	spt_swipe(x, y, 14, 0, 14, lift = false)
	held = theme_current(&g_app)
	testing.expect(t, held.mixed, "the window comes along with the list")
	sc_shot("g3-chat-held")
	spt_lift(x, y)
	sc_settle(60)
	testing.expect_value(t, g_spaces.shown, 0)
	testing.expect_value(t, theme_current(&g_app).surfaces, dark.surfaces)
	testing.expect(t, g_app.dark_mode && g_app.sb_swipe.mode == .Idle)

	// Light and dark are the app's in a space with a built-in theme, and the theme's own in this one.
	toggle_dark_mode(&g_app)
	sc_settle(5)
	testing.expect(t, !g_app.dark_mode)
	toggle_dark_mode(&g_app)
	sc_settle(5)
	testing.expect(t, g_app.dark_mode)

	// With the sidebar away there is no slide: it fades.
	g_app.sidebar_open = false
	sc_settle(60)
	sc_key(.Num_2, sp_mods)
	sc_settle(3)
	testing.expect(t, g_themes.fade > 0 && theme_current(&g_app).mixed)
	sc_settle(40)
	testing.expect(t, !theme_current(&g_app).mixed && !g_app.dark_mode)
	spaces_edit_ask(1)
	sc_settle(20)
	testing.expect(t, editing())
	sc_shot("f5-no-sidebar")
	sc_key(.Escape)
	g_app.sidebar_open = true
	sc_settle(60)

	// Settings change what shows: this space's.
	themes_select_builtin(&g_app, .Nord)
	testing.expect_value(t, spaces_theme_of(1).preset, Theme_Preset.Nord)
	testing.expect_value(t, g_app.theme_preset, Theme_Preset.Neutral)
	spaces_theme_set(1, {own = true, custom = made})
	file2 := strings.clone(spaces_json())
	defer delete(file2)
	for want in ([]string{`"color":"red"`, `"icon":"`, `"theme_id":"`, `"name":"Shops"`}) do testing.expect(t, strings.contains(file2, want), want)
	spaces_parse(transmute([]u8)file2)
	testing.expect_value(t, spaces_json(), file2)
	testing.expect(t, spaces_theme_of(1).own)
	themes_delete(&g_themes, made)
	testing.expect_value(t, spaces_theme_of(1), Theme_Pick{}) // gone: the app's
	sc_settle(60)
	testing.expect(t, g_app.dark_mode)

	// ⌘K has it too.
	testing.expect_value(t, spt_cmd("edit sp", "f6-cmd"), "Edit space|Shops\nEdit space instructions|Shops\nEdit space memory|Shops")
	sc_key(.Enter)
	sc_settle(20)
	testing.expect(t, editing())
	sc_key(.Escape)
	sg = sc_geom()
	r0 := spaces_item_rects(&sg)[0]
	sc_frame(Event{kind = .Mouse_Move, x = r0.x + 14, y = r0.y + 10})
	sc_frame(Event{kind = .Right_Mouse_Down, x = r0.x + 14, y = r0.y + 10})
	sc_settle(20)
	testing.expect(t, behavior_is_open(&g_app.beh, ID_CONTEXT_MENU), "a right click is its menu")
	testing.expect_value(t, g_spaces.cur, 1)
	sc_shot("f9-menu")
	sc_key(.Escape)
	for sk, i in ([4]Skin_Id{.Mac_OS_X_Aqua, .Classic_95, .Cobalt_01, .Blades_05}) {
		g_app.skin = sk
		sc_settle(5)
		press_open(1)
		sc_shot(fmt.tprintf("f7-skin-%d", i))
		sc_key(.Escape)
	}
	g_app.skin = skin
	sc_settle(5)
}

// A press on item `label` of space `k`'s own menu, by hand.
@(private = "file")
spt_space_menu :: proc(t: ^testing.T, k: int, label: string, loc := #caller_location) {
	sg := sc_geom()
	r := spaces_item_rects(&sg)[k]
	x, y := r.x + 14, r.y + 10
	sc_frame(Event{kind = .Mouse_Move, x = x, y = y})
	sc_frame(Event{kind = .Right_Mouse_Down, x = x, y = y})
	sc_settle(20)
	items: [CTX_MENU_MAX]Ctx_Menu_Item
	n := build_ctx_menu_items(&g_app, &items)
	at := -1
	for it, i in items[:n] do if it.label == label do at = i
	if !testing.expect(t, at >= 0, label, loc = loc) do return
	for _ in 0 ..< at do sc_key(.Down)
	sc_key(.Enter)
	sc_settle(60)
}

// Every letter on screen where it was and as dark (a caret may be blinking).
@(private = "file")
spt_same_words :: proc(rest: []Quad) -> bool {
	j := 0
	for q in g_sc.quads[:g_sc.qc] {
		if q.kind != 1 do continue
		for j < len(rest) && rest[j].kind != 1 do j += 1
		if j >= len(rest) || rest[j] != q do return false
		j += 1
	}
	return true
}

// Nothing of the page is where it was at rest, but what spans it.
@(private = "file")
spt_all_away :: proc(rest: []Quad) -> bool {
	side := compute_shell_layout(1100, 700, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0).sidebar_clip_r
	left := side.x + side.w
	seen := 0
	for r in rest do if r.x > left + 8 && r.x + r.w < 1100 - 8 && r.kind < 1.5 && r.w > 2 {
		if !chrome_mac() && r.y < 40 && r.x > 1100 - 130 do continue // the window's own buttons stay
		seen += 1
		for q in g_sc.quads[:g_sc.qc] do if q.kind == r.kind && q.x == r.x && q.y == r.y && q.w == r.w && q.u0 == r.u0 && q.v0 == r.v0 do return false
	}
	return seen > 20
}

// Skins of their own, the menu, and the page beside the sidebar.
@(test)
test_spaces_page_and_skins :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/spaces-page-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	g_spt_talk = true
	saved_themes := g_themes
	defer {
		g_spt_talk = false
		wave_finish()
		diri_os_wake_owner_only(false)
		spaces_reset()
		g_themes = saved_themes
		g_app.skin = .Default
		themes_app_is()
		themes_bump()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbg, g_app.sidebar_scroll = {}, {}
		g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_frame_test_dt = 1.0 / 60
	defer g_frame_test_dt = 0
	if !spt_load(t, home) do return
	sc_click("s-e")
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	testing.expect(t, spt_menu(2, .Move_To_Space, -1))
	for _ in 0 ..< 8 {
		sc_frame()
		testing.expect(t, !spaces_pane_moving(), "the chat you made it from stays put")
	}
	sc_settle(60)

	// The page goes with the list, and comes to rest exactly as it is without a slide.
	rest := make([dynamic]Quad)
	defer delete(rest)
	spaces_go(&g_app, 0)
	sc_settle(80)
	append(&rest, ..g_sc.quads[:g_sc.qc])
	spaces_go(&g_app, 1)
	sc_settle(80)
	spaces_go(&g_app, 0)
	moved := 0
	for k in 0 ..< 30 {
		sc_frame()
		moved += int(spaces_pane_moving())
		sc_shot(fmt.tprintf("p1-%02d", k))
		if k == 6 do testing.expect(t, spt_all_away(rest[:]), "the title and the message box go with the chat")
	}
	testing.expect(t, moved > 8 && moved < 40)
	sc_settle(80)
	testing.expect(t, !spaces_pane_moving())
	testing.expect(t, spt_same_words(rest[:]), "exactly as it was")

	// Under the fingers it moves with them, comes back with them, and the other opens when they let go.
	x, y := spt_header(0)
	spt_swipe(x, y, -14, 0, 9, "p2", lift = false)
	testing.expect(t, spaces_pane_moving())
	testing.expect_value(t, sc_open(), "a")
	sc_frame(Event{kind = .Scroll, x = x, y = y, phase = i32(Scroll_Phase.Cancelled), timestamp_s = g_spt_ts + 1})
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	sc_settle(80)
	testing.expect_value(t, sc_open(), "a")
	testing.expect(t, spt_same_words(rest[:]), "exactly as it was")
	spt_swipe(x, y, -16, 0, 11)
	for k in 0 ..< 20 {
		sc_frame()
		sc_shot(fmt.tprintf("p3-%02d", k))
	}
	sc_settle(80)
	testing.expect_value(t, sc_open(), "e")

	// Turned round at once, and again.
	for k in ([4]int{0, 1, 0, 1}) {
		spaces_go(&g_app, k)
		sc_settle(5)
	}
	sc_settle(80)
	testing.expect_value(t, sc_open(), "e")
	testing.expect(t, !spaces_pane_moving())

	// A chat opened by its name is there at once; only the list goes.
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	for _ in 0 ..< 10 {
		sc_frame()
		testing.expect(t, !spaces_pane_moving())
	}
	sc_settle(60)
	testing.expect_value(t, g_spaces.cur, 0)

	// With the sidebar away the page still goes.
	g_app.sidebar_open = false
	sc_settle(60)
	spaces_go(&g_app, 1)
	sc_settle(5)
	testing.expect(t, spaces_pane_moving())
	sc_shot("p4-alone")
	sc_settle(60)
	testing.expect_value(t, sc_open(), "e")
	g_app.sidebar_open = true
	sc_settle(60)

	// A skin for this space, by hand; the app keeps its own.
	sg := sc_geom()
	r := spaces_item_rects(&sg)[1]
	sc_click_at(r.x + 14, r.y + 10)
	sc_settle(30)
	sc_shot("s0-edit")
	order := SKIN_BUILTIN_ORDER
	for id, i in order[1:] {
		b := spaces_edit_skin_rect(i)
		sc_click_at(b.x + b.w * 0.5, b.y + b.h * 0.5)
		sc_settle(40)
		testing.expect_value(t, g_app.skin, id)
		testing.expect_value(t, app_build_prefs_snapshot(&g_app).skin, Skin_Id.Default)
		testing.expect(t, spaces_edit_of() == 1, "it stays open")
		sc_shot(fmt.tprintf("s1-%v", id))
		file := strings.clone(spaces_json())
		defer delete(file)
		testing.expect_value(t, spaces_theme_of(1), Theme_Pick{own = true, custom = -1, skinned = true, skin = id})
	}
	sc_key(.Escape)

	// Between two skins the window fades, both ways, by a press and by the fingers.
	for k in ([2]int{0, 1}) {
		spaces_go(&g_app, k)
		sc_settle(3)
		testing.expect_value(t, wave_playing(), ODIN_OS == .Darwin) // elsewhere there is no fade: it changes at once
		testing.expect(t, !spaces_moving() && !spaces_pane_moving())
		testing.expect_value(t, g_app.skin, k == 0 ? Skin_Id.Default : Skin_Id.Blades_05)
		sc_settle(60)
		testing.expect(t, !wave_playing())
		sc_shot(fmt.tprintf("s2-%d", k))
	}
	if len(g_sc.png) > 0 {
		for k in ([2]int{0, 1}) {
			spaces_go(&g_app, k)
			for i in 0 ..< 22 {
				sc_frame()
				sc_shot(fmt.tprintf("w%d-%02d", k, i))
			}
			sc_settle(60)
		}
	}
	x, y = spt_header(2)
	spt_swipe(x, y, 16, 0, 11)
	testing.expect_value(t, g_app.skin, Skin_Id.Blades_05)
	sc_settle(3)
	testing.expect_value(t, g_app.skin, Skin_Id.Default)
	sc_settle(60)
	testing.expect_value(t, sc_open(), "a")
	testing.expect(t, !spaces_moving())

	// Settings change what shows, and it is kept in the file.
	spaces_go(&g_app, 1)
	sc_settle(60)
	apply_settings_select(&g_app, .Skin, 2)
	sc_settle(5)
	testing.expect_value(t, g_app.skin, Skin_Id.Classic_95)
	testing.expect_value(t, themes_app_skin(&g_app).id, Skin_Id.Default)
	file := strings.clone(spaces_json())
	defer delete(file)
	testing.expect(t, strings.contains(file, `"skin":"classic-95"`))
	spaces_parse(transmute([]u8)file)
	testing.expect_value(t, spaces_json(), file)
	sc_settle(10)
	testing.expect_value(t, g_app.skin, Skin_Id.Classic_95)
	apply_settings_select(&g_app, .Skin, 0)
	sc_settle(5)
	testing.expect_value(t, spaces_theme_of(1), Theme_Pick{})

	// The app in a skin with colours of its own: a theme picked for a space shows all the same.
	apply_settings_select(&g_app, .Skin, 6)
	sc_settle(20)
	testing.expect_value(t, themes_app_skin(&g_app).id, Skin_Id.Blades_05)
	spaces_theme_set(1, {own = true, preset = .Nord, custom = -1})
	sc_settle(60)
	testing.expect_value(t, g_app.skin, Skin_Id.Default)
	testing.expect_value(t, theme_current(&g_app).surfaces[0], theme_build(.Nord, g_app.dark_mode, true).surfaces[0])
	testing.expect_value(t, app_build_prefs_snapshot(&g_app).skin, Skin_Id.Blades_05)
	sc_shot("s3-nord")
	spaces_theme_set(1, {})
	sc_settle(20)
	testing.expect_value(t, g_app.skin, Skin_Id.Blades_05)

	// A plugin's skin: for a space, and as the app's own while a space has another. One whose plugin is away
	// for a while is not forgotten.
	slot, reg, err := skin_plugin_register_mem("spt-dark", "Dark", transmute([]u8)string(`{"schema_version":1,"name":"Dark","dark":true,"owns_palette":true}`))
	testing.expect(t, reg, err)
	spaces_theme_set(1, {own = true, custom = -1, skinned = true, skin = .Plugin, slot = slot})
	sc_settle(10)
	testing.expect_value(t, g_app.skin, Skin_Id.Plugin)
	testing.expect_value(t, app_build_prefs_snapshot(&g_app).skin, Skin_Id.Blades_05)
	testing.expect(t, strings.contains(spaces_json(), `"skin_plugin":"spt-dark"`))
	spaces_theme_set(1, {})
	sc_settle(10)
	apply_settings_select(&g_app, .Skin, len(order) + int(slot) - 1)
	spaces_theme_set(1, {own = true, custom = -1, skinned = true, skin = .Classic_95})
	sc_settle(10)
	testing.expect_value(t, g_app.skin, Skin_Id.Classic_95)
	testing.expect_value(t, app_build_prefs_snapshot(&g_app).skin_plugin, "spt-dark")
	skin_plugins_clear()
	sc_settle(10)
	testing.expect_value(t, app_build_prefs_snapshot(&g_app).skin_plugin, "spt-dark")
	spaces_theme_set(1, {})
	sc_settle(10)
	testing.expect_value(t, app_build_prefs_snapshot(&g_app).skin_plugin, "spt-dark")
	testing.expect_value(t, theme_current(&g_app).skin, Skin_Id.Default)

	// In a skin the page slides too, and the skin's own ground stays.
	order2 := order
	for id in order2[1:] {
		g_app.skin = id
		sc_settle(30)
		spaces_go(&g_app, 0)
		sc_settle(9)
		testing.expect(t, spaces_pane_moving())
		sc_shot(fmt.tprintf("s4-%v", id))
		sc_settle(60)
		spaces_go(&g_app, 1)
		sc_settle(60)
	}
	g_app.skin = .Default
	sc_settle(20)

	// ── Its menu ──
	spt_space_menu(t, 1, "New session")
	testing.expect(t, g_app.active_agent < 0)
	testing.expect_value(t, spaces_of_group(g_app.new_chat_group), 1)
	spt_space_menu(t, 0, "Edit space")
	testing.expect_value(t, spaces_edit_of(), 0)
	sc_key(.Escape)
	sc_settle(10)
	testing.expect(t, spt_menu(4, .Move_To_Space, -1))
	sc_settle(80)
	testing.expect_value(t, spaces_name(2), "Northwind")
	spt_space_menu(t, 2, "Move left")
	testing.expect_value(t, spaces_name(1), "Northwind")
	testing.expect_value(t, g_spaces.cur, 1)
	testing.expect_value(t, sc_rows(), "ij")
	spt_space_menu(t, 0, "Merge into Northwind")
	testing.expect_value(t, g_spaces.n, 2)
	testing.expect_value(t, sc_rows(), "abcdij")
	testing.expect_value(t, spaces_name(0), "Northwind")
	spt_space_menu(t, 1, "Merge into Northwind")
	testing.expect(t, !spaces_on())
	testing.expect_value(t, sc_rows(), "abcdefghijkl")
}

@(test)
test_spaces_theme_mix_stays_readable :: proc(t: ^testing.T) {
	d, l := theme_build(.Neutral, true, true), theme_build(.Nord, false, true)
	testing.expect_value(t, theme_mix(d, l, 0), d)
	testing.expect_value(t, theme_mix(d, l, 1), l)
	low := 0
	for k in 1 ..< 50 {
		m := theme_mix(d, l, f32(k) / 50)
		testing.expect_value(t, m.dark, k < 25)
		if contrast_ratio(opaque_color(m.text), opaque_color(m.surfaces[1])) < 3 do low += 1
	}
	testing.expectf(t, low <= 8, "hard to read for %d of 50 steps", low)
}

@(test)
test_space_chat_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	// Windows paths already require JSON escaping. Exercise it on Unix too.
	pattern :: "space-chat-*" when ODIN_OS == .Windows else `space-"chat"-*`
	home := os.make_directory_temp("", pattern, context.allocator) or_else ""
	if !testing.expect(t, len(home) > 0) do return
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		spaces_reset()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.sbg, g_app.sidebar_scroll = {}, {}
		g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	}

	// A long test: no feature tip may come up under the list while it runs.
	tips_were := g_ftips.dismissed
	for id in Feature_Tip_Id do g_ftips.dismissed += {id}
	defer g_ftips.dismissed = tips_were

	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_frame_test_dt = 1.0 / 60
	defer g_frame_test_dt = 0

	dir := fmt.aprintf("%s/.diri-odin", home)
	was := g_test_data_dir
	g_test_data_dir = dir
	defer {g_test_data_dir = was; delete(dir)}
	if !spt_load(t, home) do return
	app := &g_app
	spaces_load()
	testing.expect(t, !spaces_on() && os.exists(space_chat_path(SPACE_PERSONAL)))
	testing.expect_value(t, sc_open(), "a") // creating the chat didn't take focus
	empty :: proc(t: ^testing.T) -> Rect {
		sg := sc_geom()
		n := 0
		r: Rect
		for row in sg.rows[:sg.row_count] do if row.kind == .Space_Chat {
			r = row.r
			n += 1
		}
		testing.expect_value(t, n, 1)
		testing.expect(t, r.w > 0)
		testing.expect(t, r.y + r.h <= sg.list_vp_r.y)
		for hdr in sg.group_hdr_r[:sg.group_count] do if hdr.w > 0 && hdr.y >= sg.list_vp_r.y do testing.expect(t, r.y < hdr.y)
		return r
	}
	_ = empty(t)
	sc_shot("space-first")
	app.client.state.threads[1].pinned = true
	for name in ([2]string{"Loose one", "Loose two"}) {
		append(&app.client.state.threads, Store_Thread{id = strings.clone(name), group_idx = -1, title = strings.clone(name), model_id = strings.clone("claude-opus-5-5"), updated_at = diri_now_unix()})
	}
	app.client.roster_version += 1
	sync_app_from_daemon(app)
	sc_settle(45)
	r := empty(t)
	_, ly := sc_at("Loose one")
	_, py := sc_at("s-b")
	testing.expect(t, ly > r.y+r.h && py > ly)
	sg := sc_geom()
	testing.expect_value(t, sg.rows[2].kind, Sidebar_Item_Kind.Space_Chat)
	testing.expect(t, sg.list_vp_r.y > r.y+r.h)
	testing.expect_value(t, sg.rows[5].agent_idx, find_agent_idx_by_id(app, "s-b"))
	sc_shot("space-coexist")
	sc_frame(Event{kind = .Scroll, x = 120, y = 320, dy = -430})
	sc_settle(60)
	scrolled := sc_geom()
	testing.expect(t, app.sidebar_scroll.offset > 40)
	testing.expect_value(t, scrolled.rows[2].r, r)
	sc_shot("space-scrolled")
	sc_click_at(r.x+60, r.y+12)
	sc_settle(10)
	testing.expect_value(t, app.new_chat_group, -3)
	sc_key(.Down, MOD_CMD)
	sc_settle(30)
	testing.expect_value(t, app.active_agent, sg.rows[3].agent_idx)
	sc_key(.Up, MOD_CMD)
	sc_settle(30)
	testing.expect_value(t, app.active_agent, -1)
	sc_settle()
	testing.expect_value(t, app.new_chat_group, -3)
	_ = field_append_text(&app.composer_field, "hi", true)
	sc_settle()
	_ = empty(t)
	sc_shot("space-draft")
	sc_key(.T, MOD_CMD)
	sc_settle()
	testing.expect_value(t, app.new_chat_group, -1)
	pp_open(app, Rect{455, 350, 120, 26}, 1100, 760)
	sc_settle()
	testing.expect_value(t, pp_row_label(g_pp.rows[0]), "No project")
	testing.expect_value(t, pp_row_label(g_pp.rows[1]), "garden")
	sc_shot("space-picker")
	sc_key(.Escape)
	r = empty(t)
	sc_click_at(r.x+60, r.y+12)
	sc_settle()
	testing.expect_value(t, field_str(&app.composer_field), "hi")
	field_clear(&app.composer_field)
	testing.expect_value(t, new_session_project_label(app), "Diri")
	testing.expect_value(t, mention_project_root(), space_chat_path(SPACE_PERSONAL))
	testing.expect_value(t, app.group_count, len(SPT_PROJECTS))
	testing.expect(t, !spaces_on())
	sc_shot("space-new")
	// The same instant-send path as Enter, waiting for a daemon in the scratch home.
	send :: proc(app: ^App_State, prompt: string) -> string {
		app.client.expected = true
		submit_prompt(app, prompt)
		app.client.expected = false
		id := strings.clone(app_active_thread_id(app))
		send_instant_forget(&app.client, id)
		if ti := store_find_thread(&app.client.state, id); ti >= 0 {
			th := &app.client.state.threads[ti]
			th.running = false
			if len(th.messages) > 1 {
				delete(th.messages[1].text)
				th.messages[1].text = strings.clone("The garden and the shop are in separate projects.")
			}
		}
		sync_app_from_daemon(app)
		sc_settle(70)
		return id
	}
	first := send(app, "Which projects are here?")
	defer delete(first)
	if !testing.expect(t, len(first) > 0 && space_thread_id(app_active_store_thread(app)) == SPACE_PERSONAL) do return
	live := sc_geom()
	testing.expect_value(t, live.rows[2].agent_idx, find_agent_idx_by_id(app, first))
	testing.expect(t, !strings.contains(sc_rows(), first[2:])) // absent from scrolling agent rows
	testing.expect_value(t, app.sbg.sec_len[.Space_Chat], i32(1))
	testing.expect_value(t, app.sbg.sec_len[.Ungrouped], i32(2))
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	sc_settle()
	sc_shot("space-diri")
	old_dark, old_zoom := app.dark_mode, app.ui_zoom
	app.dark_mode, app.ui_zoom = false, 1.25
	testing.expect(t, diri_os_headless_init(2, app.ui_zoom))
	sc_settle(45)
	sc_shot("space-light-125")
	app.dark_mode, app.ui_zoom = old_dark, old_zoom
	testing.expect(t, diri_os_headless_init(2, old_zoom))
	sc_settle(45)
	spaces_ctx_run(app, .Space_Edit, 0)
	sc_settle(30)
	testing.expect_value(t, spaces_edit_of(), 0)
	testing.expect_value(t, spaces_name(0), "Diri")
	testing.expect_value(t, g_spaces.list[0].icon, SPACE_DIRI_ICON)
	sc_shot("space-single-editor")
	sc_key(.Escape)
	sc_settle()
	// A scrolled list can have a project under the fixed row. Neither the
	// press nor a drag from the icon may reach that project.
	select_agent(app, find_agent_idx_by_id(app, "Loose one"))
	sc_settle()
	sc_frame(Event{kind = .Scroll, x = 120, y = 320, dy = -430})
	sc_settle(45)
	pinned := sc_geom()
	testing.expect_value(t, pinned.rows[2].r, r)
	sc_frame(Event{kind = .Mouse_Down, x = r.x+16, y = r.y+14, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Move, x = r.x+40, y = r.y+100})
	testing.expect(t, !sb_drag_active(&app.sb_drag))
	sc_frame(Event{kind = .Mouse_Up, x = r.x+40, y = r.y+100})
	sc_settle()
	testing.expect_value(t, app_active_thread_id(app), first)
	sc_frame(Event{kind = .Right_Mouse_Down, x = r.x+70, y = r.y+14})
	sc_settle()
	testing.expect_value(t, app.ctx_menu.target_kind, Ctx_Target_Kind.Agent)
	testing.expect_value(t, app.ctx_menu.target_idx, find_agent_idx_by_id(app, first))
	sc_shot("space-menu")
	sc_key(.Escape)
	sc_settle()
	// The shortest supported window still separates the fixed and scrolling areas.
	for side in ([2]Sidebar_Side{.Left, .Right}) {
		app.sidebar_side = side
		lay := compute_shell_layout(720, 300, side, app.sidebar_width, 1, side == .Left ? 0 : 1)
		short := compute_sidebar_geom_in_box(app, lay.sidebar_content_x, lay.sb_top_y, lay.sidebar_full_w, 0, 300, lay.sidebar_clip_r)
		testing.expect(t, short.rows[2].r.y + short.rows[2].r.h <= short.list_vp_r.y && short.list_vp_r.h > 0)
		testing.expect(t, !sbg_list_hit(&short, short.rows[2].r.x+30, short.rows[2].r.y+10))
	}
	app.sidebar_side = .Left
	testing.expect(t, !rename_start(app, app.active_agent))
	if len(g_sc.png) > 0 {
		sc_frame(Event{kind = .Mouse_Move, x = 660, y = 280})
		for _ in 0 ..< 30 {
			dark: bool
			ime: [4]f32
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 800, 360, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime)
		}
		bg := g_sc.bg
		bg[3] = 1
		cp := strings.clone_to_cstring(fmt.tprintf("%s/space-small.png", g_sc.png), context.temp_allocator)
		testing.expect(t, diri_os_headless_render_png(cp, g_sc.qc, 800, 360, &bg[0]))
		sc_settle(45)
	}
	for _ in 0 ..< 2 {
		space_chat_action(app, .Space_Chat, 0)
		sc_settle()
		_ = empty(t)
		testing.expect_value(t, len(app.client.state.threads), len(SPT_PROJECTS)*2+3)
	}
	second := send(app, "Start a new conversation")
	defer delete(second)
	one, two := find_agent_idx_by_id(app, first), find_agent_idx_by_id(app, second)
	if !testing.expect(t, one >= 0 && two >= 0 && one != two) do return
	testing.expect(t, sbg_closed_now(app, one) && !sbg_closed_now(app, two))
	select_agent(app, one)
	sc_settle()
	testing.expect(t, !sbg_closed_now(app, one) && sbg_closed_now(app, two))
	sbg_settle(app, one)
	sc_settle(60)
	_ = empty(t)
	sbg_reopen(app, one)
	sc_settle()
	testing.expect_value(t, app.sbg.sec_top[.Space_Chat], i32(1))
	testing.expect(t, spt_menu(2, .Move_To_Space, -1))
	sc_settle(70)
	spaces_go(app, 1)
	sc_settle(70)
	testing.expect_value(t, g_spaces.cur, 1)
	testing.expect_value(t, space_chat_id(0), SPACE_PERSONAL)
	testing.expect(t, !strings.contains(sc_rows(), first[2:]))
	testing.expect(t, os.exists(space_chat_path(space_chat_id(1))))
	testing.expect(t, !strings.contains(sc_rows(), "ose one"))
	r = empty(t)
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	sc_settle()
	sc_shot("space-created")
	sc_click_at(r.x+60, r.y+12)
	sc_settle()
	other := strings.clone(space_chat_id(1))
	defer delete(other)
	testing.expect_value(t, mention_project_root(), space_chat_path(other))
	third := send(app, "Which projects are in this space?")
	defer delete(third)
	testing.expect_value(t, space_thread_id(app_active_store_thread(app)), other)
	testing.expect_value(t, g_spaces.cur, 1)
	sc_frame(Event{kind = .Mouse_Move, x = 700, y = 400})
	sc_settle()
	sc_shot("space-acme")
	sp_rename(1, "Hunter")
	g_spaces.list[1].icon = project_style_glyph_id("rocket")
	sc_settle()
	testing.expect_value(t, spaces_name(1), "Hunter")
	testing.expect_value(t, space_thread_id(app_active_store_thread(app)), other)
	sc_shot("space-renamed")
	spaces_go(app, 0)
	sc_settle(70)
	testing.expect_value(t, g_spaces.cur, 0)
	back := sc_geom()
	testing.expect_value(t, back.rows[2].agent_idx, find_agent_idx_by_id(app, first))
	testing.expect_value(t, spaces_name(0), "Diri")
	testing.expect_value(t, g_spaces.list[0].icon, SPACE_DIRI_ICON)
	sc_click_at(r.x+60, r.y+12)
	sc_settle(30)
	testing.expect_value(t, app_active_thread_id(app), first)
	sc_shot("space-diri-after-create")
	spaces_edit_ask(0)
	sc_settle(30)
	sc_shot("space-editor")
	ev := Event{kind = .Text, text_len = 6}
	copy(ev.text[:], "Studio")
	sc_frame(ev)
	sc_key(.Tab)
	sc_key(.Tab)
	sc_key(.Right)
	sc_key(.Enter)
	sc_key(.Tab, MOD_SHIFT)
	sc_key(.Tab, MOD_SHIFT)
	sc_key(.Enter)
	sc_settle(30)
	testing.expect_value(t, spaces_name(0), "Studio")
	testing.expect_value(t, g_spaces.list[0].icon, project_style_glyph_id("briefcase"))
	testing.expect_value(t, space_thread_id(app_active_store_thread(app)), SPACE_PERSONAL)
	sc_shot("space-diri-custom")
	testing.expect(t, !strings.contains(sc_rows(), third[2:]))
	space_chat_action(app, .Space_Memory, 0)
	sc_settle(60)
	testing.expect_value(t, diff_view_cwd(), space_chat_path(SPACE_PERSONAL))
	if !testing.expect(t, g_fv.doc != nil && g_fv.doc.kind == .Text && !g_fv.doc.reading) do return
	fv_index_load_now(diff_view_cwd())
	fd_insert(g_fv.doc, "Use metric units for garden measurements.", .Type, 1)
	testing.expect(t, fv_save())
	sc_settle(45)
	sc_shot("space-memory")
	space_chat_action(app, .Space_Instructions, 0)
	sc_settle(30)
	testing.expect(t, strings.has_suffix(g_fv.doc.path, "/INSTRUCTIONS.md") && !g_fv.doc.reading)
}
