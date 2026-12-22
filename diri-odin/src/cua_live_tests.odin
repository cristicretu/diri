package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(test)
test_cua_live_ring_buffer_and_closed_carryforward :: proc(t: ^testing.T) {
	st: Cua_Live_Store
	defer cua_live_store_clear(&st)

	// Push 35 frames -> ring must cap at 32 and retain latest step 35.
	for i in 1 ..= 35 {
		raw := fmt.tprintf(
			`{{"ev":"cua_live","thread_id":"t-ring","surface":"tab:1","host":"forge","url":"http://127.0.0.1:3000","title":"PulseOps","action":"Step %d","image_path":"/tmp/s-%d.jpg","step":%d,"ts_ms":%d,"closed":false}}`,
			i, i, i, 1700000000000 + i * 100,
		)
		v, err := json.parse(transmute([]u8)raw, allocator = context.temp_allocator)
		testing.expect(t, err == .None)
		f, fok := cua_live_parse_frame(v.(json.Object))
		testing.expect(t, fok)
		cua_live_store_push(&st, f)
	}

	testing.expect_value(t, len(st.threads), 1)
	testing.expect_value(t, len(st.threads[0].frames), CUA_LIVE_MAX_FRAMES)
	testing.expect(t, st.threads[0].active)
	testing.expect_value(t, st.threads[0].frames[0].step, 4)
	testing.expect_value(t, st.threads[0].frames[CUA_LIVE_MAX_FRAMES - 1].step, 35)
	testing.expect_value(t, st.threads[0].frames[CUA_LIVE_MAX_FRAMES - 1].host, "forge")

	// Closing frame with empty image_path carries forward the last frame's image & url so user can still review it!
	cl_raw := `{"ev":"cua_live","thread_id":"t-ring","surface":"tab:1","action":"Closed surface","step":36,"ts_ms":1700000099999,"closed":true}`
	cv, cerr := json.parse(transmute([]u8)cl_raw, allocator = context.temp_allocator)
	testing.expect(t, cerr == .None)
	cf, cfok := cua_live_parse_frame(cv.(json.Object))
	testing.expect(t, cfok)
	cua_live_store_push(&st, cf)

	testing.expect(t, !st.threads[0].active)
	after := &st.threads[0].frames[len(st.threads[0].frames) - 1]
	testing.expect_value(t, after.image_path, "/tmp/s-35.jpg")
	testing.expect_value(t, after.url, "http://127.0.0.1:3000")
	testing.expect_value(t, after.host, "forge")
}

@(test)
test_cua_computer_split_sheet_and_pin_context :: proc(t: ^testing.T) {
	cua_live_store_clear(&g_cua_live)
	defer cua_live_store_clear(&g_cua_live)
	cua_computer_close()
	defer cua_computer_close()

	sheet := Rect{0, 0, 1200, 800}

	// No frames yet -> pane never splits the chat even if toggled.
	cua_computer_toggle("t-ui")
	c1, _, vis1 := cua_computer_split_sheet(sheet, "t-ui")
	testing.expect(t, !vis1)
	testing.expect_value(t, c1.w, f32(1200))

	// Push 1 frame -> pane splits cleanly beside the chat.
	v, _ := json.parse(transmute([]u8)string(`{"ev":"cua_live","thread_id":"t-ui","surface":"tab:A","url":"http://localhost:3000","title":"App","action":"Opened localhost:3000","image_path":"/tmp/a.jpg","step":1,"ts_ms":1,"closed":false}`), allocator = context.temp_allocator)
	_ = cua_live_ingest_event(v.(json.Object))

	chat_r, comp_r, vis2 := cua_computer_split_sheet(sheet, "t-ui")
	testing.expect(t, vis2)
	testing.expect(t, chat_r.w >= 360 && comp_r.w >= 340)
	testing.expect_value(t, chat_r.w + comp_r.w + 1.0, sheet.w)

	// The title's empty part still moves the window; the rest of the pane keeps its clicks.
	g_cua_comp.pane_r = comp_r
	g_cua_comp.head_r = Rect{comp_r.x, comp_r.y, comp_r.w, 40}
	testing.expect(t, !cua_computer_click(&g_app, "t-ui", comp_r.x + 60, comp_r.y + 20))
	testing.expect(t, cua_computer_click(&g_app, "t-ui", comp_r.x + 60, comp_r.y + 200))

	// Narrow window (<720px) stays single-column cleanly.
	_, _, vis_narrow := cua_computer_split_sheet(Rect{0, 0, 640, 600}, "t-ui")
	testing.expect(t, !vis_narrow)

	// Pin context formatting: clean, concise, zero leakage.
	p_local := cua_computer_format_pin_context("http://localhost:3000/settings", "Settings", "", 4, 0.642, 0.281, context.temp_allocator)
	testing.expect_value(t, p_local, "[localhost:3000/settings · step 4 · 64%, 28%] ")

	p_remote := cua_computer_format_pin_context("http://127.0.0.1:4123/", "PulseOps", "forge", 7, 0.50, 0.75, context.temp_allocator)
	testing.expect_value(t, p_remote, "[forge · 127.0.0.1:4123/ · step 7 · 50%, 75%] ")
}
