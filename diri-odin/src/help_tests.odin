package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Every topic has words in every language, short enough to be read at a glance.
@(test)
test_help_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, len(Help_Topic) % HELP_GROUPS, 0)
	for loc in Locale {
		for id in Help_Topic {
			testing.expectf(t, len(help_topic_name(loc, id)) > 0, "%v %v has no name", loc, id)
			line := help_topic_line(loc, id)
			testing.expectf(t, len(line) > 0 && len(line) <= 160, "%v %v: %d bytes", loc, id, len(line))
			testing.expectf(t, !strings.contains(line, "·"), "%v %v: no middots", loc, id)
			testing.expectf(t, id == .Undo || len(help_topic_action(loc, id)) > 0, "%v %v has no button", loc, id)
		}
		for l in Help_Link do testing.expect(t, len(HELP_LINKS[loc][l]) > 0)
	}
}

// Arrows follow the columns.
@(test)
test_help_arrows :: proc(t: ^testing.T) {
	h := new(Help_State)
	defer free(h)
	for id in Help_Topic do h.row_r[id] = Rect{f32(help_group(id)) * 200, f32(int(id) % 6) * 30, 180, 30}
	step :: proc(h: ^Help_State, dx, dy: f32) -> bool {
		id, ok := help_beside(h, dx, dy)
		if ok do h.ribbon.id = id
		return ok
	}
	h.ribbon.id = .Chat
	testing.expect(t, !step(h, 0, -1) && !step(h, -1, 0), "nothing above or left of the first")
	testing.expect(t, step(h, 0, 1))
	testing.expect_value(t, h.ribbon.id, Help_Topic.Ask_Another)
	testing.expect(t, step(h, 1, 0))
	testing.expect_value(t, h.ribbon.id, Help_Topic.Side_By_Side)
	testing.expect(t, step(h, 1, 0))
	testing.expect_value(t, h.ribbon.id, Help_Topic.Events)
	testing.expect(t, !step(h, 1, 0), "nothing right of the last column")
	// A topic this system doesn't have leaves no gap.
	h.row_r[.Computer] = {}
	testing.expect(t, step(h, 0, 1))
	testing.expect_value(t, h.ribbon.id, Help_Topic.Use_Apps)
}

