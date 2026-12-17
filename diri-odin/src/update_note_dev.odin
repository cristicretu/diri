package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "../sysport/posix"
import "core:time"

// "Diri Update Dev" (scripts/update_note_dev_app.sh, -define:UPDATE_NOTE_DEV=true): the app with a
// pretend updater, to try the update note by hand. None of this is in any other build.
//
// It lives in UN_DEV_HOME: its own HOME, state, socket and daemon, made-up projects and sessions,
// and an agent (a shell script) that works for twenty minutes. main() moves there before anything
// reads a path, whatever started it, and refuses a path in the person's real ~/.diri-odin.

UN_DEV_HOME :: "/private/tmp/diri-update-dev"

when UPDATE_NOTE_DEV {
	foreign import update_dev_lib "../build/updatedev/update_note_dev.a"
	@(default_calling_convention = "c")
	foreign update_dev_lib {
		diri_update_dev_take_replay :: proc() -> bool ---
		diri_update_dev_relaunch    :: proc() ---
	}

	@(private = "file")
	Un_Dev :: struct {
		version: [64]u8,
		len:     int,
		serial:  int,
		prompted: bool,
	}
	@(private = "file")
	un_dev: Un_Dev

	un_dev_enter :: proc() {
		home := string(UN_DEV_HOME)
		if h := os.get_env("DIRI_UPDATE_DEV_HOME", context.temp_allocator); strings.has_prefix(h, "/private/tmp/") && !strings.contains(h, "..") do home = strings.clone(h) // tests
		env, _ := os.environ(context.temp_allocator)
		for kv in env {
			k := kv[:max(0, strings.index_byte(kv, '='))]
			if k == "DIRI_OFFSCREEN" || k == "DIRI_UPDATE_DEV_HOME" do continue
			for p in ([]string{"DIRI", "CLAUDE", "ANTHROPIC", "CODEX", "OPENAI", "GEMINI", "XDG_"}) {
				if strings.has_prefix(k, p) {
					os.unset_env(k)
					break
				}
			}
		}
		os.set_env("HOME", home)
		os.set_env("CFFIXED_USER_HOME", home)
		os.set_env("SHELL", "/bin/sh")
		os.set_env("PATH", fmt.tprintf("%s/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin", home))
		os.set_env("DIRI_DAEMON_NO_LAUNCHD", "1")
		os.set_env("DIRI_TELEMETRY", "0")
		chome := strings.clone_to_cstring(home, context.temp_allocator)
		diri_posix_mkdir_0700(chome)
		st: posix.stat_t
		if posix.lstat(chome, &st) != .OK || !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.getuid() {
			fmt.eprintfln("diri update dev: %s is not ours", home)
			os.exit(2)
		}
		bad := dlife_is_owner_path(diri_data_dir(context.temp_allocator))
		for a in os.args[1:] do bad ||= dlife_is_owner_path(a) || strings.contains(a, "/.diri-odin") && !strings.has_prefix(a, home)
		if bad {
			fmt.eprintln("diri update dev: refusing a path outside its own folder")
			os.exit(2)
		}
		if len(os.args) == 1 || os.args[1] == "--render-update-note" do un_dev_seed(home)
	}

	un_dev_build_id :: proc(buf: []u8) -> string {
		return fmt.bprintf(buf, "dev-%d", posix.getpid()) // every reopen is another build
	}

	// A pretend update two seconds in; the menu item stages a newer one.
	un_dev_staged :: proc(buf: []u8) -> string {
		if g_un_rendering do return string(buf[:copy(buf, g_un_render_ver)]) // update_note_render.odin
		d := &un_dev
		app := &g_app
		if !d.prompted && daemon_client_connected(&app.client) && app.client.has_state {
			d.prompted = true
			busy := false
			for &th in app.client.state.threads do busy ||= th.running
			if !busy do _ = daemon_client_send_prompt(&app.client, "t-dev-0", 0, UN_DEV_MODEL, "Move the retry into the client and cover a dropped connection", fmt.tprintf("%s/code/website", os.get_env("HOME", context.temp_allocator)))
		}
		replay := diri_update_dev_take_replay()
		came_back := g_un.back_due || g_un.phase == .Back
		first := d.serial == 0 && !came_back && !g_un_dev_came_back
		if came_back do g_un_dev_came_back = true
		if first && app.elapsed_sec < 2 do diri_os_request_render_after(f64(2 - app.elapsed_sec) * 1000 + 4)
		if replay || (first && app.elapsed_sec >= 2) {
			d.serial += 1
			d.len = len(fmt.bprintf(d.version[:], "dev-%d-%d", posix.getpid(), d.serial))
		}
		// Offscreen, for scripts/update_note_dev_test.sh: a file in its home stands in for the click.
		if d.len > 0 && g_un.phase == .Small && os.get_env("DIRI_OFFSCREEN", context.temp_allocator) == "1" {
			click := fmt.tprintf("%s/click-restart", os.get_env("HOME", context.temp_allocator))
			if os.exists(click) {
				os.remove(click)
				update_note_restart()
			}
		}
		return string(buf[:copy(buf, d.version[:d.len])])
	}

	un_dev_install :: proc() {diri_update_dev_relaunch()}
}

@(private = "file")
g_un_dev_came_back: bool

UN_DEV_MODEL :: "claude-opus-5-5"

