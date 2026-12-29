#+build linux
package diri

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// GIFs that move, a picture on the clipboard and videos, as plat_common.c and plat_media.c do them.

foreign import pm_lib { PLATFORM_LIB }
@(default_calling_convention = "c")
foreign pm_lib {
	plat_image_read :: proc(path: cstring, w, h: ^i32) -> [^]u8 ---
}

// 4 × 4: red for 50 ms; blue for 200 ms, then taken back; green in its top left quarter for "10 ms".
@(private = "file")
PM_GIF := #load("testdata/media/three.gif")

@(private = "file")
pm_dir :: proc(name: string) -> string {
	dir := fmt.tprintf(TEST_TMP + "/diri-media-t-%d-%s", os.get_pid(), name)
	os.remove_all(dir)
	os.make_directory(dir)
	return dir
}

// The picture as the window shows it, at a point of it from 0 to 1.
@(private = "file")
pm_pixel :: proc(dir: string, uv: [4]f32, x, y: f32) -> (rgb: [3]u8, ok: bool) {
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	quads[0] = Quad{w = 64, h = 64, r = 1, g = 1, b = 1, a = 1, kind = 3, u0 = uv[0], v0 = uv[1], u1 = uv[2], v1 = uv[3]}
	bg := [4]f32{0, 0, 0, 1}
	shot := fmt.ctprintf("%s/shot.png", dir)
	if !diri_os_headless_render_png(shot, 1, 64, 64, &bg[0]) do return
	w, h: i32
	px := plat_image_read(shot, &w, &h)
	if px == nil do return
	defer libc.free(px)
	at := (int(y * f32(h)) * int(w) + int(x * f32(w))) * 4
	return {px[at], px[at + 1], px[at + 2]}, true
}

@(test)
test_media_gif_moves :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "a device") do return
	dir := pm_dir("gif")
	defer os.remove_all(dir)
	gif := fmt.ctprintf("%s/three.gif", dir)
	_ = os.write_entire_file(string(gif), PM_GIF)

	delays: [8]f32
	testing.expect_value(t, diri_os_image_frames(gif, raw_data(delays[:]), 8), 3)
	testing.expect_value(t, [3]f32{delays[0], delays[1], delays[2]}, [3]f32{50, 200, 100}) // 10 ms means 100, as in browsers

	RED, GREEN, BLUE :: [3]u8{255, 0, 0}, [3]u8{0, 255, 0}, [3]u8{0, 0, 255}
	Look :: struct {
		frame:             i32,
		top_left, the_rest: [3]u8,
	}
	for l in ([]Look{{0, RED, RED}, {1, BLUE, BLUE}, {2, GREEN, RED}, {1, BLUE, BLUE}, {0, RED, RED}, {5, GREEN, RED}}) {
		w, h: f32
		uv: [4]f32
		if !testing.expect_value(t, diri_os_image_slot(gif, &w, &h, &uv[0], &uv[1], &uv[2], &uv[3]), 1) do return
		testing.expect_value(t, diri_os_image_show_frame(gif, l.frame), l.frame % 3)
		a, a_ok := pm_pixel(dir, uv, 0.15, 0.15)
		b, b_ok := pm_pixel(dir, uv, 0.85, 0.85)
		testing.expectf(t, a_ok && b_ok && a == l.top_left && b == l.the_rest, "frame %d shows %v and %v", l.frame, a, b)
	}

	// Cut short anywhere, or no GIF at all: never a fault, and the first frame stays when nothing else can be read.
	for n in 0 ..< len(PM_GIF) {
		cut := fmt.ctprintf("%s/cut-%d.gif", dir, n)
		_ = os.write_entire_file(string(cut), PM_GIF[:n])
		uv: [4]f32
		w, h: f32
		_ = diri_os_image_slot(cut, &w, &h, &uv[0], &uv[1], &uv[2], &uv[3])
		count := diri_os_image_frames(cut, raw_data(delays[:]), 8)
		testing.expectf(t, count >= 1 && count <= 3, "cut at %d: %d frames", n, count)
		for i in 0 ..< count do _ = diri_os_image_show_frame(cut, i)
	}
	testing.expect_value(t, diri_os_image_frames(fmt.ctprintf("%s/none.gif", dir), nil, 0), 1)
}

