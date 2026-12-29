package diri

// Login-shell PATH discovery and unified CLI executable lookup.
//
// A desktop app started from Finder / Spotlight / desktop launcher inherits a minimal system PATH
// (`/usr/bin:/bin:/usr/sbin:/sbin`) that misses custom npm prefixes (`~/.npmrc` `prefix=`,
// `~/.npm-global/bin`), Node version managers (nvm, fnm, volta, mise, asdf), pnpm, yarn, bun,
// and `~/.claude/local`. Both model probing and turn execution need the user's real PATH so
// `claude` (and `#!/usr/bin/env node` shims) resolve and execute reliably.
//
// Strategy (combining T3 Code's and Zeron's approaches):
//   1. Prewarm the user's login-shell PATH once on a background thread using marker-framed `env`
//      output (`-l -i -c`, falling back to `-l -c`, then macOS `launchctl getenv PATH`), with
//      strict timeouts and retry cooldown so a broken/slow shell rc never blocks the UI.
//   2. Search in precedence order: when process PATH is a bare system PATH (Finder launch),
//      login-shell PATH comes first; otherwise a deliberate terminal/venv PATH wins. Then fall
//      back to known install dirs, `~/.npmrc` `prefix`, and Node version manager dirs (nvm sorted
//      newest-semver first, fnm, volta, pnpm, yarn, bun, mise, asdf).
//   3. Compose child PATH with `dirname(bin)` first + the resolved search dirs so scripts like
//      `#!/usr/bin/env node` always find the Node runtime they were installed with.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

SHELL_ENV_BEGIN :: "__DIRI_SHELL_ENV_BEGIN__"
SHELL_ENV_END   :: "__DIRI_SHELL_ENV_END__"

@(private = "file") SHELL_ENV_ATTEMPT_TIMEOUT :: 5 * time.Second
@(private = "file") SHELL_ENV_TOTAL_BUDGET    :: 10 * time.Second
@(private = "file") SHELL_ENV_RETRY_COOLDOWN  :: 15 * time.Second
@(private = "file") SHELL_ENV_MAX_FAILURES    :: 3

@(private = "file")
Shell_Env_State :: struct {
	mu:         sync.Mutex,
	cond:       sync.Cond,
	loaded:     bool,
	in_flight:  bool,
	failures:   int,
	retry_at:   i64, // unix seconds
	path:       string,
	// The daemon's file for the agents' PATH (shell_env_publish_to). Written each time a capture
	// ends, empty when it failed, so an agent started earlier can wait for it in its own process.
	publish:    string,
}

@(private = "file") g_shell_env: Shell_Env_State

// Test-only overrides (read only when ODIN_TEST is true) so parallel unit tests never spawn the
// machine's real login shell or see host CLIs unless explicitly opted into.
@(thread_local) g_shell_env_test_path:      string
@(thread_local) g_shell_env_test_own_path:  string
@(thread_local) g_shell_env_test_use_own:   bool
@(thread_local) g_shell_env_test_home:      string
@(thread_local) g_shell_env_test_no_sysdir: bool
// Models a capture still in flight: the login-shell PATH is only returned to callers that wait.
@(thread_local) g_shell_env_test_wait_only: bool
@(thread_local) g_shell_env_test_publish:   string

// ── Pure helpers (tested directly across all OSes) ──────────────────────────

// True when `path_val` is empty or contains only bare OS-default system directories (e.g. a
// macOS Finder launch). A terminal/venv launch has extra dirs and returns false so it keeps
// precedence over the login shell.
shell_env_is_bare_system_path :: proc(path_val: string) -> bool {
	if len(strings.trim_space(path_val)) == 0 do return true
	rest := path_val
	for seg in strings.split_iterator(&rest, ":") {
		if len(seg) == 0 do continue
		if strings.has_prefix(seg, "/var/run/com.apple.security.cryptexd") do continue
		known := false
		for sys in ([?]string{
			"/usr/local/sbin",
			"/usr/local/bin",
			"/usr/sbin",
			"/usr/bin",
			"/sbin",
			"/bin",
			"/snap/bin",
			"/usr/games",
			"/usr/local/games",
			"/System/Cryptexes/App/usr/bin",
			"/Library/Apple/usr/bin",
		}) {
			if seg == sys {
				known = true
				break
			}
		}
		if !known do return false
	}
	return true
}

// Extracts `PATH=...` between the last BEGIN marker and the first END marker after it.
// Using the last BEGIN tolerates noisy shell rc files or banners printed before our command.
shell_env_parse_path :: proc(output: string, allocator := context.temp_allocator) -> (string, bool) {
	begin := strings.last_index(output, SHELL_ENV_BEGIN)
	if begin < 0 do return "", false
	after := output[begin + len(SHELL_ENV_BEGIN):]
	end := strings.index(after, SHELL_ENV_END)
	if end < 0 do return "", false
	body := after[:end]
	for line in strings.split_lines_iterator(&body) {
		l := strings.trim_right(line, "\r")
		if strings.has_prefix(l, "PATH=") {
			val := l[5:]
			if len(val) > 0 do return strings.clone(val, allocator), true
		}
	}
	return "", false
}

