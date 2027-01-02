package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// A Codex chat paused on a 429 whose message names the reset in UTC, through the real detection
// and app_frame: the banner says when it resumes. DIRI_SIDEBAR_PNG=<dir> also writes the frame.

@(test)
test_codex_reset_in_utc_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/codex-reset-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	defer {wl_remove_tree(home); delete(home)}
	png, has_png := os.lookup_env("DIRI_SIDEBAR_PNG", context.allocator)
	g_sc.png = has_png ? png : ""
	defer if has_png do delete(png)
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	defer {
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
	if !sc_reset(t, home) do return
	peer := ac_connect(&g_app.client)
	defer ac_disconnect(&g_app.client, peer)
	defer g_app.active_agent = -1

	// Codex's words after its retries run out, with a reset 3 h 20 min from now, in UTC.
	now := diri_now_unix()
	reset := (now + 3 * 3600 + 20 * 60) / 60 * 60
	y, mo, d := time.date(time.unix(reset, 0))
	h, mi, s := time.clock(time.unix(reset, 0))
	msg := fmt.tprintf("exceeded retry limit, last status: 429 Too Many Requests. Try again at %04d-%02d-%02d %02d:%02d:%02d UTC.", y, int(mo), d, h, mi, s)

	// What the daemon saves when the turn ends (limit_daemon_on_finish).
	hit := limit_text_detect(msg, now)
	testing.expect(t, hit.hit, "a limit")
	testing.expect(t, hit.known && hit.resets_at == reset, "the reset Codex named")
	resume := hit.known ? max(hit.resets_at + LIMIT_RESUME_GRACE, now) : now + LIMIT_UNKNOWN_RETRY

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, `{{"ev":"state","state":{{"groups":[{{"name":"Fennel","path":"%s/fennel"}}],"threads":[`, home)
	fmt.sbprintf(&b, `{{"id":"t-200-1","group_idx":0,"title":"Move the timer into the recipe","cwd":"%s/fennel","model_id":"gpt-5.5-codex","last_provider":"codex","running":false,"updated_at":%d,"limit_at":%d%s,"messages":[`, home, now, resume, hit.known ? `,"limit_known":true` : "")
	fmt.sbprintf(&b, `{{"from_user":true,"text":"Move the timer into the recipe, and keep it running when I leave."}},{{"started_at":%d,"worked_secs":212,"model_id":"gpt-5.5-codex","text":"The timer now starts from the step it belongs to. Next I'm moving its state out of the recipe view."}}]}}`, now - 300)
	strings.write_string(&b, "]}}\n")
	str := strings.to_string(b)
	for len(str) > 0 {
		n := min(len(str), 2048)
		if diri_fd_write_all(peer, raw_data(str), i32(n)) != 0 do break
		str = str[n:]
		if len(str) > 0 do sc_frame()
	}
	sc_settle(8)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "t-200-1"))
	sc_settle(90)
	ti := store_find_thread(&g_app.client.state, "t-200-1")
	if !testing.expect(t, ti >= 0, "the chat arrived") do return
	line := limit_paused_line(.EN, &g_app.client.state.threads[ti].limit, diri_now_unix())
	testing.expectf(t, strings.has_prefix(line, "Usage limit · resumes at "), "banner: %q", line)
	sc_shot("codex-reset-utc")
}
