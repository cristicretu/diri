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
pm_pixel :: proc(dir: string, uv: [4]f32, x, y: f32, kind: f32 = 3) -> (rgb: [3]u8, ok: bool) {
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	quads[0] = Quad{w = 64, h = 64, r = 1, g = 1, b = 1, a = 1, kind = kind, u0 = uv[0], v0 = uv[1], u1 = uv[2], v1 = uv[3]}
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
		diri_os_headless_frame_tick() // the ones before are out of view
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

// More GIFs in view than are kept: the ones there stay, and the rest are stills. They used to push each
// other out, each read again from the disk every frame.
@(test)
test_media_gifs_in_view_stay :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "a device") do return
	dir := pm_dir("gifs")
	defer os.remove_all(dir)
	MANY :: 40
	for i in 0 ..< MANY do _ = os.write_entire_file(fmt.tprintf("%s/%d.gif", dir, i), PM_GIF)
	diri_os_headless_frame_tick()
	diri_os_headless_frame_tick() // what other tests showed is out of view
	first: [MANY]i32
	for frame in 0 ..< 3 {
		diri_os_headless_frame_tick()
		moving := 0
		for i in 0 ..< MANY {
			n := diri_os_image_frames(fmt.ctprintf("%s/%d.gif", dir, i), nil, 0)
			if n == 3 do moving += 1
			if frame == 0 do first[i] = n
			testing.expectf(t, n == first[i], "GIF %d in frame %d: %d, then %d", i, frame, first[i], n)
		}
		testing.expect_value(t, moving, 32)
	}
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

@(private = "file")
Pm_Poll :: struct {
	ms, len: f64,
	w, h:    f32,
	playing: bool,
	more:    bool,
}

