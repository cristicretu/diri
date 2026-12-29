package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A pane's message box, with everything that can be in one, before and after the focus moves to another pane:
// through the real app_frame (headless Metal). DIRI_REST_PNG=<dir> also writes the frames.

@(private = "file")
Rt_Glyph :: struct {x, y, u, v: f32}

// The letters and pictures drawn inside `r`, without colours: those say which pane has the focus.
@(private = "file")
rt_glyphs :: proc(r: Rect) -> [dynamic]Rt_Glyph {
	out := make([dynamic]Rt_Glyph, 0, 256, runtime.default_allocator()) // a frame empties the temporary one
	for q in g_sc.quads[:g_sc.qc] {
		if (q.kind != 1 && q.kind != 3) || !rect_contains(r, q.x + q.w * 0.5, q.y + q.h * 0.5) do continue
		append(&out, Rt_Glyph{q.x, q.y, q.u0, q.v0})
	}
	return out
}

// The box alone, not the row under it.
@(private = "file")
rt_box :: proc(pi: int) -> Rect {
	r := g_app.split_vis.pane_comp_rects[pi]
	return {r.x, r.y, r.w, r.h - COMPOSER_META_TOTAL}
}

// Pane 0 has the focus: its box stays as it is when pane 1 gets it.
@(private = "file")
rt_same_when_left :: proc(t: ^testing.T, name: string, loc := #caller_location) {
	sc_settle(90)
	was, box := rt_glyphs(rt_box(0)), rt_box(0)
	defer delete(was)
	sc_shot(fmt.tprintf("%s-1-focused", name))
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(90)
	sc_shot(fmt.tprintf("%s-2-left", name))
	testing.expect_value(t, rt_box(0), box, loc = loc)
	now := rt_glyphs(rt_box(0))
	defer delete(now)
	testing.expectf(t, len(was) > 0 && len(was) == len(now), "%s: %d letters and pictures with the focus, %d without", name, len(was), len(now), loc = loc)
	if len(was) == len(now) do for g, i in was do if abs(g.x - now[i].x) > 0.01 || abs(g.y - now[i].y) > 0.01 || g.u != now[i].u || g.v != now[i].v {
		testing.expectf(t, false, "%s: number %d was %v, now %v", name, i, g, now[i], loc = loc)
		break
	}
	testing.expect(t, composer_has_parts(&g_app.composer_field), "the parts are the live box's again", loc = loc)
	testing.expect_value(t, g_cq.n + g_paste_chips.n + g_secret_chips.n + g_ctx_chips.n + len(g_cinline.entries), 0, loc = loc)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	sc_settle(30)
}

// As picking it in Settings does: the font goes with it (skin_sync_platform leaves the platform's to tests).
@(private = "file")
rt_skin :: proc(id: Skin_Id) {
	if id == .Blades_05 do skin_ensure_blades_fonts()
	g_app.skin = id
	themes_bump()
	_ = theme_current(&g_app)
	diri_os_set_ui_font(strings.clone_to_cstring(skin_spec(id).ui_font, context.temp_allocator))
}

@(private = "file")
rt_clear :: proc() {
	composer_empty(&g_app)
	sc_settle(3)
}

