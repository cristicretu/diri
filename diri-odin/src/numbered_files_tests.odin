package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Files numbered together with images (inline_images.odin). test_numbered_files_render goes through
// the real app_frame (headless Metal); DIRI_NUMBERED_PNG=<dir> writes its stills.

@(private = "file")
nf_make :: proc(t: ^testing.T) -> (dir, img, doc, img2: string, ok: bool) {
	d, err := os.make_directory_temp("", "diri-numbered-*", context.temp_allocator)
	if err != nil do return
	dir = d
	img, doc, img2 = fmt.tprintf("%s/a.png", d), fmt.tprintf("%s/notes.md", d), fmt.tprintf("%s/b.jpg", d)
	for p in ([3]string{img, doc, img2}) do testing.expect(t, os.write_entire_file(p, []u8{1, 2, 3}) == nil)
	return dir, img, doc, img2, true
}

@(private = "file")
nf_reset :: proc() {
	field_clear(&g_app.composer_field)
	composer_clear_attachments(&g_app)
}

@(private = "file")
nf_type :: proc(s: string) {
	_ = field_append_text(&g_app.composer_field, s, true)
}

@(private = "file")
nf_export :: proc() -> string {
	composer_inline_sync(&g_app)
	return composer_inline_export(&g_app, field_str(&g_app.composer_field))
}

@(private = "file")
nf_msg :: proc(text: string, atts: []string, refs: int) -> Store_Message {
	m := Store_Message{from_user = true, text = text, att_refs = refs}
	for a in atts do append(&m.attachments, a)
	return m
}

@(test)
test_numbered_files_share_one_numbering :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	ii_clip_begin()
	defer ii_clip_end()
	context.allocator = runtime.default_allocator() // g_app's lists outlive the test
	dir, img, doc, img2, ok := nf_make(t)
	if !ok do return
	defer os.remove_all(dir)
	nf_reset()
	defer nf_reset()
	f := &g_app.composer_field

	nf_type("Make ")
	testing.expect(t, composer_add_attachment(&g_app, img))
	nf_type(" follow ")
	testing.expect(t, composer_add_attachment(&g_app, doc))
	nf_type(" like ")
	testing.expect(t, composer_add_attachment(&g_app, img2))
	SENT :: "Make [Image 1] follow [File 2] like [Image 3]"
	testing.expect_value(t, nf_export(), SENT)
	testing.expect_value(
		t,
		prompt_with_attachments(nf_export(), g_app.composer_attachments[:]),
		fmt.tprintf("%s\n\n[Attached files]\n1. %s\n2. %s\n3. %s", SENT, img, doc, img2),
	)

	// Backspace after the file takes it and its tile; the rest renumber; undo brings it back.
	h := field_history_for(f, 0x3F3F)
	field_history_sync(h, 0)
	field_move_cursor(f, len("Make ") + 4 + len(" follow ") + 4, false)
	_ = field_handle_event(f, Event{kind = .Key_Down, key = .Backspace})
	testing.expect_value(t, nf_export(), "Make [Image 1] follow like [Image 2]")
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	field_history_sync(h, 10)
	testing.expect(t, field_history_undo(h, 20))
	testing.expect_value(t, nf_export(), SENT)

	// Cut the file and paste it first: the numbers follow the text. The clipboard has its path.
	at := len("Make ") + 4 + len(" follow ")
	field_move_cursor(f, at, false)
	field_move_cursor(f, at + 4, true)
	plain := composer_inline_copy(field_selected_text(f))
	testing.expect_value(t, plain, doc)
	_ = field_delete_selection(f)
	composer_inline_sync(&g_app)
	field_move_cursor(f, 0, false)
	nf_type(composer_inline_paste(plain))
	testing.expect_value(t, nf_export(), "[File 1]Make [Image 2] follow like [Image 3]")
	testing.expect_value(t, g_app.composer_attachments[0], doc)

	// What can't go with its attachments (an answer, an edited prompt, a schedule) names the paths.
	testing.expect_value(t, inline_runes_to_text(field_str(f)), fmt.tprintf("%sMake %s follow like %s", doc, img, img2))

	// Kept as a draft and back.
	kept := strings.clone(nf_export(), context.temp_allocator)
	atts := make([]string, 3, context.temp_allocator)
	for a, i in g_app.composer_attachments do atts[i] = strings.clone(a, context.temp_allocator)
	composer_load_prompt(&g_app, kept, atts)
	testing.expect_value(t, nf_export(), kept)
	// The file was deleted meanwhile: its path stays in the text, and no number names another file.
	_ = os.remove(doc)
	composer_load_prompt(&g_app, kept, atts)
	testing.expect_value(t, nf_export(), fmt.tprintf("%sMake [Image 1] follow like [Image 2]", doc))
}

