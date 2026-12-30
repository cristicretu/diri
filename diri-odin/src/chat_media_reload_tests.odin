package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A chat with more pictures than the image atlas holds. The ones out of view are dropped to make room;
// that must not have them read again, or each one read drops another and it never ends (2.0.22: a chat
// with 20 videos opened about 11 of them every few seconds, for as long as it was on screen).
@(test)
test_chat_pictures_out_of_view_are_read_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME, the image atlas and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/media-reload-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/mail", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		field_clear(&g_app.composer_field)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "headless graphics") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_sc.png = ""
	diri_os_headless_images_hold(true)
	defer diri_os_headless_images_hold(false)
	if !sc_reset(t, home) do return
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return

	N :: 24 // 1200 x 900 each: the atlas holds 12
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"mail","path":"%s/mail"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Launch clips","cwd":"%s/mail","model_id":"claude-opus-5-5","messages":[`, home, home)
	for i in 0 ..< N {
		p := fmt.tprintf("%s/mail/shot-%d.bmp", home, i)
		media_test_bmp(p, 1200, 900)
		fmt.sbprintf(&b, `%s{{"from_user":true,"text":"Show me take %d"}},{{"text":"Take %d:\n\n![Take %d](%s)\n\nDone."}}`, i > 0 ? "," : "", i, i, i, p)
	}
	strings.write_string(&b, `,{"from_user":true,"text":"Build it"},{"text":"Building.","steps":["Ran make"]}]}]}}`)
	testing.expect(t, daemon_client_apply_line(&g_app.client, strings.to_string(b)))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	media_test_frames(60)
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return

	// Every one has been read. From here on nothing new comes into view, so nothing is read.
	gen := diri_os_image_gen()
	media_test_frames(60)
	testing.expectf(t, diri_os_image_gen() == gen, "at rest the pictures were loaded or moved %d times in 60 frames", diri_os_image_gen() - gen)
	gen = diri_os_image_gen()
	for r in "two words" {
		ev := Event{kind = .Text, text_len = 1}
		ev.text[0] = u8(r)
		media_test_frames(1, ev)
	}
	testing.expect_value(t, ac_composer(), "two words")
	testing.expectf(t, diri_os_image_gen() == gen, "typing loaded or moved pictures %d times", diri_os_image_gen() - gen)

	// Another chat's agent runs commands meanwhile. That is nothing to this chat.
	defer tool_details_clear_thread("s-elsewhere")
	gen = diri_os_image_gen()
	for i in 0 ..< 40 {
		tool_detail_upsert("s-elsewhere", {msg_idx = 1, step_idx = i, kind = .Command, status = .Running, command = "make"})
		media_test_frames(2)
	}
	testing.expectf(t, diri_os_image_gen() == gen, "another chat's steps loaded or moved pictures %d times", diri_os_image_gen() - gen)
	// Nor are its own new steps anything to the messages before them.
	tool_details_clear_thread("s-a")
	defer tool_details_clear_thread("s-a")
	gen = diri_os_image_gen()
	for i in 0 ..< 40 {
		tool_detail_upsert("s-a", {msg_idx = 2 * N + 1, step_idx = 0, kind = .Command, status = .Running, command = "make", output = fmt.tprintf("line %d", i)})
		media_test_frames(2)
	}
	testing.expectf(t, diri_os_image_gen() == gen, "its own steps loaded or moved pictures %d times", diri_os_image_gen() - gen)

	// A picture that comes into view is read again and drawn; its message keeps its height.
	c := &g_app.chat_h_cache
	total: f32
	for e in c.entries do total += e.total_h
	for _ in 0 ..< 200 do media_test_frames(1, Event{kind = .Scroll, x = 700, y = 300, dy = 400})
	media_test_frames(60)
	after: f32
	for e in c.entries do after += e.total_h
	testing.expectf(t, abs(after - total) < 0.5, "heights changed by %.1f when pictures were read again", after - total)
	gen = diri_os_image_gen()
	media_test_frames(60)
	testing.expectf(t, diri_os_image_gen() == gen, "scrolled up, at rest: %d times", diri_os_image_gen() - gen)
}

// A message is laid out again for its own tool details, never for another message's or chat's.
@(test)
test_tool_details_count_changes_per_message :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_tool_dir_test_mu)
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	base, _ := os.temp_dir(context.temp_allocator)
	dir := fmt.tprintf("%s/diri-td-count-%d", strings.trim_right(base, "/"), os.get_pid())
	_ = os.make_directory(dir)
	g_tool_details_dir_override = dir
	defer {
		tool_details_clear_thread("t-count-a")
		tool_details_clear_thread("t-count-b")
		g_tool_details_dir_override = ""
		os.remove_all(dir)
	}
	testing.expect_value(t, tool_details_msg_version("t-count-a", 1), u64(0))
	tool_detail_upsert("t-count-a", {msg_idx = 1, kind = .Command, command = "make"})
	one, chat := tool_details_msg_version("t-count-a", 1), tool_details_version("t-count-a")
	testing.expect(t, one != 0)

	tool_detail_upsert("t-count-b", {msg_idx = 1, kind = .Command, command = "make"})
	testing.expect_value(t, tool_details_msg_version("t-count-a", 1), one)
	testing.expect_value(t, tool_details_version("t-count-a"), chat)
	_, _ = tool_detail_append_output("t-count-a", 3, 0, "ok")
	testing.expect_value(t, tool_details_msg_version("t-count-a", 1), one)
	testing.expect(t, tool_details_version("t-count-a") != chat)
	_, _ = tool_detail_append_output("t-count-a", 1, 0, "ok")
	two := tool_details_msg_version("t-count-a", 1)
	testing.expect(t, two != one)

	// Let go of and changed again: not a number it had before.
	tool_details_rest("t-count-a")
	tool_detail_upsert("t-count-a", {msg_idx = 1, kind = .Command, status = .Done})
	now := tool_details_msg_version("t-count-a", 1)
	testing.expect(t, now != one && now != two)
}

// Frames as the app has them: pictures arrive after the frame that asked for them, one at a time.
@(private = "file")
media_test_frames :: proc(n: int, events: ..Event) {
	for i in 0 ..< n {
		if i == 0 do sc_frame(..events)
		else do sc_frame()
		_ = diri_os_headless_images_arrive()
	}
}

// A real w x h 24-bit BMP of one grey.
@(private = "file")
media_test_bmp :: proc(path: string, w, h: int) {
	row := (w * 3 + 3) &~ 3
	b := make([]u8, 54 + row * h)
	defer delete(b)
	put32 :: proc(b: []u8, at, v: int) {b[at], b[at + 1], b[at + 2], b[at + 3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)}
	b[0], b[1], b[26], b[28] = 'B', 'M', 1, 24
	put32(b, 2, len(b)); put32(b, 10, 54); put32(b, 14, 40); put32(b, 18, w); put32(b, 22, h)
	for &p in b[54:] do p = 0x80
	_ = os.write_entire_file(path, b)
}
