package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A sent message that is only pictures shows its thumbnails and no bubble (inline_images.odin).
// DIRI_IMAGE_ONLY_PNG=<dir> writes the stills of test_image_only_message_in_chat_and_split.

@(private = "file")
io_msg :: proc(text: string, atts: []string, refs := ATT_REFS_V1) -> Store_Message {
	m := Store_Message{from_user = true, text = text, att_refs = refs}
	m.attachments = make([dynamic]string, context.temp_allocator)
	append(&m.attachments, ..atts)
	return m
}

@(test)
test_image_only_message_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	many: [USER_ATT_MAX + 1]string
	for &p in many do p = "/x/a.png"
	cases := []struct {
		text: string,
		atts: []string,
		refs: int,
		want: bool,
	}{
		{"[Image 1]", {"/x/a.png"}, 1, true},
		{" [Image 1]\n\n[Image 2] ", {"/x/a.png", "/x/b.jpg"}, 1, true},
		{"[Image 1][Image 1]", {"/x/a.png"}, 1, true},
		{"[Image 1]", {"/x/a.png", "/x/notes.md"}, 1, true}, // the file has its own chip in the row
		{"", {"/x/a.png"}, 0, true},
		{" \n", {"/x/notes.md"}, 1, true},
		{"", {}, 0, false},
		{" ", {}, 0, false},
		{"see [Image 1]", {"/x/a.png"}, 1, false},
		{"[Image 1].", {"/x/a.png"}, 1, false},
		{"> quoted\n\n[Image 1]", {"/x/a.png"}, 1, false},
		{"[Image 1]", {}, 1, false},
		{"[Image 2]", {"/x/a.png"}, 1, false}, // names nothing
		{"[Image 1]", {"/x/notes.md"}, 1, false}, // not a picture
		{"[Image 1]", {"/x/a.png"}, 0, false}, // older: drawn as typed
		{"[Image 12]", many[:], 1, true},
		{"[Image 13]", many[:], 1, false}, // past the row's last thumbnail
	}
	for c in cases {
		m := io_msg(c.text, c.atts, c.refs)
		testing.expectf(t, user_msg_only_pictures(&m) == c.want, "%q with %v (refs %d): want %v", c.text, c.atts, c.refs, c.want)
	}
}

@(test)
test_image_only_message_height :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !diri_os_headless_init(2.0, 1.0) do return
	th := theme_dark()
	sm := size_metrics(.Default)
	live := Store_Thread{id = "t-io", model_id = "claude-opus-5-5"}
	defer delete(live.messages)
	append(&live.messages, io_msg("[Image 1]", {"/x/a.png"}), io_msg("[Image 1] [Image 2]", {"/x/a.png", "/x/b.png"}), io_msg("see [Image 1]", {"/x/a.png"}))
	for mi in 0 ..< 3 {
		att_h, bh, _, _ := chat_user_block_h(&live.messages[mi], 600, sm.body_pt)
		testing.expect_value(t, att_h, mi < 2 ? USER_THUMB : USER_THUMB + USER_ATT_GAP)
		testing.expect(t, (bh > 0) == (mi == 2), "a bubble only where there are words")
		h, _ := measure_chat_message(&live, mi, 600, sm, &th, false, 0, -1)
		testing.expect_value(t, h, att_h + bh + USER_TURN_GAP)
		sh, _ := measure_chat_message(&live, mi, 600, sm, &th, true, 0, -1)
		if mi < 2 do testing.expect_value(t, sh, USER_THUMB + 14.0)
		else do testing.expect(t, sh > USER_THUMB + USER_ATT_GAP + 14.0 + 2 * SPLIT_BUBBLE_PAD_Y)
	}

	// The canvas draws the pictures too, and they take no clicks there.
	qcap: i32
	dl := Draw_List{quads = diri_os_headless_quad_buf(&qcap)}
	dl.cap = qcap
	g_zoom.cur_n, g_sinline.cur_n = 0, 0
	h := mini_msg(&dl, &live, 0, 0, 600, 0, 0, sm, &th, .EN)
	testing.expect_value(t, h, USER_THUMB + USER_TURN_GAP)
	testing.expect(t, dl.count > 0, "not an empty row")
	testing.expect_value(t, g_zoom.cur_n, 0)
	testing.expect_value(t, g_sinline.cur_n, 0)
}

@(private = "file")
IO_W :: f32(1180)
@(private = "file")
IO_H :: f32(900)

