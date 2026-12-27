#+build darwin
package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// The composer's model names and a subagent's page, drawn by app_frame under every skin. The letters
// are taken out of the frame and what is left is rendered, so each one's ink is held against the ground
// that is really under it. DIRI_PANEL_PNG=<prefix> also writes the frames.

foreign import skin_panel_test_lib { PLATFORM_LIB }
@(private = "file", default_calling_convention = "c")
foreign skin_panel_test_lib {
	diri_os_headless_quad_acquire :: proc(out_quads: ^[^]Quad, out_cap: ^i32) -> i32 ---
	diri_os_headless_submit_async :: proc(slot, quad_count: i32, logical_w, logical_h: f32, bg: ^f32) -> rawptr ---
	diri_os_headless_async_finish :: proc(handle: rawptr, out_bgra: [^]u8, out_cap_bytes: i32, out_w, out_h: ^i32, png_path: cstring) -> bool ---
}

@(private = "file")
PW :: f32(1100)

@(private = "file")
SP_LONG :: "cat AGENTS.md | head -c 15000; git diff --stat; wc src/big_quads.inc.m src/film_layers.inc.m"

@(private = "file")
SP_ANSWER :: "The **header** uses `--accent`, and [the list](https://example.com) a fixed colour.\\n\\n- one in the header\\n- one in the list"

