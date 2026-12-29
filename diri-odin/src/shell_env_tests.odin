package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
se_write_exec :: proc(path, body: string) {
	_ = os.write_entire_file(path, body)
	when ODIN_OS != .Windows {
		_ = os.chmod(path, os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User})
	}
}

@(test)
test_shell_env_parse_path_and_bare_system :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	noisy := "Welcome to zsh!\n" +
		SHELL_ENV_BEGIN + "\nPATH=/stale/bin\n" +
		"motd banner line\n" +
		SHELL_ENV_BEGIN + "\r\n" +
		"HOME=/Users/dev\r\n" +
		"PATH=/Users/dev/.npm-global/bin:/opt/homebrew/bin:/usr/bin\r\n" +
		"SHELL=/bin/zsh\r\n" +
		SHELL_ENV_END + "\r\n" +
		"trailing noise\n"
	got, ok := shell_env_parse_path(noisy)
	testing.expect(t, ok)
	testing.expect_value(t, got, "/Users/dev/.npm-global/bin:/opt/homebrew/bin:/usr/bin")

	_, no_end := shell_env_parse_path(SHELL_ENV_BEGIN + "\nPATH=/a/b\n")
	testing.expect(t, !no_end)
	_, empty_path := shell_env_parse_path(SHELL_ENV_BEGIN + "\nPATH=\n" + SHELL_ENV_END + "\n")
	testing.expect(t, !empty_path)

	testing.expect(t, shell_env_is_bare_system_path(""))
	testing.expect(t, shell_env_is_bare_system_path("/usr/bin:/bin:/usr/sbin:/sbin"))
	testing.expect(t, shell_env_is_bare_system_path("/usr/local/bin:/System/Cryptexes/App/usr/bin:/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/bin:/usr/bin:/bin"))
	testing.expect(t, !shell_env_is_bare_system_path("/opt/homebrew/bin:/usr/bin:/bin"))
	testing.expect(t, !shell_env_is_bare_system_path("/Users/dev/.nvm/versions/node/v22.14.0/bin:/usr/bin"))
}

@(test)
test_shell_env_parse_npmrc_prefix :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rc := "# prefix=/ignored/comment\n; prefix=/also/ignored\nregistry=https://registry.npmjs.org/\nprefix = \"~/.custom-npm\"\n"
	testing.expect_value(t, shell_env_parse_npmrc_prefix(rc, "/Users/alice", false), "/Users/alice/.custom-npm/bin")
	testing.expect_value(t, shell_env_parse_npmrc_prefix("prefix=${HOME}/npm-packages\n", "/Users/alice", false), "/Users/alice/npm-packages/bin")
	testing.expect_value(t, shell_env_parse_npmrc_prefix("prefix=/opt/npm/bin\n", "/Users/alice", false), "/opt/npm/bin")
	testing.expect_value(t, shell_env_parse_npmrc_prefix("prefix=C:\\Users\\alice\\npm-global\n", "C:\\Users\\alice", true), "C:/Users/alice/npm-global")
	testing.expect_value(t, shell_env_parse_npmrc_prefix("registry=https://registry.npmjs.org/\n", "/Users/alice", false), "")
}

@(test)
test_shell_env_nvm_version_sort :: proc(t: ^testing.T) {
	vers := [?]string{"v9.11.2", "v20.9.0", "v22.14.0", "v18.20.4", "v20.18.1"}
	slice.sort_by(vers[:], cli_nvm_version_gt)
	testing.expect_value(t, vers[0], "v22.14.0")
	testing.expect_value(t, vers[1], "v20.18.1")
	testing.expect_value(t, vers[2], "v20.9.0")
	testing.expect_value(t, vers[3], "v18.20.4")
	testing.expect_value(t, vers[4], "v9.11.2")
}

