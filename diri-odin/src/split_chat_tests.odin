package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A long chat in a split lays out only the messages on screen, like a chat on its own. It used to
// lay out every message on every frame: 35 ms per frame for an 84-message chat.
@(test)
test_split_chat_skips_offscreen_messages :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-chat-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	N :: 60
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[`, home)
	for id, ti in ([2]string{"s-long", "s-short"}) {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":1,"messages":[`, id, id, home)
		for mi in 0 ..< (ti == 0 ? N : 2) {
			if mi > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":"Message %d. The parser drops the last token when a line ends without a newline, so the reader waits for more input.","steps":[]}}`, mi % 2 == 0, mi)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[{"focused":0,"panes":[{"k":"chat","id":"s-long"},{"k":"chat","id":"s-short"}],"tree":{"d":"row","r":0.6,"a":{"p":0},"b":{"p":1}}}]}`))
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-long"))

	frames :: proc(n: int) {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		for _ in 0 ..< n {
			diri_os_headless_frame_tick()
			_ = app_frame(nil, 0, 1300, 800, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
		}
	}
	frames(20)
	sc := &g_app.split_vis.pane_scrolls[0]
	c := &g_split_h_cache[0]
	if !testing.expect_value(t, len(c.entries), N) do return
	// Opens at its end, and stays there as the chat grows and the list refreshes.
	vp_h := g_app.split_vis.pane_vp_rects[0].h
	at_end :: proc(sc: ^Scroll_Area, vp_h: f32) -> bool {return abs(sc.offset - max(0, sc.content_h - vp_h)) < 0.6}
	testing.expectf(t, sc.content_h > vp_h && at_end(sc, vp_h), "a chat in a split opens at its end (offset %.1f, height %.1f, view %.1f, follow %v)", sc.offset, sc.content_h, vp_h, g_app.agents[g_app.splits[0].panes[0]].saved_follow)
	th := &g_app.client.state.threads[store_find_thread(&g_app.client.state, "s-long")]
	last := &th.messages[N - 1]
	grown := strings.concatenate({last.text, strings.repeat("\n\nAnother paragraph of the reply.", 6, context.temp_allocator)})
	delete(last.text)
	last.text = grown
	sync_app_from_daemon(&g_app)
	frames(3)
	testing.expect(t, at_end(sc, vp_h), "still at the end after the reply grew")
	// Scrolled up: a refresh leaves it alone.
	sc.offset = sc.content_h * 0.5
	chat_follow_pane_moved(&g_app, 0, 0, 10)
	mid := sc.offset
	sync_app_from_daemon(&g_app)
	frames(2)
	testing.expect_value(t, sc.offset, mid)
	full := sc.content_h
	testing.expect(t, full > 3000, "long enough to scroll")

	// Messages far above and below the view take their height from the cache: a changed entry shows.
	c.entries[1].total_h += 100
	c.entries[N - 2].total_h += 10
	frames(1)
	testing.expect_value(t, sc.content_h, full + 110)
	// A new width lays them all out again.
	c.entries[1].total_h -= 100
	c.entries[N - 2].total_h -= 10
	k := c.entries[1].key
	g_app.splits[0].nodes[0].ratio = 0.35
	frames(2)
	testing.expect(t, c.entries[1].key != k, "measured again at the new width")
	testing.expect(t, sc.content_h > full, "narrower is taller")
}

// Regression test: an unfocused chat pane in a split (e.g. beside a focused Home draft pane)
// must never jump on background daemon syncs, and measure_chat_content_height must agree with
// the split chat draw loop even when user messages have attachments or multi-line text.
@(test)
test_split_chat_no_flicker_on_daemon_sync :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/split-flicker-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.splits = {}
		g_app.split_home_draft = 0
		for &c in g_split_h_cache {
			chat_height_cache_destroy(&c)
			c = {}
		}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"surface","path":"%s/surface"}}],"threads":[{{"id":"s-left","group_idx":0,"title":"PR review","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":1,"messages":[`, home, home)
	for mi in 0 ..< 16 {
		if mi > 0 do strings.write_byte(&b, ',')
		if mi % 2 == 0 {
			fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"Check turn %d across all files and verify the timing regression does not reproduce after the latest patch lands on main.","attachments":["/tmp/shot-%d.png"],"steps":[]}}`, mi, mi)
		} else {
			fmt.sbprintf(&b, `{{"from_user":false,"model_id":"claude-opus-5-5","text":"Reply %d: checked the diff, ran tests, and verified the fix handles the edge case cleanly.","steps":[]}}`, mi)
		}
	}
	strings.write_string(&b, "]}]}")
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return

	app_init()
	store_state_destroy(&g_app.client.state)
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-left"))
	testing.expect(t, split_open_draft(&g_app, .Row), "open Home draft pane beside chat")

	frame_one :: proc() {
		qcap, qc: i32
		quads := diri_os_headless_quad_buf(&qcap)
		bg, ime: [4]f32
		dark: bool
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, 1440, 900, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	for _ in 0 ..< 8 do frame_one()

	sc := &g_app.split_vis.pane_scrolls[0]
	vp_h := g_app.split_vis.pane_vp_rects[0].h
	testing.expect(t, sc.content_h > vp_h, "left chat overflows viewport")
	settled_h := sc.content_h
	settled_off := sc.offset

	// 1. Pre-measurement matches the rendered split height (even with attachments & wrapped user bubbles).
	pa := &g_app.agents[g_app.splits[0].panes[0]]
	p_live := app_store_thread_for_agent(&g_app, g_app.splits[0].panes[0])
	th := theme_build(.Neutral, true, false)
	// Measured the way the pane is placed (main.odin): its column, its reply indent, its room for tables.
	measured := measure_chat_content_height(&g_app, pa, p_live, g_app.split_vis.pane_body_w[0], size_metrics_chat(g_app.size_tier), &th, true, split_pane_inset(&g_app.split_vis, 0), nil, chat_table_room(g_app.split_vis.pane_rects[0]))
	testing.expectf(t, abs(measured - settled_h) < 1.0, "split measure (%.1f) must match rendered height (%.1f)", measured, settled_h)

	// 2. Background daemon sync (dirty_version / roster_version bump from another session)
	// must not overwrite content_h or budge the unfocused left pane on any frame.
	saved_fd := g_app.client.fd
	peer := ac_connect(&g_app.client) // answer_cards_tests.odin
	defer {
		ac_disconnect(&g_app.client, peer)
		g_app.client.fd = saved_fd
	}
	g_app.client.dirty_version += 1
	frame_one()
	testing.expectf(t, abs(sc.offset - settled_off) < 0.5, "offset jumped on dirty sync frame: %.1f -> %.1f", settled_off, sc.offset)
	testing.expectf(t, abs(sc.content_h - settled_h) < 0.5, "content_h jumped on dirty sync frame: %.1f -> %.1f", settled_h, sc.content_h)
	g_app.client.roster_version += 1
	frame_one()
	testing.expectf(t, abs(sc.offset - settled_off) < 0.5, "offset jumped on roster sync frame: %.1f -> %.1f", settled_off, sc.offset)
	testing.expectf(t, abs(sc.content_h - settled_h) < 0.5, "content_h jumped on roster sync frame: %.1f -> %.1f", settled_h, sc.content_h)
	frame_one()
	testing.expectf(t, abs(sc.offset - settled_off) < 0.5, "offset jumped after sync frame: %.1f -> %.1f", settled_off, sc.offset)
}