@(private = "file")
pm_until :: proc(p: ^Pm_Poll, done: proc(p: ^Pm_Poll) -> bool) -> bool {
	for _ in 0 ..< 1000 { // 5 s
		p.more = diri_os_video_poll(&p.ms, &p.len, &p.w, &p.h, &p.playing)
		if done(p) do return true
		time.sleep(5 * time.Millisecond)
	}
	return false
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
	p: Pm_Poll
	until :: pm_until
	defer diri_os_video_close()
	testing.expect(t, !diri_os_video_open("/nowhere/a.mp4"))
	if !testing.expect(t, diri_os_video_open(#directory + "/testdata/media/count.mp4")) do return // muted until told otherwise
	if !testing.expect(t, until(&p, proc(p: ^Pm_Poll) -> bool {return p.w > 0}), "a frame comes") do return
	testing.expect(t, p.len > 1000 && p.playing)
	testing.expect_value(t, diri_os_video_length_ms(#directory + "/testdata/media/count.mp4"), p.len)
	testing.expect(t, until(&p, proc(p: ^Pm_Poll) -> bool {return p.ms > 150}), "it moves on")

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
	testing.expect(t, until(&p, proc(p: ^Pm_Poll) -> bool {return !p.playing}), "it ends")
	testing.expect_value(t, p.ms, p.len)
	diri_os_video_set_playing(true)
	testing.expect(t, until(&p, proc(p: ^Pm_Poll) -> bool {return p.playing && p.ms > 50 && p.ms < p.len / 2}), "and starts over")

	// Not a video, whatever its name says: it opens, shows nothing and stops asking for frames.
	dir := pm_dir("video")
	defer os.remove_all(dir)
	fake := fmt.ctprintf("%s/fake.mp4", dir)
	_ = os.write_entire_file(string(fake), PM_GIF[:20])
	testing.expect(t, diri_os_video_open(fake))
	testing.expect(t, until(&p, proc(p: ^Pm_Poll) -> bool {return !p.playing}) && p.w == 0, "nothing to show")
	testing.expect(t, !diri_os_video_poll(&p.ms, &p.len, &p.w, &p.h, &p.playing))
}

// Videos made to be awkward, each the way one went wrong.
@(test)
test_media_video_awkward :: proc(t: ^testing.T) {
	if !diri_os_video_plays() do return
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "a device") do return
	dir := pm_dir("awkward")
	defer os.remove_all(dir)
	defer diri_os_video_close()
	p: Pm_Poll

	make :: proc(t: ^testing.T, dir, args, name: string) -> bool {
		return testing.expectf(t, libc.system(fmt.ctprintf("ffmpeg -nostdin -loglevel error -y %s '%s/%s'", args, dir, name)) == 0, "%s is made", name)
	}
	open :: proc(t: ^testing.T, p: ^Pm_Poll, dir, name: string) -> bool {
		return testing.expectf(t, diri_os_video_open(fmt.ctprintf("%s/%s", dir, name)) && pm_until(p, proc(p: ^Pm_Poll) -> bool {return p.w > 0}), "%s shows a frame", name)
	}
	ended :: proc(p: ^Pm_Poll) -> bool {return !p.playing}
	settled :: proc(p: ^Pm_Poll) -> bool {return !p.more}

	// 31 frames last 1033 ms, and ffmpeg says 1030: it ends all the same, and the window comes to rest.
	if !make(t, dir, "-f lavfi -i testsrc=s=64x64:r=30 -frames:v 31 -c:v mpeg4 -metadata comment='Take 2. Duration: 10 s'", "a.mp4") do return
	if !open(t, &p, dir, "a.mp4") do return
	testing.expectf(t, p.len > 1000 && p.len < 1100, "its own length, not the one in its comment (%v)", p.len)
	testing.expect(t, pm_until(&p, ended) && pm_until(&p, settled), "31 frames come to an end")

	// Paused for longer than a hidden window is given: one press plays it.
	diri_os_video_seek_ms(200)
	testing.expect(t, pm_until(&p, settled))
	time.sleep(1100 * time.Millisecond)
	diri_os_video_set_playing(true)
	testing.expect(t, pm_until(&p, proc(p: ^Pm_Poll) -> bool {return !p.playing || p.ms > 400}) && p.playing, "one press plays it")

	// Written again under its name, now with a frame only when something changed: red, and blue from 4 s.
	if !make(t, dir, "-f lavfi -i color=red:s=96x64:r=30:d=5 -vf \"drawbox=c=blue:t=fill:enable='gte(t,4)',select='lt(t,1)+gte(t,4)'\" -fps_mode vfr -c:v mpeg4", "a.mp4") do return
	if !open(t, &p, dir, "a.mp4") do return
	testing.expectf(t, p.len > 4500 && p.w == 96, "the new one's length and size (%v, %v)", p.len, p.w)
	diri_os_video_set_playing(false)
	for at in ([]f64{2500, 3700, 4500}) {
		diri_os_video_seek_ms(at)
		testing.expect(t, pm_until(&p, settled))
		c, ok := pm_pixel(dir, {0, 0, 1, 1}, 0.5, 0.5, 12)
		blue := at > 4000
		testing.expectf(t, ok && (c.b > 200) == blue && (c.r > 200) == !blue, "at %v: %v", at, c)
	}

	// Sound that goes on after the picture, also from a place in the rest of it.
	if !make(t, dir, "-f lavfi -i testsrc=s=64x64:r=30:d=0.5 -f lavfi -i sine=d=1.5 -c:v mpeg4", "long.mp4") do return
	if !open(t, &p, dir, "long.mp4") do return
	testing.expect(t, pm_until(&p, proc(p: ^Pm_Poll) -> bool {return !p.playing || p.ms > 1100}) && p.playing, "the sound is heard out")
	testing.expect(t, pm_until(&p, ended) && p.ms == p.len)
	diri_os_video_set_playing(true)
	diri_os_video_seek_ms(900)
	testing.expect(t, pm_until(&p, proc(p: ^Pm_Poll) -> bool {return !p.playing || (p.ms > 1100 && p.ms < 1400)}) && p.playing, "on from there")

	// Written as it was recorded, so it doesn't say how long it is: it plays again.
	if !make(t, dir, "-f lavfi -i testsrc=s=64x64:r=30:d=0.5 -c:v mpeg4 -f matroska pipe:1 >", "live.mkv") do return
	if !open(t, &p, dir, "live.mkv") do return
	testing.expect(t, pm_until(&p, ended) && p.len == 0 && p.ms > 400)
	diri_os_video_set_playing(true)
	testing.expect(t, pm_until(&p, proc(p: ^Pm_Poll) -> bool {return p.playing && p.ms > 50 && p.ms < 300}), "again from the start")

	// Pixels that aren't square, and half see-through white over black.
	if !make(t, dir, "-f lavfi -i testsrc=s=144x108:r=30:d=0.2 -vf setsar=4/3 -c:v mpeg4", "wide.mp4") do return
	if open(t, &p, dir, "wide.mp4") do testing.expect_value(t, [2]f32{p.w, p.h}, [2]f32{192, 108})
	if !make(t, dir, "-f lavfi -i color=white@0.5:s=64x64:r=30:d=0.2,format=rgba -c:v qtrle", "clear.mov") do return
	if open(t, &p, dir, "clear.mov") {
		c, ok := pm_pixel(dir, {0, 0, 1, 1}, 0.5, 0.5, 12)
		testing.expectf(t, ok && c.r > 100 && c.r < 155, "half white: %v", c)
	}
}