// Reads `prefix=...` from an `.npmrc` body and returns the bin directory (`<prefix>/bin` on
// POSIX, `<prefix>` on Windows), or "" when no usable prefix is declared.
shell_env_parse_npmrc_prefix :: proc(text, home: string, is_windows := ODIN_OS == .Windows, allocator := context.temp_allocator) -> string {
	rest := text
	prefix := ""
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 || line[0] == '#' || line[0] == ';' do continue
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		key := strings.trim_space(line[:eq])
		if key != "prefix" do continue
		val := strings.trim_space(line[eq + 1:])
		if len(val) >= 2 && ((val[0] == '"' && val[len(val) - 1] == '"') || (val[0] == '\'' && val[len(val) - 1] == '\'')) {
			val = val[1:len(val) - 1]
		}
		val = strings.trim_space(val)
		if len(val) > 0 do prefix = val
	}
	if len(prefix) == 0 do return ""
	expanded := prefix
	if len(home) > 0 {
		if expanded == "~" {
			expanded = home
		} else if strings.has_prefix(expanded, "~/") || strings.has_prefix(expanded, "~\\") {
			expanded = fmt.tprintf("%s/%s", strings.trim_right(home, "/\\"), expanded[2:])
		} else if strings.has_prefix(expanded, "${HOME}") {
			expanded = fmt.tprintf("%s%s", strings.trim_right(home, "/\\"), expanded[7:])
		} else if strings.has_prefix(expanded, "$HOME/") || expanded == "$HOME" {
			expanded = fmt.tprintf("%s%s", strings.trim_right(home, "/\\"), expanded[5:])
		}
	}
	expanded = strings.trim_right(expanded, "/\\")
	if len(expanded) == 0 do return ""
	if is_windows {
		out, _ := strings.replace_all(expanded, "\\", "/", allocator)
		return out
	}
	if !strings.has_prefix(expanded, "/") do return ""
	if strings.has_suffix(expanded, "/bin") do return strings.clone(expanded, allocator)
	return fmt.aprintf("%s/bin", expanded, allocator = allocator)
}

// Compares two nvm version folder names ("v22.14.0" vs "v9.11.2") so newest sorts first.
cli_nvm_version_gt :: proc(a, b: string) -> bool {
	parse_triple :: proc(s: string) -> (maj, minor, patch: int, ok: bool) {
		v := strings.trim_prefix(s, "v")
		if len(v) == 0 || v[0] < '0' || v[0] > '9' do return 0, 0, 0, false
		parts: [3]int
		rest := v
		for i in 0 ..< 3 {
			dot := strings.index_byte(rest, '.')
			seg := dot >= 0 ? rest[:dot] : rest
			if dash := strings.index_any(seg, "-+"); dash >= 0 do seg = seg[:dash]
			n, nok := strconv.parse_int(seg, 10)
			if !nok && i == 0 do return 0, 0, 0, false
			parts[i] = n
			if dot < 0 do break
			rest = rest[dot + 1:]
		}
		return parts[0], parts[1], parts[2], true
	}
	am, an, ap, aok := parse_triple(a)
	bm, bn, bp, bok := parse_triple(b)
	if aok && bok {
		if am != bm do return am > bm
		if an != bn do return an > bn
		if ap != bp do return ap > bp
	}
	return a > b
}

// ── Login shell capture (POSIX) ─────────────────────────────────────────────

@(private = "file")
shell_env_base_name :: proc(shell_path: string) -> string {
	s := strings.trim_right(shell_path, "/")
	if idx := strings.last_index_byte(s, '/'); idx >= 0 {
		return s[idx + 1:]
	}
	return s
}

@(private = "file")
shell_env_capture_script :: proc(shell_path: string) -> string {
	if shell_env_base_name(shell_path) == "nu" {
		return "print '" + SHELL_ENV_BEGIN + "'; ^env; print '" + SHELL_ENV_END + "'"
	}
	return "echo " + SHELL_ENV_BEGIN + "; env; echo " + SHELL_ENV_END
}

@(private = "file")
shell_env_build_probe_env :: proc(allocator := context.temp_allocator) -> []string {
	envs, err := os.environ(allocator)
	if err != nil do return nil
	out := make([dynamic]string, 0, len(envs) + 2, allocator)
	for e in envs {
		if strings.has_prefix(e, "TERM=") || strings.has_prefix(e, "DIRI_RESOLVING_ENVIRONMENT=") do continue
		append(&out, e)
	}
	append(&out, "TERM=dumb", "DIRI_RESOLVING_ENVIRONMENT=1")
	return out[:]
}