// The page through the real frame. DIRI_HELP_PNG=<folder> also saves pictures of it; with
// DIRI_HELP_FILM set as well, every frame of a few moves.
@(test)
test_help_page :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()

	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/help-settings-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, _ := os.lookup_env("DIRI_HELP_PNG", context.allocator)
	defer delete(png)
	film, _ := os.lookup_env("DIRI_HELP_FILM", context.allocator)
	defer delete(film)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	saved_help := new_clone(g_help)
	saved_red := g_help_force_reduce
	saved_loc := g_app.locale
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
		g_app.locale = saved_loc
		g_help = saved_help^
		free(saved_help)
		g_help_force_reduce = saved_red
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
		dir:   string,
		film:  bool,
		shot:  int,
	}
	frame :: proc(f: ^F, events: ..Event) {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	save :: proc(f: ^F, name: string) {
		if len(f.dir) == 0 do return
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", f.dir, name), f.qc, f.w, f.h, &bg[0])
	}
	run :: proc(f: ^F, n: int) {
		for _ in 0 ..< n {
			frame(f)
			if f.film {
				save(f, fmt.tprintf("film-%04d", f.shot))
				f.shot += 1
			}
		}
	}
	click :: proc(f: ^F, r: Rect) {
		x, y := r.x + r.w * 0.5, r.y + r.h * 0.5
		frame(f, Event{kind = .Mouse_Move, x = x, y = y})
		frame(f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		frame(f, Event{kind = .Mouse_Up, x = x, y = y})
	}
	open :: proc(f: ^F) {
		_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})
		g_app.settings_tab = .Help
		g_app.settings_scroll.offset = 0
		help_settings_on_open()
		frame(f)
	}

	f := F{w = 1100, h = 760, dir = png}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	g_app.locale = .EN
	g_help = {}
	g_help_force_reduce = false

	open(&f)
	for _ in 0 ..< 16 do frame(&f, Event{kind = .Mouse_Move, x = 5, y = 5}) // Settings itself is in
	help_settings_on_open()
	f.film = len(film) > 0
	run(&f, 140)

	// All of it is on the page: nothing to scroll in a window of the usual size.
	testing.expect(t, g_app.settings_scroll.content_h <= g_help.vp.h, "Help fits without scrolling")
	for id in Help_Topic do testing.expectf(t, (g_help.row_r[id].w > 0) == help_topic_here(id), "%v", id)

	// At rest it asks for no frames.
	testing.expect(t, help_ribbon_resting(&g_help.ribbon))

	// A click picks, and the ribbon sets off from where it was: no jump in the first frame.
	before := new_clone(g_help.ribbon.now)
	defer free(before)
	click(&f, g_help.row_r[.Ask_Another])
	testing.expect_value(t, g_help.ribbon.id, Help_Topic.Ask_Another)
	far: f32
	for n in 0 ..< RIB_N do for i in 0 ..= RIB_M {
		d := g_help.ribbon.now[n][i] - before[n][i]
		far = max(far, abs(d[0]), abs(d[1]))
	}
	testing.expectf(t, far < 24, "the ribbon jumped %.1f pt", far)
	run(&f, 20) // and is interrupted halfway
	mid := new_clone(g_help.ribbon.now)
	defer free(mid)
	click(&f, g_help.row_r[.Canvas])
	far = 0
	for n in 0 ..< RIB_N do for i in 0 ..= RIB_M {
		d := g_help.ribbon.now[n][i] - mid[n][i]
		far = max(far, abs(d[0]), abs(d[1]))
	}
	testing.expectf(t, far < 60, "interrupted, the ribbon jumped %.1f pt", far)
	run(&f, 130)
	if f.film {
		for id in ([3]Help_Topic{.Schedule, .Mark_Up, .Tools}) {
			click(&f, g_help.row_r[id])
			run(&f, 125)
		}
	}
	f.film = false

	// Every figure stays on its stage, up and down.
	for id in Help_Topic {
		if !help_topic_here(id) do continue
		help_pick(&g_help, id)
		run(&f, 130)
		for n in 0 ..< RIB_N do for i in 0 ..= RIB_M {
			y := g_help.ribbon.now[n][i][1]
			if y < 0 || y > g_help.stage.h {
				testing.expectf(t, false, "%v: strand %d leaves the stage (%.1f of %.1f)", id, n, y, g_help.stage.h)
				break
			}
		}
		testing.expectf(t, f.qc < 12000, "%v: %d quads", id, f.qc)
		save(&f, fmt.tprintf("dark-%02d-%v", int(id) + 1, id))
	}
	if len(png) > 0 {
		g_app.dark_mode = false
		for id in Help_Topic {
			help_pick(&g_help, id)
			run(&f, 130)
			save(&f, fmt.tprintf("light-%02d-%v", int(id) + 1, id))
		}
		for loc in ([2]Locale{.ES, .ZH}) {
			g_app.locale = loc
			for id in ([4]Help_Topic{.Chat, .Permission, .Changes, .Notes}) {
				help_pick(&g_help, id)
				run(&f, 130)
				save(&f, fmt.tprintf("%v-%02d-%v", loc, int(id) + 1, id))
			}
		}
		g_app.locale = .EN
		g_app.dark_mode = true
		for size in ([3][2]f32{{860, 600}, {700, 520}, {1600, 1000}}) {
			f.w, f.h = size[0], size[1]
			help_pick(&g_help, .Computer)
			run(&f, 130)
			save(&f, fmt.tprintf("size-%dx%d", int(f.w), int(f.h)))
		}
		f.w, f.h = 1100, 760
		run(&f, 3)
	}

	// Keys: down the column, and ⏎ does what the button does.
	help_pick(&g_help, .Chat)
	run(&f, 2)
	frame(&f, Event{kind = .Key_Down, key = .Down})
	testing.expect_value(t, g_help.ribbon.id, Help_Topic.Ask_Another)
	frame(&f)
	frame(&f, Event{kind = .Key_Down, key = .Enter})
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	testing.expect(t, strings.has_suffix(field_str(&g_app.composer_field), "@"), "the @ is in the message box")

	// Buttons that lead to a page of Settings stay in Settings.
	pages := [?]struct {
		id:  Help_Topic,
		tab: Settings_Tab,
	}{{.Permission, .General}, {.Events, .Events}, {.Computer, .Hosts}, {.Tools, .Mcp}}
	for p in pages {
		open(&f)
		help_pick(&g_help, p.id)
		run(&f, 2)
		click(&f, g_help.act_r)
		testing.expect_value(t, g_app.settings_tab, p.tab)
		testing.expect(t, behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG))
	}

	// Nothing to open without a project: no button.
	open(&f)
	help_pick(&g_help, .Changes)
	run(&f, 2)
	testing.expect_value(t, g_help.act_r.w, f32(0))

	// The links.
	click(&f, g_help.link_r[.Keys])
	testing.expect_value(t, g_app.settings_tab, Settings_Tab.Keyboard)

	// The ring opens over the window, waiting for a click.
	open(&f)
	help_pick(&g_help, .Ring)
	run(&f, 2)
	click(&f, g_help.act_r)
	testing.expect_value(t, g_app.beh.overlay_count, 0)
	testing.expect(t, g_ring.sticky, "the ring is open")
	frame(&f, Event{kind = .Key_Down, key = .Escape})

	// Reduce Motion: the still picture, at once.
	g_help_force_reduce = true
	open(&f)
	help_pick(&g_help, .Notes)
	frame(&f)
	testing.expect(t, help_ribbon_resting(&g_help.ribbon))
	save(&f, "reduce")
}
