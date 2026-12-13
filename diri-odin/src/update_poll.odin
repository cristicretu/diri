package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// ── The fast update check ────────────────────────────────────────────────────
// The updaters themselves (Sparkle on macOS, updater_desktop.odin elsewhere) look every 6 hours.
// So that a release reaches running copies within about 15 minutes, the app also asks the
// telemetry Worker's GET /latest (telemetry/worker/src/latest.ts), a few bytes cached at the edge:
// 10 s after launch, every 15 minutes, and when the app comes to the front if the last ask was
// 5 minutes ago or more. When the answer is newer than this copy, it starts the updater's own
// check at once: Sparkle's quiet background check (the one its scheduler runs, never the
// "Check for Updates" one), or the desktop updater's. Finding, downloading, signature checks
// and installing stay theirs; this only decides when they look. Each version starts at most one
// check per run, so a version the feed doesn't offer this copy (yet) isn't asked about again.
//
// The request carries nothing about the copy: no install id, no query, no cookies. It follows
// the automatic update setting, not the telemetry one: no automatic checks, no requests. Release
// builds only (DIRI_RELEASE); a dev build asks when DIRI_UPDATE_POLL=1, and
// DIRI_UPDATE_POLL_URL points it elsewhere. Tests never touch the network.

UPDATE_POLL_RELEASE   :: #config(DIRI_RELEASE, false)
UPDATE_POLL_URL       :: "https://telemetry.diri.sh/latest"
UPDATE_POLL_FIRST_S   :: f32(10) // after launch: Sparkle has loaded by then
UPDATE_POLL_EVERY_S   :: i64(15 * 60)
UPDATE_POLL_ACTIVE_S  :: i64(5 * 60) // coming to the front asks again after this long
UPDATE_POLL_MAX_BYTES :: 4096

Update_Poll :: struct {
	inited:     bool,
	allowed:    bool, // this kind of build asks at all
	url:        [256]u8,
	url_len:    int,
	last_unix:  i64, // when the last ask started; 0 = not yet
	was_active: bool,
	in_flight:  bool,
	body:       [UPDATE_POLL_MAX_BYTES]u8, // written by the worker thread
	body_len:   i32,
	triggered:  [160]u8, // the version (and build) the last check was started for
	trig_len:   int,
}

g_update_poll: Update_Poll

Update_Poll_Answer :: struct {
	version, build, desktop: string,
}

// Whether an ask is due. `edge`: the app just came to the front.
update_poll_due :: proc(last, now: i64, edge: bool) -> bool {
	if last == 0 do return true
	gap := now - last
	if gap < 0 do return true // the clock went back
	return gap >= UPDATE_POLL_EVERY_S || (edge && gap >= UPDATE_POLL_ACTIVE_S)
}

// The Worker's answer. Strings are in `allocator`. Fails closed: anything but a plain version is
// no answer.
update_poll_parse :: proc(body: string, allocator := context.temp_allocator) -> (a: Update_Poll_Answer, ok: bool) {
	v, err := json.parse(transmute([]u8)body, allocator = context.temp_allocator)
	if err != nil do return
	root, is_obj := v.(json.Object)
	if !is_obj do return
	plain :: proc(s: string) -> bool {return len(s) > 0 && len(s) < 64 && semver_parse(s).valid}
	a.version = strings.clone(json_obj_str(root, "version"), allocator)
	a.build = strings.clone(json_obj_str(root, "build"), allocator)
	a.desktop = strings.clone(json_obj_str(root, "desktop"), allocator)
	if !plain(a.version) do return {}, false
	if len(a.build) > 0 && !plain(a.build) do a.build = ""
	if len(a.desktop) > 0 && !plain(a.desktop) do a.desktop = ""
	return a, true
}

// The key a started check is remembered by: "2.0.1+2026121201".
update_poll_key :: proc(buf: []u8, version, build: string) -> string {
	return fmt.bprintf(buf, "%s+%s", version, build)
}

