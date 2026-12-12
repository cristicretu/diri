package cua

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// `diri-cua render-rim OUT [light] [frames] [multi]`: the edge light on a driven window, headless
// (an offscreen Metal texture over a drawn window; nothing is shown on screen).
//   before.png, after.png              one window, the cursor alone and with the light
//   multi-before.png, multi-after.png  three agents in three windows and one window nobody drives
//   f-NNNN.png  (frames)               the light arriving, moving, and leaving, at 30 fps
//   GPU ms for one frame of a 3456 x 2234 px window (a full-screen Retina window)
run_render_rim :: proc(args: []string) -> int {
	if len(args) < 1 || !strings.has_prefix(args[0], "/") {
		fmt.eprintln("render-rim: give an absolute OUT directory")
		return 2
	}
	out := strings.trim_right(args[0], "/")
	_ = os.make_directory_all(out)
	dark := !slice.contains(args, "light")
	png :: proc(out, name: string, scene: i32, dark, rim: bool, motion, alive, reveal, cursor: f32) -> bool {
		p := strings.clone_to_cstring(fmt.tprintf("%s/%s.png", out, name), context.temp_allocator)
		ok := cua_hal_rim_render_png(p, scene, dark, rim, motion, alive, reveal, cursor)
		if !ok do fmt.eprintln("render-rim: failed", name)
		return ok
	}
	ok := png(out, "before", 0, dark, false, 0, 0, 0, 1)
	ok &= png(out, "after", 0, dark, true, 4.2, 1, 1, 1)
	ok &= png(out, "multi-before", 1, dark, false, 0, 0, 0, 1)
	ok &= png(out, "multi-after", 1, dark, true, 4.2, 1, 1, 1)
	if !ok do return 1

	if slice.contains(args, "frames") {
		scene := i32(slice.contains(args, "multi") ? 1 : 0)
		live :: 4.0  // moving, seconds
		leave :: 0.7 // as kFadeOut in macos_cua_overlay.m
		n := int((live + leave + 0.4) * 30)
		for i in 0 ..< n {
			t := f32(i) / 30
			alive, reveal, cursor := rim_timeline(t, live, leave)
			if !png(out, fmt.tprintf("f-%04d", i), scene, dark, true, t, alive, reveal, cursor) do return 1
		}
	}
	ms := cua_hal_rim_gpu_ms(3456, 2234, 120)
	fmt.printf("rim GPU %.3f ms per frame (3456 x 2234 px window, median of 120)\n", ms)
	return 0
}

// The live timeline of macos_cua_rim.m (tick:) and macos_cua_overlay.m, for frames rendered offline:
// the light fades in over 0.6 s and spreads round over 1.1 s; `leave` s after `live` it is gone.
rim_timeline :: proc(t, live, leave: f32) -> (alive, reveal, cursor: f32) {
	ease_out :: proc(x: f32) -> f32 { y := clamp(x, 0, 1); return 1 - (1 - y) * (1 - y) * (1 - y) }
	ease_in_out :: proc(x: f32) -> f32 { y := clamp(x, 0, 1); return y * y * (3 - 2 * y) }
	alive = ease_out(t / 0.6)
	reveal = ease_out(t / 1.1)
	cursor = clamp(t / 0.12, 0, 1)
	if t > live {
		f := (t - live) / leave
		alive *= 1 - ease_in_out(f)
		cursor *= 1 - clamp(f, 0, 1)
	}
	return
}