UN_DEV_CLAUDE :: `#!/bin/sh
# Stand-in for the Claude CLI: no model, no network. Works for twenty minutes.
case " $* " in
*" text "*) echo "Move the retry into the client"; exit 0 ;;
*" --include-partial-messages "*) ;;
*" --no-session-persistence "*) exit 0 ;; # the app asking which models there are
*) echo "0.0.0 (stand-in)"; exit 0 ;;
esac
printf '%s\n' '{"type":"system","subtype":"init","session_id":"update-dev"}'
printf '%s\n' '{"type":"stream_event","event":{"type":"message_start"}}'
printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"The retry lives in three callers. I will move it into the client, then cover a dropped connection.\n\n"}}}'
i=0
for f in src/client.ts src/retry.ts src/queue.ts src/client.test.ts src/upload.ts src/session.ts; do
  i=$((i + 1))
  printf '%s\n' "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t$i\",\"name\":\"Read\",\"input\":{\"file_path\":\"$PWD/$f\"}}]},\"session_id\":\"update-dev\"}"
  sleep 2
done
while [ $i -lt 300 ]; do
  i=$((i + 1))
  printf '%s\n' "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"t$i\",\"name\":\"Bash\",\"input\":{\"command\":\"pnpm test client --run $i\"}}]},\"session_id\":\"update-dev\"}"
  sleep 4
done
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"Done.","session_id":"update-dev"}'
`

// Made-up projects, sessions, a little usage for today, and the stand-in agent.
un_dev_seed :: proc(home: string) {
	put :: proc(path, body: string) {
		wl_mkdir_all(path[:strings.last_index_byte(path, '/')])
		_ = os.write_entire_file(path, transmute([]u8)body)
	}
	bin := fmt.tprintf("%s/.local/bin/claude", home)
	put(bin, UN_DEV_CLAUDE)
	_ = posix.chmod(strings.clone_to_cstring(bin, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	projects := [3]string{"website", "api", "mobile"}
	for p in projects do put(fmt.tprintf("%s/code/%s/README.md", home, p), "A made-up project.\n")

	dt, _ := time.time_to_datetime(time.now())
	put(
		fmt.tprintf("%s/.claude/projects/-code-website/today.jsonl", home),
		fmt.tprintf(`{{"type":"assistant","timestamp":"%04d-%02d-%02dT%02d:%02d:%02d.000Z","sessionId":"u1","requestId":"r1","message":{{"id":"m1","role":"assistant","model":"claude-opus-5-5","usage":{{"input_tokens":21000,"output_tokens":184000,"cache_creation_input_tokens":310000,"cache_read_input_tokens":7900000}}}}}}` + "\n",
			dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second),
	)

	state := fmt.tprintf("%s/.diri-odin/state.json", home)
	if os.exists(state) do return // keep what the person changed (sidebar side, theme)
	now := diri_now_unix()
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"version":1,"prefs":{"onboarding_completed":true,"dark_mode":true,"theme_preset":0,"tint_surfaces":true,"full_width":false,"ui_zoom":1.0,"sidebar_side":0,"sidebar_width":244.0,"size_tier":0,"locale":0,"alerts_on":false,"sounds_on":false,"auto_speak":false,"followup_mode":0,"default_model":"claude-opus-5-5","last_active_thread_id":"t-dev-0"},"groups":[`)
	for p, i in projects do fmt.sbprintf(&sb, `%s{{"name":"%s","path":"%s/code/%s"}}`, i > 0 ? "," : "", p, home, p)
	strings.write_string(&sb, `],"threads":[`)
	titles := [?]struct {
		g:    int,
		ago:  i64,
		t, a: string,
	} {
		{0, 60, "Move the retry into the client", "The retry sits in three callers today: upload, session refresh and the queue. Each has its own backoff."},
		{0, 1500, "Pricing page copy", "Cut the page to three plans and one table."},
		{0, 9000, "Fix the login redirect", "The redirect dropped the query string. It keeps it now."},
		{0, 90000, "Image sizes on the blog", "Every post serves two sizes."},
		{1, 420, "Rate limits for the public API", "Limits are per key, 60 a minute."},
		{1, 5400, "Why is the health check slow?", "It waits for a cold connection. A pooled one takes 4 ms."},
		{1, 12000, "Webhook retries", "Failed deliveries retry for a day."},
		{1, 200000, "Split the jobs table", "The migration runs in batches of 5,000 rows."},
		{2, 3000, "Offline drafts", "Drafts are saved on the phone and sent later."},
		{2, 40000, "Share sheet crash", "The crash came from a nil preview image."},
		{2, 170000, "Haptics on swipe", "One tap at the threshold."},
		{2, 400000, "Dark mode icons", "All 24 icons follow the theme."},
	}
	for s, i in titles {
		if i > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"id":"t-dev-%d","group_idx":%d,"title":"%s","cwd":"%s/code/%s","model_id":"claude-opus-5-5","last_provider":"claude","claude_sid":"","codex_sid":"","gemini_sid":"","running":false,"pinned":false,"archived":false,"last_error":"","updated_at":%d,"ctx_used":0,"ctx_window":0,"ctx_model":"","messages":[{{"from_user":true,"model_id":"claude-opus-5-5","text":"%s","steps":[]}},{{"from_user":false,"model_id":"claude-opus-5-5","text":"%s","steps":["Read README.md"]}}]}}`,
			i, s.g, s.t, home, projects[s.g], now - s.ago, s.t, s.a)
	}
	strings.write_string(&sb, `]}`)
	put(state, strings.to_string(sb))
}
