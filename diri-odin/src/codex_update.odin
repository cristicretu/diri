package diri

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// ── Codex updates ───────────────────────────────────────────────────────────
// Codex says a new version is out only on its own terminal screen, which Diri never shows, so a
// Codex that only Diri runs falls behind, and OpenAI's newer models never reach the model list
// (the list is what the installed Codex reports; model_catalog.odin).
//
// Diri compares the installed Codex with the newest release, looking where Codex itself looks:
// the Homebrew cask for a cask install (the cask lags npm), npm otherwise. When it is behind, the
// model picker shows one row under Codex's models; clicking it runs `codex update`, which knows how
// Codex was installed (npm, pnpm, bun, Homebrew or its own installer). Nothing is installed without
// that click. After an update the new Codex fetches its model list and the picker reloads.

CODEX_UPDATE_CHECK_SECS :: 6 * 60 * 60 // after a check that found the newest version
CODEX_UPDATE_RETRY_SECS :: 10 * 60     // after one that couldn't
CODEX_UPDATE_TIMEOUT    :: 10 * time.Minute
CODEX_NPM_LATEST_URL    :: "https://registry.npmjs.org/@openai/codex/latest"
CODEX_CASK_URL          :: "https://formulae.brew.sh/api/cask/codex.json"
@(private = "file")
CODEX_CURL :: "curl.exe" when ODIN_OS == .Windows else "/usr/bin/curl"

Codex_Update_State :: enum u8 {
	None,      // up to date, not installed, or not known yet
	Available, // a newer Codex is out
	Running,   // `codex update` is running
	Failed,    // the last update failed, or left Codex where it was
}

// Main thread only.
Codex_Update :: struct {
	state:      Codex_Update_State,
	current:    [32]u8, // installed version, "" when unknown
	latest:     [32]u8, // newest release; kept through a failed check
	cn, ln:     int,
	busy:       bool,   // a check or update is running in the background
	queued:     bool,   // update asked while a check ran
	last_check: i64,
}
g_codex_update: Codex_Update

@(private = "file")
Codex_Update_Job :: struct {
	update:          bool, // run `codex update` first
	ok:              bool, // it exited 0
	current, latest: string,
}

codex_update_current :: proc() -> string {return string(g_codex_update.current[:g_codex_update.cn])}
codex_update_latest :: proc() -> string {return string(g_codex_update.latest[:g_codex_update.ln])}

// "codex-cli 0.173.0" → "0.173.0"; "" when there's no version in it.
codex_version_parse :: proc(text: string) -> string {
	rest := text
	for f in strings.fields_iterator(&rest) {
		if len(f) > 0 && f[0] >= '0' && f[0] <= '9' && strings.index_byte(f, '.') > 0 do return f
	}
	return ""
}

// Whether version `a` is newer than `b` ("0.177.3" > "0.173.0"). A pre-release ("0.178.0-alpha.1")
// is older than its release.
codex_version_newer :: proc(a, b: string) -> bool {
	core :: proc(v: string) -> (string, bool) {
		end := len(v)
		if i := strings.index_any(v, "-+"); i >= 0 do end = i
		return v[:end], end < len(v) && v[end] == '-'
	}
	ac, apre := core(a)
	bc, bpre := core(b)
	for {
		if len(ac) == 0 && len(bc) == 0 do break
		an, bn: int
		an, ac = codex_version_part(ac)
		bn, bc = codex_version_part(bc)
		if an != bn do return an > bn
	}
	return bpre && !apre
}

@(private = "file")
codex_version_part :: proc(v: string) -> (int, string) {
	dot := strings.index_byte(v, '.')
	part, rest := v, ""
	if dot >= 0 do part, rest = v[:dot], v[dot + 1:]
	n, _ := strconv.parse_int(part, 10)
	return n, rest
}

// The `version` of npm's latest document or the Homebrew cask's ("0.177.3", or "0.177.3,abc").
codex_latest_parse :: proc(body: string) -> string {
	v, err := json.parse_string(body, allocator = context.temp_allocator)
	if err != nil do return ""
	obj, ok := v.(json.Object)
	if !ok do return ""
	ver := json_obj_str(obj, "version", "")
	if i := strings.index_byte(ver, ','); i >= 0 do ver = ver[:i]
	if len(ver) == 0 || ver[0] < '0' || ver[0] > '9' do return ""
	return ver
}

