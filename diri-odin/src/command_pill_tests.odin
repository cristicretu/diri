package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A sent message's commands through the real app_frame (headless Metal), on an invented chat and
// a scratch HOME. DIRI_CMD_PNG=<folder> also writes the frames as PNGs.

@(private = "file")
CP_W :: f32(1000)
@(private = "file")
CP_H :: f32(760)

@(private = "file")
g_cp: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	png:   string,
}

@(private = "file")
CP_MSGS := [?]string{
	"/code-review the payments branch",
	"Two things to fix before it merges: the retry charges the card again, and the refund test never runs.",
	"/release 2.4.0\n- **hold** the Windows build\n- notes are in `/tmp/notes.md`",
	"Mac and Linux are out. The Windows build is waiting for you.",
	"@src/export.odin needs a /security-review too",
	"Started. I'll post what it finds here.",
	"The logs are in /tmp and src/main, not /nowhere",
	"Found them.",
	"شغّل /code-review على هذا الفرع",
}

@(private = "file")
cp_state_json :: proc(home: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"claude-opus-5-5","last_active_thread_id":"t-cmd"}},"groups":[{{"name":"shop","path":"%s"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-cmd","group_idx":0,"title":"Payments branch","cwd":"%s","model_id":"claude-opus-5-5","last_provider":"claude","running":false,"updated_at":%d,"messages":[`, home, diri_now_unix())
	for text, i in CP_MSGS {
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"from_user":%v,"model_id":"claude-opus-5-5","text":`, i % 2 == 0)
		json_write_str(&b, text)
		strings.write_string(&b, `,"steps":[]}`)
	}
	strings.write_string(&b, "]}]}")
	return strings.to_string(b)
}

@(private = "file")
cp_frames :: proc(n: int) {
	for _ in 0 ..< n {
		dark: bool
		ime: [4]f32
		diri_os_headless_frame_tick()
		_ = app_frame(nil, 0, CP_W, CP_H, 1.0 / 60, g_cp.quads, g_cp.qcap, &g_cp.qc, &g_cp.bg, &dark, &ime)
	}
}

@(private = "file")
cp_shot :: proc(name: string) {
	if len(g_cp.png) == 0 do return
	bg := g_cp.bg
	bg[3] = 1
	path := fmt.ctprintf("%s/%s.png", g_cp.png, name)
	_ = diri_os_headless_render_png(path, g_cp.qc, CP_W, CP_H, &bg[0])
}

// The recorded (selectable) run that is exactly `text`.
@(private = "file")
cp_run :: proc(text: string) -> (r: Words_Text_Run, ok: bool) {
	for x in g_app.words_wi.runs[:g_app.words_wi.run_count] do if x.text == text do return x, true
	return
}

@(private = "file")
cp_list :: proc(cwd: string, names: []string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"ev":"commands","agent":"claude","cwd":`)
	json_write_str(&b, cwd)
	strings.write_string(&b, `,"items":[`)
	for n, i in names do fmt.sbprintf(&b, `%s{{"name":"%s","desc":""}}`, i > 0 ? "," : "", n)
	strings.write_string(&b, "]}")
	v, _ := json.parse_string(strings.to_string(b), allocator = context.temp_allocator)
	cmd_client_apply(v.(json.Object))
}

@(test)
test_sent_commands_in_chat :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/command-pill-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(home)
	defer { wl_remove_tree(home); delete(home) }
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	png, has_png := os.lookup_env("DIRI_CMD_PNG", context.allocator)
	g_cp.png = has_png ? png : ""
	defer if has_png do delete(png)

	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	dir := fmt.tprintf("%s/.diri-odin", home)
	_ = os.make_directory_all(dir)
	path := fmt.aprintf("%s/state.json", dir)
	defer delete(path)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)cp_state_json(home)) == nil, "fixture written") do return
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state), "fixture loads") do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	for ai in 0 ..< g_app.agent_count do if agent_id(&g_app.agents[ai]) == "t-cmd" do select_agent(&g_app, ai)
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_cp.quads = diri_os_headless_quad_buf(&g_cp.qcap)

	// No list for this chat yet.
	cp_frames(40)
	cp_list(home, {"code-review", "release", "security-review"})
	cp_frames(4)
	cp_shot("dark")

	// The command is still text: one run, selectable and copied as typed.
	for w in ([]string{"/release", "/code-review"}) {
		_, ok := cp_run(w)
		testing.expectf(t, ok, "%s is selectable text", w)
	}
	if r, ok := cp_run("/release"); ok {
		last, _ := cp_run("build")
		g_app.words_sel = Words_Selection{active = true, ax = r.r.x - 2, ay = r.y_doc + 10, fx = last.r.x + last.r.w, fy = last.y_doc + 10}
		cp_frames(2)
		cp_shot("selected")
		got := words_extract_selected_text(&g_app.words_wi, &g_app.words_sel)
		testing.expectf(t, strings.has_prefix(got, "/release 2.4.0\n"), "copies as typed: %q", got)
		g_app.words_sel = {}
	}

	g_app.dark_mode = false
	cp_frames(4)
	cp_shot("light")
	g_app.dark_mode = true
}