// Captures PATH from one shell binary, trying interactive-login first then plain login.
// Each attempt gets `timeout`; all of them together stay within `budget` (the capture's total).
shell_env_capture_from_shell :: proc(shell_path: string, timeout := SHELL_ENV_ATTEMPT_TIMEOUT, allocator := context.temp_allocator, budget: time.Duration = 0) -> (string, bool) {
	when ODIN_OS == .Windows {
		return "", false
	} else {
		if len(shell_path) == 0 || !cli_is_exec_file(shell_path) do return "", false
		name := shell_env_base_name(shell_path)
		if name == "nologin" || name == "false" do return "", false
		script := shell_env_capture_script(shell_path)
		env := shell_env_build_probe_env(context.temp_allocator)
		home := os.get_env("HOME", context.temp_allocator)
		cwd := len(home) > 0 && os.is_dir(home) ? home : ""

		attempts := make([dynamic][]string, 0, 2, context.temp_allocator)
		switch name {
		case "csh", "tcsh":
			append(&attempts, []string{shell_path, "-c", script})
		case "fish":
			append(&attempts, []string{shell_path, "-l", "-c", script})
			append(&attempts, []string{shell_path, "-c", script})
		case "nu":
			append(&attempts, []string{shell_path, "-l", "-c", script})
		case:
			append(&attempts, []string{shell_path, "-l", "-i", "-c", script})
			append(&attempts, []string{shell_path, "-l", "-c", script})
		}
		started := time.tick_now()
		for cmd in attempts {
			t := timeout
			if budget > 0 {
				left := budget - time.tick_since(started)
				if left <= 0 do break
				t = min(t, left)
			}
			out, _, ok := run_capture_timed(cmd, "", cwd, env, t)
			if !ok do continue
			if p, pok := shell_env_parse_path(out, allocator); pok do return p, true
		}
		return "", false
	}
}

@(private = "file")
shell_env_capture_posix :: proc(allocator := context.temp_allocator) -> (string, bool) {
	when ODIN_OS == .Windows {
		return "", false
	} else {
		if v, ok := os.lookup_env("DIRI_NO_LOGIN_SHELL", context.temp_allocator); ok && len(v) > 0 {
			return "", false
		}
		cands := make([dynamic]string, 0, 5, context.temp_allocator)
		push_unique :: proc(list: ^[dynamic]string, p: string) {
			if len(p) == 0 do return
			for e in list^ do if e == p do return
			append(list, p)
		}
		if sh, ok := os.lookup_env("SHELL", context.temp_allocator); ok do push_unique(&cands, strings.trim_space(sh))
		when ODIN_OS == .Darwin {
			push_unique(&cands, "/bin/zsh")
			push_unique(&cands, "/bin/bash")
		} else {
			push_unique(&cands, "/bin/bash")
			push_unique(&cands, "/bin/zsh")
		}
		push_unique(&cands, "/bin/sh")

		started := time.now()
		for sh in cands {
			elapsed := time.since(started)
			if elapsed >= SHELL_ENV_TOTAL_BUDGET do break
			rem := SHELL_ENV_TOTAL_BUDGET - elapsed
			t := min(SHELL_ENV_ATTEMPT_TIMEOUT, rem)
			// Within the total budget, so agents waiting for the PATH wait at most 12 s (with launchctl).
			if p, ok := shell_env_capture_from_shell(sh, t, allocator, budget = rem); ok {
				return p, true
			}
		}
		when ODIN_OS == .Darwin {
			out, code, ok := run_capture_timed({"/bin/launchctl", "getenv", "PATH"}, "", "", nil, 2 * time.Second)
			if ok && code == 0 {
				trimmed := strings.trim_space(out)
				if len(trimmed) > 0 do return strings.clone(trimmed, allocator), true
			}
		}
		return "", false
	}
}

@(private = "file")
shell_env_prewarm_thread :: proc() {
	defer free_all(context.temp_allocator)
	_ = shell_env_user_path(wait = true)
}

// Kicks off background login-shell PATH capture once. Safe to call from GUI or daemon startup.
shell_env_prewarm :: proc() {
	when ODIN_TEST || ODIN_OS == .Windows {
		return
	} else {
		if v, ok := os.lookup_env("DIRI_NO_LOGIN_SHELL", context.temp_allocator); ok && len(v) > 0 do return
		sync.mutex_lock(&g_shell_env.mu)
		skip := g_shell_env.loaded || g_shell_env.in_flight || g_shell_env.failures >= SHELL_ENV_MAX_FAILURES
		if !skip {
			now := time.to_unix_seconds(time.now())
			if g_shell_env.retry_at > 0 && now < g_shell_env.retry_at do skip = true
		}
		sync.mutex_unlock(&g_shell_env.mu)
		if skip do return
		if th := thread.create_and_start(shell_env_prewarm_thread, init_context = runtime.default_context(), self_cleanup = true); th == nil {
			// Best effort: background callers still capture on demand. Agents waiting go on without it.
			sync.mutex_lock(&g_shell_env.mu)
			publish := g_shell_env.publish
			sync.mutex_unlock(&g_shell_env.mu)
			if len(publish) > 0 do shell_env_write_published(publish, "")
		}
	}
}

