package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// PNGs of unsent words staying with their chat, for looking at:
//   odin test src … -define:THREAD_DRAFTS_PNG_OUT=/abs/dir -define:ODIN_TEST_NAMES=diri.test_thread_drafts_png
THREAD_DRAFTS_PNG_OUT :: #config(THREAD_DRAFTS_PNG_OUT, "")

@(test)
test_thread_drafts_png :: proc(t: ^testing.T) {
	when THREAD_DRAFTS_PNG_OUT == "" do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	_ = os.make_directory_all(THREAD_DRAFTS_PNG_OUT)
	home := fmt.aprintf("%s/home", THREAD_DRAFTS_PNG_OUT)
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		field_clear(&g_app.composer_field)
		composer_quotes_clear()
		composer_paste_clear()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	Chat :: struct {
		id, title, ask, reply: string,
		group:                 int,
	}
	chats := [?]Chat {
		{"s-inv", "Index the invoices table", "The invoices list is slow for accounts with a lot of rows.", "The list sorts by `due_date`, which has no index, so Postgres scans the whole table.\n\nI added `invoices_account_due_idx` on `(account_id, due_date)`. On the copy of production data the query went from 840 ms to 6 ms.\n\nThe old `invoices_due_idx` is no longer used by any query.", 0},
		{"s-nav", "Fix the mobile menu", "The menu stays open after tapping a link on a phone.", "The link closes the menu, but the page change re-mounts the header, which reads the old open state back.\n\nThe menu now closes when the route changes, so it is shut on the new page too. I checked Home, Pricing and Docs at 390 px.", 1},
		{"s-pdf", "Export invoices as PDF", "Add a PDF export.", "Done.", 0},
		{"s-img", "Compress the hero image", "The hero image is 2 MB.", "Done.", 1},
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"billing","path":"%s/billing"}},{{"name":"website","path":"%s/website"}}],"threads":[`, home, home)
	now := diri_now_unix()
	for c, i in chats {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":%d,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":`, c.id, c.group, c.title, home, now - i64(i) * 900)
		json_write_str(&b, c.ask)
		strings.write_string(&b, `,"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":`)
		json_write_str(&b, c.reply)
		strings.write_string(&b, `,"steps":[]}]}`)
	}
	strings.write_string(&b, "]}")
	path := fmt.aprintf("%s/.diri-odin/state.json", home) // frames empty the temp allocator
	defer delete(path)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return

	W, H :: f32(1120), f32(640)
	Shot :: struct {
		qc: i32,
		bg: [4]f32,
	}
	frames :: proc(s: ^Shot, n: int) {
		qcap: i32
		quads := diri_os_headless_quad_buf(&qcap)
		ime: [4]f32
		dark: bool
		for _ in 0 ..< n {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, W, H, 1.0 / 60, quads, qcap, &s.qc, &s.bg, &dark, &ime)
		}
	}
	png :: proc(t: ^testing.T, s: ^Shot, name, theme: string) {
		frames(s, 40)
		bg := s.bg
		bg[3] = 1
		p := strings.clone_to_cstring(fmt.tprintf("%s/%s-%s.png", THREAD_DRAFTS_PNG_OUT, name, theme), context.temp_allocator)
		testing.expect(t, diri_os_headless_render_png(p, s.qc, W, H, &bg[0]), name)
	}
	row :: proc(id: string) -> int {return find_agent_idx_by_id(&g_app, id)}

	for theme in ([2]string{"dark", "light"}) {
		app_init()
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
		g_app.client.has_state = true
		g_app.splits = {}
		field_clear(&g_app.composer_field)
		composer_quotes_clear()
		sync_app_from_daemon(&g_app)
		g_app.onboarding.active = false
		g_app.ui_view.path = ""
		g_app.dark_mode = theme == "dark"
		g_themes.builtin_auto = false
		s: Shot

		// Half a reply in one chat, then a look at another.
		select_agent(&g_app, row("s-inv"))
		frames(&s, 10)
		_ = composer_quote_add("The old `invoices_due_idx` is no longer used by any query.", "Claude Opus 5.5", false)
		_ = field_append_text(&g_app.composer_field, "Drop it in production too, after tonight's backup", true)
		png(t, &s, "1-typed", theme)
		select_agent(&g_app, row("s-nav"))
		png(t, &s, "2-other-chat", theme)
		select_agent(&g_app, row("s-inv"))
		png(t, &s, "3-back", theme)

		// The same two chats side by side.
		_ = split_put(&g_app, row("s-nav"), g_app.active_agent, .Right, true)
		png(t, &s, "4-split-right", theme)
	}
}