@(test)
test_media_copied_picture :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	diri_os_clipboard_use_private(true)
	defer diri_os_clipboard_use_private(false)
	icon := #directory + "/../assets/icon.png"
	buf: [1024]u8
	diri_os_clipboard_set(raw_data(string("words")), 5)
	was := diri_os_clipboard_change()
	testing.expect(t, diri_os_clipboard_set_picture(strings.clone_to_cstring(icon, context.temp_allocator)))
	testing.expect(t, diri_os_clipboard_change() != was, "something new")
	testing.expect_value(t, diri_os_clipboard_text_len(), 0)
	n := diri_os_clipboard_extract_files(nil, raw_data(buf[:]), len(buf))
	testing.expect_value(t, string(buf[:n]), icon)
	diri_os_clipboard_set(raw_data(string("words")), 5)
	testing.expect_value(t, diri_os_clipboard_extract_files(nil, raw_data(buf[:]), len(buf)), 0)
	for none in ([]cstring{"/nowhere/a.png", "https://example.com/a.png", #directory + "/plat_media_tests.odin"}) {
		testing.expectf(t, !diri_os_clipboard_set_picture(none), "%s is no picture", none)
	}
}

// The player itself: its first frame, a seek while paused, on to the end, and again. Needs ffmpeg.
@(test)
test_media_video_plays :: proc(t: ^testing.T) {
	if !diri_os_video_plays() do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "a device") do return
	Poll :: struct {
		ms, len: f64,
		w, h:    f32,
		playing: bool,
	}
	until :: proc(p: ^Poll, done: proc(p: ^Poll) -> bool) -> bool {
		for _ in 0 ..< 1000 { // 5 s
			_ = diri_os_video_poll(&p.ms, &p.len, &p.w, &p.h, &p.playing)
			if done(p) do return true
			time.sleep(5 * time.Millisecond)
		}
		return false
	}
	p: Poll
	defer diri_os_video_close()
	testing.expect(t, !diri_os_video_open("/nowhere/a.mp4"))
	if !testing.expect(t, diri_os_video_open(#directory + "/testdata/media/count.mp4")) do return // muted until told otherwise
	if !testing.expect(t, until(&p, proc(p: ^Poll) -> bool {return p.w > 0}), "a frame comes") do return
	testing.expect(t, p.len > 1000 && p.playing)
	testing.expect_value(t, diri_os_video_length_ms(#directory + "/testdata/media/count.mp4"), p.len)
	testing.expect(t, until(&p, proc(p: ^Poll) -> bool {return p.ms > 150}), "it moves on")

	diri_os_video_set_playing(false)
	frames := diri_os_video_frames()
	diri_os_video_seek_ms(p.len / 2)
	want := p.len / 2
	_ = diri_os_video_poll(&p.ms, &p.len, &p.w, &p.h, &p.playing)
	testing.expectf(t, abs(p.ms - want) < 1, "it says where it goes at once (%v, not %v)", p.ms, want)
	diri_os_video_seek_ms(p.len / 4) // before the first has arrived
	for i := 0; i < 1000 && diri_os_video_poll(&p.ms, &p.len, &p.w, &p.h, &p.playing); i += 1 do time.sleep(5 * time.Millisecond)
	testing.expectf(t, abs(p.ms - p.len / 4) < 1 && !p.playing && diri_os_video_frames() > frames, "paused where it was sent (%v)", p.ms)

	diri_os_video_seek_ms(p.len - 200)
	diri_os_video_set_playing(true)
	testing.expect(t, until(&p, proc(p: ^Poll) -> bool {return !p.playing}), "it ends")
	testing.expect_value(t, p.ms, p.len)
	diri_os_video_set_playing(true)
	testing.expect(t, until(&p, proc(p: ^Poll) -> bool {return p.playing && p.ms > 50 && p.ms < p.len / 2}), "and starts over")

	// Not a video, whatever its name says: it opens, shows nothing and stops asking for frames.
	dir := pm_dir("video")
	defer os.remove_all(dir)
	fake := fmt.ctprintf("%s/fake.mp4", dir)
	_ = os.write_entire_file(string(fake), PM_GIF[:20])
	testing.expect(t, diri_os_video_open(fake))
	testing.expect(t, until(&p, proc(p: ^Poll) -> bool {return !p.playing}) && p.w == 0, "nothing to show")
	testing.expect(t, !diri_os_video_poll(&p.ms, &p.len, &p.w, &p.h, &p.playing))
}