// Whether `version`/`build` is newer than this copy and no check was started for it yet.
update_poll_wants :: proc(cur_version, cur_build, version, build, last_triggered: string) -> bool {
	if len(version) == 0 do return false
	kbuf: [160]u8
	if update_poll_key(kbuf[:], version, build) == last_triggered do return false
	return appcast_version_compare(cur_version, cur_build, version, build) > 0
}

// The automatic update setting: Sparkle's "check automatically" on macOS (SUEnableAutomaticChecks,
// on unless turned off with `defaults`), the desktop updater on Linux and Windows (release
// packages that update themselves or point at a download).
@(private = "file")
update_poll_auto_on :: proc() -> bool {
	when ODIN_OS == .Darwin {
		return diri_os_updater_has_sparkle() && diri_os_updater_auto_checks()
	} else {
		return desk_updater_active()
	}
}

@(private = "file")
update_poll_init :: proc(p: ^Update_Poll) {
	p.inited = true
	p.allowed = analytics_build_allows(UPDATE_POLL_RELEASE, os.get_env("DIRI_UPDATE_POLL", context.temp_allocator))
	url := os.get_env("DIRI_UPDATE_POLL_URL", context.temp_allocator)
	if len(url) == 0 || len(url) >= len(p.url) do url = UPDATE_POLL_URL
	p.url_len = copy(p.url[:len(p.url) - 1], url) // NUL-terminated for the fetch
}

// Once per frame. One compare until an ask is due.
update_poll_tick :: proc(elapsed_sec: f32) {
	when ODIN_TEST do return
	p := &g_update_poll
	if !p.inited do update_poll_init(p)
	if !p.allowed || p.in_flight do return
	if elapsed_sec < UPDATE_POLL_FIRST_S {
		diri_os_request_render_after(f64(UPDATE_POLL_FIRST_S - elapsed_sec) * 1000 + 50)
		return
	}
	active := diri_os_app_is_active()
	edge := active && !p.was_active
	p.was_active = active
	now := diri_now_unix()
	if !update_poll_due(p.last_unix, now, edge) {
		diri_os_request_render_after(f64(p.last_unix + UPDATE_POLL_EVERY_S - now) * 1000 + 50)
		return
	}
	if !update_poll_auto_on() do return // turned off, or Sparkle not loaded yet
	p.last_unix = now
	p.in_flight = true
	diri_os_dispatch_async_bg(update_poll_work, update_poll_done, nil)
}

@(private = "file")
update_poll_work :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	p := &g_update_poll
	p.body_len = 0
	when ODIN_OS == .Darwin {
		n := diri_os_updater_fetch_appcast(cstring(raw_data(p.url[:])), raw_data(p.body[:]), i32(len(p.body)))
		p.body_len = max(n, 0)
	} else {
		url := string(p.url[:p.url_len])
		st, out, _, err := proc_exec(
			os.Process_Desc{command = {DESK_CURL, "-fsS", "--proto", "=https", "--max-time", "15", "-A", "Diri", url}},
			context.temp_allocator,
		)
		if err == nil && st.exited && st.exit_code == 0 && len(out) < len(p.body) do p.body_len = i32(copy(p.body[:], out))
	}
}

@(private = "file")
update_poll_done :: proc "c" (_: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	p := &g_update_poll
	p.in_flight = false
	update_poll_apply(p, &g_app.updater, string(p.body[:p.body_len]))
}