// Returns the captured login-shell PATH ("" on Windows or if not yet captured).
// With `wait = false`, never blocks the caller; triggers a background prewarm and returns whatever
// is already cached. With `wait = true`, captures (or waits for an in-flight capture) once.
shell_env_user_path :: proc(wait := false) -> string {
	when ODIN_TEST {
		if g_shell_env_test_wait_only && !wait do return ""
		return g_shell_env_test_path
	} else when ODIN_OS == .Windows {
		return ""
	} else {
		sync.mutex_lock(&g_shell_env.mu)
		if g_shell_env.loaded {
			p := g_shell_env.path
			sync.mutex_unlock(&g_shell_env.mu)
			return p
		}
		if !wait {
			need_prewarm := !g_shell_env.in_flight && g_shell_env.failures < SHELL_ENV_MAX_FAILURES
			if need_prewarm {
				now := time.to_unix_seconds(time.now())
				if g_shell_env.retry_at > 0 && now < g_shell_env.retry_at do need_prewarm = false
			}
			sync.mutex_unlock(&g_shell_env.mu)
			if need_prewarm do shell_env_prewarm()
			return ""
		}
		for g_shell_env.in_flight && !g_shell_env.loaded {
			sync.cond_wait(&g_shell_env.cond, &g_shell_env.mu)
		}
		if g_shell_env.loaded {
			p := g_shell_env.path
			sync.mutex_unlock(&g_shell_env.mu)
			return p
		}
		now := time.to_unix_seconds(time.now())
		if g_shell_env.failures >= SHELL_ENV_MAX_FAILURES || (g_shell_env.retry_at > 0 && now < g_shell_env.retry_at) {
			sync.mutex_unlock(&g_shell_env.mu)
			return ""
		}
		g_shell_env.in_flight = true
		retry_publish := g_shell_env.publish
		sync.mutex_unlock(&g_shell_env.mu)
		// A retry after a failed capture: agents started now wait for it, not the old empty answer.
		if len(retry_publish) > 0 do _ = os.remove(retry_publish)

		captured, ok := shell_env_capture_posix(runtime.heap_allocator())

		sync.mutex_lock(&g_shell_env.mu)
		g_shell_env.in_flight = false
		if ok && len(captured) > 0 {
			g_shell_env.path = captured
			g_shell_env.loaded = true
			g_shell_env.failures = 0
			g_shell_env.retry_at = 0
		} else {
			g_shell_env.failures += 1
			g_shell_env.retry_at = time.to_unix_seconds(time.now()) + i64(SHELL_ENV_RETRY_COOLDOWN / time.Second)
		}
		p := g_shell_env.path
		loaded := g_shell_env.loaded
		publish := g_shell_env.publish
		sync.cond_broadcast(&g_shell_env.cond)
		sync.mutex_unlock(&g_shell_env.mu)
		if len(publish) > 0 do shell_env_write_published(publish, loaded ? cli_composed_path("", false, context.temp_allocator) : "")
		return p
	}
}

@(private = "file")
shell_env_write_published :: proc(file, path: string) {
	tmp := fmt.tprintf("%s.tmp", file)
	if os.write_entire_file(tmp, path) == nil && os.rename(tmp, file) == nil do return // never half a PATH
	_ = os.remove(tmp)
	_ = os.write_entire_file(file, "") // can't say it: waiting agents go on with what they have
}

// The daemon calls this before shell_env_prewarm: agents it starts before the login-shell PATH
// is captured wait for `file` in their own process (cli_argv_wait_login_path) instead of the
// daemon loop waiting for the capture. The file holds the whole PATH an agent would get
// (cli_composed_path), so a waiting agent ends up with the same PATH as one started later.
shell_env_publish_to :: proc(file: string) {
	when ODIN_TEST || ODIN_OS == .Windows {
		return
	} else {
		if v, ok := os.lookup_env("DIRI_NO_LOGIN_SHELL", context.temp_allocator); ok && len(v) > 0 do return
		_ = os.remove(file)
		sync.mutex_lock(&g_shell_env.mu)
		g_shell_env.publish = strings.clone(file, runtime.heap_allocator())
		loaded := g_shell_env.loaded
		sync.mutex_unlock(&g_shell_env.mu)
		if loaded do shell_env_write_published(file, cli_composed_path("", false, context.temp_allocator))
	}
}

// The publish file, while agents should wait for it rather than the caller: the PATH isn't known
// yet and a capture will (or already did, and failed) write the file. Once captures have failed
// for good, or the PATH is known, the caller composes the PATH itself without waiting.
shell_env_publish_pending :: proc() -> (string, bool) {
	when ODIN_TEST {
		return g_shell_env_test_publish, g_shell_env_test_wait_only && len(g_shell_env_test_publish) > 0
	} else when ODIN_OS == .Windows {
		return "", false
	} else {
		sync.mutex_lock(&g_shell_env.mu)
		defer sync.mutex_unlock(&g_shell_env.mu)
		if g_shell_env.loaded || len(g_shell_env.publish) == 0 || g_shell_env.failures >= SHELL_ENV_MAX_FAILURES do return "", false
		return g_shell_env.publish, true
	}
}