// A Homebrew cask install: the command is, or links into, the Caskroom.
codex_is_cask :: proc(bin: string) -> bool {
	if strings.contains(bin, "/Caskroom/") do return true
	when ODIN_OS != .Windows {
		if lnk, err := os.read_link(bin, context.temp_allocator); err == nil do return strings.contains(lnk, "/Caskroom/")
	}
	return false
}

// What the row says after a check or an update.
codex_update_next :: proc(updated, update_ok, behind: bool) -> Codex_Update_State {
	if updated && (!update_ok || behind) do return .Failed
	return behind ? .Available : .None
}

// The picker's row is there while a newer Codex is out, updating, or failed.
codex_update_row_shown :: proc() -> bool {return g_codex_update.state != .None}

codex_update_row_text :: proc(loc: Locale) -> (label, action: string) {
	#partial switch g_codex_update.state {
	case .Available: return tr_fmt(loc, .Codex_Update_To, codex_update_latest()), ""
	case .Running:   return tr(loc, .Codex_Updating), ""
	case .Failed:    return tr(loc, .Codex_Update_Failed), tr(loc, .Codex_Update_Retry)
	}
	return "", ""
}

@(private = "file")
tr_fmt :: proc(loc: Locale, id: Str_Id, arg: string) -> string {
	s := tr(loc, id)
	i := strings.index(s, "%s")
	if i < 0 do return s
	return strings.concatenate({s[:i], arg, s[i + 2:]}, context.temp_allocator)
}

// Checks for a newer Codex at most every CODEX_UPDATE_CHECK_SECS (sooner after a failed check).
// Main thread; never blocks.
codex_update_check_maybe :: proc() {
	when ODIN_TEST {
		return
	}
	u := &g_codex_update
	if u.busy || u.state == .Running do return
	now := time.to_unix_seconds(time.now())
	wait := i64(u.ln > 0 ? CODEX_UPDATE_CHECK_SECS : CODEX_UPDATE_RETRY_SECS)
	if u.last_check > 0 && now - u.last_check < wait do return
	u.last_check = now
	codex_update_launch(false)
}

// The row was clicked: run `codex update`. Main thread.
codex_update_start :: proc() {
	u := &g_codex_update
	if u.state == .Running do return
	u.state = .Running
	if u.busy {
		u.queued = true // after the check under way
		return
	}
	codex_update_launch(true)
}

@(private = "file")
codex_update_launch :: proc(update: bool) {
	when ODIN_TEST {
		return
	}
	job := new(Codex_Update_Job, runtime.heap_allocator())
	job.update = update
	g_codex_update.busy = true
	diri_os_dispatch_async_bg(codex_update_work, codex_update_done, job)
}

@(private = "file")
codex_update_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	job := (^Codex_Update_Job)(p)
	bin := limits_find_codex_bin() // limits.odin: also finds Codex under a node version manager
	if len(bin) == 0 do return
	env := lim_probe_env(filepath.dir(bin))
	cwd := diri_ensure_data_dir()
	if job.update {
		_, code, ok := run_capture_timed({bin, "update"}, "", cwd, env, CODEX_UPDATE_TIMEOUT)
		job.ok = ok && code == 0
		// The new Codex fetches its model list now rather than at the next chat.
		if job.ok do _, _, _ = run_capture_timed({bin, "debug", "models"}, "", cwd, env, MODEL_PROBE_TIMEOUT)
	}
	if out, code, ok := run_capture_timed({bin, "--version"}, "", cwd, env, MODEL_PROBE_TIMEOUT); ok && code == 0 {
		job.current = strings.clone(codex_version_parse(out), runtime.heap_allocator())
	}
	url := codex_is_cask(bin) ? CODEX_CASK_URL : CODEX_NPM_LATEST_URL
	if out, code, ok := run_capture_timed({CODEX_CURL, "-fsSL", "--max-time", "20", url}, "", cwd, nil, 30 * time.Second); ok && code == 0 {
		job.latest = strings.clone(codex_latest_parse(out), runtime.heap_allocator())
	}
}

@(private = "file")
codex_update_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	job := (^Codex_Update_Job)(p)
	defer {
		delete(job.current, runtime.heap_allocator())
		delete(job.latest, runtime.heap_allocator())
		free(job, runtime.heap_allocator())
	}
	codex_update_apply(job.update, job.ok, job.current, job.latest)
	if job.update && job.ok do models_refresh_maybe(force = true) // model_catalog.odin
	diri_os_request_render()
}

