package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "../sysport/posix"
import "core:testing"

// What was sent or answered on the phone arriving in the open chat (phone_hand.odin): the curves, the
// knock, what the daemon says, and all of it through the real app_frame (headless Metal).

@(private = "file")
Pt :: struct {
	quads: [^]Quad,
	qcap:  i32,
	qc:    i32,
	bg:    [4]f32,
	more:  bool, // the last frame asked for another
}
@(private = "file")
g_pt: Pt
@(private = "file")
g_pt_cues: [dynamic]Alert_Sound_Cue
@(private = "file")
g_pt_covered, g_pt_active, g_pt_muted: bool

@(private = "file")
pt_frame :: proc() {
	dark: bool
	ime: [4]f32
	diri_os_headless_frame_tick()
	g_pt.more = app_frame(nil, 0, 1280, 800, 1.0 / 60, g_pt.quads, g_pt.qcap, &g_pt.qc, &g_pt.bg, &dark, &ime)
}

@(private = "file")
pt_settle :: proc(n := 20) {for _ in 0 ..< n do pt_frame()}

@(private = "file")
pt_live_frame :: proc(dt: f32) -> (ms: f64, wants_more: bool) {
	pt_frame()
	return 0, g_pt.more
}

// How many frames `s` seconds may take.
@(private = "file")
pt_frames :: proc(s: f32) -> int {return int(s * 60) + 3}

@(private = "file")
pt_rims :: proc() -> (n: int) {
	for q in g_pt.quads[:g_pt.qc] do if q.kind == BREATH_KIND do n += 1
	return
}

// Chats a (open) and b. `msgs` follow a's first turn; `extra` is a's further fields.
@(private = "file")
pt_push :: proc(home: string, msgs := "", extra := "") {
	line := fmt.tprintf(`{{"ev":"state","state":{{"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[{{"id":"s-a","group_idx":0,"title":"Fix the login race","cwd":"%s/parser","model_id":"claude-opus-5-5","last_provider":"claude","running":true,"updated_at":%d,"messages":[{{"from_user":true,"jid":"m-0","text":"Fix the login race"}},{{"jid":"m-1","text":"The session cookie expired first."}}%s]%s}},{{"id":"s-b","group_idx":0,"title":"Retry on 429","cwd":"%s/parser","model_id":"claude-opus-5-5","last_provider":"claude","updated_at":%d,"messages":[]}}]}}}}`, home, home, diri_now_unix(), msgs, extra, home, diri_now_unix() - 60)
	_ = daemon_client_apply_line(&g_app.client, line)
}

@(private = "file")
pt_tell :: proc(line: string) {_ = daemon_client_apply_line(&g_app.client, line)} // as its socket reader would

@(private = "file")
pt_arrived :: proc(jid: string, tid := "s-a") {pt_tell(fmt.tprintf(`{{"ev":"phone_row","action":"arrived","id":"%s","msg":"%s"}}`, tid, jid))}

@(private = "file")
pt_answered :: proc(item, picks: string, tid := "s-a") {pt_tell(fmt.tprintf(`{{"ev":"phone_row","action":"answered","id":"%s","item":"%s","picks":[%s]}}`, tid, item, picks))}

@(private = "file")
pt_add :: proc(msgs: ^string, jid, text: string) {
	old := msgs^
	msgs^ = fmt.aprintf(`%s,{{"from_user":true,"jid":"%s","text":"%s"}}`, old, jid, text)
	delete(old)
}

@(private = "file")
pt_fresh :: proc() {
	pt_settle(90)
	phone_hand_reset()
	clear(&g_pt_cues)
}

@(private = "file")
pt_with_bridge :: proc() -> (old: Notify_Bridge, had: bool) {
	old, had = g_alerts.bridge, g_alerts.has_bridge
	_ = alert_bridge(&g_alerts)
	b := &g_alerts.bridge
	b^ = fake_notify_bridge()
	b.play_cue = proc(cue: Alert_Sound_Cue) {append(&g_pt_cues, cue)}
	b.window_seen = proc() -> bool {return !g_pt_covered}
	b.app_active = proc() -> bool {return g_pt_active}
	b.sound_off = proc() -> bool {return g_pt_muted}
	return
}

