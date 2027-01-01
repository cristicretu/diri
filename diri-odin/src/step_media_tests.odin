package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(test)
test_step_media_names :: proc(t: ^testing.T) {
	Case :: struct {
		text: string,
		want: []string,
	}
	for c in ([]Case{
		{"node shot.mjs --out=shots/a.png --width 390", {"shots/a.png"}},
		{"Saved /tmp/x/after.PNG (1280x720).", {"/tmp/x/after.PNG"}},
		{"Output #0, mp4, to 'out/booking.mp4':", {"out/booking.mp4"}},
		{"wrote \"My shot 2.png\"", {"My shot 2.png", "2.png"}},
		{"see file:///tmp/a.jpg, ./b.webm; c.gif", {"///tmp/a.jpg", "./b.webm", "c.gif"}},
		{`saved C:\shots\a.png`, {`C:\shots\a.png`}},
		{"a.png.bak a.pngx .png shots.png/x photo.png-old", {}},
		{"nothing here. mp4 or png", {}},
	}) {
		got := make([dynamic]string, context.temp_allocator)
		step_media_names(c.text, &got)
		if !testing.expectf(t, len(got) == len(c.want), "%q: %v", c.text, got[:]) do continue
		for w, i in c.want do testing.expectf(t, got[i] == w, "%q: %v", c.text, got[:])
	}
}

@(private = "file")
sm_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "diri-step-media-*", context.temp_allocator)
	testing.expect(t, err == nil)
	return dir
}

@(private = "file")
sm_join :: proc(a, b: string) -> string {return strings.concatenate({a, "/", b}, context.temp_allocator)}

@(private = "file")
sm_read :: proc(p: string) -> string {
	b, _ := os.read_entire_file(p, context.temp_allocator)
	return string(b)
}

// Two steps write the same file: each keeps the one it wrote.
@(test)
test_step_media_keeps_what_each_step_made :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_tool_dir_test_mu)
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	dir := sm_dir(t)
	defer os.remove_all(dir)
	saved := g_tool_details_dir_override
	defer g_tool_details_dir_override = saved
	g_tool_details_dir_override = sm_join(dir, "data")
	_ = os.make_directory_all(sm_join(dir, "data"))
	_ = os.make_directory_all(sm_join(dir, "w/web/shots"))
	cwd := sm_join(dir, "w")
	tid := "t-step-media"
	tool_details_clear_thread(tid)
	defer tool_details_clear_thread(tid)
	_ = os.write_entire_file(sm_join(cwd, "old.png"), "old")
	time.sleep(250 * time.Millisecond)

	made: [2]string
	for i in 0 ..< 2 {
		tool_detail_upsert(tid, {msg_idx = 1, step_idx = i, kind = .Command, status = .Running, command = "cd web && node shot.mjs"})
		_ = os.write_entire_file(sm_join(cwd, "web/shots/a.png"), fmt.tprintf("picture %d", i))
		testing.expect(t, !step_media_keep(tid, cwd, true, 1, i), "not while it runs")
		tool_detail_upsert(tid, {msg_idx = 1, step_idx = i, status = .Done, output = "shots/a.png\nold.png\nmissing.png"})
		testing.expect(t, step_media_keep(tid, cwd, true, 1, i))
		testing.expect(t, !step_media_keep(tid, cwd, true, 1, i), "once")
		d, _ := tool_detail_get(tid, 1, i)
		if !testing.expectf(t, len(d.images) == 1, "only what it made: %v", d.images) do return
		made[i] = d.images[0]
		time.sleep(20 * time.Millisecond)
	}
	os.remove(sm_join(cwd, "web/shots/a.png"))
	testing.expect_value(t, sm_read(made[0]), "picture 0")
	testing.expect_value(t, sm_read(made[1]), "picture 1")
	when ODIN_OS == .Darwin {
		testing.expect(t, att_base_name(made[0]) == "a.png" && att_base_name(made[1]) == "a.png")
		original := sm_join(cwd, "After 预览 (2).PNG")
		_ = os.write_entire_file(original, "whole")
		copy := step_media_keep_file(original)
		testing.expect(t, step_media_is_kept(copy) && att_base_name(copy) == att_base_name(original))
		testing.expect_value(t, step_media_keep_file(copy), copy)
		testing.expect(t, !step_media_is_kept(sm_join(dir, "data/images-other/tm-1.png")))
		// The phone gets it too, dots in its name and all.
		dots := sm_join(cwd, "After...final.png")
		_ = os.write_entire_file(dots, "dots")
		kept := step_media_keep_file(dots)
		testing.expect(t, att_base_name(kept) == "After...final.png" && phone_is_kept_media(kept), kept)
	}

	// A picture that was read: one copy of the file, in place of the agent's own.
	_ = os.write_entire_file(sm_join(cwd, "shot.png"), "whole")
	ti := sm_join(dir, "data/images/ti-1.png")
	_ = os.write_entire_file(ti, "scaled")
	imgs := make([dynamic]string, context.temp_allocator)
	append(&imgs, ti)
	tool_detail_upsert(tid, {msg_idx = 1, step_idx = 2, kind = .Read, status = .Done, file_path = "shot.png", images = imgs})
	testing.expect(t, step_media_keep(tid, cwd, true, 1, 2))
	d, _ := tool_detail_get(tid, 1, 2)
	if testing.expect_value(t, len(d.images), 1) do testing.expect_value(t, sm_read(d.images[0]), "whole")

	// On a host the file isn't here: the agent's own copy stays.
	tool_detail_upsert(tid, {msg_idx = 1, step_idx = 3, kind = .Read, status = .Done, file_path = sm_join(cwd, "shot.png"), images = imgs})
	testing.expect(t, !step_media_keep(tid, cwd, false, 1, 3))
	d, _ = tool_detail_get(tid, 1, 3)
	testing.expect(t, len(d.images) == 1 && d.images[0] == ti)

	// A chat from before: the file and the agent's copy are one picture.
	both := make([dynamic]string, context.temp_allocator)
	append(&both, "/w/shot.png", ti)
	shown := step_media_shown({file_path = "/w/shot.png", images = both})
	testing.expect(t, len(shown) == 1 && shown[0] == ti)
}

