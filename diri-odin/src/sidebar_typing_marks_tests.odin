package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"

// Typing in the composer while agents work: the sidebar's working marks stay in their Core
// Animation layers on every frame. The caret glides after each key, and that glide used to count
// as a moving frame, so each keystroke pulled the marks back into frames and handed them over again
// about 50 ms later, which read as a flash. DIRI_TYPING_MARKS_TRACE=<file> writes the per-frame
// count of hosted marks as CSV (frame,key,hosted).

@(test)
test_typing_keeps_sidebar_marks_hosted :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/typing-marks-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	// The caret glides, as on a Mac without Reduce Motion (CI's have it on).
	prev_tested := g_composer_smooth_tested
	g_composer_smooth_tested = true
	g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = true, false
	defer {
		g_composer_smooth_tested = prev_tested
		g_composer_smooth_reduce_fixed, g_composer_smooth_reduce = false, false
	}
	defer {
		g_ca_marks_force = false
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	g_sc.png = ""
	if !sc_reset(t, home) do return

	working :: proc() {
		for id in ([2]string{"s-b", "s-c"}) {
			if i := find_agent_idx_by_id(&g_app, id); i >= 0 do g_app.agents[i].turn = .Working
		}
	}
	g_ca_marks_force = true
	// Until nothing animates: a test before this one can leave a spring running for a while.
	for n := 0; n < 600; n += 1 {
		working()
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		if !app_frame(nil, 0, 1100, 760, 1.0 / 60, g_sc.quads, g_sc.qcap, &g_sc.qc, &g_sc.bg, &dark, &ime) do break
	}
	rest := g_ca_mark_hosted_last
	if !testing.expectf(t, rest == 2, "both working rows hosted at rest (got %d)", rest) do return

	trace := strings.builder_make() // heap: app_frame frees the temp allocator every frame
	defer strings.builder_destroy(&trace)
	strings.write_string(&trace, "frame,key,hosted\n")
	frame, dropped := 0, 0
	for r in "Retry the refresh once" {
		ev := Event{kind = .Text}
		buf, n := utf8.encode_rune(r)
		copy(ev.text[:], buf[:n])
		ev.text_len = i32(n)
		// A key every 8 frames (~15 keys a second at 120 Hz).
		for k in 0 ..< 8 {
			working()
			if k == 0 do sc_frame(ev)
			else do sc_frame()
			fmt.sbprintf(&trace, "%d,%d,%d\n", frame, k == 0 ? 1 : 0, g_ca_mark_hosted_last)
			if g_ca_mark_hosted_last < rest do dropped += 1
			frame += 1
		}
	}
	testing.expect_value(t, field_str(&g_app.composer_field), "Retry the refresh once")
	testing.expectf(t, dropped == 0, "marks left their layers on %d of %d typing frames", dropped, frame)
	if path, ok := os.lookup_env("DIRI_TYPING_MARKS_TRACE", context.allocator); ok {
		_ = os.write_entire_file(path, transmute([]u8)strings.to_string(trace))
		delete(path)
	}
}
