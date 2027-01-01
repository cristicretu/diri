package diri

// Settings › General › Prevent sleep while running (off by default): while it is on and an agent
// works, the computer doesn't go to sleep on its own. The display still dims and sleeps, and
// closing the lid or choosing Sleep still sleeps.
//
// The daemon holds it, not the app: agents run in the daemon, and they go on after the window is
// closed. One hold for all agents, taken when the first starts working and let go the turn the last
// one stops, the setting goes off, or the daemon ends. Nothing is spawned: an IOKit power assertion
// on macOS, SetThreadExecutionState on Windows; both end with the process if it is killed. Linux
// has no setting yet (HAS_KEEP_AWAKE), so the row isn't shown there.
//
// Cost while off: one bool read per loop turn. While on: a pass over the chats once a second.

import "core:encoding/json"
import "core:strings"
import "core:testing"

KEEP_AWAKE_LOOK_MS :: i64(1000) // how often the running agents are counted while the setting is on

KEEP_AWAKE_SETTING := [Locale][2]string{
	.EN = {"Prevent sleep while running", "Keeps this computer awake while an agent is working. The display can still sleep."},
	.ES = {"Evitar reposo mientras trabaja", "Mantiene el ordenador despierto mientras un agente trabaja. La pantalla puede apagarse."},
	.ZH = {"运行时阻止睡眠", "有代理在工作时，电脑不会自动睡眠。显示器仍可关闭。"},
	.JA = {"実行中はスリープしない", "エージェントの動作中、コンピューターが自動でスリープしないようにします。ディスプレイは消灯します。"},
	.KO = {"실행 중 절전 방지", "에이전트가 작업하는 동안 컴퓨터가 절전 모드로 들어가지 않게 합니다. 화면은 꺼질 수 있습니다."},
}

Keep_Awake_Os :: struct {
	take: proc() -> (token: u32, ok: bool),
	drop: proc(token: u32),
}

Keep_Awake :: struct {
	held:    bool,
	token:   u32,  // the macOS assertion id
	failed:  bool, // the system refused: not asked again until the agents stop or the setting changes
	look_ms: i64,  // next count of the running agents
	os:      Keep_Awake_Os, // tests put fakes here; zero = the real one
}

keep_awake_want :: proc(enabled: bool, running: int) -> bool {
	return enabled && running > 0
}

// Take or let go so the hold matches `want`. Asking twice for the same thing does nothing.
keep_awake_set :: proc(k: ^Keep_Awake, want: bool) {
	os := k.os.take != nil ? k.os : Keep_Awake_Os{keep_awake_os_take, keep_awake_os_drop}
	if !want {
		k.failed = false
		if !k.held do return
		os.drop(k.token)
		k.held, k.token = false, 0
		dlog("keep awake: let go")
		return
	}
	if k.held || k.failed do return
	token, ok := os.take()
	if !ok {
		k.failed = true
		dlog("keep awake: the system refused")
		return
	}
	k.held, k.token = true, token
	dlog("keep awake: holding")
}

// Each loop turn. The setting going off lets go at once; agents are counted once a second.
keep_awake_tick :: proc(d: ^Daemon, now_ms: i64) {
	k := &d.keep_awake
	if !d.state.prefs.keep_awake {
		keep_awake_set(k, false)
		k.look_ms = 0
		return
	}
	if k.look_ms > 0 && now_ms < k.look_ms do return
	k.look_ms = now_ms + KEEP_AWAKE_LOOK_MS
	keep_awake_set(k, keep_awake_want(true, keep_awake_running(d)))
}

// Chats with a turn in flight, here or on a remote host this Mac drives, chats whose turn is over
// while subagents or commands it started still work (live_turns.odin), and agents working in a
// terminal. A shell running a build is not an agent, and neither is a dev server the agent left on:
// a chat where only commands are left doesn't keep the Mac up all night.
keep_awake_running :: proc(d: ^Daemon) -> int {
	n := fam_working_agents() // dterm_family.odin
	for &th in d.state.threads do if th.running || (th.background && !th.only_commands && !th.only_scheduled) do n += 1
	return n
}

// ── The system's half ───────────────────────────────────────────────────────