@(test)
test_numbered_files_folder :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	context.allocator = runtime.default_allocator()
	dir, _, _, _, ok := nf_make(t)
	if !ok do return
	defer os.remove_all(dir)
	nf_reset()
	defer nf_reset()
	sub := fmt.tprintf("%s/shots.png", dir) // a folder, whatever its name ends in
	_ = os.make_directory_all(sub)
	testing.expect(t, composer_add_attachment(&g_app, sub))
	testing.expect(t, !composer_add_attachment(&g_app, sub), "once")
	testing.expect_value(t, nf_export(), "[File 1]")
	p := g_app.composer_attachments[0]
	testing.expect_value(t, p, fmt.tprintf("%s/", sub)) // the agent reads that it is a folder
	testing.expect_value(t, att_base_name(p), "shots.png")
	testing.expect_value(t, att_icon(p), UI_Icon.Folder)
	testing.expect_value(t, att_icon("/x/notes.md"), UI_Icon.File_06)

	// Legacy unnormalized folder paths (without trailing separator) still reload as [File N] chips.
	plain_dir := fmt.tprintf("%s/docs", dir)
	_ = os.make_directory_all(plain_dir)
	composer_load_prompt(&g_app, "Check [File 1] and [File 2]", []string{plain_dir, sub})
	testing.expect_value(t, nf_export(), "Check [File 1] and [File 2]")
	testing.expect_value(t, len(g_app.composer_attachments), 2)
	testing.expect(t, composer_inline_key_for(g_app.composer_attachments[0]) >= 0, "plain folder chip linked")
	testing.expect(t, composer_inline_key_for(g_app.composer_attachments[1]) >= 0, "png-named folder chip linked")
	testing.expect(t, inline_has_tok(field_str(&g_app.composer_field)), "chips restored in text")
}

