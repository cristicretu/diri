package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
rec_test_call :: proc(ctx: ^Mcp_Context, tool, raw_args: string) -> (payload: string, is_err: bool) {
	val, perr := json.parse(transmute([]u8)raw_args, allocator = context.temp_allocator)
	if perr != .None do return "bad json", true
	obj := val.(json.Object)
	payload, is_err = mcp_dispatch_tool(ctx, tool, obj, context.temp_allocator)
	recorder_observe_tool_call(ctx, tool, obj, is_err)
	return
}

@(test)
test_cua_record_chaptered_mp4_and_manifest :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	root := fmt.tprintf("%s/diri-cua-rec-test-%d", cua_tmp_dir(), os.get_pid())
	skills_rm_rf(root)
	defer skills_rm_rf(root)

	reg: Surface_Registry
	sm: Session_Manager
	rec: Recorder_State
	registry_init(&reg, mock_only = true)
	session_manager_init(&sm, enable_overlay = false)
	recorder_init(&rec, root)
	defer {
		recorder_destroy(&rec)
		session_manager_destroy(&sm)
		registry_destroy(&reg)
	}

	nodes := [2]Ui_Node{
		{role = .Text_Field, flags = {.Enabled, .Editable, .Focusable}, bounds = {0.1, 0.1, 0.5, 0.08}, label = "Search", native_id = 1},
		{role = .Button,     flags = {.Enabled, .Focusable},            bounds = {0.1, 0.25, 0.2, 0.08}, label = "Go", native_id = 2},
	}
	registry_add_mock(&reg, "mock:site", .Mock_Surface, "Demo Site", "http://127.0.0.1:4321", nodes[:])
	ctx := Mcp_Context{reg = &reg, sm = &sm, rec = &rec}
	defer delete(ctx.last_surface)

	// 1. Start recording bound to mock:site.
	p1, e1 := rec_test_call(&ctx, "cua_record", `{"action":"start","title":"Site E2E","surface":"mock:site","width":640,"height":360,"fps":10}`)
	testing.expect(t, !e1, p1)
	testing.expect(t, strings.contains(p1, `"recording":true`), p1)

	// 2. Chapter 1 (passing) + act + check.
	p2, e2 := rec_test_call(&ctx, "cua_record", `{"action":"chapter","title":"Home page renders"}`)
	testing.expect(t, !e2, p2)
	time.sleep(30 * time.Millisecond)

	_, ea := rec_test_call(&ctx, "cua_act", `{"surface":"mock:site","actions":[{"op":"fill","role":"input","name":"Search","text":"odin"},{"op":"click","role":"btn","name":"Go"}]}`)
	testing.expect(t, !ea)
	time.sleep(30 * time.Millisecond)

	p3, e3 := rec_test_call(&ctx, "cua_record", `{"action":"check","label":"Hero and nav visible","status":"passed"}`)
	testing.expect(t, !e3, p3)
	time.sleep(30 * time.Millisecond)

	// 3. Chapter 2 (failing check) -> chapter status automatically derives "failed".
	p4, e4 := rec_test_call(&ctx, "cua_record", `{"action":"chapter","title":"Archive link loads"}`)
	testing.expect(t, !e4, p4)
	time.sleep(30 * time.Millisecond)

	p5, e5 := rec_test_call(&ctx, "cua_record", `{"action":"check","label":"/v1/ returned 404","status":"failed"}`)
	testing.expect(t, !e5, p5)

	// 4. Stop -> finalize H.264 MP4 + poster.jpg + recording.json.
	p6, e6 := rec_test_call(&ctx, "cua_record", `{"action":"stop","summary":"1 passed, 1 failed on /v1/"}`)
	testing.expect(t, !e6, p6)
	testing.expect(t, strings.contains(p6, `"saved":true`), p6)
	testing.expect(t, strings.contains(p6, `"passed":1`), p6)
	testing.expect(t, strings.contains(p6, `"failed":1`), p6)
	testing.expect(t, strings.contains(p6, `![Site E2E](diri-recording://rec-`), p6)

	// Verify real MP4 + JPEG files on disk!
	val, perr := json.parse(transmute([]u8)p6, allocator = context.temp_allocator)
	testing.expect(t, perr == .None)
	obj := val.(json.Object)
	vpath := jstr(obj, "video")
	ppath := jstr(obj, "poster")
	mpath := jstr(obj, "manifest")

	vbytes, verr := os.read_entire_file(vpath, context.temp_allocator)
	testing.expect(t, verr == nil && len(vbytes) > 500, "MP4 should exist and be non-empty")
	testing.expect(t, len(vbytes) >= 8 && string(vbytes[4:8]) == "ftyp", "MP4 must have valid ftyp box")

	pbytes, perr2 := os.read_entire_file(ppath, context.temp_allocator)
	testing.expect(t, perr2 == nil && len(pbytes) > 100 && pbytes[0] == 0xFF && pbytes[1] == 0xD8, "poster.jpg must be valid JPEG")

	mbytes, merr := os.read_entire_file(mpath, context.temp_allocator)
	testing.expect(t, merr == nil && strings.contains(string(mbytes), `"Home page renders"`), "manifest must contain chapters")

	// 5. List returns our saved recording.
	lp, lerr := rec_test_call(&ctx, "cua_record", `{"action":"list"}`)
	testing.expect(t, !lerr, lp)
	testing.expect(t, strings.contains(lp, `"Site E2E"`), lp)
}

@(test)
test_cua_record_dead_air_compression_and_realtime_motion :: proc(t: ^testing.T) {
	rec: Recorder_State
	recorder_init(&rec)
	defer recorder_destroy(&rec)

	// Real-time 12.5fps motion frames (80ms apart) preserve exact 1:1 timing.
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 100), i64(0))
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 180), i64(80))
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 260), i64(160))

	// A 20-second LLM thinking pause compresses to REC_MAX_IDLE_GAP_MS (650ms) instead of dead air.
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 20_260), i64(160 + REC_MAX_IDLE_GAP_MS))

	// Subsequent motion frames resume 1:1 real-time smoothly.
	testing.expect_value(t, recorder_video_pts_ms_at(&rec, 20_340), i64(160 + REC_MAX_IDLE_GAP_MS + 80))
}

@(test)
test_recorder_cursor_glides_to_clicks :: proc(t: ^testing.T) {
	r := Recorder_State{from_x = 0.2, from_y = 0.2, cursor_x = 0.8, cursor_y = 0.6, clicked = true}
	at :: proc(r: ^Recorder_State, ms: int) -> (x, y: f32, ring: bool) {
		r.moved = time.tick_add(time.tick_now(), -time.Duration(ms) * time.Millisecond)
		return recorder_cursor_at(r)
	}
	x, _, ring := at(&r, REC_GLIDE_MS / 4)
	testing.expect(t, x > 0.2 && x < 0.8 && !ring, "on its way, not clicked yet")
	x, _, ring = at(&r, REC_GLIDE_MS + 50)
	testing.expect(t, x == 0.8 && ring, "arrived, click marked")
	x, _, ring = at(&r, REC_GLIDE_MS + REC_RING_MS + 50)
	testing.expect(t, x == 0.8 && !ring, "the mark goes away")
}