when ODIN_OS != .Windows {
	@(test)
	test_shell_env_capture_from_fake_shell :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		tmp := fmt.tprintf("%s/../build/test-homes/shell-env-%d-%d", #directory, os.get_pid(), time.to_unix_nanoseconds(time.now()))
		_ = os.make_directory_all(tmp)
		defer wl_remove_tree(tmp)

		// Fake interactive-login shell with noisy startup output + custom npm PATH.
		ok_sh := fmt.tprintf("%s/fake-zsh", tmp)
		se_write_exec(ok_sh, `#!/bin/sh
if [ "$TERM" != "dumb" ] || [ "$DIRI_RESOLVING_ENVIRONMENT" != "1" ]; then
  echo "missing probe env" >&2
  exit 1
fi
echo "noisy oh-my-zsh startup banner"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-c" ]; then
    shift
    PATH="/custom/npm-prefix/bin:/opt/homebrew/bin:/usr/bin" exec /bin/sh -c "$1"
  fi
  shift
done
exit 1
`)
		got, ok := shell_env_capture_from_shell(ok_sh, 3 * time.Second)
		testing.expect(t, ok, "captures PATH from fake interactive login shell")
		testing.expect_value(t, got, "/custom/npm-prefix/bin:/opt/homebrew/bin:/usr/bin")

		// Fake shell where `-i` fails but fallback `-l -c` succeeds.
		fb_sh := fmt.tprintf("%s/fallback-zsh", tmp)
		se_write_exec(fb_sh, `#!/bin/sh
for a in "$@"; do
  if [ "$a" = "-i" ]; then exit 1; fi
done
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-c" ]; then
    shift
    PATH="/fallback/login/bin:/usr/bin" exec /bin/sh -c "$1"
  fi
  shift
done
exit 1
`)
		got2, ok2 := shell_env_capture_from_shell(fb_sh, 3 * time.Second)
		testing.expect(t, ok2, "falls back from -l -i -c to -l -c")
		testing.expect_value(t, got2, "/fallback/login/bin:/usr/bin")

		// Fake hanging shell: must time out and return false quickly without hanging.
		hang_sh := fmt.tprintf("%s/hang-zsh", tmp)
		se_write_exec(hang_sh, "#!/bin/sh\nsleep 10\n")
		t0 := time.now()
		_, ok3 := shell_env_capture_from_shell(hang_sh, 250 * time.Millisecond)
		testing.expect(t, !ok3, "hanging shell times out cleanly")
		testing.expect(t, time.since(t0) < 3 * time.Second, "timeout did not wait for sleep 10")
	}

	@(test)
	test_cli_find_bin_precedence_and_npm_locations :: proc(t: ^testing.T) {
		defer free_all(context.temp_allocator)
		home := fmt.tprintf("%s/../build/test-homes/cli-find-%d-%d", #directory, os.get_pid(), time.to_unix_nanoseconds(time.now()))
		_ = os.make_directory_all(home)
		defer wl_remove_tree(home)

		prev_home, prev_own, prev_use, prev_sh, prev_nosys := g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir
		defer {
			g_shell_env_test_home = prev_home
			g_shell_env_test_own_path = prev_own
			g_shell_env_test_use_own = prev_use
			g_shell_env_test_path = prev_sh
			g_shell_env_test_no_sysdir = prev_nosys
		}
		g_shell_env_test_home = home
		g_shell_env_test_use_own = true
		g_shell_env_test_no_sysdir = true

		// 1. Bare Finder PATH lets login-shell PATH beat fallback dirs.
		shell_dir := fmt.tprintf("%s/from-shell/bin", home)
		fb_dir := fmt.tprintf("%s/.npm-global/bin", home)
		_ = os.make_directory_all(shell_dir)
		_ = os.make_directory_all(fb_dir)
		se_write_exec(fmt.tprintf("%s/mytool", shell_dir), "#!/bin/sh\n")
		se_write_exec(fmt.tprintf("%s/mytool", fb_dir), "#!/bin/sh\n")
		g_shell_env_test_own_path = "/usr/bin:/bin:/usr/sbin:/sbin"
		g_shell_env_test_path = shell_dir
		testing.expect_value(t, cli_find_bin("mytool"), fmt.tprintf("%s/mytool", shell_dir))

		// 2. Deliberate terminal/venv PATH beats login-shell PATH.
		venv_dir := fmt.tprintf("%s/venv/bin", home)
		_ = os.make_directory_all(venv_dir)
		se_write_exec(fmt.tprintf("%s/mytool", venv_dir), "#!/bin/sh\n")
		g_shell_env_test_own_path = fmt.tprintf("%s:/usr/bin:/bin", venv_dir)
		testing.expect_value(t, cli_find_bin("mytool"), fmt.tprintf("%s/mytool", venv_dir))

		// 3. Empty login-shell PATH + bare system PATH still finds custom ~/.npmrc prefix.
		g_shell_env_test_own_path = "/usr/bin:/bin"
		g_shell_env_test_path = ""
		npm_custom := fmt.tprintf("%s/weird-npm-prefix/bin", home)
		_ = os.make_directory_all(npm_custom)
		_ = os.write_entire_file(fmt.tprintf("%s/.npmrc", home), "prefix=~/weird-npm-prefix\n")
		se_write_exec(fmt.tprintf("%s/npm-only-cli", npm_custom), "#!/bin/sh\n")
		testing.expect_value(t, cli_find_bin("npm-only-cli"), fmt.tprintf("%s/npm-only-cli", npm_custom))

		// 4. nvm sorts by semver so v22.14.0 beats v9.11.2.
		nvm9 := fmt.tprintf("%s/.nvm/versions/node/v9.11.2/bin", home)
		nvm22 := fmt.tprintf("%s/.nvm/versions/node/v22.14.0/bin", home)
		_ = os.make_directory_all(nvm9)
		_ = os.make_directory_all(nvm22)
		se_write_exec(fmt.tprintf("%s/nvm-cli", nvm9), "#!/bin/sh\n")
		se_write_exec(fmt.tprintf("%s/nvm-cli", nvm22), "#!/bin/sh\n")
		testing.expect_value(t, cli_find_bin("nvm-cli"), fmt.tprintf("%s/nvm-cli", nvm22))

		// 5. The Antigravity editor's own `agy` is passed over for the real one, and alone it is nothing.
		editor := fmt.tprintf("%s/Antigravity.app/Contents/Resources/app/bin", home)
		editor_path := fmt.tprintf("%s/.antigravity/antigravity/bin", home)
		_ = os.make_directory_all(editor)
		_ = os.make_directory_all(editor_path)
		se_write_exec(fmt.tprintf("%s/antigravity", editor), "#!/usr/bin/env bash\nELECTRON_RUN_AS_NODE=1 \"$ELECTRON\" \"$CLI\" \"$@\"\n")
		testing.expect(t, os.symlink(fmt.tprintf("%s/antigravity", editor), fmt.tprintf("%s/agy", editor_path)) == nil, "linked the editor's agy")
		g_shell_env_test_path = editor_path
		testing.expect_value(t, cli_find_bin("agy"), "")
		testing.expect_value(t, bin_in_dir(editor_path, "agy"), "")
		cli_dir := fmt.tprintf("%s/.local/bin", home)
		_ = os.make_directory_all(cli_dir)
		se_write_exec(fmt.tprintf("%s/agy", cli_dir), "#!/bin/sh\n")
		testing.expect_value(t, cli_find_bin("agy"), fmt.tprintf("%s/agy", cli_dir))
		testing.expect_value(t, bin_in_dir(cli_dir, "agy"), fmt.tprintf("%s/agy", cli_dir))
		g_shell_env_test_path = ""

		// 6. Non-executable file is skipped.
		_ = os.write_entire_file(fmt.tprintf("%s/not-exec", npm_custom), "plain text")
		testing.expect_value(t, cli_find_bin("not-exec"), "")
	}

	// End-to-end repro of the reported bug: `claude` is installed in a custom npm prefix (declared
	// in ~/.npmrc) as a `#!/usr/bin/env node` script alongside its `node` runtime, while Diri has
	// a bare Finder PATH (`/usr/bin:/bin`). Both `models_probe_claude` and `cli_resolve_local_argv`
	// must find `claude`, compose PATH so `node` resolves, and return Claude's models.
	@(test)
	test_models_probe_claude_npm_shebang_node_and_local_argv :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		home := fmt.tprintf("%s/../build/test-homes/claude-npm-probe-%d-%d", #directory, os.get_pid(), time.to_unix_nanoseconds(time.now()))
		_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
		npm_bin := fmt.tprintf("%s/my-npm-global/bin", home)
		_ = os.make_directory_all(npm_bin)
		defer wl_remove_tree(home)

		_ = os.write_entire_file(fmt.tprintf("%s/.npmrc", home), "prefix=~/my-npm-global\n")

		// Fake `node` beside `claude` (not on /usr/bin:/bin). Reads the script path $1 and echoes
		// a real Claude initialize control_response after reading the initialize request on stdin.
		fake_node := fmt.tprintf("%s/node", npm_bin)
		se_write_exec(fake_node, fmt.tprintf("#!/bin/sh\nread -r _req\ncat <<'EOF'\n%sEOF\n", MODEL_FIXTURE_CLAUDE_INIT))

		// Fake npm-installed `claude` script using `#!/usr/bin/env node` — would fail under Finder's
		// minimal PATH unless `models_probe_claude` passes `cli_probe_env(dirname(bin))`.
		fake_claude := fmt.tprintf("%s/claude", npm_bin)
		se_write_exec(fake_claude, "#!/usr/bin/env node\n// fake claude cli\n")

		prev_home, prev_own, prev_use, prev_sh, prev_nosys := g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir
		defer {
			g_shell_env_test_home = prev_home
			g_shell_env_test_own_path = prev_own
			g_shell_env_test_use_own = prev_use
			g_shell_env_test_path = prev_sh
			g_shell_env_test_no_sysdir = prev_nosys
		}
		g_shell_env_test_home = home
		g_shell_env_test_use_own = true
		g_shell_env_test_own_path = "/usr/bin:/bin"
		g_shell_env_test_path = ""
		g_shell_env_test_no_sysdir = true

		// 1. Live `models_probe_claude` finds npm-installed `claude` and runs it via sibling `node`.
		entries := make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		st := models_probe_claude(&entries)
		testing.expect_value(t, st, Model_Provider_Status.Ok)
		opus, has_opus := entry_find(entries[:], "claude-opus-5-5")
		testing.expect(t, has_opus && opus.listed && opus.label == "Claude Opus 5.5", "Claude models probed via npm shebang")

		// 2. Local daemon argv resolution wraps bare `claude` with `/usr/bin/env PATH=<npm_bin>:... <abs_claude>`.
		argv := make([dynamic]cstring, 0, 8, context.temp_allocator)
		append(&argv, cstring("claude"), cstring("-p"), cstring("hello"), nil)
		testing.expect(t, cli_resolve_local_argv(&argv, "claude", context.temp_allocator))
		testing.expect_value(t, string(argv[0]), "/usr/bin/env")
		testing.expect(t, strings.has_prefix(string(argv[1]), fmt.tprintf("PATH=%s:", npm_bin)), "npm bin dir first on child PATH")
		testing.expect_value(t, string(argv[2]), fake_claude)
		testing.expect_value(t, string(argv[3]), "-p")

		// 3. Preserves existing `/usr/bin/env` wrapper (e.g. from accounts_apply_argv).
		argv2 := make([dynamic]cstring, 0, 8, context.temp_allocator)
		append(&argv2, cstring("/usr/bin/env"), cstring("CLAUDE_SECURESTORAGE_CONFIG_DIR=/tmp/acct"), cstring("claude"), cstring("-p"), nil)
		testing.expect(t, cli_resolve_local_argv(&argv2, "claude", context.temp_allocator))
		testing.expect_value(t, string(argv2[0]), "/usr/bin/env")
		testing.expect(t, strings.has_prefix(string(argv2[1]), fmt.tprintf("PATH=%s:", npm_bin)))
		testing.expect_value(t, string(argv2[2]), "CLAUDE_SECURESTORAGE_CONFIG_DIR=/tmp/acct")
		testing.expect_value(t, string(argv2[3]), fake_claude)
	}
}

// Headless Metal visual test for PR before/after screenshots.
// Runs the real app_frame composer model picker:
//   01-before-unavailable-dark: Claude missed under bare Finder PATH ("claude not installed")
//   02-after-discovered-dark:   real `models_probe_claude` finds `#!/usr/bin/env node` claude in custom ~/.npmrc prefix
//   03-after-discovered-light:  same discovered state in light mode
// Set DIRI_NPM_CLAUDE_PNG=<dir> to write PNGs.
when ODIN_OS == .Darwin {
	@(test)
	test_claude_npm_discovery_visual_frames :: proc(t: ^testing.T) {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		context.allocator = runtime.default_allocator()

		saved_home := test_home_save()
		defer test_home_restore(saved_home)
		saved_bank := models_bank_published()
		defer models_bank_publish(saved_bank)

		home := fmt.aprintf("%s/../build/test-homes/claude-npm-vis-%d", #directory, os.get_pid())
		wl_remove_tree(home)
		_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
		npm_bin := fmt.tprintf("%s/custom-npm-prefix/bin", home)
		_ = os.make_directory_all(npm_bin)
		defer {wl_remove_tree(home); delete(home)}

		_ = os.write_entire_file(fmt.tprintf("%s/.npmrc", home), "prefix=~/custom-npm-prefix\n")
		se_write_exec(fmt.tprintf("%s/node", npm_bin), fmt.tprintf("#!/bin/sh\nread -r _req\ncat <<'EOF'\n%sEOF\n", MODEL_FIXTURE_CLAUDE_INIT))
		se_write_exec(fmt.tprintf("%s/claude", npm_bin), "#!/usr/bin/env node\n// npm global claude\n")

		png, has_png := os.lookup_env("DIRI_NPM_CLAUDE_PNG", context.allocator)
		g_sc.png = has_png ? png : ""
		defer {
			g_sc.png = ""
			if has_png do delete(png)
		}

		os.set_env("HOME", home)
		diri_os_wake_owner_only(true)
		acp_test_pin_none()
		defer {
			acp_test_unlock_dirs()
			diri_os_wake_owner_only(false)
			store_state_destroy(&g_app.client.state)
			g_app.client.state = {}
			g_app.client.has_state = false
			for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
			delete(g_app.ui_view.entries)
			g_app.ui_view = {}
		}

		prev_home, prev_own, prev_use, prev_sh, prev_nosys := g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir
		defer {
			g_shell_env_test_home = prev_home
			g_shell_env_test_own_path = prev_own
			g_shell_env_test_use_own = prev_use
			g_shell_env_test_path = prev_sh
			g_shell_env_test_no_sysdir = prev_nosys
		}
		g_shell_env_test_home = home
		g_shell_env_test_use_own = true
		g_shell_env_test_own_path = "/usr/bin:/bin"
		g_shell_env_test_path = ""
		g_shell_env_test_no_sysdir = true

		if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
		g_sc.quads = diri_os_headless_quad_buf(&g_sc.qcap)
		if !sc_reset(t, home) do return

		open_picker :: proc() {
			g_app.beh.overlay_count = 0
			_ = behavior_open_overlay(&g_app.beh, Overlay_Layer{
				id = ID_MODE_MENU, kind = .Dropdown,
				roving_count = i32(len(model_catalog_slice())),
				roving_index = i32(model_row_by_id(model_selected_id())),
			})
			model_line_open(0, 0)
			sc_settle()
		}

		// BEFORE: Codex + Gemini present, Claude missing (simulating old workspace_find_bin missing custom npm prefix).
		before_per: [Agent_Provider][dynamic]Model_Entry
		before_st := [Agent_Provider]Model_Provider_Status{.Claude = .Unavailable, .Codex = .Ok, .Gemini = .Ok, .Grok = .Unavailable, .Acp = .Unavailable}
		for p in Agent_Provider do before_per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		_ = models_parse_codex_cache(MODEL_FIXTURE_CODEX_CACHE, &before_per[.Codex], context.temp_allocator)
		_ = models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &before_per[.Gemini], context.temp_allocator)
		before_bank := model_bank_build(&before_per, before_st, 1, runtime.heap_allocator())
		models_bank_publish(before_bank)
		model_select_id(&g_app, "gpt-6.2-sol")
		testing.expect_value(t, model_provider_status(.Claude), Model_Provider_Status.Unavailable)
		open_picker()
		sc_shot("01-before-unavailable-dark")

		// AFTER: live `models_probe_claude` discovers `claude` in ~/custom-npm-prefix/bin via ~/.npmrc
		// and executes `#!/usr/bin/env node` using the composed PATH.
		after_per: [Agent_Provider][dynamic]Model_Entry
		after_st := [Agent_Provider]Model_Provider_Status{.Claude = .Unknown, .Codex = .Ok, .Gemini = .Ok, .Grok = .Unavailable, .Acp = .Unavailable}
		for p in Agent_Provider do after_per[p] = make([dynamic]Model_Entry, 0, 16, context.temp_allocator)
		after_st[.Claude] = models_probe_claude(&after_per[.Claude])
		testing.expect_value(t, after_st[.Claude], Model_Provider_Status.Ok)
		_ = models_parse_codex_cache(MODEL_FIXTURE_CODEX_CACHE, &after_per[.Codex], context.temp_allocator)
		_ = models_parse_agy_list(MODEL_FIXTURE_AGY_MODELS, &after_per[.Gemini], context.temp_allocator)
		after_bank := model_bank_build(&after_per, after_st, 1, runtime.heap_allocator())
		models_bank_publish(after_bank)
		model_select_id(&g_app, "claude-opus-5-5")
		testing.expect(t, model_index_by_id("claude-opus-5-5") >= 0, "Claude Opus visible in picker")
		open_picker()
		sc_shot("02-after-discovered-dark")

		g_app.dark_mode = false
		open_picker()
		sc_shot("03-after-discovered-light")
		g_app.dark_mode = true
		g_app.beh.overlay_count = 0
	}
}

// #1604: an agent found in a fallback dir (~/.local/bin) before the login-shell PATH capture
// finished started without the folders the person added to PATH in their shell profile.
@(test)
test_agent_path_waits_for_login_shell_path :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		sync.mutex_lock(&g_dterm_test_mu)
		defer sync.mutex_unlock(&g_dterm_test_mu)
		defer free_all(context.temp_allocator)
		home := fmt.tprintf("%s/../build/test-homes/login-path-wait-%d-%d", #directory, os.get_pid(), time.to_unix_nanoseconds(time.now()))
		local_bin := fmt.tprintf("%s/.local/bin", home)
		_ = os.make_directory_all(local_bin)
		defer wl_remove_tree(home)
		fake_claude := fmt.tprintf("%s/claude", local_bin)
		se_write_exec(fake_claude, "#!/bin/sh\n")
		profile_dir := fmt.tprintf("%s/my-tools", home)

		prev_home, prev_own, prev_use, prev_sh, prev_nosys, prev_wait := g_shell_env_test_home, g_shell_env_test_own_path, g_shell_env_test_use_own, g_shell_env_test_path, g_shell_env_test_no_sysdir, g_shell_env_test_wait_only
		defer {
			g_shell_env_test_home = prev_home
			g_shell_env_test_own_path = prev_own
			g_shell_env_test_use_own = prev_use
			g_shell_env_test_path = prev_sh
			g_shell_env_test_no_sysdir = prev_nosys
			g_shell_env_test_wait_only = prev_wait
		}
		g_shell_env_test_home = home
		g_shell_env_test_use_own = true
		g_shell_env_test_own_path = "/usr/bin:/bin" // a desktop launcher's PATH
		g_shell_env_test_path = fmt.tprintf("%s:/usr/bin:/bin", profile_dir)
		g_shell_env_test_no_sysdir = true
		g_shell_env_test_wait_only = true // capture still running

		argv := make([dynamic]cstring, 0, 8, context.temp_allocator)
		append(&argv, cstring("claude"), cstring("-p"), nil)
		testing.expect(t, cli_resolve_local_argv(&argv, "claude", context.temp_allocator))
		testing.expect_value(t, string(argv[2]), fake_claude)
		path_kv := string(argv[1])
		testing.expect(t, strings.has_prefix(path_kv, "PATH="), path_kv)
		testing.expect(t, slice.contains(strings.split(path_kv[len("PATH="):], ":", context.temp_allocator), profile_dir), path_kv)

		acp := path_env_for("/opt/agent/bin")
		testing.expect(t, slice.contains(strings.split(acp[len("PATH="):], ":", context.temp_allocator), profile_dir), acp)

		// The daemon publishes the PATH instead: the agent starts at once and waits for it in its own
		// process, so the daemon loop is not held up.
		se_write_exec(fake_claude, "#!/bin/sh\necho \"PATH=$PATH\"\n")
		publish := fmt.tprintf("%s/login-path", home)
		prev_pub := g_shell_env_test_publish
		defer g_shell_env_test_publish = prev_pub
		g_shell_env_test_publish = publish
		cmd_of :: proc(argv: [dynamic]cstring) -> []string {
			cmd := make([dynamic]string, 0, len(argv), context.temp_allocator)
			for a in argv do if a != nil do append(&cmd, string(a))
			return cmd[:]
		}
		run_path :: proc(argv: [dynamic]cstring) -> []string {
			cmd := make([dynamic]string, 0, len(argv), context.temp_allocator)
			for a in argv do if a != nil do append(&cmd, string(a))
			out, _, _ := run_capture_timed(cmd[:], "", "", nil, 5 * time.Second)
			line := strings.trim_space(out)
			if !strings.has_prefix(line, "PATH=") do return nil
			return strings.split(line[len("PATH="):], ":", context.temp_allocator)
		}
		// What the daemon writes once the capture ends (shell_env_publish_to).
		composed := cli_composed_path("", true, context.temp_allocator)

		wargv := make([dynamic]cstring, 0, 8, context.temp_allocator)
		append(&wargv, cstring("/usr/bin/env"), cstring("A=1"), cstring("claude"), cstring("-p"), nil)
		testing.expect(t, cli_resolve_local_argv(&wargv, "claude", context.temp_allocator))
		testing.expect_value(t, string(wargv[0]), "/usr/bin/env")
		testing.expect(t, !strings.contains(string(wargv[1]), profile_dir), "no wait in the daemon")
		testing.expect(t, cli_argv_wrapped_at(wargv[:], 3))
		testing.expect_value(t, string(wargv[3 + CLI_WAIT_PATH_ARGS]), fake_claude)
		testing.expect_value(t, string(wargv[4 + CLI_WAIT_PATH_ARGS]), "-p")

		_ = os.write_entire_file(publish, composed)
		got := run_path(wargv)
		testing.expect(t, len(got) > 1 && got[0] == local_bin && slice.contains(got, profile_dir), strings.join(got, ":", context.temp_allocator))
		// The same PATH, in the same order, as an agent started after the capture.
		testing.expect(t, strings.join(got[1:], ":", context.temp_allocator) == composed, strings.join(got, ":", context.temp_allocator))

		// A failed capture publishes nothing: the agent runs with the PATH it was started with.
		_ = os.write_entire_file(publish, "")
		got = run_path(wargv)
		testing.expect(t, len(got) > 0 && got[0] == local_bin && !slice.contains(got, profile_dir), strings.join(got, ":", context.temp_allocator))

		// An agent only on the login-shell PATH: no path to resolve yet, so the wrapper's exec finds it.
		login_only := fmt.tprintf("%s/login-only", profile_dir)
		_ = os.make_directory_all(profile_dir)
		se_write_exec(login_only, "#!/bin/sh\necho \"PATH=$PATH\"\n")
		largv := make([dynamic]cstring, 0, 8, context.temp_allocator)
		append(&largv, cstring("login-only"), nil)
		testing.expect(t, !cli_resolve_local_argv(&largv, "login-only", context.temp_allocator), "not found yet: the title job can try agy")
		testing.expect_value(t, string(largv[2 + CLI_WAIT_PATH_ARGS]), "login-only")
		_ = os.write_entire_file(publish, composed)
		got = run_path(largv)
		testing.expect(t, len(got) > 0 && got[0] == profile_dir, strings.join(got, ":", context.temp_allocator))

		// ACP agents get the same wrapper, from the same check that left the shell PATH out.
		kv, wait_file := cli_login_path_env(local_bin)
		testing.expect_value(t, wait_file, publish)
		testing.expect(t, !strings.contains(kv, profile_dir), kv)
		aargv := make([dynamic]cstring, 0, 8, context.temp_allocator)
		append(&aargv, cstring("/usr/bin/env"), strings.clone_to_cstring(kv, context.temp_allocator))
		at := len(aargv)
		append(&aargv, strings.clone_to_cstring(fake_claude, context.temp_allocator), nil)
		cli_argv_wait_login_path(&aargv, at, local_bin, wait_file)
		got = run_path(aargv)
		testing.expect(t, len(got) > 1 && got[0] == local_bin && slice.contains(got, profile_dir), strings.join(got, ":", context.temp_allocator))

		// The wrapper's own variables never reach the agent: an exported `p` or `f` stays as it was.
		se_write_exec(fake_claude, "#!/bin/sh\necho \"$p|$f|${__diri_p-unset}\"\n")
		vout, _, _ := run_capture_timed(cmd_of(wargv), "", "", []string{"p=keep-p", "f=keep-f", "PATH=/usr/bin:/bin"}, 5 * time.Second)
		testing.expect_value(t, strings.trim_space(vout), "keep-p|keep-f|unset")

		// Once the PATH is known nothing waits.
		g_shell_env_test_wait_only = false
		_, wait_file = cli_login_path_env(local_bin)
		testing.expect_value(t, wait_file, "")
		g_shell_env_test_wait_only = true
	}
}