@(test)
test_numbered_files_windows_paths :: proc(t: ^testing.T) {
	// Windows file and folder paths using backslashes.
	testing.expect(t, !att_is_folder(`C:\Users\alex\notes.md`))
	testing.expect(t, att_is_folder(`C:\Users\alex\docs\`))
	testing.expect(t, att_is_folder(`C:\Users\alex\shots.png\`))
	testing.expect_value(t, att_base_name(`C:\Users\alex\notes.md`), "notes.md")
	testing.expect_value(t, att_base_name(`C:\Users\alex\docs\`), "docs")
	testing.expect_value(t, att_base_name(`C:\Users\alex\shots.png\`), "shots.png")
	testing.expect_value(t, att_icon(`C:\Users\alex\notes.md`), UI_Icon.File_06)
	testing.expect_value(t, att_icon(`C:\Users\alex\docs\`), UI_Icon.Folder)
	testing.expect_value(t, att_icon(`C:\Users\alex\shots.png\`), UI_Icon.Folder)
	testing.expect_value(t, inline_kind_of(`C:\Users\alex\shots.png\`), Inline_Kind.File)
	testing.expect_value(t, inline_kind_of(`C:\Users\alex\photo.png`), Inline_Kind.Image)
	testing.expect_value(t, att_path_trim(`C:\Users\alex\docs\`), `C:\Users\alex\docs`)
	testing.expect_value(t, att_path_trim(`C:\Users\alex\docs`), `C:\Users\alex\docs`)
	testing.expect_value(t, att_folder_sep(`C:\Users\alex\shots`), `\`)
	testing.expect_value(t, att_folder_sep(`C:\Users\RUNNER~1\AppData\Local\Temp\diri-numbered-1/shots.png`), `/`)
	testing.expect_value(t, att_folder_sep(`/tmp/shots.png`), `/`)
	testing.expect_value(t, att_folder_sep(`shots`), `/`)
}

@(test)
test_numbered_files_sent_message :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	atts := []string{"/x/a.png", "/x/notes.md", "/x/b.jpg"}
	TEXT :: "see [Image 1], [File 2] and [Image 3], not [File 1], [Image 2], [File 9] or [File 02]"
	tok :: proc(kind: Inline_Kind, n: int) -> string {
		b := inline_tok_bytes(inline_sent_key(kind, n))
		return strings.clone(string(b[:]))
	}
	for kind in Inline_Kind do for n in ([?]int{1, 12, 0x7F}) {
		k, ok := inline_tok_at(tok(kind, n), 0)
		testing.expect(t, ok && k == inline_sent_key(kind, n) && !inline_key_is_draft(k), "round trip")
	}

	m := nf_msg(TEXT, atts, ATT_REFS_LATEST)
	got := user_msg_display_text(&m)
	testing.expect_value(t, got, fmt.tprintf("see %s, %s and %s, not [File 1], [Image 2], [File 9] or [File 02]", tok(.Image, 1), tok(.File, 2), tok(.Image, 3)))
	testing.expect_value(t, inline_runes_to_text(got), TEXT) // a copy from the chat reads as sent
	testing.expect_value(t, user_msg_ref_mask(&m), u128(7))

	// Older messages are drawn as they were: files stay text and their tiles have no number.
	m.att_refs = ATT_REFS_V1
	testing.expect_value(t, user_msg_display_text(&m), fmt.tprintf("see %s, [File 2] and %s, not [File 1], [Image 2], [File 9] or [File 02]", tok(.Image, 1), tok(.Image, 3)))
	testing.expect_value(t, user_msg_ref_mask(&m), u128(5))
	m.att_refs = 0
	testing.expect_value(t, user_msg_display_text(&m), TEXT)
	testing.expect_value(t, user_msg_ref_mask(&m), u128(0))

	// Only references: the tiles say it all.
	only := nf_msg("[Image 1] [File 2]", atts, ATT_REFS_V2)
	testing.expect(t, user_msg_only_atts(&only))
	only.att_refs = ATT_REFS_V1
	testing.expect(t, !user_msg_only_atts(&only))

	// A draft that joins another: numbered after what is there.
	testing.expect_value(t, inline_refs_shift("[Image 1] [File 2] [File 7]", atts, 2), "[Image 3] [File 4] [File 7]")

	// A number widens a file's tile; without one it is as wide as it was.
	plain, numbered := user_att_layout(atts, 600), user_att_layout(atts, 600, 7)
	testing.expect_value(t, numbered.items[1].r.w, max(plain.items[1].r.w, measure_text("notes.md", 12.0, .Regular) + 40.0 + ATT_NUM_W))
	testing.expect_value(t, numbered.items[0].r.w, plain.items[0].r.w)
}

// ── Stills ───────────────────────────────────────────────────────────────────

@(private = "file")
NF_W :: f32(1180)
@(private = "file")
NF_H :: f32(760)

@(private = "file")
nf_frames :: proc(mx, my: f32, shot := "") {
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	ev := [1]Event{{kind = .Mouse_Move, x = mx, y = my}}
	for _ in 0 ..< 30 {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(ev[:]), 1, NF_W, NF_H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	dir := os.get_env("DIRI_NUMBERED_PNG", context.temp_allocator)
	if len(dir) == 0 || len(shot) == 0 do return
	_ = os.make_directory_all(dir)
	bg[3] = 1
	path := fmt.tprintf("%s/%s-%s.png", dir, shot, g_app.dark_mode ? "dark" : "light")
	_ = diri_os_headless_render_png(strings.clone_to_cstring(path, context.temp_allocator), qc, NF_W, NF_H, &bg[0])
}

@(test)
test_numbered_files_render :: proc(t: ^testing.T) {
	img := fmt.aprintf("%s/../../docs/images/status-diagnostics.png", #directory)
	img2 := fmt.aprintf("%s/../../docs/images/website-release-downloads.png", #directory)
	defer {delete(img); delete(img2)}
	if !os.exists(img) || !os.exists(img2) do return
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/numbered-files-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		nf_reset()
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	doc := fmt.aprintf("%s/spacing-rules.md", home)
	defer delete(doc)
	_ = os.write_entire_file(doc, "Rows are 8 px apart.\n")

	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-nf"}},"groups":[{{"name":"site","path":"%s"}}],"threads":[{{"id":"t-nf","group_idx":0,"title":"Settings spacing","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, home, diri_now_unix())
	fmt.sbprintf(&b, `{{"from_user":true,"model_id":"claude-opus-5-5","text":"The gaps in [Image 1] should follow [File 2], the way [Image 3] already does.","att_refs":2,"attachments":["%s","%s","%s"],"steps":[]}},`, img, doc, img2)
	strings.write_string(&b, `{"from_user":false,"model_id":"claude-opus-5-5","text":"The rules ask for 8 px between rows. The status panel uses 6 px, so I'll change it there.","steps":[]}]}]}`)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if !testing.expect(t, os.write_entire_file(path, strings.to_string(b)) == nil) do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-nf" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0)) do return

	REST :: [2]f32{NF_W * 0.5, 80}
	nf_reset()
	g_app.beh.focused_id = ID_COMPOSER_INPUT
	nf_type("Now do the same for ")
	_ = composer_add_attachment(&g_app, img)
	nf_type(" using ")
	_ = composer_add_attachment(&g_app, doc)
	nf_type(" and compare it with ")
	_ = composer_add_attachment(&g_app, img2)
	for _ in 0 ..< 2 {
		nf_frames(REST.x, REST.y, "composer")
		testing.expect_value(t, g_cinline.prev_n, 3)
		testing.expect_value(t, g_app.composer_att_hit.count, 3)

		// Pointer on the file's chip, then on its tile: both light up either way.
		key := composer_inline_key_for(doc)
		chip := g_cinline.prev[1].r
		nf_frames(chip.x + chip.w * 0.5, chip.y + chip.h * 0.5, "composer-hover-chip")
		testing.expect_value(t, g_cinline.hover_key, key)
		x := g_app.composer_att_hit.remove_rects[1]
		nf_frames(x.x - 20, x.y + 8, "composer-hover-tile")
		testing.expect_value(t, g_cinline.hover_key, key)

		// The sent message: three tiles, then three chips.
		nf_frames(REST.x, REST.y)
		testing.expect_value(t, g_sinline.prev_n, 6)
		for i in 0 ..< min(6, g_sinline.prev_n) do testing.expect_value(t, g_sinline.prev[i].idx, i % 3 + 1)
		sent := g_sinline.prev[4].r
		nf_frames(sent.x + sent.w * 0.5, sent.y + sent.h * 0.5, "sent-hover")
		testing.expect_value(t, g_sinline.hover_idx, 2)
		toggle_dark_mode(&g_app)
	}
}