@(private = "file")
sp_state :: proc() -> string {
	now := diri_now_unix()
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"ev":"state","state":{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"alerts_on":false,"sounds_on":false,"screensaver_off":true,"sidebar_width":244,"default_model":"claude-opus-5-5"},"groups":[{"name":"fennel","path":"/tmp/hot/fennel"}],"threads":[`)
	fmt.sbprintf(&b, `{{"id":"t-sub","group_idx":0,"title":"Redesign Fennel","cwd":"/tmp/hot/fennel","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[{{"from_user":true,"text":"Find what the screens have in common."}},{{"started_at":%d,"model_id":"claude-opus-5-5","text":"Two subagents read the code first.","steps":[`, now, now - 90)
	recs := [?]string{
		"Read styles/theme.css",
		subagent_make_record('S', {"x1", fmt.tprint(now - 80), "0", "Explore", "Compare colours across the app"}, context.temp_allocator),
		subagent_make_record('T', {"x1", "text", "I start with the **header** and the `theme.css` file."}, context.temp_allocator),
		subagent_make_record('C', {"x1", "", fmt.tprintf("Run %s", clip_step_text(SP_LONG, 66))}, context.temp_allocator),
		subagent_make_record('C', {"x1", "", "Read styles/theme.css"}, context.temp_allocator),
		subagent_make_record('C', {"x1", "", "Edited src/header.css"}, context.temp_allocator),
		subagent_make_record('T', {"x1", "thinking", "The two greens differ by one step."}, context.temp_allocator),
		subagent_make_record('C', {"x1", "", "Search accent in styles"}, context.temp_allocator),
		subagent_make_record('C', {"x1", "", "Failed: Run npm test"}, context.temp_allocator),
		subagent_make_record('R', {"x1", "done", "42000", "The header and the list use **different** greens.\n\n- `--accent` in the header\n- a fixed colour in the list"}, context.temp_allocator),
		subagent_make_record('S', {"x2", fmt.tprint(now - 80), "0", "Explore", "Find screens nobody covers"}, context.temp_allocator),
		subagent_make_record('C', {"x2", "", "Search screens"}, context.temp_allocator),
	}
	for r, i in recs {
		if i > 0 do strings.write_byte(&b, ',')
		json_write_str(&b, r)
	}
	strings.write_string(&b, `]}]},`)
	// One that is done: what it worked for, its steps, its answer on the panel, a reply that was stopped.
	fmt.sbprintf(&b, `{{"id":"t-done","group_idx":0,"title":"Compare the greens","cwd":"/tmp/hot/fennel","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[{{"from_user":true,"text":"Which green is it?"}},{{"started_at":%d,"worked_secs":83,"model_id":"claude-opus-5-5","text":"%s","steps":["Read styles/theme.css","Edited src/header.css","Run npm test"]}},{{"from_user":true,"text":"Use one."}},{{"started_at":%d,"worked_secs":4,"model_id":"claude-opus-5-5","text":%q}}`, now - 500, now - 600, SP_ANSWER, now - 500, TURN_STOPPED_TEXT)
	strings.write_string(&b, `]}]}}`)
	return strings.to_string(b)
}

@(private = "file")
Sp_Home :: struct {home: string, skin: Skin_Id}

@(private = "file")
sp_begin :: proc(t: ^testing.T, name: string) -> (s: Sp_Home, ok: bool) {
	s.home = fmt.aprintf("%s/../build/test-homes/%s-%d", #directory, name, os.get_pid())
	s.skin = g_app.skin
	wl_remove_tree(s.home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", s.home))
	os.set_env("HOME", s.home)
	diri_os_wake_owner_only(true)
	g_marks_still, g_marks_still_fixed = true, true
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	app_init()
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	_ = daemon_client_apply_line(&g_app.client, sp_state())
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-sub"))
	hot_settle(PW)
	return s, true
}

@(private = "file")
sp_end :: proc(s: Sp_Home) {
	g_app.skin = s.skin
	themes_bump()
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	field_clear(&g_app.composer_field)
	g_fam, g_fam_page = {}, {}
	g_mln = {at = -1, look = -1}
	store_state_destroy(&g_app.client.state)
	g_app.client.state = {}
	g_app.client.has_state = false
	g_app.agent_count, g_app.group_count, g_app.active_agent = 0, 0, -1
	chat_height_cache_destroy(&g_app.chat_h_cache)
	g_app.chat_h_cache = {}
	g_marks_still, g_marks_still_fixed = false, false
	diri_os_wake_owner_only(false)
	wl_remove_tree(s.home)
	delete(s.home)
}

@(private = "file")
sp_event :: proc(ev: Event) {
	evs := [1]Event{ev}
	_ = hot_frame(PW, evs[:])
}

@(private = "file")
sp_shot :: proc(quads: []Quad, name: string) {
	dir, set := os.lookup_env("DIRI_PANEL_PNG", context.temp_allocator)
	if !set do return
	out := make([]u8, int(PW * HOT_H) * 16)
	defer delete(out)
	sp_render(quads, out, strings.clone_to_cstring(fmt.tprintf("%s%s.png", dir, name), context.temp_allocator))
}

@(private = "file")
sp_render :: proc(quads: []Quad, out: []u8, png: cstring = nil) -> bool {
	buf: [^]Quad
	cap, pw, ph: i32
	slot := diri_os_headless_quad_acquire(&buf, &cap)
	if slot < 0 do return false
	copy(buf[:cap], quads)
	bg := theme_current(&g_app).surfaces[0]
	bg[3] = 1
	hd := diri_os_headless_submit_async(slot, i32(len(quads)), PW, HOT_H, &bg[0])
	if hd == nil do return false
	return diri_os_headless_async_finish(hd, raw_data(out), i32(len(out)), &pw, &ph, png)
}

// The frame on screen, copied out.
@(private = "file")
sp_quads :: proc() -> []Quad {
	f := hot_frame(PW)
	cap: i32
	quads := diri_os_headless_quad_buf(&cap)
	mine := make([]Quad, f.quads)
	copy(mine, quads[:f.quads])
	return mine
}

@(private = "file")
Sp_Place :: enum {Chat, Picker, Picker_Hover, Permissions, Lines, Page, Done, Side, Home, Schedules, Canvas}

@(private = "file")
sp_frames :: proc(n: int) {for _ in 0 ..< n do _ = hot_frame(PW)}

@(private = "file")
sp_press :: proc(r: Rect) {
	x, y := r.x + min(60, r.w * 0.5), r.y + r.h * 0.5
	sp_event({kind = .Mouse_Move, x = x, y = y})
	sp_event({kind = .Mouse_Down, x = x, y = y, key = Key_Code(1)})
	sp_event({kind = .Mouse_Up, x = x, y = y})
}

@(private = "file")
sp_canvas :: proc() {
	sheet := compute_shell_layout(PW, HOT_H, g_app.sidebar_side, g_app.sidebar_width, 1.0, 0.0).sheet_r
	canvas_toggle(&g_app, canvas_frame_make(sheet, {}, PW, HOT_H, 40, sheet.y + 20, sheet.x + 60, {}))
	sp_frames(80)
}

@(private = "file")
sp_go :: proc(t: ^testing.T, place: Sp_Place) {
	for g_app.beh.overlay_count > 0 do behavior_dismiss_top(&g_app.beh)
	g_fam.open, g_fam_page, g_perm_ui.menu_open = false, {}, false
	side_chat_close(&g_app, "t-done")
	if sched_page_active(&g_app) do sched_page_close()
	if canvas_is_open() do sp_canvas()
	sp_event({kind = .Mouse_Move, x = 2, y = 2})
	at := place == .Home ? -1 : find_agent_idx_by_id(&g_app, place == .Done || place == .Side ? "t-done" : "t-sub")
	if at >= 0 do select_agent(&g_app, at)
	else do g_app.active_agent = -1
	field_clear(&g_app.composer_field)
	sp_frames(60)
	#partial switch place {
	case .Chat, .Picker, .Picker_Hover, .Permissions, .Lines:
		for w in ([]string{"The header and the list use two greens here, ", "so pick one and use it in both. ", "Keep the search box as it is, ", "then check the rows that are done, waiting or failed. ", "Do the same for the footer and the buttons, ", "and tell me which screens you did not open so that ", "I can look at them later."}) {
			ev := Event{kind = .Text, text_len = i32(len(w))}
			copy(ev.text[:], w)
			sp_event(ev)
		}
		sp_frames(60)
	}
	#partial switch place {
	case .Picker, .Picker_Hover:
		if !testing.expect(t, g_mln.trigger.w > 0, "the model's name in the composer") do return
		sp_press(g_mln.trigger)
		if place == .Picker_Hover do sp_event({kind = .Mouse_Move, x = g_mln.trigger.x + 60, y = g_mln.trigger.y + g_mln.trigger.h * 0.5 - 66})
	case .Permissions:
		if !testing.expect(t, g_perm_ui.ctrl_r.w > 0, "the permission control") do return
		sp_press(g_perm_ui.ctrl_r)
	case .Lines:
		if !testing.expect(t, g_fam.line_r.w > 0, "the line over the composer") do return
		fam_lines_open(&g_app, 0, 0, false)
	case .Page:
		fam_page_open(&g_app, 1, 0, {}, 13)
	case .Done:
		app_active_store_thread(&g_app).messages[1].steps_user_toggled = true
		app_active_store_thread(&g_app).messages[1].steps_expanded = true
	case .Side:
		if s := side_chat_open(&g_app, "t-done"); s != nil && len(s.items) == 0 {
			append(&s.items, Side_Item{question = strings.clone("Which one is brighter?"), answer = strings.clone("The one in the **header**."), id = strings.clone("a")})
			append(&s.items, Side_Item{question = strings.clone("And in the list?"), error = strings.clone("Claude couldn't answer."), id = strings.clone("b")})
		}
	case .Schedules:
		sched_page_open(&g_app, .List, "")
	case .Canvas:
		sp_canvas()
	}
	sp_frames(60)
}

// Letters and icons lighter or darker than their ground by less than they need, `what` for each run.
@(private = "file")
sp_unread :: proc(quads: []Quad, left: f32, out: ^[dynamic]string) {
	is_ink :: proc(q: ^Quad) -> bool {return q.kind == 1 || q.kind == 1.25}
	bare := slice.clone(quads) // hidden, not taken out: a blurred veil goes in by its place in the list
	defer delete(bare)
	for &q in bare do if is_ink(&q) || q.kind == 0 && q.w <= 2.5 && q.h > 8 && q.h < 40 do q.a, q.border_a = 0, 0 // nor the caret
	W, H := int(PW * 2), int(HOT_H * 2)
	px := make([]u8, int(PW * HOT_H) * 16)
	defer delete(px)
	if !sp_render(bare[:], px) {
		append(out, "could not render")
		return
	}
	// A quad that hides what was drawn before it, as a list's ground does. A blurred veil isn't a quad.
	covers :: proc(b: ^Quad, x, y: f32) -> bool {
		if b.kind != 0 && b.kind != 37 || b.a < 0.9 || b.kind == 37 && b.u0 != 0 && b.u0 != 4 do return false
		return x > b.x && x < b.x + b.w && y > b.y && y < b.y + b.h && (b.clip_w <= 0 || x > b.clip_x && x < b.clip_x + b.clip_w && y > b.clip_y && y < b.clip_y + b.clip_h)
	}
	veil: i32
	for r in g_composer_blur_regions[:g_composer_blur_count] do if r.veil > 0.5 do veil = r.q0
	th := theme_current(&g_app)
	white_edge := !skin_panel_light_ink(&th)
	last: [2]f32
	outer: for &q, i in quads {
		if i32(i) < veil do continue
		if white_edge && min(q.r, q.g, q.b) > 0.99 && q.a < 0.8 do continue // the light edge under dark words
		if !is_ink(&q) || q.a < 0.3 || q.w < 2 || q.h < 3 || q.x < left do continue
		if q.r + q.g + q.b == 0 && q.a <= INK_SHADOW do continue // a shadow
		x0, y0, x1, y1 := q.x, q.y, q.x + q.w, q.y + q.h
		if q.clip_w > 0 && (x0 < q.clip_x || y0 < q.clip_y || x1 > q.clip_x + q.clip_w || y1 > q.clip_y + q.clip_h) do continue
		if q.fade_size > 0 && (y0 < q.fade_y0 + q.fade_size || y1 > q.fade_y1 - q.fade_size) do continue
		if x0 < 0 || y0 < 0 || x1 > PW || y1 > HOT_H do continue
		ink := Color{q.r, q.g, q.b, q.a}
		for &b in quads[i + 1:] do if covers(&b, x0 + q.w * 0.5, y0 + q.h * 0.5) do continue outer
		on_button := false // the send button's face is lit like glass: its arrow is a shape, not a word
		for &b in quads[:i] do if (b.kind == QUAD_SKIN_GEL || b.kind == QUAD_SKIN_SURFACE || b.kind == QUAD_SKIN_BLADES && b.u0 == f32(Blades_Mode.Orb)) && b.w < 40 && x0 > b.x && x1 < b.x + b.w && y0 > b.y && y1 < b.y + b.h do on_button = true
		if on_button do continue
		// On the coloured panel itself it is light, though the skin's dark ink measures well enough there.
		if !white_edge && rel_luminance(ink) < 0.6 {
			ground := -1
			#reverse for &b, k in quads[:i] do if covers(&b, x0 + q.w * 0.5, y0 + q.h * 0.5) || b.kind == QUAD_SKIN_BLADES && b.u0 != 0 && b.a > 0.3 && x0 >= b.x && x1 <= b.x + b.w && y0 >= b.y && y1 <= b.y + b.h {
				ground = k
				break
			}
			panel := surface_color(&th, 1) // a session on the canvas has it as a plain colour
			if g := ground >= 0 ? &quads[ground] : nil; g != nil && (g.kind == QUAD_SKIN_BLADES && g.u0 == f32(Blades_Mode.Panel) || g.kind == 0 && abs(g.r - panel[0]) + abs(g.g - panel[1]) + abs(g.b - panel[2]) < 0.01) {
				if abs(q.y - last.y) >= 12 || q.x <= last.x || q.x - last.x >= 40 do append(out, fmt.tprintf("(%.0f, %.0f) dark on the panel, ink %.2f %.2f %.2f %.2f", q.x, q.y, q.r, q.g, q.b, q.a))
				last = {q.x, q.y}
				continue
			}
		}
		at_all: [9]f32
		for &c, k in at_all {
			sx, sy := f32(k % 3) * 0.5, f32(k / 3) * 0.5
			at := (min(int((y0 + sy * q.h) * 2), H - 1) * W + min(int((x0 + sx * q.w) * 2), W - 1)) * 4
			ground := Color{f32(px[at + 2]) / 255, f32(px[at + 1]) / 255, f32(px[at]) / 255, 1}
			c = contrast_ratio(color_over(ink, ground), ground)
		}
		slice.sort(at_all[:])
		worst := at_all[2] // the caret and the like cross a letter's box
		// Icons stand on whole points; a logo or a sign has a colour of its own.
		mark := q.kind != 1 || (q.x == f32(int(q.x)) && q.y == f32(int(q.y))) || max(q.r, q.g, q.b) - min(q.r, q.g, q.b) > 0.12
		need: f32 = mark ? 3 : 4.5
		if worst >= need - 0.02 do continue
		// White can't reach that on the coloured panel. Pure white, or nearly, with the dark edge under it is
		// as far as it goes.
		if min(q.r, q.g, q.b) >= 0.9 && q.a > 0.95 && worst > 2.5 {
			edge := false
			for b in quads[max(0, i - 260):i] do if b.u0 == q.u0 && b.v0 == q.v0 && b.x == q.x + 1 && b.y == q.y + 1 && b.r + b.g + b.b == 0 && b.a > 0.4 do edge = true
			if edge do continue
		}
		if abs(q.y - last.y) < 12 && q.x > last.x && q.x - last.x < 40 {
			last = {q.x, q.y} // the same words
			continue
		}
		last = {q.x, q.y}
		append(out, fmt.tprintf("(%.0f, %.0f) %s %.1f:1, needs %.1f, ink %.2f %.2f %.2f %.2f", q.x, q.y, mark ? "mark" : "letter", worst, need, q.r, q.g, q.b, q.a))
	}
}

// What is written straight on a skin's ground reads there: the picker's names, the lines round a reply and
// over the composer, a subagent's page, the side chat, the new-chat page, the schedules, the canvas.
@(test)
test_what_stands_on_a_skins_ground_reads :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	s, ok := sp_begin(t, "skin-panel")
	defer sp_end(s)
	if !ok do return
	for &m in model_catalog_slice() do if m.provider == .Claude do m.efforts = {.Low, .Medium, .High, .XHigh, .Max}
	for id in SKIN_BUILTIN_ORDER {
		g_app.skin = id
		themes_bump()
		for place in Sp_Place {
			sp_go(t, place)
			q := sp_quads()
			defer delete(q)
			sp_shot(q, fmt.tprintf("%v-%v", id, place))
			if id == .Default do continue // its fainter words are its own look
			bad := make([dynamic]string, 0, 8, context.temp_allocator)
			sp_unread(q, g_app.sidebar_width + skin_frame_left(PW) + 2, &bad)
			for b in bad {
				if place == .Canvas && !strings.contains(b, "dark on the panel") do continue // its sessions are small and faded
				testing.expectf(t, false, "%v, %v: %s", id, place, b)
			}
		}
	}
}

// A step says where its words were cut.
@(test)
test_a_cut_step_ends_in_an_ellipsis :: proc(t: ^testing.T) {
	testing.expect_value(t, clip_step_text("  git status\nsecond line", 66), "git status")
	testing.expect_value(t, clip_step_text("git status", 10), "git status")
	testing.expect_value(t, clip_step_text(SP_LONG, 66), "cat AGENTS.md | head -c 15000; git diff --stat; wc src/big_quads.i…")
	testing.expect_value(t, clip_step_text("one two three", 8), "one two…")
	testing.expect_value(t, clip_step_text("aéé", 2), "a…") // never inside a letter
	testing.expect_value(t, step_kind_guess(fmt.tprintf("Run %s", clip_step_text(SP_LONG, 66))), Step_Kind.Command)
}

// White is for a panel it reads on. A plugin's pale panel keeps the plugin's own ink, and so does every
// skin without one.
@(test)
test_panel_ink_goes_by_the_panels_colour :: proc(t: ^testing.T) {
	for id in SKIN_BUILTIN_ORDER {
		th := theme_light()
		if id != .Default do skin_apply_theme(&th, id)
		p := blades_panel_theme(&th)
		on := skin_spec(id).chrome_material == .Blades
		testing.expect_value(t, skin_on_panel(&p), on)
		testing.expectf(t, on || p.text == th.text && p.text_muted == th.text_muted, "%v has no such panel", id)
		red := rgba_hex(0xDC2626)
		testing.expect_value(t, skin_panel_tone(&p, red) == red, !on)
		testing.expect_value(t, blades_box_theme(&p).text, th.text)
	}
	plugin :: proc(t: ^testing.T, name, panel: string) -> Theme {
		slot, ok, err := skin_plugin_register_mem(name, name, transmute([]u8)strings.concatenate({`{"name":"Panel","materials":{"chrome":"blades"},"colors":{"canvas_bg":"`, panel, `"}}`}, context.temp_allocator))
		testing.expect(t, ok, err)
		th := theme_light()
		th.skin, th.skin_plugin_slot = .Plugin, slot
		return th
	}
	pale, deep := plugin(t, "panel-pale", "#CFE3F5"), plugin(t, "panel-deep", "#7A2E4B")
	testing.expect(t, skin_is_blades(&pale) && skin_is_blades(&deep), "both have a panel")
	testing.expect_value(t, blades_panel_theme(&pale).text, pale.text)
	testing.expect_value(t, blades_panel_theme(&deep).text, Color{1, 1, 1, 1})
}
