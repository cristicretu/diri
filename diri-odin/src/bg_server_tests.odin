package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// A chat whose agent is done but left a dev server running, next to one whose agent is at work.
// DIRI_SIDEBAR_PNG=<dir> also writes the frames.

@(private = "file")
bgs_state :: proc(home: string, server_running, agent_running, only: bool) -> string {
	now := diri_now_unix()
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"s-srv"}},"groups":[{{"name":"fennel","path":"%s/fennel"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"s-srv","group_idx":0,"title":"Preview the recipe page","cwd":"%s/fennel","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d`, home, now - 30)
	if server_running {
		fmt.sbprintf(&b, `,"background":true,"only_commands":%v,"live_ok":true,"commands":`, only)
		json_write_str(&b, fmt.tprintf("%d\x1fpnpm dev", now - 12 * 60 - 5))
	}
	fmt.sbprintf(&b, `,"messages":[{{"from_user":true,"text":"Start the dev server so I can look at the new recipe page."}},{{"started_at":%d,"worked_secs":41,"model_id":"claude-opus-5-5","text":"The dev server is up at http://localhost:5173/recipes. It keeps running in the background, so edits show up as you save. The new page has the search field inside the list and opens a recipe in one tap.","steps":["Bash pnpm dev"]}}]}}`, now - 13 * 60)
	fmt.sbprintf(&b, `,{{"id":"s-work","group_idx":0,"title":"Fix the timer drift","cwd":"%s/fennel","model_id":"claude-opus-5-5","last_provider":"claude","running":%v,"updated_at":%d,"messages":[{{"from_user":true,"text":"The kitchen timer runs slow after a few minutes. Find out why."}},{{"started_at":%d,"model_id":"claude-opus-5-5","text":"","steps":["Read src/Timer.swift"]}}]}}`, home, agent_running, now - 20, now - 95)
	fmt.sbprintf(&b, `,{{"id":"s-idle","group_idx":0,"title":"Weekly email","cwd":"%s/fennel","model_id":"claude-opus-5-5","updated_at":%d,"messages":[]}}`, home, now - 90000)
	fmt.sbprintf(&b, "]}")
	return strings.to_string(b)
}

@(test)
test_bg_server_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/bg-server-%d", #directory, os.get_pid())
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
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_fam, g_fam_page = {}, {}
		g_app.active_agent = -1
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)

	// 1. The agent is done and left a dev server on: it reads as done, not as working.
	if !sc_load(t, home, bgs_state(home, true, true, true), "s-srv") do return
	sc_settle(40)
	a := &g_app.agents[func_idx("s-srv")]
	testing.expect_value(t, resolve_agent_status(a), Thread_Status.Left_On)
	testing.expect(t, !row_working(a), "its turn is over")
	live := app_active_store_thread(&g_app)
	testing.expect(t, !thread_composer(&g_app, live, model_spec_by_id(live.model_id)).stop, "the box sends; Stop is on the line")
	testing.expect_value(t, resolve_agent_status(&g_app.agents[func_idx("s-work")]), Thread_Status.Working)
	testing.expect_value(t, sbg_slot_kind(.Left_On, false), Sbg_Slot_Kind.Left_On)
	sc_shot("bgs-01-server")

	// 2. Stop is there only with the pointer on the line, and stops that chat's process.
	testing.expect(t, g_fam.line_r.w > 0 && g_fam.stop_r.w == 0)
	ly := g_fam.line_r.y + g_fam.line_r.h * 0.5
	sc_frame(Event{kind = .Mouse_Move, x = g_fam.line_r.x + g_fam.line_r.w + 200, y = ly})
	sc_settle(4)
	testing.expect(t, g_fam.stop_r.w > 0, "Stop under the pointer")
	testing.expect_value(t, g_fam.stop_ai, func_idx("s-srv"))
	sc_shot("bgs-02-hover")
	sr := g_fam.stop_r
	sc_frame(Event{kind = .Mouse_Move, x = sr.x + sr.w * 0.5, y = ly})
	sc_settle(2)
	sc_shot("bgs-03-hover-stop")
	sc_frame(Event{kind = .Mouse_Down, x = sr.x + sr.w * 0.5, y = ly, key = Key_Code(1)})
	sc_frame(Event{kind = .Mouse_Up, x = sr.x + sr.w * 0.5, y = ly})
	testing.expect(t, !g_fam.open, "Stop doesn't open the lines")

	// 3. A daemon from before this says only `background`: it stays working, as it was.
	if !sc_load(t, home, bgs_state(home, true, true, false), "s-srv") do return
	sc_settle(10)
	testing.expect_value(t, resolve_agent_status(&g_app.agents[func_idx("s-srv")]), Thread_Status.Working)
	sc_shot("bgs-04-old-daemon")

	// 4. Seen from another chat.
	if !sc_load(t, home, bgs_state(home, true, true, true), "s-work") do return
	sc_settle(3)
	sc_shot("bgs-05-settling")
	time.sleep(700 * time.Millisecond) // the marks keep the app's clock
	sc_settle(4)
	sc_shot("bgs-06-other")

	// 5. The turn ends while you watch: the dots stop where they are and all but the middle go quiet.
	// The marks' clock is held and stepped, so every frame is the same on every run.
	if len(g_sc.png) > 0 {
		g_edge.held, g_edge.t = true, 100
		defer g_edge.held = false
		if !sc_load(t, home, bgs_state(home, true, true, false), "s-work") do return
		sc_settle(4)
		if !sc_load(t, home, bgs_state(home, true, true, true), "s-work") do return
		for k in 0 ..= 9 {
			g_edge.t = 100 + f64(k) * 0.06
			sc_frame()
			sc_shot(fmt.tprintf("settle/frame_%02d", k))
		}
	}
}

@(private = "file")
func_idx :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}
