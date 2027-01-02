package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Every Settings page through the real app_frame, from fixture data only.
// DIRI_SETTINGS_PNG=<dir> also writes one PNG per page.
@(test)
test_settings_pages_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/settings-pages-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SETTINGS_PNG", context.allocator)
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
		g_app.settings_tab = .General
		g_app.settings_scroll.offset = 0
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	F :: struct {
		quads: [^]Quad,
		cap:   i32,
		qc:    i32,
		bg:    [4]f32,
		w, h:  f32,
	}
	frame :: proc(f: ^F, events: ..Event) -> bool {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		return app_frame(raw_data(events), i32(len(events)), f.w, f.h, 1.0 / 60, f.quads, f.cap, &f.qc, &f.bg, &dark, &ime)
	}
	settle :: proc(f: ^F) {for _ in 0 ..< 40 do _ = frame(f)}
	f := F{w = 1100, h = 760}
	f.quads = diri_os_headless_quad_buf(&f.cap)
	app_init()
	g_app.onboarding.active = false
	g_app.dark_mode = true
	_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{id = ID_SETTINGS_DIALOG, kind = .Modal})

	for tab in Settings_Tab {
		if !settings_tab_here(tab) do continue
		g_app.settings_tab = tab
		g_app.settings_scroll.offset = 0
		settle(&f)
		testing.expect(t, behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG))
		if tab == .Notifications {
			br := alert_bridge(&g_alerts)
			auth := br.auth
			defer br.auth = auth
			br.auth = proc() -> Notify_Auth {return .Authorized}
			v := &g_notify_settings
			testing.expect(t, notify_settings_click(&g_app, v.quiet_r.x + 5, v.quiet_r.y + 5))
			settle(&f)
			testing.expect(t, g_app.notify.quiet.enabled)
			if has_png do _ = diri_os_headless_render_png(fmt.ctprintf("%s/quiet-hours.png", png), f.qc, f.w, f.h, &f.bg[0])
			for r, i in v.time_r {
				testing.expect(t, notify_settings_click(&g_app, r.x + 5, r.y + 5))
				settle(&f)
				if has_png && i == 1 do _ = diri_os_headless_render_png(fmt.ctprintf("%s/quiet-hours-end.png", png), f.qc, f.w, f.h, &f.bg[0])
				if i == 0 {
					testing.expect(t, notify_settings_key(&g_app, .Down))
					testing.expect(t, notify_settings_key(&g_app, .Enter))
				} else {
					next := ff_list_row(&v.time_list, v.time_menu_r, v.time_list.cur + 1)
					testing.expect(t, notify_settings_click(&g_app, next.x + 5, next.y + 5))
				}
			}
			testing.expect_value(t, g_app.notify.quiet, Quiet_Hours{true, 22 * 60 + 15, 8 * 60 + 15})
			f.w, f.h = 640, 420
			settle(&f)
			testing.expect(t, v.time_r[0].y > v.quiet_r.y + v.quiet_r.h, "times fit under the label in a narrow window")
			if has_png do _ = diri_os_headless_render_png(fmt.ctprintf("%s/quiet-hours-small.png", png), f.qc, f.w, f.h, &f.bg[0])
			f.w, f.h = 1100, 760
			g_app.notify.quiet = QUIET_DEFAULT
			settle(&f)
		}
		if !has_png do continue
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/%02d-tab%d.png", png, settings_nav_order(tab), tab), f.qc, f.w, f.h, &bg[0])
	}
	// General's two views, from General's rows; Esc comes back.
	rules := [?][2]string{{"/Users/sam/code/atlas", "mcp__plugin_slack_slack__slack_read_channel"}, {"/Users/sam/code/web", "WebFetch"}, {"/Users/sam/code/atlas", "mcp__diri-computer-use__cua_open"}}
	for r in rules do append(&g_app.client.state.approval_rules, Approval_Rule{project = strings.clone(r[0]), tool = strings.clone(r[1])})
	defer {
		for &r in g_app.client.state.approval_rules {delete(r.project); delete(r.tool)}
		clear(&g_app.client.state.approval_rules)
	}
	order := perm_rules_by_project(g_app.client.state.approval_rules[:])
	testing.expect_value(t, len(order), 3)
	testing.expect(t, order[0] == 0 && order[1] == 2 && order[2] == 1, "one heading per project")
	wtc_view_fixture(WTC_RENDER_FIXTURE)
	g_app.settings_tab = .General
	settle(&f)
	testing.expect(t, g_set_gen.allowed_r.w > 0 && g_set_gen.wtc_r.w > 0, "a row for each view")
	if has_png {
		bg := f.bg
		bg[3] = 1
		_ = diri_os_headless_render_png(fmt.ctprintf("%s/general.png", png), f.qc, f.w, f.h, &bg[0])
	}
	views := [?]struct {sub: Settings_Sub, r: ^Rect, name: string}{{.Always_Allowed, &g_set_gen.allowed_r, "general-always-allowed"}, {.Worktrees, &g_set_gen.wtc_r, "general-worktrees"}}
	for v in views {
		g_app.settings_scroll.offset = max(0, g_app.settings_scroll.content_h - settings_general_vp(compute_settings_geom(&g_app, f.w, f.h).pane_r).h) // the rows are at the end of the page
		settle(&f)
		x, y := v.r.x + 40, v.r.y + v.r.h * 0.5
		_ = frame(&f, Event{kind = .Mouse_Move, x = x, y = y})
		_ = frame(&f, Event{kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
		_ = frame(&f, Event{kind = .Mouse_Up, x = x, y = y})
		settle(&f)
		testing.expect_value(t, g_set_gen.sub, v.sub)
		testing.expect_value(t, compute_settings_geom(&g_app, f.w, f.h).row_count, 0)
		if has_png {
			bg := f.bg
			bg[3] = 1
			_ = diri_os_headless_render_png(fmt.ctprintf("%s/%s.png", png, v.name), f.qc, f.w, f.h, &bg[0])
		}
		_ = frame(&f, Event{kind = .Key_Down, key = .Escape})
		settle(&f)
		testing.expect_value(t, g_set_gen.sub, Settings_Sub.None)
		testing.expect(t, behavior_is_open(&g_app.beh, ID_SETTINGS_DIALOG), "Esc leaves the view, not Settings")
	}
	settings_open_sub(&g_app, .Worktrees)
	g_app.settings_tab = .Appearance
	settle(&f)
	testing.expect_value(t, g_set_gen.sub, Settings_Sub.None) // another page drops the view
}