@(test)
test_step_media_trim_drops_the_oldest :: proc(t: ^testing.T) {
	dir := sm_dir(t)
	defer os.remove_all(dir)
	for n in ([]string{"tm-1-a.png", "tm-2-b.png", "tm-3-c.png", "ti-4.png"}) {
		_ = os.write_entire_file(sm_join(dir, n), "0123456789")
		time.sleep(15 * time.Millisecond)
	}
	step_media_trim(dir, 20)
	testing.expect(t, !os.exists(sm_join(dir, "tm-1-a.png")) && os.exists(sm_join(dir, "tm-2-b.png")) && os.exists(sm_join(dir, "tm-3-c.png")))
	testing.expect(t, os.exists(sm_join(dir, "ti-4.png")), "what others keep there stays")
	version := sm_join(dir, "tm-0123456789abcdef")
	_ = os.make_directory(version)
	_ = os.write_entire_file(sm_join(version, "Demo clip.mov"), "video")
	step_media_trim(dir, 0)
	testing.expect(t, !os.exists(version), "the file and its empty snapshot directory go together")
	_ = os.make_directory(version)
	_ = os.write_entire_file(sm_join(version, "Demo clip.mov"), "video")
	_ = os.write_entire_file(sm_join(version, ".DS_Store"), "finder")
	step_media_trim(dir, 0)
	testing.expect(t, !os.exists(version), "what Finder left in the folder goes with it")
	testing.expect(t, os.exists(sm_join(dir, "ti-4.png")), "a tool result stays")
}

@(test)
test_image_head_size :: proc(t: ^testing.T) {
	png := []u8{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 5, 0, 0, 0, 2, 0xD0}
	w, h, ok := image_head_size(png)
	testing.expect(t, ok && w == 1280 && h == 720)
	gif := []u8{'G', 'I', 'F', '8', '9', 'a', 0x40, 1, 0xF0, 0}
	w, h, ok = image_head_size(gif)
	testing.expect(t, ok && w == 320 && h == 240)
	jpg := []u8{0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC2, 0, 17, 8, 2, 0xD0, 5, 0, 3, 1, 0, 0}
	w, h, ok = image_head_size(jpg)
	testing.expect(t, ok && w == 1280 && h == 720)
	// Cut short, or lying about its length: no size, and nothing read past the end.
	for n in 0 ..< len(jpg) do _, _, _ = image_head_size(jpg[:n])
	_, _, ok = image_head_size([]u8{0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, 'E', 'x', 'i', 'f', 0, 0})
	testing.expect(t, !ok)
}

@(test)
test_step_strip_fits :: proc(t: ^testing.T) {
	many := make([]string, 12, context.temp_allocator)
	for &m, i in many do m = fmt.tprintf("/nowhere/%d.png", i)
	for w in ([]f32{240, 420, 668, 1000}) {
		for n in ([]int{1, 2, 3, 12}) {
			s := step_strip(many[:n], w, 125, 125)
			testing.expectf(t, s.n >= 1 && s.n + s.more == n && s.used <= w * STEP_STRIP_SHARE + 1, "%d in %.0f: %v", n, w, s)
		}
	}
	testing.expect_value(t, step_strip(nil, 600, 125, 125).used, 0)
}