// A finished check or update. Main thread (and tests).
codex_update_apply :: proc(updated, update_ok: bool, current, latest: string) {
	u := &g_codex_update
	u.busy = false
	u.cn = copy(u.current[:], current)
	if len(latest) > 0 do u.ln = copy(u.latest[:], latest) // a failed check keeps the last answer
	if u.queued && !updated {
		u.queued = false
		codex_update_launch(true)
		return
	}
	behind := u.cn > 0 && u.ln > 0 && codex_version_newer(codex_update_latest(), codex_update_current())
	u.state = codex_update_next(updated, update_ok, behind)
}

// ── Tests ───────────────────────────────────────────────────────────────────

@(test)
test_codex_version_parse :: proc(t: ^testing.T) {
	testing.expect_value(t, codex_version_parse("codex-cli 0.173.0\n"), "0.173.0")
	testing.expect_value(t, codex_version_parse("codex-cli 0.178.0-alpha.2"), "0.178.0-alpha.2")
	testing.expect_value(t, codex_version_parse("env: node: No such file or directory"), "")
	testing.expect_value(t, codex_version_parse(""), "")
}

@(test)
test_codex_version_newer :: proc(t: ^testing.T) {
	testing.expect(t, codex_version_newer("0.177.3", "0.173.0"))
	testing.expect(t, codex_version_newer("0.177.10", "0.177.9"), "numbers, not text")
	testing.expect(t, codex_version_newer("1.0.0", "0.999.9"))
	testing.expect(t, !codex_version_newer("0.173.0", "0.173.0"))
	testing.expect(t, !codex_version_newer("0.173.0", "0.177.3"), "an older release is not an update")
	testing.expect(t, codex_version_newer("0.178.0", "0.178.0-alpha.1"), "the release after its pre-release")
	testing.expect(t, !codex_version_newer("0.177.3", "0.178.0-alpha.1"), "a pre-release past the latest")
	testing.expect(t, codex_version_newer("0.177.3.1", "0.177.3"))
}

@(test)
test_codex_latest_parse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// npm's latest document and the Homebrew cask, trimmed to what matters.
	testing.expect_value(t, codex_latest_parse(`{"name":"@openai/codex","version":"0.177.4","bin":{"codex":"bin/codex.js"}}`), "0.177.4")
	testing.expect_value(t, codex_latest_parse(`{"token":"codex","version":"0.177.3","sha256":{}}`), "0.177.3")
	testing.expect_value(t, codex_latest_parse(`{"token":"codex","version":"0.177.3,a1b2"}`), "0.177.3")
	testing.expect_value(t, codex_latest_parse(`{"version":"latest"}`), "")
	testing.expect_value(t, codex_latest_parse(`<html>rate limited</html>`), "")
}

@(test)
test_codex_is_cask :: proc(t: ^testing.T) {
	testing.expect(t, codex_is_cask("/opt/homebrew/Caskroom/codex/0.177.3/codex-aarch64-apple-darwin"))
	testing.expect(t, !codex_is_cask("/nonexistent/diri-test/bin/codex"))
}

@(test)
test_codex_update_states :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // g_codex_update is app-wide: the model picker's frames read it
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	saved := g_codex_update
	defer g_codex_update = saved
	g_codex_update = {}

	// A check finds a newer Codex: the row offers it.
	codex_update_apply(false, false, "0.173.0", "0.177.4")
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Available)
	label, action := codex_update_row_text(.EN)
	testing.expect_value(t, label, "Update Codex to 0.177.4")
	testing.expect_value(t, action, "")

	// A check that can't reach npm keeps the last answer.
	codex_update_apply(false, false, "0.173.0", "")
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Available)

	// The click; the update fails.
	g_codex_update.state = .Running
	label, _ = codex_update_row_text(.EN)
	testing.expect_value(t, label, "Updating Codex…")
	codex_update_apply(true, false, "0.173.0", "0.177.4")
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Failed)
	label, action = codex_update_row_text(.EN)
	testing.expect_value(t, label, "Couldn't update Codex")
	testing.expect_value(t, action, "Try again")

	// It exits 0 but Codex is still the old one: still failed.
	codex_update_apply(true, true, "0.173.0", "0.177.4")
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.Failed)

	// It works: the row goes away.
	codex_update_apply(true, true, "0.177.4", "0.177.4")
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.None)
	testing.expect(t, !codex_update_row_shown())

	// Codex uninstalled: no row, whatever npm says.
	codex_update_apply(false, false, "", "0.180.0")
	testing.expect_value(t, g_codex_update.state, Codex_Update_State.None)
}
