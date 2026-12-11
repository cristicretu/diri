package diri

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "../sysport/posix"

// The wave on its own, away from the person's Diri: made-up projects and chats for the headless
// renderer (wave_render.odin) and for "Diri Wave Dev.app" (scripts/wave_dev_app.sh).

// Only that script's build sets this. It opens on the welcome's last chapter, ⌘⇧A goes back there,
// and it runs on the home next to its own bundle whatever it is started with.
WAVE_DEV :: #config(DIRI_WAVE_DEV, false)

WAVE_DEV_MARK :: "/build/wavedev/"

// First thing in main. False: not where the script put it, so it must not run at all.
wave_dev_enter :: proc() -> bool {
	buf: [4096]u8
	n := diri_exe_path(raw_data(buf[:]), i32(len(buf)))
	exe := string(buf[:max(n, 0)])
	i := strings.index(exe, WAVE_DEV_MARK)
	if i < 0 do return false
	home := fmt.tprintf("%s%shome", exe[:i], WAVE_DEV_MARK)
	if pw := posix.getpwuid(posix.getuid()); pw == nil || home == strings.trim_right(string(pw.pw_dir), "/") do return false
	tmp := fmt.tprintf("%s/tmp", home)
	wl_mkdir_all(tmp)
	for kv in ([][2]string{
		{"HOME", home},
		{"CFFIXED_USER_HOME", home},
		{"TMPDIR", tmp},
		{"DIRI_DAEMON_NO_LAUNCHD", "1"},
		{"DIRI_TELEMETRY", "0"},
		{"DO_NOT_TRACK", "1"},
	}) {
		_ = os.set_env(kv[0], kv[1])
	}
	for k in ([]string{"DIRIJOR_APP_SUPPORT", "DIRI_SOCKET", "DIRIJOR_SOCKET", "DIRI_SESSION_ID", "DIRIJOR_SESSION_ID", "CODEX_HOME", "CLAUDE_CONFIG_DIR", "XDG_CONFIG_HOME", "DIRI_CUA_DRIVER", "DIRI_UPDATE_FEED_URL"}) {
		_ = os.unset_env(k)
	}
	wave_fixture(home)
	return true
}

// The welcome at its last chapter, Done ready.
wave_dev_last_chapter :: proc(app: ^App_State) {
	wave_finish()
	if !app.onboarding.active do welcome_open(app, true)
	wl.intro_on = false
	wl_set_section(.More)
	wl.ch_t, wl.fade_t = 10, 10
	diri_os_request_render()
}

// DIRI_WAVE_AUTOPLAY=<n>: presses Done by itself n times, writes what each run cost to
// home/wave.log and quits. For checking the real window (display link, drawables) off screen.
@(private = "file")
Wave_Auto :: struct {
	left:    int,
	started: bool,
	wait:    f32,
	run:     bool,
	frames, late: int,
	gpu_sum, gpu_max, cpu_max, interval_max, mb0, mb_max: f32,
	sb:      strings.Builder,
}

@(private = "file")
g_auto: Wave_Auto

wave_dev_auto :: proc(dt: f32) {
	a := &g_auto
	if !a.started {
		a.started = true
		v, _ := os.lookup_env("DIRI_WAVE_AUTOPLAY", context.temp_allocator)
		a.left, _ = strconv.parse_int(v)
	}
	if a.left <= 0 do return
	diri_os_request_render_after(8)
	st: Frame_Stats
	diri_os_last_frame_stats(&st)
	if a.run && wave_playing() {
		a.frames += 1
		if a.frames > 3 {
			a.gpu_sum += st.gpu_ms
			a.gpu_max = max(a.gpu_max, st.gpu_ms)
			a.cpu_max = max(a.cpu_max, st.cpu_ms - st.drawable_wait_ms)
			a.interval_max = max(a.interval_max, st.interval_ms)
			if st.interval_ms > st.budget_ms * 1.5 do a.late += 1
		}
		a.mb_max = max(a.mb_max, diri_os_footprint_mb())
		return
	}
	a.wait += dt
	if a.run { // it ended: a second of rest, then the numbers
		if a.wait < 1.5 do return
		fmt.sbprintf(&a.sb, "display %d Hz, %d frames, %d late, longest gap %.1f ms, CPU max %.2f ms, GPU mean %.2f max %.2f ms, memory %.0f / %.0f / %.0f MB\n", st.display_hz, a.frames, a.late, a.interval_max, a.cpu_max, a.gpu_sum / f32(max(a.frames - 3, 1)), a.gpu_max, a.mb0, a.mb_max, diri_os_footprint_mb())
		_ = os.write_entire_file(fmt.tprintf("%s/wave.log", os.get_env("HOME", context.temp_allocator)), a.sb.buf[:])
		a.left -= 1
		a.run, a.wait = false, 0
		if a.left == 0 do os.exit(0)
		wave_dev_last_chapter(&g_app)
		return
	}
	if a.wait < 2.5 do return
	a.run, a.wait, a.frames, a.late = true, 0, 0, 0
	a.gpu_sum, a.gpu_max, a.cpu_max, a.interval_max, a.mb_max = 0, 0, 0, 0, 0
	a.mb0 = diri_os_footprint_mb()
	wl_activate(WL_ID_CONTINUE)
}

