package cua

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
shot_test_steps :: proc(text: string) -> json.Array {
	v, _ := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
	return v.(json.Array)
}

// A wait step means the same on the desktop path and, through these names, in browser tabs.
@(test)
test_wait_step_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	arr := shot_test_steps(`[{"ms":3000},{"duration_ms":40,"ms":3000},{"timeout_ms":900},{}]`)
	for want, i in ([?]int{3000, 40, 900, 80}) {
		testing.expect_value(t, step_wait_ms(arr[i].(json.Object), 80), want)
	}
	raw, err := os.read_entire_file_from_path("chrome-ext/background.js", context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect(t, strings.contains(string(raw), "[step.duration_ms, step.ms, step.timeout_ms].find("), "the extension reads the same names in the same order")
}

@(test)
test_shot_header_states_the_factor :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	h := shot_header("tab:b7", {1600, 826, 2048, 1057}, false, "Work", context.temp_allocator)
	testing.expect_value(t, h, `[tab:b7] screenshot 1600x826 jpeg | profile: Work | click x/y = image pixels x 1.28, or pass image pixels with coord_space:"screenshot"`)
	testing.expect_value(t, shot_header("tab:b7", {700, 400, 700, 400}, true, "", context.temp_allocator), `[tab:b7] screenshot 700x400 jpeg annotated | click x/y match image pixels`)
	// An extension from before this reports no page size; nothing is claimed about it.
	testing.expect_value(t, shot_header("tab:b7", {800, 413, 0, 0}, false, "", context.temp_allocator), `[tab:b7] screenshot 800x413 jpeg`)
}

@(test)
test_shot_steps_to_page :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sid := "tab:b99071"
	tab := ab_tab_register("99071", "", false)
	delete(tab.surface_id)
	tab.surface_id = strings.clone(sid)
	defer {
		for x, i in g_ab.tabs do if x.surface_id == sid {
			gone := x
			ordered_remove(&g_ab.tabs, i)
			delete(gone.surface_id)
			delete(gone.target_id)
			delete(gone.ws_url)
			break
		}
		if len(g_ab.tabs) == 0 {
			delete(g_ab.tabs)
			g_ab.tabs = nil
		}
	}

	steps := shot_test_steps(`[{"op":"click","x":100,"y":50,"coord_space":"screenshot"},{"op":"click","x":100,"y":50},{"op":"drag","x0":0,"y0":0,"x1":1600,"y1":826,"coord_space":"Screenshot"}]`)
	_, err := shot_steps_to_page(sid, steps)
	testing.expect(t, strings.contains(err, "needs a screenshot"), err)

	tab.shot = {1600, 826, 2048, 1057}
	out, err2 := shot_steps_to_page(sid, steps)
	testing.expect_value(t, err2, "")
	c := out[0].(json.Object)
	testing.expect_value(t, jf32(c, "x"), 128)
	testing.expect_value(t, jf32(c, "y"), 63.98)
	testing.expect_value(t, jstr(c, "coord_space"), "")
	testing.expect_value(t, jf32(out[1].(json.Object), "x"), 100) // page pixels pass unchanged
	d := out[2].(json.Object)
	testing.expect_value(t, jf32(d, "x0"), 1.01) // 1 and under would read as a fraction
	testing.expect_value(t, jf32(d, "x1"), 2048)
	testing.expect_value(t, jstr(steps[0].(json.Object), "coord_space"), "screenshot") // the caller's steps are left alone

	_, err3 := shot_steps_to_page(sid, shot_test_steps(`[{"op":"click","x":1700,"y":5,"coord_space":"screenshot"}]`))
	testing.expect(t, strings.contains(err3, "outside the 1600x826 screenshot"), err3)
	_, err4 := shot_steps_to_page("win:42", steps)
	testing.expect(t, strings.contains(err4, "browser tabs"), err4)
	same, err5 := shot_steps_to_page("win:42", shot_test_steps(`[{"op":"click","px":0.5,"py":0.5,"coord_space":"phone"}]`))
	testing.expect(t, err5 == "" && len(same) == 1)
}

@(test)
test_shot_jpeg_size :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// SOI, a 4-byte APP0, then a frame header for 1600x826.
	w, h := shot_jpeg_size("/9j/4AAEAAD/wAARCAM6BkADASIAAhEBAxEB")
	testing.expect_value(t, w, 1600)
	testing.expect_value(t, h, 826)
	w, h = shot_jpeg_size("AAAA")
	testing.expect_value(t, w, 0)
}

// The checkbox helpers are one file: the extension loads it, diri-cua is built with it.
@(test)
test_controls_js_ships_with_the_extension :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, strings.contains(AB_SNAPSHOT_JS, "globalThis.__diriTG = "))
	testing.expect(t, strings.contains(ab_semantic_js("checkbox", "Maps"), "globalThis.__diriTG = "))
	for path in ([?]string{"build.sh", "build.ps1"}) {
		raw, err := os.read_entire_file_from_path(path, context.temp_allocator)
		testing.expect_value(t, err, nil)
		testing.expect(t, strings.contains(string(raw), "controls.js"), path)
	}
}
