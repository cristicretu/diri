package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// phone_schedules.odin: what the phone's schedule list says and changes, against a daemon of its own.

@(private = "file")
scratch :: proc(name: string) -> string {
	dir := fmt.aprintf("%s/diri-%s-%d", strings.trim_right(os.get_env("TMPDIR", context.temp_allocator), "/"), name, os.get_pid())
	os.remove_all(dir)
	_ = os.make_directory(dir)
	return dir
}

@(private = "file")
scratch_end :: proc(dir: string) {
	os.remove_all(dir)
	delete(dir)
}

@(private = "file")
launch :: proc(d: ^Daemon, tidx: int, s: ^Schedule) {
	th := &d.state.threads[tidx]
	th.running = true
	append(&th.messages, Store_Message{from_user = true, text = strings.clone(s.prompt)})
}

@(private = "file")
tokyo :: proc(t: i64, _: rawptr) -> i64 {return 9 * 3600}

@(private = "file")
daemon_new :: proc(dir: string, now: i64) -> ^Daemon {
	d := new(Daemon)
	d.listen_fd = -1
	store_state_init(&d.state)
	d.state_path = fmt.aprintf("%s/state.json", dir)
	d.schedules.now_override = now
	d.schedules.zone = Sched_Zone{offset = tokyo}
	sched_engine_init(&d.schedules, fmt.tprintf("%s/journal", dir), "")
	d.schedules.launch_hook = launch
	d.schedules.no_fsync = true
	append(&d.state.groups, Store_Group{name = strings.clone("app"), path = strings.clone("/src/app")}, Store_Group{name = strings.clone("site"), path = strings.clone("/src/site")})
	return d
}

@(private = "file")
daemon_free :: proc(d: ^Daemon) {
	sched_engine_destroy(&d.schedules)
	store_state_destroy(&d.state)
	delete(d.state_path)
	delete(d.clients)
	free(d)
}

@(private = "file")
call :: proc(t: ^testing.T, method, path: string, body := "", want := 200, loc := #caller_location) -> json.Object {
	res := phone_test_dispatch(method, path, body)
	testing.expect_value(t, res.status, want, loc)
	v, err := json.parse(res.body[:], allocator = context.temp_allocator)
	testing.expect_value(t, err, json.Error.None, loc)
	o, _ := v.(json.Object)
	return o
}

@(private = "file")
nth :: proc(o: json.Object, i: int, key := "schedules") -> json.Object {
	a, _ := o[key].(json.Array)
	if i >= len(a) do return nil
	r, _ := a[i].(json.Object)
	return r
}