// app_frame, before any event is handled.
wave_dev_keys :: proc(events: []Event) {
	for &ev in events {
		if ev.kind == .Key_Down && ev.key == .A && ev.mods & (MOD_CMD | MOD_SHIFT) == MOD_CMD | MOD_SHIFT {
			ev.kind = .None
			wave_dev_last_chapter(&g_app)
		}
	}
}

// A home with three projects, and chats that look like someone's week. Written once.
wave_fixture :: proc(home: string) {
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(path) do return
	wl_mkdir_all(fmt.tprintf("%s/.diri-odin", home))
	posix.chmod(strings.clone_to_cstring(fmt.tprintf("%s/.diri-odin", home), context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	st: Store_State
	store_state_init(&st)
	defer store_state_destroy(&st)
	st.prefs.onboarding_completed = true
	now := now_unix_ms() / 1000
	names := [3]string{"diri", "website", "api"}
	for name in names {
		dir := fmt.tprintf("%s/code/%s", home, name)
		wl_mkdir_all(fmt.tprintf("%s/.git", dir))
		_ = os.write_entire_file(fmt.tprintf("%s/README.md", dir), transmute([]u8)string("Made-up project for trying the wave.\n"))
		append(&st.groups, Store_Group{name = strings.clone(name), path = strings.clone(dir)})
	}
	Chat :: struct {
		group:    int,
		title:    string,
		ask, say: string,
		ago:      i64,
	}
	chats := []Chat{
		{0, "Fix the login redirect", "Signing in sends people back to the start page. Find out why.", "The return address was dropped when the session cookie expired. It is kept in the sign-in link now, with a test for an expired session.", 420},
		{0, "Update the API docs", "The docs still show the old pagination.", "All nine pages now show cursor pagination, and the examples run.", 3600},
		{1, "Tighten the pricing page copy", "Shorter, please. Keep the numbers.", "Cut from 310 words to 140. The plan names and prices are unchanged.", 7200},
		{1, "Compress the hero images", "They are 4 MB on a phone.", "Now 380 KB as AVIF, with a JPEG for older browsers.", 86400},
		{2, "Add rate limiting to the public API", "100 requests a minute per key.", "Done, with the limit in the response headers.", 90000},
		{2, "Why is the health check slow?", "It takes two seconds.", "It opened a new database connection every time. It uses the pool now and answers in 12 ms.", 172800},
	}
	for c, i in chats {
		at := now - c.ago
		t := Store_Thread{
			id         = fmt.aprintf("t-wave-%d", i + 1),
			kind       = strings.clone("chat"),
			group_idx  = c.group,
			title      = strings.clone(c.title),
			cwd        = fmt.aprintf("%s/code/%s", home, names[c.group]),
			updated_at = at,
			live_from  = -1,
		}
		append(&t.messages, Store_Message{from_user = true, text = strings.clone(c.ask), started_at = at - 60})
		append(&t.messages, Store_Message{text = strings.clone(c.say), started_at = at - 50, worked_secs = 42})
		append(&st.threads, t)
	}
	_ = store_state_save_atomic(path, &st)
}