@(test)
test_composer_at_rest_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/composer-rest-parts-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_REST_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer {
		if has_png do delete(png)
		g_sc.png = ""
	}
	os.set_env("HOME", home)
	diri_os_wake_owner_only(true)
	skin := g_app.skin
	defer {
		diri_os_wake_owner_only(false)
		composer_empty(&g_app)
		thread_drafts_destroy(&g_app)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_app.splits = {}
		g_app.split_left_n = 0
		rt_skin(skin)
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
	if !sc_reset(t, home) do return

	pic := fmt.aprintf("%s/../assets/icon.png", #directory)
	pic2 := fmt.aprintf("%s/login.png", home)
	raw, rerr := os.read_entire_file_from_path(pic, context.temp_allocator)
	if !testing.expect(t, rerr == nil && os.write_entire_file(pic2, raw) == nil) do return
	file := fmt.aprintf("%s/notes-from-the-login-review.txt", home)
	_ = os.write_entire_file(file, "notes")
	defer {delete(pic); delete(pic2); delete(file)}

	_ = split_put(&g_app, find_agent_idx_by_id(&g_app, "s-b"), g_app.active_agent, .Right, true, focus = false)
	sc_settle(60)
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	f := &g_app.composer_field

	// One picture and words long enough to wrap, in the skin it was reported in too.
	for s in ([2]Skin_Id{.Default, .Blades_05}) {
		rt_skin(s)
		_ = composer_add_attachment(&g_app, pic)
		_ = field_append_text(f, "what is this? I see four lines and a font I don't know, and the type is off again", true)
		rt_same_when_left(t, s == .Default ? "picture" : "picture-blades")
		rt_clear()
	}
	rt_skin(skin)

	// Two pictures and a file, the second picture named first, and one with no place in the text.
	_ = composer_add_attachment(&g_app, pic)
	_ = field_append_text(f, "should look like ", true)
	_ = composer_add_attachment(&g_app, pic2)
	_ = field_append_text(f, " as said in ", true)
	_ = composer_add_attachment(&g_app, file)
	f.cursor = 0
	rt_same_when_left(t, "files")
	rt_clear()

	// A quote between words, a mention, and a picture numbered after the quote.
	_ = field_append_text(f, "about this ", true)
	_ = composer_quote_add("The second one arrives after the first has replaced it, so the server rejects it.", "", false)
	_ = field_append_text(f, "look in @src/login.odin and at ", true)
	composer_context_add(Context_Chip{kind = .Thread, token = "@Retry-on-429", label = "Retry on 429"})
	_ = field_append_text(f, "@Retry-on-429 ", true)
	_ = composer_add_attachment(&g_app, pic)
	rt_same_when_left(t, "quote")
	rt_clear()

	// Pasted text and a secret, alone and with words.
	_ = composer_paste_chip_add(strings.repeat("a line of a log\n", 3000, context.temp_allocator))
	_, _ = composer_secret_chip_add("OPENAI_API_KEY", "sk-test-0000000000000000", "sk-")
	rt_same_when_left(t, "pasted")
	_ = field_append_text(f, "why does this fail?", true)
	rt_same_when_left(t, "pasted-words")
	rt_clear()

	// More files than the strip shows at once.
	for i in 0 ..< 30 {
		p := fmt.tprintf("%s/shot-%d.txt", home, i)
		_ = os.write_entire_file(p, "x")
		_ = composer_add_attachment(&g_app, p, false)
	}
	rt_same_when_left(t, "many")
	rt_clear()

	// A ⌘D pane that was never sent: its picture and words are in its box, not in the hint's grey.
	sc_key(.D, MOD_CMD)
	si := split_active_index(&g_app)
	if !testing.expect(t, si >= 0 && split_focused_draft(&g_app) != 0, "a new pane has the focus") do return
	_ = composer_add_attachment(&g_app, pic)
	_ = field_append_text(f, "what is this?", true)
	sc_settle(60)
	key := td_key_pane(split_focused_draft(&g_app))
	sc_shot("new-pane-1-focused")
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	sc_settle(60)
	sc_shot("new-pane-2-left")
	rf, atts := rest_begin(&g_app, MAX_SPLIT_PANES, key)
	testing.expect_value(t, len(atts), 1)
	k, ok := inline_tok_at(field_str(rf), 0)
	testing.expect(t, ok && composer_inline_num(k) == 1, "the picture's number is in the text")
	testing.expect(t, strings.has_suffix(field_str(rf), "what is this?"), field_str(rf))
	rest_end(MAX_SPLIT_PANES)
}
