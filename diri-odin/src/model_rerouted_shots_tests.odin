package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// A Codex reply that Codex moved to another model (codex_server.odin cx_on_rerouted) is headed by
// the model that wrote it. DIRI_REROUTE_PNG=<dir> writes the chat as main stores it (the picked
// model on every reply) and as this branch stores it, in dark and light; without it the test
// leaves the app alone.

@(private = "file")
RR_W :: f32(1180)
@(private = "file")
RR_H :: f32(760)

@(private = "file")
rr_frames :: proc(n: int, variant, theme: string) { // literals only: app_frame frees temp memory
	qcap, qc: i32
	quads := diri_os_headless_quad_buf(&qcap)
	bg, ime: [4]f32
	dark: bool
	ev := [1]Event{{kind = .Mouse_Move, x = RR_W * 0.5, y = 8}}
	for _ in 0 ..< n {
		diri_os_headless_frame_tick()
		_ = app_frame(raw_data(ev[:]), 1, RR_W, RR_H, 1.0 / 60, quads, qcap, &qc, &bg, &dark, &ime)
	}
	dir := os.get_env("DIRI_REROUTE_PNG", context.temp_allocator)
	if len(dir) == 0 do return
	_ = os.make_directory_all(dir)
	bg[3] = 1
	_ = diri_os_headless_render_png(strings.clone_to_cstring(fmt.tprintf("%s/%s-%s.png", dir, variant, theme), context.temp_allocator), qc, RR_W, RR_H, &bg[0])
}

@(test)
test_model_rerouted_reply_head :: proc(t: ^testing.T) {
	PICKED :: "gpt-6.2-astra"
	for rerouted in ([2]string{PICKED, "gpt-6.2-sol"}) {
		msgs := [4]Store_Message{{from_user = true, model_id = PICKED, text = "a"}, {model_id = PICKED, text = "b"}, {from_user = true, model_id = PICKED, text = "c"}, {model_id = rerouted, text = "d"}}
		testing.expect_value(t, reply_head_kind(msgs[:], 3, PICKED), rerouted == PICKED ? Reply_Head.First : Reply_Head.Switch)
	}
	if len(os.get_env("DIRI_REROUTE_PNG", context.temp_allocator)) == 0 do return

	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/reroute-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
		diri_os_wake_owner_only(false)
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	app_init()

	turns := [2][2]string{
		{"Why does the login form freeze on Safari?", "The submit handler waits on a promise that never settles in Safari, because the form's `requestSubmit` polyfill swallows the event. Awaiting the fetch directly fixes it."},
		{"Check whether the session cookie can be read by other sites.", "It can be sent with cross-site requests: the cookie is set without `SameSite`, so Safari treats it as `None`. Setting `SameSite=Lax; Secure; HttpOnly` keeps it on this site."},
	}
	for variant in ([2]string{"main", "branch"}) {
		rerouted := variant == "branch" ? "gpt-6.2-sol" : PICKED // main keeps the picked model on the reply
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, `{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":244.0,"alerts_on":false,"sounds_on":false,"default_model":"%s"}},"groups":[{{"name":"web","path":"%s"}}],"threads":[`, PICKED, home)
		fmt.sbprintf(&b, `{{"id":"rr-a","group_idx":0,"title":"Safari login","cwd":"%s","model_id":"%s","last_provider":"codex","running":false,"updated_at":%d,"messages":[`, home, PICKED, diri_now_unix())
		for turn, i in turns {
			if i > 0 do strings.write_byte(&b, ',')
			fmt.sbprintf(&b, `{{"from_user":true,"model_id":"%s","text":`, PICKED)
			json_write_str(&b, turn[0])
			fmt.sbprintf(&b, `,"steps":[]}},{{"from_user":false,"model_id":"%s","text":`, i == 1 ? rerouted : PICKED)
			json_write_str(&b, turn[1])
			strings.write_string(&b, `,"steps":[]}`)
		}
		strings.write_string(&b, "]}]}")
		path := fmt.tprintf("%s/.diri-odin/state.json", home)
		if !testing.expect(t, os.write_entire_file(path, transmute([]u8)strings.to_string(b)) == nil) do return
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
		g_app.client.has_state = true
		sync_app_from_daemon(&g_app)
		g_app.onboarding.active = false
		g_app.ui_view.path = ""
		select_agent(&g_app, find_agent_idx_by_id(&g_app, "rr-a"))

		th := &g_app.client.state.threads[0]
		want := variant == "branch" ? Reply_Head.Switch : Reply_Head.First
		testing.expect_value(t, reply_head_kind(th.messages[:], 3, th.model_id), want)
		testing.expect_value(t, model_spec_by_id(reply_model_id(&th.messages[3], th.model_id)).label, variant == "branch" ? "GPT-6.2-Sol" : "GPT-6.2-Astra")

		for theme in ([2]string{"dark", "light"}) {
			if theme == "light" do toggle_dark_mode(&g_app)
			rr_frames(40, variant, theme)
		}
		toggle_dark_mode(&g_app)
	}
}