when ODIN_OS == .Darwin {
	foreign import keep_awake_iokit "system:IOKit.framework"
	foreign import keep_awake_cf "system:CoreFoundation.framework"

	@(default_calling_convention = "c")
	foreign keep_awake_iokit {
		IOPMAssertionCreateWithName :: proc(type: rawptr, level: u32, name: rawptr, id: ^u32) -> i32 ---
		IOPMAssertionRelease :: proc(id: u32) -> i32 ---
	}
	@(default_calling_convention = "c")
	foreign keep_awake_cf {
		CFStringCreateWithCString :: proc(alloc: rawptr, s: cstring, encoding: u32) -> rawptr ---
		CFRelease :: proc(cf: rawptr) ---
	}

	@(private = "file")
	CF_UTF8 :: u32(0x08000100)
	@(private = "file")
	IOPM_ON :: u32(255)

	keep_awake_os_take :: proc() -> (u32, bool) {
		// kIOPMAssertionTypePreventUserIdleSystemSleep; the name is what `pmset -g assertions` shows.
		type := CFStringCreateWithCString(nil, "PreventUserIdleSystemSleep", CF_UTF8)
		name := CFStringCreateWithCString(nil, "Diri: an agent is working", CF_UTF8)
		defer if type != nil do CFRelease(type)
		defer if name != nil do CFRelease(name)
		if type == nil || name == nil do return 0, false
		id: u32
		ok := IOPMAssertionCreateWithName(type, IOPM_ON, name, &id) == 0 // before `id` is read
		return id, ok
	}

	keep_awake_os_drop :: proc(id: u32) {
		_ = IOPMAssertionRelease(id)
	}
} else when ODIN_OS == .Windows {
	foreign import keep_awake_kernel32 "system:Kernel32.lib"

	@(default_calling_convention = "system")
	foreign keep_awake_kernel32 {
		SetThreadExecutionState :: proc(flags: u32) -> u32 ---
	}

	@(private = "file")
	ES_SYSTEM_REQUIRED :: u32(0x00000001)
	@(private = "file")
	ES_CONTINUOUS :: u32(0x80000000)

	// Per thread: the daemon's loop takes and lets go on its own thread.
	keep_awake_os_take :: proc() -> (u32, bool) {
		return 0, SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED) != 0
	}

	keep_awake_os_drop :: proc(_: u32) {
		_ = SetThreadExecutionState(ES_CONTINUOUS)
	}
} else {
	keep_awake_os_take :: proc() -> (u32, bool) {return 0, false}
	keep_awake_os_drop :: proc(_: u32) {}
}

// ── Tests ───────────────────────────────────────────────────────────────────
// A fake system: no real assertion is taken.

@(private = "file")
g_ka_fake: struct {
	takes, drops, next: u32,
	live:   int,
	refuse: bool,
}

@(private = "file")
ka_fake :: proc() -> Keep_Awake_Os {
	g_ka_fake = {next = 40}
	take :: proc() -> (u32, bool) {
		g_ka_fake.takes += 1
		if g_ka_fake.refuse do return 0, false
		g_ka_fake.next += 1
		g_ka_fake.live += 1
		return g_ka_fake.next, true
	}
	drop :: proc(id: u32) {
		g_ka_fake.drops += 1
		g_ka_fake.live -= 1
	}
	return {take, drop}
}

@(test)
test_keep_awake_wants_the_setting_and_a_running_agent :: proc(t: ^testing.T) {
	testing.expect(t, !keep_awake_want(false, 0))
	testing.expect(t, !keep_awake_want(false, 3), "off: agents running don't matter")
	testing.expect(t, !keep_awake_want(true, 0), "on, nothing running")
	testing.expect(t, keep_awake_want(true, 1))
	def := store_prefs_default()
	defer store_prefs_destroy(&def)
	testing.expect(t, !def.keep_awake, "off by default")
	testing.expect(t, HAS_KEEP_AWAKE == (ODIN_OS == .Darwin || ODIN_OS == .Windows))
}

@(test)
test_keep_awake_takes_once_and_lets_go_once :: proc(t: ^testing.T) {
	k := Keep_Awake{os = ka_fake()}
	keep_awake_set(&k, false)
	testing.expect_value(t, g_ka_fake.drops, 0) // nothing held: nothing to let go
	keep_awake_set(&k, true)
	keep_awake_set(&k, true)
	testing.expect_value(t, g_ka_fake.takes, 1)
	testing.expect(t, k.held && k.token == 41)
	keep_awake_set(&k, false)
	keep_awake_set(&k, false)
	testing.expect_value(t, g_ka_fake.drops, 1)
	testing.expect(t, !k.held && k.token == 0 && g_ka_fake.live == 0)
	keep_awake_set(&k, true)
	testing.expect(t, k.held && k.token == 42, "a new hold the next time")
	keep_awake_set(&k, false)
	testing.expect_value(t, g_ka_fake.live, 0)
}