// Waits for the published PATH ($1), then runs the program with its own dir ($2) first and the
// published PATH after it. An empty file (the capture failed) keeps the PATH it was started with.
// Gives up after 15 s; a capture takes at most 12 (shell_env_capture_posix).
@(private = "file")
CLI_WAIT_PATH_SCRIPT :: `__diri_f=$1; __diri_d=$2; shift 2; __diri_n=0
while [ ! -e "$__diri_f" ] && [ "$__diri_n" -lt 300 ]; do sleep 0.05; __diri_n=$((__diri_n+1)); done
__diri_p=$(cat "$__diri_f" 2>/dev/null)
if [ -n "$__diri_p" ]; then
	if [ -n "$__diri_d" ]; then __diri_p="$__diri_d:$__diri_p"; fi
	PATH=$__diri_p; export PATH
fi
unset __diri_f __diri_d __diri_n __diri_p
exec "$@"`

CLI_WAIT_PATH_NAME :: "diri-wait-path" // $0 of the wrapper; daemon_posix.c looks past it for the agent's name
CLI_WAIT_PATH_ARGS :: 6 // /bin/sh -c <script> diri-wait-path <file> <dir>

// True when argv[at] starts the wrapper cli_argv_wait_login_path adds; the program is at at + 6.
cli_argv_wrapped_at :: proc(argv: []cstring, at: int) -> bool {
	return at >= 0 && at + CLI_WAIT_PATH_ARGS < len(argv) && argv[at] != nil && string(argv[at]) == "/bin/sh" &&
		argv[at + 3] != nil && string(argv[at + 3]) == CLI_WAIT_PATH_NAME
}

// Runs the program at `argv[prog_idx]` through a /bin/sh wrapper that waits for the PATH published
// in `file` (shell_env_publish_pending), so the daemon loop keeps serving every other session while
// the login-shell PATH is captured (#1604). `bin_dir` goes first on that PATH. Takes the file from
// the same check that left the login-shell PATH out, so a capture ending in between can't lose it.
cli_argv_wait_login_path :: proc(argv: ^[dynamic]cstring, prog_idx: int, bin_dir, file: string, allocator := context.temp_allocator) {
	if len(file) == 0 || prog_idx < 0 || prog_idx >= len(argv) do return
	inject_at(argv, prog_idx,
		cstring("/bin/sh"), cstring("-c"), cstring(CLI_WAIT_PATH_SCRIPT), cstring(CLI_WAIT_PATH_NAME),
		strings.clone_to_cstring(file, allocator), strings.clone_to_cstring(bin_dir, allocator))
}

// `PATH=...` for a program in `bin_dir`, and the file to wait on (cli_argv_wait_login_path) when the
// login-shell PATH isn't known yet and the daemon will publish it; "" when the PATH is complete.
cli_login_path_env :: proc(bin_dir: string, allocator := context.temp_allocator) -> (kv: string, wait_file: string) {
	file, pending := shell_env_publish_pending()
	kv = fmt.aprintf("PATH=%s", cli_composed_path(bin_dir, !pending, context.temp_allocator), allocator = allocator)
	return kv, pending ? file : ""
}

// ── Unified CLI directory search & binary resolution ────────────────────────

cli_is_exec_file :: proc(p: string) -> bool {
	if len(p) == 0 do return false
	when ODIN_OS == .Windows {
		return os.is_file(p)
	} else {
		fi, err := os.stat(p, context.temp_allocator)
		if err != nil || fi.type == .Directory do return false
		return .Execute_User in fi.mode || .Execute_Group in fi.mode || .Execute_Other in fi.mode
	}
}

// Executable `name` inside `dir`, or "". Checks execute permission on POSIX and `.exe/.cmd/.bat` on Windows.
cli_bin_in_dir :: proc(dir, name: string, allocator := context.temp_allocator) -> string {
	if len(dir) == 0 || len(name) == 0 do return ""
	when ODIN_OS == .Windows {
		p := bin_in_dir(dir, name)
		return len(p) > 0 ? strings.clone(p, allocator) : ""
	} else {
		d := strings.trim_right(dir, "/")
		p := len(d) == 0 ? fmt.tprintf("/%s", name) : fmt.tprintf("%s/%s", d, name)
		return cli_is_exec_file(p) && !bin_is_agy_editor(name, p) ? strings.clone(p, allocator) : ""
	}
}

@(private = "file")
cli_append_unique_dir :: proc(out: ^[dynamic]string, dir: string, allocator: runtime.Allocator) {
	d := strings.trim_space(dir)
	if len(d) == 0 do return
	when ODIN_OS == .Windows {
		d = path_own(d)
	}
	if len(d) > 1 do d = strings.trim_right(d, "/")
	for e in out^ {
		when ODIN_OS == .Windows {
			if strings.equal_fold(e, d) do return
		} else {
			if e == d do return
		}
	}
	append(out, strings.clone(d, allocator))
}

@(private = "file")
cli_append_path_string :: proc(out: ^[dynamic]string, path_val: string, allocator: runtime.Allocator) {
	rest := path_val
	for seg in strings.split_iterator(&rest, PATH_SEP) {
		cli_append_unique_dir(out, seg, allocator)
	}
}