@(test)
test_phone_schedules_make_edit_run_delete :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("schedules")
	defer scratch_end(dir)
	// Wed, Dec 30, 23:00 UTC: already Thursday 8:00 in Tokyo, where this Mac is.
	now := sched_days_from_civil(2026, 12, 30) * 86400 + 23 * 3600
	d := daemon_new(dir, now)
	defer daemon_free(d)
	pump := test_pump_start(d)
	defer test_pump_stop(pump)
	list := &d.schedules.list

	o := call(t, "GET", "/api/schedules")
	testing.expect_value(t, json_obj_str(o, "today", ""), "2026-12-31")
	testing.expect_value(t, json_obj_int(o["zone"].(json.Object), "offset", 0), 9 * 3600)

	// New. The phone gives the Mac's wall clock; asking twice makes one.
	new_ := fmt.tprintf(`{{"id":"p-1","prompt":"  Check CI  ","project":"/src/app","model":"%s","when":{{"repeat":"weekdays","minute":540}}}}`, model_catalog_slice()[0].id)
	for _ in 0 ..< 2 do o = call(t, "POST", "/api/schedules", new_)
	testing.expect_value(t, len(list), 1)
	s := nth(o, 0)
	testing.expect_value(t, json_obj_str(s, "id", ""), "p-1")
	testing.expect_value(t, json_obj_str(s, "name", ""), "Check CI")
	testing.expect_value(t, json_obj_str(s, "rule", ""), "Every weekday at 9:00")
	testing.expect_value(t, json_obj_str(s, "next", ""), "today 9:00")
	testing.expect_value(t, json_obj_str(s, "project", ""), "app")
	testing.expect_value(t, json_obj_str(s, "projectID", ""), "/src/app")
	testing.expect_value(t, list[0].next_due, now + 3600)
	testing.expect_value(t, list[0].cwd, "/src/app")

	// What the phone doesn't show survives an edit that doesn't name it.
	list[0].extra_args = strings.clone("--verbose")
	list[0].gate_script = strings.clone("git diff --quiet")
	list[0].gate_timeout_s = 40
	list[0].wake_mac = true
	o = call(t, "POST", "/api/schedules/p-1", `{"name":"CI"}`)
	testing.expect_value(t, list[0].name, "CI")
	testing.expect_value(t, list[0].prompt, "Check CI")
	testing.expect_value(t, list[0].extra_args, "--verbose")
	testing.expect_value(t, list[0].gate_script, "git diff --quiet")
	testing.expect_value(t, list[0].gate_timeout_s, 40)
	testing.expect(t, list[0].wake_mac)
	testing.expect_value(t, json_obj_int(nth(o, 0), "checkSeconds", 0), 40)

	// Once: a day and a minute of the Mac's clock.
	o = call(t, "POST", "/api/schedules/p-1", `{"when":{"repeat":"once","day":"2027-01-02","minute":615}}`)
	testing.expect_value(t, list[0].rule.at, sched_days_from_civil(2027, 1, 2) * 86400 + 615 * 60 - 9 * 3600)
	w := nth(o, 0)["when"].(json.Object)
	testing.expect_value(t, json_obj_str(w, "repeat", ""), "once")
	testing.expect_value(t, json_obj_str(w, "day", ""), "2027-01-02")
	testing.expect_value(t, json_obj_int(w, "minute", 0), 615)

	// Refused, and nothing changed.
	bad := [?][2]string{
		{`{"when":{"repeat":"once","day":"2026-12-31","minute":60}}`, "That time has passed."},
		{`{"when":{"repeat":"once","day":"2027-02-30","minute":60}}`, "That isn't a date."},
		{`{"when":{"repeat":"chosen","days":0,"minute":60}}`, "Choose at least one day."},
		{`{"when":{"repeat":"chosen","days":255,"minute":60}}`, "Choose at least one day."},
		{`{"when":{"repeat":"daily","minute":1440}}`, "That isn't a time."},
		{`{"when":{"repeat":"interval","every":4,"unit":"minutes"}}`, "Choose between 5 minutes and 7 days."},
		{`{"when":{"repeat":"interval","every":169,"unit":"hours"}}`, "Choose between 5 minutes and 7 days."},
		{`{"when":{"repeat":"keep","minute":1}}`, "say when it runs"},
		{`{"prompt":"  "}`, "Write a prompt first."},
		{`{"model":"no-such-model-9"}`, "that model isn't available on your Mac"},
	}
	for c in bad do testing.expect_value(t, json_obj_str(call(t, "POST", "/api/schedules/p-1", c[0], 400), "error", ""), c[1])
	_ = call(t, "POST", "/api/schedules/p-1", `{"project":"/etc"}`, 409)
	_ = call(t, "POST", "/api/schedules", `{"id":"../x","prompt":"a","when":{"repeat":"daily","minute":1}}`, 400)
	_ = call(t, "POST", "/api/schedules", `{"id":"p-2","prompt":"a"}`, 400)
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, list[0].rule.kind, Sched_Kind.Once)

	// Another project leaves the host of the old one.
	list[0].host = strings.clone("forge")
	list[0].remote_cwd = strings.clone("~/app")
	o = call(t, "POST", "/api/schedules/p-1", `{"project":"/src/site"}`)
	testing.expect_value(t, list[0].host, "")
	testing.expect_value(t, list[0].remote_cwd, "")
	testing.expect_value(t, list[0].cwd, "/src/site")
	testing.expect_value(t, list[0].group_idx, 1)

	// Run now: the same tap twice is one run, another tap waits for it.
	o = call(t, "POST", "/api/schedules/p-1/run", `{"run":"tap-1"}`)
	session := json_obj_str(o, "session", "")
	testing.expect(t, len(session) > 0)
	o = call(t, "POST", "/api/schedules/p-1/run", `{"run":"tap-1"}`)
	testing.expect_value(t, json_obj_str(o, "session", ""), session)
	testing.expect_value(t, len(list[0].runs), 1)
	testing.expect(t, json_obj_bool(nth(o, 0), "working", false))
	testing.expect_value(t, json_obj_str(call(t, "POST", "/api/schedules/p-1/run", `{"run":"tap-2"}`, 409), "error", ""), "The last run is still working")
	_ = call(t, "POST", "/api/schedules/p-1/run", `{}`, 400)

	// The run ends badly; opening it marks it read.
	ti := store_find_thread(&d.state, session)
	d.state.threads[ti].running = false
	d.state.threads[ti].last_error = strings.clone("No such branch")
	sched_check_finished(d, now + 60)
	o = call(t, "GET", "/api/schedules")
	testing.expect(t, json_obj_bool(nth(o, 0), "failed", false))
	rn := nth(nth(o, 0), 0, "runs")
	testing.expect_value(t, json_obj_str(rn, "id", ""), "tap-1")
	testing.expect_value(t, json_obj_str(rn, "words", ""), "No such branch")
	testing.expect_value(t, json_obj_str(rn, "session", ""), session)
	testing.expect(t, !json_obj_bool(rn, "seen", true))
	o = call(t, "POST", "/api/schedules/p-1/seen", `{"run":"tap-1"}`)
	testing.expect(t, json_obj_bool(nth(nth(o, 0), 0, "runs"), "seen", false))

	// The first tap's retry, after a restart of the daemon, still finds its run.
	again: Sched_Engine
	again.now_override, again.zone, again.no_fsync = now + 100, d.schedules.zone, true
	sched_engine_init(&again, fmt.tprintf("%s/journal", dir), "")
	testing.expect(t, len(again.list) == 1 && sched_find_run(&again.list[0], "tap-1") >= 0)
	sched_engine_destroy(&again)

	// Paused, and a schedule Diri 1.0 still has asks first.
	o = call(t, "POST", "/api/schedules/p-1/set", `{"paused":true,"wakeMac":false}`)
	testing.expect(t, list[0].paused && !list[0].wake_mac)
	testing.expect(t, !("next" in nth(o, 0)))
	delete(list[0].note)
	list[0].note = strings.clone(D1_NOTE_RUNNING)
	o = call(t, "POST", "/api/schedules/p-1/set", `{"paused":false}`, 409)
	testing.expect_value(t, json_obj_str(o, "code", ""), "diri1")
	testing.expect(t, list[0].paused)
	_ = call(t, "POST", "/api/schedules/p-1/set", `{"paused":false,"both":true}`)
	testing.expect(t, !list[0].paused)

	// Deleting twice is fine; anything else on a gone schedule isn't.
	for _ in 0 ..< 2 do _ = call(t, "POST", "/api/schedules/p-1/delete", "{}")
	testing.expect_value(t, len(list), 0)
	_ = call(t, "POST", "/api/schedules/p-1", `{"name":"x"}`, 404)
	_ = call(t, "POST", "/api/schedules/p-1/run", `{"run":"tap-3"}`, 404)
	_ = call(t, "POST", "/api/schedules/p-1/explode", `{}`, 404)
}

