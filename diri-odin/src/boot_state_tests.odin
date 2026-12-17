package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Opening while the daemon is up but hasn't answered: the first frame already has the person's
// settings and sessions, and the daemon's copy then replaces the saved one.
@(test)
test_first_frame_has_saved_settings_before_daemon_answers :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/boot-state-%d", #directory, os.get_pid())
	_ = os.make_directory_all(home)
	defer {wl_remove_tree(home); delete(home)}
	os.set_env("HOME", home)
	path := fmt.aprintf("%s/state.json", home)
	defer delete(path)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":false,"theme_preset":2,"ui_zoom":1.25,"sidebar_side":1,"sidebar_width":300.0,"locale":1,"last_active_thread_id":"s-1"},"groups":[{"name":"parser","path":"/tmp/parser"}],"threads":[`)
	big := strings.repeat("A long reply about the parser. ", 300, context.temp_allocator)
	for i in 0 ..< 250 { // about 2.4 MB, like a real one
		if i > 0 do strings.write_byte(&b, ',')
		fmt.sbprintf(&b, `{{"id":"s-%d","group_idx":0,"title":"Session %d","model_id":"claude-opus-5-5","running":%v,"updated_at":1796218000,"messages":[{{"from_user":false,"text":"%s"}}]}}`, i, i, i == 1, big)
	}
	strings.write_string(&b, "]}")
	_ = os.write_entire_file(path, b.buf[:])

	reset :: proc() {
		store_state_destroy(&g_app.client.state)
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		app_init()
	}
	defer {reset(); diri_os_set_ui_zoom(1.0); themes_apply_prefs(&g_app, &Store_Prefs{})}
	reset()
	t0 := time.tick_now()
	boot_first_state(&g_app, path, true)
	fmt.eprintfln("first state from disk: %.1f ms for %d KB", time.duration_milliseconds(time.tick_since(t0)), len(b.buf) / 1024)
	testing.expect_value(t, g_app.ui_zoom, f32(1.25))
	testing.expect_value(t, g_app.dark_mode, false)
	testing.expect_value(t, g_app.sidebar_side, Sidebar_Side.Right)
	testing.expect_value(t, g_app.sidebar_width, f32(300))
	testing.expect_value(t, int(g_app.locale), 1)
	testing.expect(t, g_app.agent_count > 1, "sessions are listed")
	testing.expect(t, g_app.active_agent >= 0 && agent_id(&g_app.agents[g_app.active_agent]) == "s-1", "the last session is open")
	i := find_agent_idx_by_id(&g_app, "s-1")
	testing.expect(t, i >= 0 && row_working(&g_app.agents[i]), "a running agent still shows as working")

	// The daemon's answer is taken as usual.
	testing.expect(t, daemon_client_apply_line(&g_app.client, `{"ev":"state","state":{"version":1,"prefs":{"onboarding_completed":true},"groups":[{"name":"parser","path":"/tmp/parser"}],"threads":[{"id":"s-1","group_idx":0,"title":"Session 1","model_id":"claude-opus-5-5","running":false,"messages":[]}]}}`))
	testing.expect(t, g_app.client.roster_version != g_app.daemon_sync_ver, "the next frame syncs it")
	sync_app_from_daemon(&g_app)
	i = find_agent_idx_by_id(&g_app, "s-1")
	testing.expect(t, i >= 0 && !row_working(&g_app.agents[i]))
	testing.expect_value(t, g_app.ui_zoom, f32(1.25))
}