@(private = "file")
cli_append_npmrc_prefix :: proc(out: ^[dynamic]string, home: string, allocator: runtime.Allocator) {
	// Respect NPM_CONFIG_PREFIX first, then NPM_CONFIG_USERCONFIG / ~/.npmrc.
	if env_pref, ok := os.lookup_env("NPM_CONFIG_PREFIX", context.temp_allocator); ok && len(strings.trim_space(env_pref)) > 0 {
		p := strings.trim_right(strings.trim_space(env_pref), "/\\")
		when ODIN_OS == .Windows {
			cli_append_unique_dir(out, p, allocator)
		} else {
			if strings.has_suffix(p, "/bin") do cli_append_unique_dir(out, p, allocator)
			else do cli_append_unique_dir(out, fmt.tprintf("%s/bin", p), allocator)
		}
	}
	npmrc_paths := make([dynamic]string, 0, 2, context.temp_allocator)
	if uc, ok := os.lookup_env("NPM_CONFIG_USERCONFIG", context.temp_allocator); ok && len(strings.trim_space(uc)) > 0 {
		append(&npmrc_paths, strings.trim_space(uc))
	}
	if len(home) > 0 {
		append(&npmrc_paths, fmt.tprintf("%s/.npmrc", strings.trim_right(home, "/\\")))
	}
	for rc in npmrc_paths {
		data, err := os.read_entire_file_from_path(rc, context.temp_allocator)
		if err != nil do continue
		if bin_dir := shell_env_parse_npmrc_prefix(string(data), home, ODIN_OS == .Windows, context.temp_allocator); len(bin_dir) > 0 {
			cli_append_unique_dir(out, bin_dir, allocator)
		}
	}
}

// Known install locations and Node/npm version manager directories, used as fallback behind the
// user's real PATH and login-shell PATH.
cli_fallback_dirs :: proc(home: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 32, allocator)
	h := strings.trim_right(home, "/\\")
	when ODIN_OS == .Windows {
		if active, ok := os.lookup_env("FNM_MULTISHELL_PATH", context.temp_allocator); ok do cli_append_unique_dir(&out, active, allocator)
		if fnm_dir, ok := os.lookup_env("FNM_DIR", context.temp_allocator); ok && len(fnm_dir) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/aliases/default", strings.trim_right(fnm_dir, "/\\")), allocator)
		}
		if appdata, ok := os.lookup_env("APPDATA", context.temp_allocator); ok && len(appdata) > 0 {
			ad := strings.trim_right(appdata, "/\\")
			cli_append_unique_dir(&out, fmt.tprintf("%s/npm", ad), allocator)
			cli_append_unique_dir(&out, fmt.tprintf("%s/fnm/aliases/default", ad), allocator)
		}
		if nvm_sym, ok := os.lookup_env("NVM_SYMLINK", context.temp_allocator); ok do cli_append_unique_dir(&out, nvm_sym, allocator)
		if volta, ok := os.lookup_env("VOLTA_HOME", context.temp_allocator); ok && len(volta) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/bin", strings.trim_right(volta, "/\\")), allocator)
		}
		if pnpm, ok := os.lookup_env("PNPM_HOME", context.temp_allocator); ok do cli_append_unique_dir(&out, pnpm, allocator)
		if local, ok := os.lookup_env("LOCALAPPDATA", context.temp_allocator); ok && len(local) > 0 {
			ld := strings.trim_right(local, "/\\")
			cli_append_unique_dir(&out, fmt.tprintf("%s/Volta/bin", ld), allocator)
			cli_append_unique_dir(&out, fmt.tprintf("%s/pnpm", ld), allocator)
			cli_append_unique_dir(&out, fmt.tprintf("%s/Programs/nodejs", ld), allocator)
		}
		cli_append_npmrc_prefix(&out, h, allocator)
		if len(h) > 0 {
			for rel in ([?]string{".claude/local", ".local/bin", ".bun/bin", "scoop/shims", ".cargo/bin"}) {
				cli_append_unique_dir(&out, fmt.tprintf("%s/%s", h, rel), allocator)
			}
		}
	} else {
		skip_sys := false
		when ODIN_TEST {
			skip_sys = g_shell_env_test_no_sysdir
		}
		if len(h) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/.claude/local", h), allocator)
			cli_append_unique_dir(&out, fmt.tprintf("%s/.local/bin", h), allocator)
		}
		if !skip_sys {
			when ODIN_OS == .Darwin {
				cli_append_unique_dir(&out, "/opt/homebrew/bin", allocator)
			} else {
				cli_append_unique_dir(&out, "/home/linuxbrew/.linuxbrew/bin", allocator)
			}
			cli_append_unique_dir(&out, "/usr/local/bin", allocator)
		}
		cli_append_npmrc_prefix(&out, h, allocator)
		if volta, ok := os.lookup_env("VOLTA_HOME", context.temp_allocator); ok && len(volta) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/bin", strings.trim_right(volta, "/")), allocator)
		}
		if pnpm, ok := os.lookup_env("PNPM_HOME", context.temp_allocator); ok do cli_append_unique_dir(&out, pnpm, allocator)
		if fnm_dir, ok := os.lookup_env("FNM_DIR", context.temp_allocator); ok && len(fnm_dir) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/aliases/default/bin", strings.trim_right(fnm_dir, "/")), allocator)
		}
		if mise, ok := os.lookup_env("MISE_DATA_DIR", context.temp_allocator); ok && len(mise) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/shims", strings.trim_right(mise, "/")), allocator)
		}
		if asdf, ok := os.lookup_env("ASDF_DATA_DIR", context.temp_allocator); ok && len(asdf) > 0 {
			cli_append_unique_dir(&out, fmt.tprintf("%s/shims", strings.trim_right(asdf, "/")), allocator)
		}
		if len(h) > 0 {
			for rel in ([?]string{
				".npm-global/bin",
				".npm/bin",
				".npm-packages/bin",
				".volta/bin",
				".bun/bin",
				"Library/pnpm",
				".local/share/pnpm",
				".yarn/bin",
				".config/yarn/global/node_modules/.bin",
				".local/share/mise/shims",
				".asdf/shims",
				".local/share/fnm/aliases/default/bin",
				"Library/Application Support/fnm/aliases/default/bin",
				".fnm/aliases/default/bin",
				".nvm/current/bin",
				".cargo/bin",
			}) {
				cli_append_unique_dir(&out, fmt.tprintf("%s/%s", h, rel), allocator)
			}
			for root in ([2]string{fmt.tprintf("%s/.nvm/versions/node", h), fmt.tprintf("%s/.local/share/nvm", h)}) {
				entries, err := os.read_all_directory_by_path(root, context.temp_allocator)
				if err != nil do continue
				names := make([dynamic]string, 0, len(entries), context.temp_allocator)
				for e in entries do if strings.has_prefix(e.name, "v") do append(&names, e.name)
				slice.sort_by(names[:], cli_nvm_version_gt)
				for n in names do cli_append_unique_dir(&out, fmt.tprintf("%s/%s/bin", root, n), allocator)
			}
		}
		if !skip_sys {
			cli_append_unique_dir(&out, "/usr/bin", allocator)
			cli_append_unique_dir(&out, "/bin", allocator)
		}
	}
	return out[:]
}