// A rule the phone can't say is shown in words and stays when the rest is edited.
@(test)
test_phone_schedules_keep_a_rule_they_cannot_say :: proc(t: ^testing.T) {
	sync.mutex_guard(&g_phone_test_mu)
	defer free_all(context.temp_allocator)
	dir := scratch("schedkeep")
	defer scratch_end(dir)
	d := daemon_new(dir, sched_days_from_civil(2026, 12, 30) * 86400)
	defer daemon_free(d)
	daemon_handle_client_line(d, -1, `{"op":"sched_upsert","rule":{"kind":"interval","every":60,"mins":"0,25,50","hours":261632},"prompt":"Look","new_id":"mac-1"}`)
	if !testing.expect_value(t, len(d.schedules.list), 1) do return
	pump := test_pump_start(d)
	defer test_pump_stop(pump)
	rule := d.schedules.list[0].rule
	id := d.schedules.list[0].id
	o := call(t, "GET", "/api/schedules")
	testing.expect_value(t, json_obj_str(nth(o, 0)["when"].(json.Object), "repeat", ""), "keep")
	_ = call(t, "POST", fmt.tprintf("/api/schedules/%s", id), `{"prompt":"Look twice"}`)
	testing.expect_value(t, d.schedules.list[0].rule, rule)
	testing.expect_value(t, d.schedules.list[0].prompt, "Look twice")
}

@(test)
test_phone_zone_name :: proc(t: ^testing.T) {
	n := phone_zone_name()
	testing.expect(t, !strings.has_prefix(n, "/") && !strings.contains(n, "zoneinfo"))
}