@(private = "file")
io_frames :: proc(n: int, mx, my: f32, shot := "", theme := "") {
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	ev := [1]Event{{kind = .Mouse_Move, x = mx, y = my}}
	for _ in 0 ..< n {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(ev[:]), 1, IO_W, IO_H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	dir := os.get_env("DIRI_IMAGE_ONLY_PNG", context.temp_allocator)
	if len(dir) == 0 || len(shot) == 0 do return
	_ = os.make_directory_all(dir)
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s-%s.png", dir, shot, theme), context.temp_allocator), qc, IO_W, IO_H, &bg[0])
}

@(test)
test_image_only_message_in_chat_and_split :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/image-only-%d", #directory, os.get_pid())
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

	img1 := fmt.tprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	img2 := fmt.tprintf("%s/../../docs/images/website-release-downloads.png", #directory)
	gone := fmt.tprintf("%s/gone.png", home)
	sent := []struct {
		text: string,
		atts: []string,
	}{{"[Image 1]", {img1}}, {"[Image 1] [Image 2]", {img1, img2}}, {"Match the header in [Image 1] please.", {img1}}, {"[Image 1]", {gone}}}
	replies := []string{"That is the status panel. What should change in it?", "Both use the old spacing.", "Done, the header matches now.", "I can't open that picture."}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5"}},"groups":[{{"name":"site","path":"%s"}}],"threads":[`, home)
	for id, ti in ([2]string{"io-a", "io-b"}) {
		if ti > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"%s","group_idx":0,"title":"%s","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, id, ti == 0 ? "Panel spacing" : "Release notes", home, diri_now_unix() - i64(ti))
		for s, i in sent {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, `{"from_user":true,"model_id":"claude-opus-5-5","text":`)
			json_write_str(&b, s.text)
			strings.write_string(&b, `,"att_refs":1,"attachments":[`)
			for p, k in s.atts {
				if k > 0 do strings.write_byte(&b, ',')
				json_write_str(&b, p)
			}
			strings.write_string(&b, `],"steps":[]},{"from_user":false,"model_id":"claude-opus-5-5","text":`)
			json_write_str(&b, replies[i])
			strings.write_string(&b, `,"steps":[]}`)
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
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "io-a"))

	hits :: proc(mi: int, pane := 0) -> (n: int) {
		key := ZOOM_KEY_CHAT | u64(pane) << 40 | u64(mi) << 8
		for h in g_sinline.cur[:g_sinline.cur_n] do if h.msg_key == key do n += 1
		return
	}
	row :: proc(mi: int) -> Rect {
		for r in g_msg_act.rows[:g_msg_act.row_count] do if r.mi == mi do return r.r
		return {}
	}
	for theme in ([2]string{"dark", "light"}) {
		if theme == "light" do toggle_dark_mode(&g_app)
		io_frames(40, IO_W * 0.5, 8, "chat", theme)

		// Thumbnails only where there are no words; a chip as well where the text has one.
		testing.expect_value(t, hits(0), 1)
		testing.expect_value(t, hits(2), 2)
		testing.expect_value(t, hits(4), 2)
		testing.expect_value(t, hits(6), 1) // its file is gone: the empty thumbnail stays
		for mi in ([3]int{0, 2, 6}) do testing.expect_value(t, row(mi).h, USER_THUMB + 16)
		testing.expect_value(t, row(2).w, 2 * USER_THUMB + USER_ATT_GAP)

		// The pointer on a thumbnail brings up the message's actions, under the row.
		for mi in ([3]int{0, 2, 6}) {
			r := row(mi)
			io_frames(20, r.x + r.w - 20, r.y + 40, mi == 0 ? "chat-hover" : "", theme)
			seen: bit_set[Msg_Action]
			copy_r: Rect
			for h in g_msg_act.hits[:g_msg_act.hit_count] {
				if h.mi != mi do continue
				seen += {h.act}
				if h.act == .Copy do copy_r = h.r
				testing.expect(t, h.r.y >= r.y + USER_THUMB, "under the thumbnails")
			}
			testing.expectf(t, seen >= {.Copy, .Edit, .Retry, .Fork}, "message %d offers %v", mi, seen)
			testing.expect_value(t, msg_actions_row_at(&g_app, r.x + 10, r.y + 10), mi) // right-click
			// They stay while the pointer goes down to them.
			io_frames(3, copy_r.x + 12, copy_r.y + 12)
			testing.expect_value(t, g_msg_act.hov_mi, mi)
		}
	}
	toggle_dark_mode(&g_app)

	layout_restore_from_bytes(&g_app, transmute([]u8)string(`{"version":1,"sidebar_open":true,"splits":[{"focused":0,"panes":[{"k":"chat","id":"io-a"},{"k":"chat","id":"io-b"}],"tree":{"d":"row","r":0.5,"a":{"p":0},"b":{"p":1}}}]}`))
	if !testing.expect(t, g_app.splits[0].active, "split restored") do return
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "io-a"))
	for theme in ([2]string{"dark", "light"}) {
		if theme == "light" do toggle_dark_mode(&g_app)
		io_frames(40, IO_W * 0.5, 8, "split", theme)
		for pane in 1 ..= 2 {
			testing.expect_value(t, hits(0, pane), 1)
			testing.expect_value(t, hits(2, pane), 2)
			testing.expect_value(t, hits(4, pane), 2)
			testing.expect_value(t, hits(6, pane), 1)
		}
	}
	toggle_dark_mode(&g_app)
}