@(test)
test_phone_hand_curves :: proc(t: ^testing.T) {
	last := f32(1e9)
	for i in 0 ..= 60 {
		dy, a := phone_hand_pose(f32(i) / 60 * PH_DUR, 100, false)
		testing.expect(t, dy <= last + 1e-3 && dy >= -1e-3, "comes up without going past its place")
		testing.expect(t, a >= 0 && a <= 1)
		last = dy
		sy, sa := phone_hand_pose(f32(i) / 60 * PH_DUR, 100, true)
		testing.expect(t, sy == 0 && sa >= 0 && sa <= 1, "Reduce Motion: no travel")
	}
	dy, a := phone_hand_pose(0, 100, false)
	testing.expect(t, abs(dy - 100) < 1e-3 && a == 0)
	dy, a = phone_hand_pose(PH_DUR, 100, false)
	testing.expect(t, abs(dy) < 1e-3 && a == 1)
	_, a = phone_hand_pose(PH_DUR_STILL, 100, true)
	testing.expect_value(t, a, f32(1))

	testing.expect_value(t, phone_hand_light(0), f32(0))
	testing.expect(t, phone_hand_light(0.32) > 0.9, "brightest as it lands")
	testing.expect(t, phone_hand_light(PH_DUR_LIGHT) < 1e-4, "gone when it is let go")

	_, a = phone_hand_card_pose(PH_CARD_HOLD, false)
	testing.expect_value(t, a, f32(1))
	dy, a = phone_hand_card_pose(PH_CARD_HOLD + PH_CARD_OUT, false)
	testing.expect(t, a < 1e-4 && abs(dy - PH_CARD_SINK) < 1e-3)
	dy, _ = phone_hand_card_pose(PH_CARD_HOLD + PH_CARD_OUT, true)
	testing.expect_value(t, dy, f32(0))
}

@(test)
test_phone_hand_knock_sound :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	peak :: proc(pcm: []f32) -> (p: f32) {
		for s in pcm do p = max(p, abs(s))
		return
	}
	for v in Notify_Voice {
		pcm, dur := notify_synth_knock(v, 0)
		p := peak(pcm)
		testing.expect(t, dur < 0.5 && p > 0.05 && p <= 0.25, "short and quiet")
		needs, _ := notify_synth_render({voice = v, kind = .Needs_Input})
		testing.expectf(t, p < peak(needs), "%v: quieter than an agent that needs you (%v, %v)", v, p, peak(needs))
		n := len(pcm)
		testing.expect(t, abs(pcm[0]) < 0.005 && abs(pcm[n - 1]) < 0.005 && abs(pcm[n - 2]) < 0.005, "no clicks")
		// Two knocks: loud, quieter just before the second, loud again.
		at := proc(pcm: []f32, s: f32) -> (m: f32) {
			i := int(s * NOTIFY_SYNTH_RATE) * 2
			for x in pcm[i:i + NOTIFY_SYNTH_RATE / 100 * 2] do m = max(m, abs(x))
			return
		}
		one, gap, two := max(at(pcm, 0.01), at(pcm, 0.02)), at(pcm, 0.10), max(at(pcm, 0.115), at(pcm, 0.125))
		testing.expectf(t, gap < one * 0.7 && gap < two * 0.7, "%v: two knocks (%v %v %v)", v, one, gap, two)
	}
}

@(test)
test_phone_hand_daemon_tells_first :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu)
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	sv: [2]posix.FD
	if !testing.expect(t, posix.socketpair(.UNIX, .STREAM, .IP, &sv) == .OK) do return
	defer {posix.close(sv[0]); posix.close(sv[1])}
	diri_fd_set_blocking(i32(sv[0]), 0)
	diri_fd_set_blocking(i32(sv[1]), 0)
	d: Daemon
	defer {store_state_destroy(&d.state); delete(d.clients)}
	phone_hand_tell_message(&d, "t-1", "m-1") // no app: nothing to tell, nothing breaks
	append(&d.clients, Daemon_Client_Conn{fd = i32(sv[0]), is_app = true})
	phone_hand_tell_message(&d, "t-1", `m-"1`)
	phone_hand_tell_answer(&d, "t-1", "q-1", {"Lint, Tests", `Say "no"`})
	testing.expect_value(t, ac_drain(i32(sv[1])), `{"ev":"phone_row","action":"arrived","id":"t-1","msg":"m-\"1"}` + "\n" + `{"ev":"phone_row","action":"answered","id":"t-1","item":"q-1","picks":["Lint, Tests","Say \"no\""]}` + "\n")

	// An approval: the app hears which one and what was decided before the request goes.
	th := Store_Thread{id = strings.clone("t-1"), title = strings.clone("x")}
	append(&th.tool_approvals, Tool_Approval{id = strings.clone("ap-1"), tool = strings.clone("Bash"), msg_idx = 1, created_at = diri_now_unix()})
	append(&d.state.threads, th)
	act := Phone_Chat_Do{tid = "t-1", op = .Approve, item = "gone", decision = "allow"}
	phone_chat_do(&d, &act)
	testing.expect_value(t, ac_drain(i32(sv[1])), "") // one that isn't there says nothing
	act = {tid = "t-1", op = .Approve, item = "ap-1", decision = "deny"}
	phone_chat_do(&d, &act)
	testing.expect(t, act.done)
	testing.expect(t, strings.has_prefix(ac_drain(i32(sv[1])), `{"ev":"phone_row","action":"answered","id":"t-1","item":"ap-1","picks":["deny"]}` + "\n"))
}