@(private = "file")
cli_home_dir :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_TEST {
		if len(g_shell_env_test_home) > 0 do return g_shell_env_test_home
	}
	when ODIN_OS == .Windows {
		if p, ok := os.lookup_env("USERPROFILE", allocator); ok && len(p) > 0 do return p
	}
	return os.get_env("HOME", allocator)
}

@(private = "file")
cli_own_path :: proc(allocator := context.temp_allocator) -> string {
	when ODIN_TEST {
		if g_shell_env_test_use_own do return g_shell_env_test_own_path
	}
	return os.get_env("PATH", allocator)
}

// Ordered, deduplicated search directories for local CLI executables.
cli_search_dirs :: proc(wait_shell := false, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 32, allocator)
	own := cli_own_path(context.temp_allocator)
	shell := shell_env_user_path(wait = wait_shell)
	home := cli_home_dir(context.temp_allocator)

	when ODIN_OS != .Windows {
		if shell_env_is_bare_system_path(own) {
			cli_append_path_string(&out, shell, allocator)
			cli_append_path_string(&out, own, allocator)
		} else {
			cli_append_path_string(&out, own, allocator)
			cli_append_path_string(&out, shell, allocator)
		}
	} else {
		cli_append_path_string(&out, own, allocator)
		when !ODIN_TEST do cli_append_path_string(&out, win_user_path(), allocator) // paths_windows.odin
	}
	for d in cli_fallback_dirs(home, context.temp_allocator) {
		cli_append_unique_dir(&out, d, allocator)
	}
	return out[:]
}

// Full path of a local CLI executable, or "" when not installed.
// Respects CLAUDE_CODE_EXECUTABLE for `claude`.
cli_find_bin :: proc(bin: string, wait_shell := false, allocator := context.temp_allocator) -> string {
	if len(bin) == 0 do return ""
	if bin == "claude" {
		if ov, ok := os.lookup_env("CLAUDE_CODE_EXECUTABLE", context.temp_allocator); ok && len(strings.trim_space(ov)) > 0 {
			p := strings.trim_space(ov)
			if cli_is_exec_file(p) do return strings.clone(p, allocator)
		}
	}
	if strings.index_byte(bin, '/') >= 0 || (ODIN_OS == .Windows && strings.index_byte(bin, '\\') >= 0) {
		return cli_is_exec_file(bin) ? strings.clone(bin, allocator) : ""
	}
	for dir in cli_search_dirs(wait_shell, context.temp_allocator) {
		if p := cli_bin_in_dir(dir, bin, allocator); len(p) > 0 do return p
	}
	return ""
}

// Deduplicated PATH value (without `PATH=` prefix) with `extra_dir` first so an npm/nvm shim
// (`#!/usr/bin/env node`) finds its sibling `node`, followed by login-shell PATH and fallback dirs.
cli_composed_path :: proc(extra_dir := "", wait_shell := false, allocator := context.temp_allocator) -> string {
	dirs := make([dynamic]string, 0, 32, context.temp_allocator)
	if len(extra_dir) > 0 do cli_append_unique_dir(&dirs, extra_dir, context.temp_allocator)
	for d in cli_search_dirs(wait_shell, context.temp_allocator) {
		cli_append_unique_dir(&dirs, d, context.temp_allocator)
	}
	return strings.join(dirs[:], PATH_SEP, allocator)
}