@(test)
test_keep_awake_refused_is_not_asked_every_turn :: proc(t: ^testing.T) {
	k := Keep_Awake{os = ka_fake()}
	g_ka_fake.refuse = true
	keep_awake_set(&k, true)
	keep_awake_set(&k, true)
	testing.expect_value(t, g_ka_fake.takes, 1)
	testing.expect(t, !k.held)
	keep_awake_set(&k, false)
	testing.expect_value(t, g_ka_fake.drops, 0)
	g_ka_fake.refuse = false
	keep_awake_set(&k, true)
	testing.expect(t, k.held, "asked again once the agents stopped and started")
	keep_awake_set(&k, false)
}

@(test)
test_keep_awake_follows_the_daemons_chats :: proc(t: ^testing.T) {
	d: Daemon
	d.keep_awake.os = ka_fake()
	append(&d.state.threads, Store_Thread{}, Store_Thread{})
	defer delete(d.state.threads)
	now := i64(10_000)

	keep_awake_tick(&d, now)
	testing.expect(t, !d.keep_awake.held, "off by default")
	d.state.threads[0].running = true
	keep_awake_tick(&d, now)
	testing.expect(t, !d.keep_awake.held && g_ka_fake.takes == 0, "a running chat alone doesn't hold it")

	d.state.prefs.keep_awake = true
	keep_awake_tick(&d, now)
	testing.expect(t, d.keep_awake.held, "on, and a chat is running")
	d.state.threads[1].running = true
	d.state.threads[0].running = false
	keep_awake_tick(&d, now + KEEP_AWAKE_LOOK_MS)
	testing.expect(t, d.keep_awake.held && g_ka_fake.takes == 1, "another chat carries it on")

	d.state.threads[1].running = false
	keep_awake_tick(&d, now + KEEP_AWAKE_LOOK_MS + 10)
	testing.expect(t, d.keep_awake.held, "counted once a second")
	keep_awake_tick(&d, now + 2 * KEEP_AWAKE_LOOK_MS)
	testing.expect(t, !d.keep_awake.held && g_ka_fake.drops == 1, "the last one stopped")

	d.state.threads[0].running = true
	keep_awake_tick(&d, now + 3 * KEEP_AWAKE_LOOK_MS)
	testing.expect(t, d.keep_awake.held)
	d.state.prefs.keep_awake = false
	keep_awake_tick(&d, now + 3 * KEEP_AWAKE_LOOK_MS + 1)
	testing.expect(t, !d.keep_awake.held, "turned off mid-run: let go at once")
	d.state.prefs.keep_awake = true
	keep_awake_tick(&d, now + 3 * KEEP_AWAKE_LOOK_MS + 2)
	testing.expect(t, d.keep_awake.held, "turned on mid-run: held at once")

	// The turn is over but a subagent still works: held. Only a dev server left on: let go.
	d.state.threads[0].running = false
	d.state.threads[0].background = true
	keep_awake_tick(&d, now + 5 * KEEP_AWAKE_LOOK_MS) // past the last count's second
	testing.expect(t, d.keep_awake.held, "background work after the turn holds it")
	d.state.threads[0].only_commands = true
	keep_awake_tick(&d, now + 6 * KEEP_AWAKE_LOOK_MS)
	testing.expect(t, !d.keep_awake.held, "a server left on doesn't")
	d.state.threads[0].background, d.state.threads[0].only_commands = false, false

	keep_awake_set(&d.keep_awake, false) // the daemon's end
	testing.expect_value(t, g_ka_fake.live, 0)
	testing.expect_value(t, g_ka_fake.takes, g_ka_fake.drops)
}

@(test)
test_keep_awake_setting_is_saved_and_read_back :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	read :: proc(text: string, into: bool) -> bool {
		v, err := json.parse(transmute([]u8)text, allocator = context.temp_allocator)
		if err != .None do return !into
		p := Store_Prefs{keep_awake = into}
		store_prefs_from_json(v.(json.Object), &p)
		defer store_prefs_destroy(&p)
		return p.keep_awake
	}
	for on in ([]bool{true, false}) {
		p := Store_Prefs{keep_awake = on}
		sb := strings.builder_make(context.temp_allocator)
		json_write_prefs(&sb, &p)
		text := strings.to_string(sb)
		testing.expect(t, strings.contains(text, on ? `"keep_awake":true` : `"keep_awake":false`), "off is written too: save_prefs merges")
		testing.expect_value(t, read(text, !on), on)
	}
	testing.expect(t, !read(`{"alerts_on":true}`, false), "prefs from before the setting: off")
}