@(private = "file")
PT_ASK :: `,"pending_ask":{"id":"q-1","provider":"claude","tool_use_id":"tu","msg_idx":1,"questions":[{"question":"Which checks?","header":"Checks","multiSelect":true,"options":[{"label":"Lint"},{"label":"Tests"},{"label":"Build"}]}]}`

@(private = "file")
pt_approval :: proc(id: string) -> string {
	return fmt.tprintf(`,"tool_approvals":[{{"id":"%s","tool":"Bash","title":"Run a command","detail":"npm test","rule":"Always allow npm test","msg_idx":1,"at":1}}]`, id)
}

@(test)
test_phone_hand_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_dterm_test_mu) // swaps HOME and app-wide state: one at a time
	defer sync.mutex_unlock(&g_dterm_test_mu)
	defer free_all(context.temp_allocator)
	context.allocator = runtime.default_allocator()
	saved := test_home_save()
	defer test_home_restore(saved)
	home := fmt.aprintf("%s/../build/test-homes/phone-hand-%d", #directory, os.get_pid())
	wl_remove_tree(home)
	_ = os.make_directory_all(fmt.tprintf("%s/.diri-odin", home))
	_ = os.make_directory_all(fmt.tprintf("%s/parser", home))
	defer {wl_remove_tree(home); delete(home)}
	diri_os_wake_owner_only(true)
	os.set_env("HOME", home)
	peer: i32 = -1
	g_marks_still, g_marks_still_fixed = false, true
	fake: Fake_Notify
	g_fake_notify = &fake
	old_bridge, had_bridge := pt_with_bridge()
	old_notify, old_alerts, old_season := g_app.notify, g_app.alerts_on, g_welcome_headless
	g_welcome_headless = true // no snow in December
	defer {
		ac_disconnect(&g_app.client, peer)
		diri_os_wake_owner_only(false)
		phone_hand_reset()
		delete(g_pt_cues)
		g_pt_cues = {}
		g_alerts.bridge, g_alerts.has_bridge = old_bridge, had_bridge
		g_fake_notify = nil
		fake_notify_destroy(&fake)
		g_app.notify, g_app.alerts_on, g_welcome_headless = old_notify, old_alerts, old_season
		store_state_destroy(&g_app.client.state)
		g_app.client.state = {}
		g_app.client.has_state = false
		g_app.dark_mode = true
		for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
		delete(g_app.ui_view.entries)
		g_app.ui_view = {}
		g_marks_still, g_marks_still_fixed = false, false
	}
	if !testing.expect(t, diri_os_headless_init(2.0, 1.0), "Metal headless") do return
	g_pt.quads = diri_os_headless_quad_buf(&g_pt.qcap)
	store_state_destroy(&g_app.client.state)
	path := fmt.tprintf("%s/.diri-odin/state.json", home)
	first := fmt.tprintf(`{{"version":1,"prefs":{{"onboarding_completed":true,"dark_mode":true,"ui_zoom":1.0,"sidebar_width":260.0,"default_model":"claude-opus-5-5","last_active_thread_id":"s-a"}},"groups":[{{"name":"parser","path":"%s/parser"}}],"threads":[]}}`, home)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)first) == nil) do return
	for k in g_app.ui_view.entries do delete(k, runtime.heap_allocator())
	delete(g_app.ui_view.entries)
	app_init()
	if !testing.expect(t, store_state_load(path, &g_app.client.state)) do return
	g_app.client.has_state = true
	sync_app_from_daemon(&g_app)
	g_app.onboarding.active = false
	g_app.ui_view.path = ""
	g_perm_ui.sent_len = 0
	peer = ac_connect(&g_app.client)
	if !testing.expect(t, peer >= 0, "socketpair") do return
	pt_push(home)
	pt_settle(4)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))
	pt_settle(90)
	if !testing.expect_value(t, app_active_thread_id(&g_app), "s-a") do return
	g_app.alerts_on = true
	g_app.notify = {sounds = {notify_sound_choice(NOTIFY_SOUND_NAMES[Notify_Voice.Rosewood]), 0, 0}}
	phone_hand_reset()

	// A message sent here, or one nobody was told of: just there, and silent.
	msgs: string // each frame empties the temp allocator
	defer delete(msgs)
	pt_add(&msgs, "m-2", "And the signup page")
	pt_push(home, msgs)
	pt_frame()
	testing.expect(t, pt_rims() == 0 && len(g_pt_cues) == 0)
	pt_fresh()

	// One from the phone: told first, nothing until the daemon shows it, then up into its place.
	pt_arrived("m-3")
	pt_frame()
	testing.expect(t, g_ph.n == 1 && !g_ph.list[0].shown && len(g_pt_cues) == 0)
	pt_add(&msgs, "m-3", "Check the reset page too")
	pt_push(home, msgs)
	pt_frame()
	h := &g_ph.list[0]
	testing.expect(t, h.shown && h.rise >= PH_RISE_MIN && h.rise <= PH_RISE_MAX)
	testing.expect_value(t, len(g_pt_cues), 1)
	if len(g_pt_cues) == 1 do testing.expect(t, g_pt_cues[0].knock && g_pt_cues[0].name == NOTIFY_SOUND_NAMES[Notify_Voice.Rosewood])
	y0, last := h.br.y, h.br.y
	lit, frames := 0, 1
	for ; h.on && frames < 120; frames += 1 {
		testing.expect(t, g_pt.more, "it asks for its own frames")
		pt_frame()
		lit = max(lit, pt_rims())
		testing.expect(t, h.br.y <= last + 1.5, "always on its way up")
		last = h.br.y
	}
	testing.expect_value(t, lit, 1)
	testing.expect(t, y0 - last > PH_RISE_MIN * 0.8, "it came up")
	testing.expectf(t, frames <= int(PH_DUR_LIGHT * 60) + 3, "over in under a second (%d frames)", frames)
	testing.expect(t, g_ph.n == 0 && len(g_pt_cues) == 1)
	pt_settle(3)
	testing.expect_value(t, pt_rims(), 0)
	pt_fresh()

	// The same message again, one for a chat that isn't open, one under a covered window, and one the
	// daemon is late with: all just there.
	pt_arrived("m-9", "s-b")
	pt_frame()
	testing.expect_value(t, g_ph.n, 0)
	g_pt_covered = true
	pt_arrived("m-4")
	pt_frame()
	testing.expect_value(t, g_ph.n, 0)
	g_pt_covered = false
	pt_arrived("m-4")
	pt_frame()
	testing.expect_value(t, g_ph.n, 1)
	g_ph.list[0].heard -= PH_LATE + 0.1
	pt_add(&msgs, "m-4", "Late one")
	pt_push(home, msgs)
	pt_frame()
	testing.expect(t, g_ph.n == 0 && pt_rims() == 0 && len(g_pt_cues) == 0)
	for i in 0 ..< PH_MAX + 3 do pt_arrived(fmt.tprintf("x-%d", i)) // more than it keeps
	pt_frame()
	testing.expect_value(t, g_ph.n, PH_MAX)
	pt_fresh()

	// Cost: waiting for a message that never comes, and with nothing at all, no frame is asked for.
	// The caret blinks a few times in either.
	idle := idle_probe_run(pt_live_frame, 0.3, 0.6)
	pt_arrived("never")
	pt_frame()
	testing.expect_value(t, g_ph.n, 1)
	waiting := idle_probe_run(pt_live_frame, 0.3, 0.6) // well inside PH_LATE
	testing.expectf(t, idle.by_trigger[.Anim] == 0 && waiting.by_trigger[.Anim] <= 1, "no frames of its own (%d idle, %d waiting)", idle.by_trigger[.Anim], waiting.by_trigger[.Anim])
	testing.expectf(t, waiting.by_trigger[.Timer] <= idle.by_trigger[.Timer] + 2, "no timed wakes (%d idle, %d waiting)", idle.by_trigger[.Timer], waiting.by_trigger[.Timer])
	pt_fresh()

	// Reduce Motion: a fade where it is, over sooner, no light.
	g_marks_still = true
	pt_arrived("m-5")
	pt_add(&msgs, "m-5", "Still one")
	pt_push(home, msgs)
	pt_frame()
	place, n := g_ph.list[0].br.y, 1
	testing.expect(t, g_ph.list[0].shown)
	for ; g_ph.list[0].on && n < 60; n += 1 {
		pt_frame()
		testing.expect_value(t, pt_rims(), 0)
		testing.expect(t, abs(g_ph.list[0].br.y - place) < 0.01, "no travel")
	}
	testing.expectf(t, n <= pt_frames(PH_DUR_STILL), "a short fade (%d frames)", n)
	g_marks_still = false
	pt_fresh()

	// The knock follows the settings: off, no sound chosen, muted, only in the background; and not twice in a row.
	knock :: proc() -> int {
		clear(&g_pt_cues)
		phone_hand_knock(&g_app, 0)
		return len(g_pt_cues)
	}
	testing.expect_value(t, knock(), 1)
	testing.expect_value(t, knock(), 0)
	g_ph.knocked = 0
	g_app.alerts_on = false
	testing.expect_value(t, knock(), 0)
	g_app.alerts_on = true
	was := g_app.notify.sounds[0]
	g_app.notify.sounds[0] = 0
	testing.expect_value(t, knock(), 0)
	g_app.notify.sounds[0] = was
	g_pt_muted = true
	testing.expect_value(t, knock(), 0)
	g_pt_muted = false
	g_app.notify.bg_only, g_pt_active = true, true
	testing.expect_value(t, knock(), 0)
	g_pt_active = false
	testing.expect_value(t, knock(), 1)
	g_app.notify.bg_only = false

	// Approvals: the card stays with the row that was picked, then goes.
	for c in ([?]struct {id, pick: string, row: int}{{"ap-0", "allow", 0}, {"ap-1", "always", 1}, {"ap-2", "deny", 2}}) {
		pt_fresh()
		pt_push(home, msgs, pt_approval(c.id))
		pt_settle(30)
		hit := g_perm_ui.card_hit
		if !testing.expect(t, hit.card_r.w > 0 && hit.opt_n == 3, "the card is up") do return
		pt_answered(c.id, fmt.tprintf(`"%s"`, c.pick))
		pt_push(home, msgs)
		pt_frame()
		testing.expect(t, g_ph.card_on && g_perm_ui.card_hit.card_r.w == 0, "the request itself is gone at once")
		testing.expect(t, g_ph.pick_n == 1 && g_ph.pick_r[0] == hit.opt_r[c.row], c.pick)
		testing.expect_value(t, len(g_pt_cues), 1)
		n = 1
		for ; g_ph.card_on && n < 90; n += 1 do pt_frame()
		testing.expectf(t, n <= pt_frames(PH_CARD_HOLD + PH_CARD_OUT), "then it goes (%d frames)", n)
		testing.expect(t, g_ph.card == nil)
	}

	// Another request right behind it: the old card doesn't stay in its way.
	pt_fresh()
	pt_push(home, msgs, pt_approval("ap-7"))
	pt_settle(30)
	pt_answered("ap-7", `"allow"`)
	pt_push(home, msgs, pt_approval("ap-8"))
	pt_frame()
	n = 1
	for ; g_ph.card_on && n < 60; n += 1 do pt_frame()
	testing.expectf(t, n <= pt_frames(PH_CARD_OUT), "it only fades (%d frames)", n)
	testing.expect(t, g_perm_ui.card_hit.card_r.w > 0, "the next one is up")

	// Answered, then another chat opened: nothing of it there.
	pt_answered("ap-8", `"allow"`)
	pt_push(home, msgs)
	pt_frame()
	testing.expect(t, g_ph.card_on)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-b"))
	pt_settle(2)
	testing.expect(t, !g_ph.card_on && g_ph.card == nil)
	select_agent(&g_app, find_agent_idx_by_id(&g_app, "s-a"))

	// A question: the rows whose words were picked, all of them for a multiple choice.
	pt_fresh()
	pt_push(home, msgs, PT_ASK)
	pt_settle(30)
	hit := g_ask_ui.hit
	if !testing.expect(t, hit.card_r.w > 0 && hit.opt_n >= 3, "the question is up") do return
	pt_answered("other", `"Lint"`) // one that isn't on screen
	pt_frame()
	testing.expect(t, !g_ph.card_on)
	pt_answered("q-1", `"Lint, Build"`)
	pt_push(home, msgs)
	pt_frame()
	testing.expect(t, g_ph.card_on && g_ph.pick_n == 2)
	testing.expect(t, g_ph.pick_r[0] == hit.opt_r[0] && g_ph.pick_r[1] == hit.opt_r[2])
}