// From an agent's result to what the iPhone is sent.
@(test)
test_step_media_from_result_to_phone :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_tool_dir_test_mu)
	defer sync.mutex_unlock(&g_tool_dir_test_mu)
	defer phone_logs_reset()
	dir := sm_dir(t)
	defer os.remove_all(dir)
	saved := g_tool_details_dir_override
	defer g_tool_details_dir_override = saved
	g_tool_details_dir_override = sm_join(dir, "data")
	_ = os.make_directory_all(sm_join(dir, "data"))
	tid := "t-step-media-phone"
	tool_details_clear_thread(tid)
	defer tool_details_clear_thread(tid)

	d: Daemon
	d.state = Store_State{groups = make([dynamic]Store_Group), threads = make([dynamic]Store_Thread)}
	defer store_state_destroy(&d.state)
	append(&d.state.threads, Store_Thread{id = strings.clone(tid), title = strings.clone("Shots"), model_id = strings.clone(DEFAULT_MODEL_ID), cwd = strings.clone(dir), live_from = -1})
	th := &d.state.threads[0]
	append(&th.messages, Store_Message{model_id = strings.clone(DEFAULT_MODEL_ID)})
	job := Daemon_Job{thread_id = tid, provider = .Claude}
	daemon_record_or_upgrade_tool_step(&d, th, &job, &th.messages[0], {id = "toolu_1", label = "Take a picture", meta = {kind = .Command, status = .Running}, has_detail = true, detail = {kind = .Command, status = .Running, command = "node shot.mjs"}})
	_ = os.write_entire_file(sm_join(dir, "a.png"), "a picture")
	_ = os.write_entire_file(sm_join(dir, "b.mp4"), "a video")
	daemon_apply_tool_result(&d, th, &job, &th.messages[0], {tool_id = "toolu_1", output = "a.png b.mp4"})
	det, _ := tool_detail_get(tid, 0, 0)
	if !testing.expectf(t, len(det.images) == 2 && step_media_is_kept(det.images[0]) && step_media_is_kept(det.images[1]), "%v", det.images) do return
	page, ok := phone_messages_page_json(&d, tid)
	testing.expect(t, ok)
	media := strings.builder_make(context.temp_allocator)
	strings.write_string(&media, `"media":[`)
	json_write_str(&media, det.images[0])
	strings.write_byte(&media, ',')
	json_write_str(&media, det.images[1])
	strings.write_byte(&media, ']')
	testing.expect(t, strings.contains(page, strings.to_string(media)), page)
	// One that is gone isn't offered.
	_ = os.remove(det.images[0])
	page, _ = phone_messages_page_json(&d, tid)
	strings.builder_reset(&media)
	strings.write_string(&media, `"media":[`)
	json_write_str(&media, det.images[1])
	strings.write_byte(&media, ']')
	testing.expect(t, strings.contains(page, strings.to_string(media)), page)
}

@(test)
test_step_media_audio :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// What Gemini's tool says in place of a file it can't print; anything more is the step's own words.
	testing.expect(t, step_media_is_note("Showing 0–20500 ms of 20500 ms.\nShowing binary file of type audio/wav (EndTime=20500)"))
	testing.expect(t, step_media_is_note("Showing binary file of type image/png.\n"))
	testing.expect(t, !step_media_is_note("Showing binary file of type image/png.\nIt is a cat."))
	testing.expect(t, !step_media_is_note("Showing lines 1 to 20"))
	testing.expect(t, !step_media_is_note(""))

	names := make([dynamic]string, context.temp_allocator)
	step_media_names("wrote out/mix.wav and 'my take.mp3', see notes.txt", &names)
	testing.expect_value(t, len(names), 3) // and "take.mp3", should the quotes be something else
	if len(names) == 3 {
		testing.expect_value(t, names[0], "out/mix.wav")
		testing.expect_value(t, names[1], "my take.mp3")
	}

	// A chat from before audio was kept still names the file.
	old := Tool_Detail{kind = .Read, status = .Done, file_path = "/x/vocals.wav"}
	shown := step_media_shown(old)
	testing.expect(t, len(shown) == 1 && shown[0] == "/x/vocals.wav")
	old.file_path = "/x/notes.txt"
	testing.expect_value(t, len(step_media_shown(old)), 0)
}