// Environment array for background CLI probes (`claude`, `codex`, `agy`, `opencode`): inherits
// current env with PATH replaced by `cli_composed_path(bin_dir)` and host Claude session markers
// stripped so launching Diri from inside Claude Code cannot hijack the probe.
cli_probe_env :: proc(bin_dir: string, wait_shell := false, allocator := context.temp_allocator) -> []string {
	envs, err := os.environ(allocator)
	if err != nil do return nil
	out := make([dynamic]string, 0, len(envs) + 1, allocator)
	for e in envs {
		when ODIN_OS == .Windows {
			if len(e) >= 5 && strings.equal_fold(e[:5], "PATH=") do continue
		} else {
			if strings.has_prefix(e, "PATH=") do continue
		}
		if cli_is_claude_host_session_var(e) do continue
		append(&out, e)
	}
	append(&out, fmt.aprintf("PATH=%s", cli_composed_path(bin_dir, wait_shell, context.temp_allocator), allocator = allocator))
	return out[:]
}

@(private = "file")
cli_is_claude_host_session_var :: proc(entry: string) -> bool {
	for prefix in ([?]string{
		"CLAUDECODE=",
		"CLAUDE_CODE_SESSION_ID=",
		"CLAUDE_CODE_HOST_SESSION_ID=",
		"CLAUDE_CODE_CHILD_SESSION=",
		"CLAUDE_CODE_SESSION_ATTENDED=",
		"CLAUDE_CODE_MESSAGING_SOCKET=",
		"CLAUDE_CODE_MESSAGING_TOKEN=",
		"CLAUDE_CODE_ENTRYPOINT=",
	}) {
		if strings.has_prefix(entry, prefix) do return true
	}
	return false
}

// Rewrites a local daemon `argv` (which may already be wrapped with `/usr/bin/env KEY=VAL ...`)
// so `bin_name` is resolved to its full path and runs with `PATH=<cli_composed_path(dir)>`.
// Leaves `argv` unchanged if `bin_name` is already overridden to a path or not found.
cli_resolve_local_argv :: proc(argv: ^[dynamic]cstring, bin_name: string, allocator := context.temp_allocator) -> bool {
	if len(argv) == 0 || len(bin_name) == 0 do return false
	has_env := string(argv[0]) == "/usr/bin/env"
	prog_idx := 0
	if has_env {
		prog_idx = 1
		for prog_idx < len(argv) && argv[prog_idx] != nil {
			s := string(argv[prog_idx])
			if s == "-u" && prog_idx + 1 < len(argv) {
				prog_idx += 2
				continue
			}
			if s == "-i" {
				prog_idx += 1
				continue
			}
			if s == "--" {
				prog_idx += 1
				break
			}
			if strings.index_byte(s, '=') >= 0 {
				prog_idx += 1
				continue
			}
			break
		}
	}
	if prog_idx >= len(argv) || argv[prog_idx] == nil do return false
	if string(argv[prog_idx]) != bin_name do return false

	// An agent found in a fallback dir like ~/.local/bin must still get the folders the person added
	// to PATH in their shell profile (#1604). While the daemon is still capturing that PATH the agent
	// waits for it in its own process (cli_argv_wait_login_path); otherwise this waits for it here.
	wait_file, wrap := shell_env_publish_pending()
	bin := cli_find_bin(bin_name, wait_shell = false, allocator = allocator)
	if len(bin) == 0 && !wrap do bin = cli_find_bin(bin_name, wait_shell = true, allocator = allocator)
	dir := ""
	if len(bin) > 0 {
		argv[prog_idx] = strings.clone_to_cstring(bin, allocator)
		dir = filepath.dir(bin)
		if dir == "." do dir = ""
	} else if !wrap {
		return false
	} // else: maybe only on the login-shell PATH; the wrapper's exec finds it there once it is known
	path_kv := strings.clone_to_cstring(fmt.tprintf("PATH=%s", cli_composed_path(dir, !wrap, context.temp_allocator)), allocator)
	if has_env {
		// Replace an existing PATH=... if present, otherwise insert right after `/usr/bin/env`.
		replaced := false
		for i in 1 ..< prog_idx {
			if argv[i] != nil && strings.has_prefix(string(argv[i]), "PATH=") {
				argv[i] = path_kv
				replaced = true
				break
			}
		}
		if !replaced {
			inject_at(argv, 1, path_kv)
			prog_idx += 1
		}
	} else {
		inject_at(argv, 0, cstring("/usr/bin/env"), path_kv)
		prog_idx += 2
	}
	if wrap do cli_argv_wait_login_path(argv, prog_idx, dir, wait_file, allocator)
	return len(bin) > 0 // false: not found yet, though it may be on the login-shell PATH (the title job tries agy)
}