// What an answer starts (main thread). True when it started a check. A body that isn't an answer
// (unreachable, a 503) starts nothing: the updaters' own schedule still runs.
update_poll_apply :: proc(p: ^Update_Poll, u: ^Updater_State, body: string) -> bool {
	a, ok := update_poll_parse(body)
	if !ok do return false
	last := string(p.triggered[:p.trig_len])
	when ODIN_OS == .Darwin {
		if !update_poll_wants(updater_current_version(u), updater_current_build(u), a.version, a.build, last) do return false
		if !diri_os_updater_check_in_background() do return false // Sparkle is busy: the next ask tries again
		p.trig_len = len(update_poll_key(p.triggered[:], a.version, a.build))
	} else {
		if !update_poll_wants(updater_current_version(u), "", a.desktop, "", last) do return false
		desk_check_now()
		if !g_desk.job.busy && g_desk.staged_len == 0 do return false
		p.trig_len = len(update_poll_key(p.triggered[:], a.desktop, ""))
	}
	return true
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_update_poll_due :: proc(t: ^testing.T) {
	T :: i64(1_800_000_000)
	testing.expect(t, update_poll_due(0, T, false), "launch")
	testing.expect(t, !update_poll_due(T, T + 60, false))
	testing.expect(t, !update_poll_due(T, T + 60, true), "coming to the front a minute later")
	testing.expect(t, update_poll_due(T, T + UPDATE_POLL_ACTIVE_S, true), "coming to the front five minutes later")
	testing.expect(t, !update_poll_due(T, T + UPDATE_POLL_ACTIVE_S, false))
	testing.expect(t, update_poll_due(T, T + UPDATE_POLL_EVERY_S, false), "every 15 minutes")
	testing.expect(t, update_poll_due(T, T - 10, false), "the clock went back")
}

@(test)
test_update_poll_parse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a, ok := update_poll_parse(`{"version":"2.0.1","build":"2026121201","desktop":"2.0.1"}`)
	testing.expect(t, ok)
	testing.expect_value(t, a.version, "2.0.1")
	testing.expect_value(t, a.build, "2026121201")
	testing.expect_value(t, a.desktop, "2.0.1")
	a, ok = update_poll_parse(`{"version":"2.1.0"}`)
	testing.expect(t, ok && a.build == "" && a.desktop == "")
	a, ok = update_poll_parse(`{"version":"2.1.0","build":"x y","desktop":"soon"}`)
	testing.expect(t, ok && a.build == "" && a.desktop == "", "odd fields are dropped, not guessed")
	_, ok = update_poll_parse(`{"error":"unavailable"}`)
	testing.expect(t, !ok, "the 503 body")
	_, ok = update_poll_parse(`{"version":"latest"}`)
	testing.expect(t, !ok)
	_, ok = update_poll_parse(`<html>`)
	testing.expect(t, !ok)
	_, ok = update_poll_parse(``)
	testing.expect(t, !ok)
}

@(test)
test_update_poll_wants :: proc(t: ^testing.T) {
	kbuf: [160]u8
	testing.expect(t, update_poll_wants("2.0.1", "2026121201", "2.0.2", "2026121301", ""), "newer")
	testing.expect(t, !update_poll_wants("2.0.1", "2026121201", "2.0.1", "2026121201", ""), "this one")
	testing.expect(t, !update_poll_wants("2.0.2", "2026121301", "2.0.1", "2026121201", ""), "older")
	testing.expect(t, update_poll_wants("2.0.1", "2026121201", "2.0.1", "2026121202", ""), "a rebuild of the same version")
	testing.expect(t, !update_poll_wants("2.0.1", "2026121201", "2.0.2", "2026121301", update_poll_key(kbuf[:], "2.0.2", "2026121301")), "already started a check for it")
	testing.expect(t, update_poll_wants("2.0.1", "2026121201", "2.0.3", "2026121401", update_poll_key(kbuf[:], "2.0.2", "2026121301")), "a later one")
	testing.expect(t, update_poll_wants("2.0.1", "", "2.0.2", "", ""), "desktop: versions only")
	testing.expect(t, !update_poll_wants("2.0.1", "", "", "", ""), "no desktop field")
	testing.expect(t, update_poll_wants("2.0.0-beta.9", "", "2.0.0", "", ""), "a beta to its release")
}
