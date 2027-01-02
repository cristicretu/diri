package diri

import "core:strings"
import "core:testing"
import "core:time"
import "../sysport/posix"

// Agent alerts (Settings > Notifications):
// a run that finishes, fails or starts waiting on the user posts a system notification
// ("<session title>" / "Finished" | "Failed" | "Needs your input") and plays that event's sound,
// unless the user is looking at the session (Diri active, window key, session on screen).
// "Only when Diri is in the background" also silences everything while Diri is the active app.
// The dock badge counts sessions waiting on the user.
//
// Transitions are detected once per frame in `alerts_tick` from the sidebar roster
// (`Agent_Thread.turn` / `.needs_attention`), which sync_app_from_daemon and
// poll_all_terminals already keep current for chats and terminal agents alike. The steady state
// is one id compare and two bool compares per session; no allocation, no message scans.
//
// Permission: macOS is asked the first time an alert fires (or from Settings), never at launch.
// Until it answers, the alert waits; if it is denied, the sound still plays and Settings says so.
// Sounds are played by Diri, not the banner, at the system alert volume, so each event keeps its
// own sound whatever the notification permission is.

Alert_Kind :: enum u8 {
	None,
	Finished,
	Failed,
	Needs_Input,
}

Alert_Obs :: struct {
	running:   bool,
	answering: bool, // thread_answering (live_turns.odin)
	attention: bool,
	silent:    bool, // archived / not an agent: track state, never alert
}

ALERT_ID_CAP :: 64

Alert_Slot :: struct {
	id_buf:    [ALERT_ID_CAP]u8,
	id_len:    int,
	running:   bool,
	answering: bool,
	attention: bool,
	quiet:     Quiet_News, // the result held for the end of quiet hours
	told:      Quiet_News, // what the summary on screen says about it
	unread:    bool, // notified while unseen; viewing the session withdraws the notification
	run_from:  f64, // when it last started working (tracker clock, seconds)
	done_at:   f64, // when it last finished, alerted or not
}

// A status that flaps (a misread screen, a signal that comes and goes) finishes again and again.
// A finish after less than ALERT_FLAP_RUN_S of work, within ALERT_FLAP_WINDOW_S of the session's
// last finish, is the same finish: no second alert. Each one moves the window on, so a row that
// keeps flapping stays quiet; a real turn that took longer still alerts.
ALERT_FLAP_RUN_S    :: 3.0
ALERT_FLAP_WINDOW_S :: 30.0

// macOS UNAuthorizationStatus, plus the two states before there is one.
Notify_Auth :: enum i8 {
	Unavailable    = -2, // not the bundled app (dev binary, tests, headless)
	Unknown        = -1, // not read yet
	Not_Determined = 0,
	Denied         = 1,
	Authorized     = 2,
	Provisional    = 3,
	Ephemeral      = 4,
}

// Synthesized voices (notify_synth.odin) come first, followed by macOS /System/Library/Sounds.
// Defaults use Diri Glass for all three events: warm mid-register cadence (Finished),
// crisp high double-tap (Needs you), and a low damped drop (Failed).
NOTIFY_SYNTH_COUNT :: 6
NOTIFY_SOUND_NAMES := [?]string{
	// Synthesized in Diri (notify_synth.odin)
	"Diri Glass", "Rosewood", "Pebble", "Harp", "Celesta", "Felt",
	// macOS /System/Library/Sounds
	"Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero", "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink",
}
NOTIFY_EVENT_COUNT :: 3
// Sound choice: 0 = none, else 1 + index into NOTIFY_SOUND_NAMES.
NOTIFY_DEFAULT_SOUNDS :: [NOTIFY_EVENT_COUNT]u8{1, 1, 1} // Diri Glass

notify_sound_voice :: proc(choice: u8) -> (Notify_Voice, bool) {
	if choice == 0 || int(choice) > NOTIFY_SYNTH_COUNT do return .Diri_Glass, false
	return Notify_Voice(choice - 1), true
}

notify_sound_voice_by_name :: proc(name: string) -> (Notify_Voice, bool) {
	for i in 0 ..< NOTIFY_SYNTH_COUNT {
		if NOTIFY_SOUND_NAMES[i] == name do return Notify_Voice(i), true
	}
	return .Diri_Glass, false
}

Quiet_Hours :: struct {
	enabled: bool,
	start, end: int, // local minutes since midnight
}

QUIET_DEFAULT :: Quiet_Hours{start = 22 * 60, end = 8 * 60}

notify_quiet_at :: proc(q: Quiet_Hours, minute: int) -> bool {
	if !q.enabled do return false
	if q.start > q.end do return minute >= q.start || minute < q.end
	return minute >= q.start && minute < q.end
}

notify_quiet_now :: proc(q: Quiet_Hours) -> bool {
	if !q.enabled do return false
	when ODIN_OS != .Windows {
		// localtime_r can keep the old zone after the computer changes zones.
		@(static) checked: i64
		if now := diri_now_unix(); now != checked {
			posix.tzset()
			checked = now
		}
	}
	lt: [7]i32
	diri_local_time(raw_data(lt[:]))
	return notify_quiet_at(q, int(lt[3] * 60 + lt[4]))
}

Notify_Prefs :: struct {
	quiet:   Quiet_Hours,
	bg_only: bool,
	sounds:  [NOTIFY_EVENT_COUNT]u8, // per event, Finished / Failed / Needs_Input
}

notify_event_slot :: proc(kind: Alert_Kind) -> int {
	#partial switch kind {
	case .Finished:    return 0
	case .Failed:      return 1
	case .Needs_Input: return 2
	}
	return -1
}

notify_sound_name :: proc(choice: u8) -> string {
	if choice == 0 || int(choice) > len(NOTIFY_SOUND_NAMES) do return ""
	return NOTIFY_SOUND_NAMES[choice - 1]
}

notify_sound_choice :: proc(name: string) -> u8 {
	for n, i in NOTIFY_SOUND_NAMES do if n == name do return u8(i + 1)
	return 0
}

// Prefs form: "Glass,Basso,Ping"; an empty name is "None".
notify_sounds_encode :: proc(s: [NOTIFY_EVENT_COUNT]u8, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	for c, i in s {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, notify_sound_name(c))
	}
	return strings.to_string(sb)
}

// Missing pref: the defaults, or no sounds if the old "Completion sound" switch was off.
notify_sounds_decode :: proc(enc: string, legacy_sounds_on: bool) -> (out: [NOTIFY_EVENT_COUNT]u8) {
	if len(enc) == 0 {
		if legacy_sounds_on do out = NOTIFY_DEFAULT_SOUNDS
		return
	}
	out = NOTIFY_DEFAULT_SOUNDS
	rest := enc
	for i in 0 ..< NOTIFY_EVENT_COUNT {
		part := rest
		if j := strings.index_byte(rest, ','); j >= 0 {
			part = rest[:j]
			rest = rest[j + 1:]
		} else {
			rest = ""
		}
		out[i] = notify_sound_choice(part)
		if len(rest) == 0 && i < NOTIFY_EVENT_COUNT - 1 {
			// Short list from a future/older format: keep defaults for the rest.
			break
		}
	}
	return
}

// ── Decision ─────────────────────────────────────────────────────────────────────────────────

Notify_View :: struct {
	quiet:      bool,
	away:       bool, // nobody has used Diri for a while; only asked during quiet hours
	master:     bool, // Settings > Notifications switch
	bg_only:    bool, // "Only when Diri is in the background"
	app_active: bool,
	window_key: bool,
	visible:    bool, // the session is on screen (selected or in the visible split)
	auth:       Notify_Auth,
}

Notify_Decision :: struct {
	summarize:    bool, // otherwise eligible, but quiet hours are in effect
	post:         bool, // post (or queue until permission is answered) a system notification
	request_auth: bool, // first alert with permission undecided: ask macOS now
	sound:        bool, // play this event's sound (still subject to the burst gate)
}

notify_decide :: proc(v: Notify_View, kind: Alert_Kind) -> Notify_Decision {
	if kind == .None || !v.master do return {}
	if v.app_active && v.window_key && v.visible && !(v.quiet && v.away) do return {} // looking at it
	if v.quiet do return {summarize = true}
	if v.bg_only && v.app_active do return {}
	d := Notify_Decision{sound = true}
	switch v.auth {
	case .Authorized, .Provisional, .Ephemeral:
		d.post = true
	case .Not_Determined:
		d.post = true // held by the platform layer until the user answers
		d.request_auth = true
	case .Unknown:
		d.post = true // the platform layer reads the status first, then delivers or asks
	case .Denied, .Unavailable:
	}
	return d
}

// Several agents settling together make one sound, not a cascade (after Diri 1.0's SoundGate).
NOTIFY_SOUND_MIN_GAP :: 0.9 // seconds between any two sounds
NOTIFY_SOUND_SAME_GAP :: 4.0 // seconds before the same event's sound repeats

Notify_Sound_Gate :: struct {
	last_any:  f64,
	last_kind: [NOTIFY_EVENT_COUNT]f64,
	played:    bool, // anything played yet (0 is a valid clock reading in tests)
	played_k:  [NOTIFY_EVENT_COUNT]bool,
}

notify_sound_gate_allow :: proc(g: ^Notify_Sound_Gate, kind: Alert_Kind, now: f64) -> bool {
	k := notify_event_slot(kind)
	if k < 0 do return false
	if g.played && now - g.last_any < NOTIFY_SOUND_MIN_GAP do return false
	if g.played_k[k] && now - g.last_kind[k] < NOTIFY_SOUND_SAME_GAP do return false
	g.played = true
	g.last_any = now
	g.played_k[k] = true
	g.last_kind[k] = now
	return true
}

// Of the sounds due in one frame, the one that most needs the user wins.
notify_sound_priority :: proc(kind: Alert_Kind) -> int {
	#partial switch kind {
	case .Needs_Input: return 3
	case .Failed:      return 2
	case .Finished:    return 1
	}
	return 0
}

// Coalescing: the third alert of one kind within NOTIFY_BURST_SECS of the previous replaces the
// per-session banners with one "3 sessions finished" banner, updated as more arrive.
NOTIFY_BURST_SECS :: 2.0
NOTIFY_SUMMARY_AT :: 3
NOTIFY_BURST_KEEP :: 8

Notify_Burst :: struct {
	last:   f64,
	count:  int,
	ids:    [NOTIFY_BURST_KEEP][ALERT_ID_CAP]u8,
	id_len: [NOTIFY_BURST_KEEP]int,
	titles: [NOTIFY_BURST_KEEP][48]u8,
	t_len:  [NOTIFY_BURST_KEEP]int,
}

// Records one alert; `summary` means post/replace the combined banner instead of a single one,
// and `first_summary` that the earlier single banners of this burst should be withdrawn.
notify_burst_note :: proc(b: ^Notify_Burst, now: f64, id, title: string) -> (summary, first_summary: bool) {
	if b.count == 0 || now - b.last > NOTIFY_BURST_SECS do b^ = {}
	b.last = now
	// The same session again in one burst is not another session.
	for i in 0 ..< min(b.count, NOTIFY_BURST_KEEP) {
		if notify_burst_id(b, i) == id do return b.count >= NOTIFY_SUMMARY_AT, false
	}
	if b.count < NOTIFY_BURST_KEEP {
		i := b.count
		b.id_len[i] = min(len(id), ALERT_ID_CAP)
		copy(b.ids[i][:b.id_len[i]], id[:b.id_len[i]])
		tl := utf8_prefix_len(title, 48)
		b.t_len[i] = tl
		copy(b.titles[i][:tl], title[:tl])
	}
	b.count += 1
	summary = b.count >= NOTIFY_SUMMARY_AT
	first_summary = b.count == NOTIFY_SUMMARY_AT
	return
}

notify_burst_id :: proc(b: ^Notify_Burst, i: int) -> string {
	return string(b.ids[i][:b.id_len[i]])
}

utf8_prefix_len :: proc(s: string, cap: int) -> int {
	if len(s) <= cap do return len(s)
	n := cap
	for n > 0 && (s[n] & 0xC0) == 0x80 do n -= 1
	return n
}

// ── Platform seam (faked in tests) ───────────────────────────────────────────────────────────

Alert_Sound_Cue :: struct {
	name:        string,
	kind:        Alert_Kind,
	run_secs:    f32, // how long the session ran (0 when unknown)
	pan:         f32, // -0.35..+0.35 from split-pane position
	walk_step:   int, // harmonic walk step for consecutive finishes
	burst_count: int, // >= 2 adds a soft companion harmonic note
	seed:        u32, // micro-drift seed (0 = deterministic)
	knock:       bool, // something came from the phone (phone_hand.odin), not an agent's event
}

Notify_Bridge :: struct {
	post:         proc(ident, thread_id, title, body: string),
	remove:       proc(ident: string),
	play:         proc(name: string),
	play_cue:     proc(cue: Alert_Sound_Cue),
	request_auth: proc(),
	auth:         proc() -> Notify_Auth,
	sound_off:    proc() -> bool, // the user turned off sounds for Diri in System Settings
	set_badge:    proc(n: i32),
	app_active:   proc() -> bool,
	window_key:   proc() -> bool,
	window_shown: proc() -> bool, // not hidden, not minimised
	window_seen:  proc() -> bool, // nor covered by other windows
	attention:    proc(),         // one Dock bounce while Diri isn't active
}

@(private = "file")
os_cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

notify_os_play_cue :: proc(cue: Alert_Sound_Cue) {
	if len(cue.name) == 0 do return
	if voice, ok := notify_sound_voice_by_name(cue.name); ok {
		pcm: []f32
		if cue.knock do pcm, _ = notify_synth_knock(voice, cue.pan)
		else do pcm, _ = notify_synth_render({
			voice       = voice,
			kind        = cue.kind != .None ? cue.kind : .Finished,
			run_secs    = cue.run_secs,
			pan         = cue.pan,
			walk_step   = cue.walk_step,
			burst_count = cue.burst_count,
			seed        = cue.seed,
		}, context.temp_allocator)
		if len(pcm) >= 2 {
			_ = diri_os_alert_pcm_play(raw_data(pcm), i32(len(pcm) / 2), NOTIFY_SYNTH_RATE, 1.0)
		}
		return
	}
	diri_os_play_sound(os_cstr(cue.name))
}

notify_bridge_play_cue :: proc(br: ^Notify_Bridge, cue: Alert_Sound_Cue) {
	if br.play_cue != nil {
		br.play_cue(cue)
	} else if br.play != nil {
		br.play(cue.name)
	}
}

NOTIFY_OS_BRIDGE :: Notify_Bridge{
	post = proc(ident, thread_id, title, body: string) {
		diri_os_notify_post(os_cstr(ident), os_cstr(thread_id), os_cstr(title), os_cstr(body))
	},
	remove = proc(ident: string) { diri_os_notify_remove(os_cstr(ident)) },
	play = proc(name: string) { diri_os_play_sound(os_cstr(name)) },
	play_cue = notify_os_play_cue,
	request_auth = proc() { diri_os_notify_request_auth() },
	auth = proc() -> Notify_Auth {
		s := diri_os_notify_auth_status()
		if s < -2 || s > 4 do return .Unknown
		return Notify_Auth(s)
	},
	sound_off = proc() -> bool { return diri_os_notify_sound_muted_by_system() },
	set_badge = proc(n: i32) { diri_os_set_dock_badge(n) },
	app_active = proc() -> bool { return diri_os_app_is_active() },
	window_key = proc() -> bool { return diri_os_window_is_key() },
	window_shown = proc() -> bool { return diri_os_window_is_shown() },
	window_seen = proc() -> bool { return diri_os_window_is_seen() },
	attention = proc() { diri_os_request_attention() },
}

// ── Tracker ──────────────────────────────────────────────────────────────────────────────────

Alert_Tracker :: struct {
	slots:        [MAX_AGENTS]Alert_Slot, // aligned with app.agents by index
	count:        int,
	scratch:      [MAX_AGENTS]Alert_Slot,
	badge:        i32, // last value sent to the dock
	os_ready:     bool,
	any_unread:   bool,
	quiet_pending: bool, // a summary may be due when quiet hours end
	quiet_watch:   bool, // look at the clock every minute (app_term_pump)
	quiet_told:    bool, // the summary is up
	input_at:      i64, // when somebody last used Diri
	bursts:       [NOTIFY_EVENT_COUNT]Notify_Burst,
	gate:         Notify_Sound_Gate,
	walk_step:    int, // harmonic walk across consecutive Finished chimes
	last_walk_at: f64,
	play_seq:     u32, // monotonic counter for organic micro-drift seeds
	bridge:       Notify_Bridge,
	has_bridge:   bool,
	clock0:       time.Tick,
}

g_alerts: Alert_Tracker

alert_bridge :: proc(tr: ^Alert_Tracker) -> ^Notify_Bridge {
	if !tr.has_bridge {
		tr.bridge = NOTIFY_OS_BRIDGE
		tr.has_bridge = true
		tr.clock0 = time.tick_now()
	}
	return &tr.bridge
}

alert_slot_id :: proc(s: ^Alert_Slot) -> string {
	return string(s.id_buf[:s.id_len])
}

// Pure transition rule. Needs-input wins over completion; a stop that leaves the thread waiting
// on the user is reported once, as Needs_Input.
alert_transition :: proc(prev_running, prev_attention: bool, next: Alert_Obs) -> Alert_Kind {
	if next.silent do return .None
	if next.attention && !prev_attention do return .Needs_Input
	if prev_running && !next.running && !next.attention do return .Finished
	return .None
}

// Realigns slots with `ids` (only when the roster order changed), then records each observation
// and writes the transition into `fires`. A session seen for the first time never fires.
alert_tracker_step :: proc(tr: ^Alert_Tracker, ids: []string, obs: []Alert_Obs, fires: []Alert_Kind, now := f64(0)) -> (any_fire: bool) {
	n := min(len(ids), len(obs), len(fires), MAX_AGENTS)
	aligned := tr.count == n
	if aligned {
		for i in 0 ..< n {
			if alert_slot_id(&tr.slots[i]) != ids[i] {
				aligned = false
				break
			}
		}
	}
	if !aligned {
		for i in 0 ..< n {
			ns := &tr.scratch[i]
			ns^ = {}
			found := false
			if len(ids[i]) > 0 {
				for j in 0 ..< tr.count {
					if alert_slot_id(&tr.slots[j]) == ids[i] {
						ns^ = tr.slots[j]
						found = true
						break
					}
				}
			}
			if !found {
				ns.id_len = min(len(ids[i]), ALERT_ID_CAP)
				copy(ns.id_buf[:ns.id_len], ids[i][:ns.id_len])
				ns.running = obs[i].running
				ns.answering = obs[i].answering
				ns.attention = obs[i].attention
				if obs[i].running do ns.run_from = now
			}
		}
		for i in 0 ..< n do tr.slots[i] = tr.scratch[i]
		tr.count = n
	}
	for i in 0 ..< n {
		s := &tr.slots[i]
		fires[i] = .None
		// Sessions without a stable id cannot be routed back to; never alert for them.
		if len(ids[i]) > 0 && len(ids[i]) <= ALERT_ID_CAP {
			fires[i] = alert_transition(s.running, s.attention, obs[i])
			// Asked while subagents worked, and answered: that is worth saying before they are done.
			if fires[i] == .None && s.answering && !obs[i].answering && !obs[i].silent && !obs[i].attention do fires[i] = .Finished
		}
		if obs[i].running && !s.running do s.run_from = now
		if fires[i] == .Finished && !s.answering {
			again := s.done_at > 0 && now - s.done_at < ALERT_FLAP_WINDOW_S && now - s.run_from < ALERT_FLAP_RUN_S
			s.done_at = now
			if again do fires[i] = .None
		}
		if obs[i].silent || fires[i] != .None do s.quiet = .None
		if obs[i].silent do s.told = .None
		s.running = obs[i].running
		s.answering = obs[i].answering
		s.attention = obs[i].attention
		if fires[i] != .None do any_fire = true
	}
	return
}

alert_body :: proc(loc: Locale, kind: Alert_Kind) -> string {
	switch kind {
	case .None:
	case .Finished:
		switch loc {
		case .EN: return "Finished"
		case .ES: return "Terminado"
		case .ZH: return "已完成"
		case .JA: return "完了"
		case .KO: return "완료됨"
		}
	case .Failed:
		switch loc {
		case .EN: return "Failed"
		case .ES: return "Falló"
		case .ZH: return "失败"
		case .JA: return "失敗"
		case .KO: return "실패함"
		}
	case .Needs_Input:
		switch loc {
		case .EN: return "Needs your input"
		case .ES: return "Necesita tu respuesta"
		case .ZH: return "需要你的输入"
		case .JA: return "入力が必要です"
		case .KO: return "입력이 필요합니다"
		}
	}
	return ""
}

alert_summary_title :: proc(loc: Locale, kind: Alert_Kind, n: int) -> string {
	#partial switch kind {
	case .Finished:
		switch loc {
		case .EN: return n == 1 ? "1 session finished" : fmt_t("%d sessions finished", n)
		case .ES: return n == 1 ? "1 sesión terminada" : fmt_t("%d sesiones terminadas", n)
		case .ZH: return fmt_t("%d 个会话已完成", n)
		case .JA: return fmt_t("%d 件のセッションが完了", n)
		case .KO: return fmt_t("세션 %d개 완료됨", n)
		}
	case .Failed:
		switch loc {
		case .EN: return n == 1 ? "1 session failed" : fmt_t("%d sessions failed", n)
		case .ES: return n == 1 ? "1 sesión falló" : fmt_t("%d sesiones fallaron", n)
		case .ZH: return fmt_t("%d 个会话失败", n)
		case .JA: return fmt_t("%d 件のセッションが失敗", n)
		case .KO: return fmt_t("세션 %d개 실패함", n)
		}
	case .Needs_Input:
		switch loc {
		case .EN: return n == 1 ? "1 session needs you" : fmt_t("%d sessions need you", n)
		case .ES: return n == 1 ? "1 sesión te necesita" : fmt_t("%d sesiones te necesitan", n)
		case .ZH: return fmt_t("%d 个会话需要你", n)
		case .JA: return fmt_t("%d 件のセッションが応答待ち", n)
		case .KO: return fmt_t("세션 %d개가 응답을 기다리는 중", n)
		}
	}
	return ""
}

@(private = "file")
fmt_t :: proc(f: string, n: int) -> string {
	// One %d, no fmt import in the hot path's file.
	i := strings.index(f, "%d")
	if i < 0 do return f
	buf: [24]u8
	v := n
	j := len(buf)
	if v == 0 {
		j -= 1
		buf[j] = '0'
	}
	for v > 0 {
		j -= 1
		buf[j] = u8('0' + v % 10)
		v /= 10
	}
	return strings.concatenate({f[:i], string(buf[j:]), f[i + 2:]}, context.temp_allocator)
}

alert_summary_body :: proc(b: ^Notify_Burst) -> string {
	n := min(b.count, NOTIFY_BURST_KEEP, 3)
	parts := make([dynamic]string, 0, n + 1, context.temp_allocator)
	for i in 0 ..< n do append(&parts, string(b.titles[i][:b.t_len[i]]))
	if b.count > n do append(&parts, "…")
	return strings.join(parts[:], ", ", context.temp_allocator)
}

alert_ident :: proc(thread_id: string) -> string {
	return strings.concatenate({"diri-thread-", thread_id}, context.temp_allocator)
}

alert_summary_ident :: proc(kind: Alert_Kind) -> string {
	#partial switch kind {
	case .Finished:    return "diri-batch-finished"
	case .Failed:      return "diri-batch-failed"
	case .Needs_Input: return "diri-batch-needs-input"
	}
	return "diri-batch"
}

// One alert after the per-frame decision: post/coalesce the banner. Returns whether its sound is due.
alert_deliver :: proc(tr: ^Alert_Tracker, br: ^Notify_Bridge, loc: Locale, kind: Alert_Kind, d: Notify_Decision, now: f64, id, title: string) {
	if d.request_auth do br.request_auth()
	if !d.post do return
	k := notify_event_slot(kind)
	if k < 0 do return
	b := &tr.bursts[k]
	summary, first := notify_burst_note(b, now, id, title)
	if !summary {
		br.post(alert_ident(id), id, title, alert_body(loc, kind))
		return
	}
	if first {
		for i in 0 ..< min(b.count, NOTIFY_BURST_KEEP) - 1 do br.remove(alert_ident(notify_burst_id(b, i)))
	}
	br.post(alert_summary_ident(kind), notify_burst_id(b, 0), alert_summary_title(loc, kind, b.count), alert_summary_body(b))
}

// The terminal timer also runs behind other windows. Recheck the local clock at
// the next minute boundary, even if no agent changes state before morning.
alert_quiet_wake :: proc() {
	ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	diri_os_request_term_pump_after(f64(60_001 - ms % 60_000))
}

// Somebody used Diri in the last few minutes. Left in front overnight, it has nobody looking at it.
ALERT_AWAY_S :: 5 * 60

alert_note_input :: proc(tr: ^Alert_Tracker, events: []Event) {
	for ev in events do if ss_is_input(ev.kind) {
		tr.input_at = diri_now_unix()
		return
	}
}

// What the morning's summary says about a session, if it still holds. `held` is the result it had.
// Questions and usage limits count for as long as they last, whenever they began.
Quiet_News :: enum u8 {
	None,
	Needs_Input,
	Failed,
	Paused,
	Finished,
}

alert_quiet_news :: proc(s: ^Alert_Slot, held: Quiet_News, paused: bool) -> Quiet_News {
	if s.attention do return .Needs_Input
	if paused do return .Paused
	if s.running || (held != .Finished && held != .Failed) do return .None // at work again: its next finish says so
	return held
}

// Read during quiet hours or after the summary, here or on the phone: no longer news.
alert_quiet_seen_id :: proc(tr: ^Alert_Tracker, id: string) {
	for &s in tr.slots[:tr.count] do if alert_slot_id(&s) == id do s.quiet, s.told = .None, .None
}

// The switch or the times changed. Whoever ended quiet hours by hand is looking at Diri: no summary.
alert_quiet_changed :: proc(tr: ^Alert_Tracker, quiet: bool) {
	if quiet do return
	tr.quiet_pending = false
	for &s in tr.slots[:tr.count] do s.quiet = .None
}

alert_quiet_part :: proc(loc: Locale, news: Quiet_News, n: int) -> string {
	switch news {
	case .None:
	case .Needs_Input: return alert_summary_title(loc, .Needs_Input, n)
	case .Failed:      return alert_summary_title(loc, .Failed, n)
	case .Finished:    return alert_summary_title(loc, .Finished, n)
	case .Paused:
		switch loc {
		case .EN: return n == 1 ? "1 session paused for a usage limit" : fmt_t("%d sessions paused for a usage limit", n)
		case .ES: return n == 1 ? "1 sesión en pausa por el límite de uso" : fmt_t("%d sesiones en pausa por el límite de uso", n)
		case .ZH: return fmt_t("%d 个会话因用量上限暂停", n)
		case .JA: return fmt_t("%d 件のセッションが利用上限で一時停止中", n)
		case .KO: return fmt_t("세션 %d개가 사용량 한도로 일시 중지됨", n)
		}
	}
	return ""
}

QUIET_IDENT :: "diri-quiet"

// `looking`: somebody is at Diri, so what is on screen needs no mention.
alert_quiet_summary :: proc(tr: ^Alert_Tracker, br: ^Notify_Bridge, app: ^App_State, obs: []Alert_Obs, looking: bool) {
	tr.quiet_pending = false
	d := notify_decide({master = app.alerts_on, bg_only = app.notify.bg_only, app_active = br.app_active(), auth = br.auth()}, .Finished)
	counts: [Quiet_News]int
	first: [Quiet_News]int
	for &s, i in tr.slots[:tr.count] {
		news := obs[i].silent || (looking && is_agent_visible(app, i)) ? Quiet_News.None : alert_quiet_news(&s, s.quiet, app.agents[i].limit_resume_at > 0)
		s.quiet = .None
		if !d.post do continue
		s.told = news
		if counts[news] == 0 do first[news] = i
		counts[news] += 1
	}
	parts: [len(Quiet_News)]string
	n, open := 0, -1 // a click opens the first of the most urgent
	for news in Quiet_News {
		if news == .None || counts[news] == 0 do continue
		if open < 0 do open = first[news]
		parts[n] = alert_quiet_part(app.locale, news, counts[news])
		n += 1
	}
	if n == 0 do return
	if d.request_auth do br.request_auth()
	tr.quiet_told = true
	br.post(QUIET_IDENT, alert_slot_id(&tr.slots[open]), notify_str(app.locale, .Quiet_Hours), strings.join(parts[:n], ", ", context.temp_allocator))
}

// Once per frame, after the daemon sync and terminal poll.
alerts_tick :: proc(app: ^App_State, quiet: bool, tr: ^Alert_Tracker) {
	br := alert_bridge(tr)
	if !tr.os_ready && app.prefs_synced_once {
		tr.os_ready = true
		_ = diri_os_notify_setup(false) // delegate + status read; no permission prompt at launch
	}

	n := min(app.agent_count, MAX_AGENTS)
	ids: [MAX_AGENTS]string
	obs: [MAX_AGENTS]Alert_Obs
	fires: [MAX_AGENTS]Alert_Kind
	waiting: i32 = 0
	paused := false
	for i in 0 ..< n {
		a := &app.agents[i]
		ids[i] = agent_id(a)
		is_agent := row_kind(a) == .Chat || row_kind(a) == .Terminal
		obs[i] = Alert_Obs{
			running   = row_working(a),
			answering = a.turn == .Answering,
			attention = a.needs_attention,
			silent    = !is_agent || a.archived,
		}
		if a.needs_attention && !obs[i].silent do waiting += 1
		if a.limit_resume_at > 0 && !obs[i].silent do paused = true
	}
	now := time.duration_seconds(time.tick_since(tr.clock0))
	any_fire := alert_tracker_step(tr, ids[:n], obs[:n], fires[:n], now)

	away := diri_now_unix() - tr.input_at >= ALERT_AWAY_S
	if quiet && app.alerts_on && (waiting > 0 || paused) do tr.quiet_pending = true
	if tr.quiet_pending && !quiet do alert_quiet_summary(tr, br, app, obs[:n], br.app_active() && !away)

	if any_fire {
		app_active := br.app_active()
		window_key := br.window_key()
		auth := br.auth()
		best := Alert_Kind.None
		best_idx := -1
		finished_sounds := 0
		for i in 0 ..< n {
			kind := fires[i]
			if kind == .None do continue
			a := &app.agents[i]
			if kind == .Finished && limit_agent_quiet(app, i) do continue // usage_limit.odin says it, without a sound
			if kind == .Finished && alert_stopped(app, i) do continue // the person stopped it, perhaps from another chat
			if kind == .Finished && alert_run_failed(app, i) do kind = .Failed
			if kind == .Finished && sched_agent_is_run(app, i) do continue // schedules_ui.odin: a finished run waits in the sidebar
			d := notify_decide(Notify_View{
				quiet      = quiet,
				away       = away,
				master     = app.alerts_on,
				bg_only    = app.notify.bg_only,
				app_active = app_active,
				window_key = window_key,
				visible    = is_agent_visible(app, i),
				auth       = auth,
			}, kind)
			if d.summarize {
				if kind != .Needs_Input do tr.slots[i].quiet = kind == .Failed ? .Failed : .Finished
				tr.quiet_pending = true
				continue
			}
			if d.post do tr.slots[i].unread = true
			alert_deliver(tr, br, app.locale, kind, d, now, ids[i], agent_title(a, app.locale))
			if d.sound {
				if kind == .Finished do finished_sounds += 1
				if notify_sound_priority(kind) > notify_sound_priority(best) {
					best = kind
					best_idx = i
				}
			}
		}
		if best != .None {
			name := notify_sound_name(app.notify.sounds[notify_event_slot(best)])
			if len(name) > 0 && !br.sound_off() && notify_sound_gate_allow(&tr.gate, best, now) {
				cue := alert_build_sound_cue(tr, app, name, best, best_idx, finished_sounds, now)
				notify_bridge_play_cue(br, cue)
			}
		}
	}

	tr.quiet_watch = app.alerts_on && app.notify.quiet.enabled && (tr.quiet_pending || waiting > 0 || paused)
	if tr.quiet_watch do alert_quiet_wake()
	limit_alerts_tick(app, br, quiet) // usage_limit.odin: paused / resumed for a usage limit
	mcpx_ask_notify_tick(app, br) // mcpx_ask.odin: an agent's MCP change waiting while Diri is behind

	// Viewing a notified session (in the foreground) withdraws its notification.
	if tr.any_unread || any_fire || tr.quiet_pending || tr.quiet_told {
		tr.any_unread = false
		told := false
		app_active := br.app_active()
		for i in 0 ..< tr.count {
			s := &tr.slots[i]
			if !s.unread && s.quiet == .None && s.told == .None do continue
			seen := app_active && is_agent_visible(app, i)
			if seen && !away do s.quiet, s.told = .None, .None
			if s.told != .None && alert_quiet_news(s, s.told, app.agents[i].limit_resume_at > 0) != s.told do s.told = .None
			if s.told != .None do told = true
			if !s.unread do continue
			if seen {
				s.unread = false
				br.remove(alert_ident(alert_slot_id(s)))
			} else {
				tr.any_unread = true
			}
		}
		if tr.quiet_told && !told do br.remove(QUIET_IDENT) // all of it opened, answered or under way again
		tr.quiet_told = told
	}

	want := app.alerts_on ? waiting : 0
	if want != tr.badge {
		tr.badge = want
		br.set_badge(want)
	}
}

// Subtle stereo pan (-0.32..+0.32) for sessions in a horizontal split; 0 otherwise.
agent_stereo_pan :: proc(app: ^App_State, idx: int) -> f32 {
	if app == nil || idx < 0 || idx >= app.agent_count do return 0
	si, pi := find_split_for_agent(app, idx)
	if si < 0 do return 0
	sp := &app.splits[si]
	if sp.pane_count < 2 do return 0

	// When this split is laid out in split_vis, use real pane centers so top/bottom stacks stay centered.
	active_si, _ := find_split_for_agent(app, app.active_agent)
	if active_si == si && app.split_vis.pane_rects[pi].w > 0 {
		min_cx := f32(1e9)
		max_cx := f32(-1e9)
		for k in 0 ..< sp.pane_count {
			r := app.split_vis.pane_rects[k]
			if r.w <= 0 do continue
			cx := r.x + r.w * 0.5
			if cx < min_cx do min_cx = cx
			if cx > max_cx do max_cx = cx
		}
		if max_cx - min_cx > 1.0 {
			r := app.split_vis.pane_rects[pi]
			cx := r.x + r.w * 0.5
			norm := ((cx - min_cx) / (max_cx - min_cx)) * 2.0 - 1.0
			return clamp(norm * 0.32, -0.32, 0.32)
		}
		return 0
	}
	return -0.32 + 0.64 * f32(pi) / f32(sp.pane_count - 1)
}

// Harmonic walk resets back to the home voicing after 5 minutes of quiet.
NOTIFY_WALK_RESET_SECS :: 300.0

alert_build_sound_cue :: proc(tr: ^Alert_Tracker, app: ^App_State, name: string, kind: Alert_Kind, agent_idx, finished_sounds: int, now: f64) -> Alert_Sound_Cue {
	run_secs: f32
	if agent_idx >= 0 && agent_idx < tr.count {
		rf := tr.slots[agent_idx].run_from
		if rf > 0 && now > rf do run_secs = f32(now - rf)
	}
	walk_step := 0
	burst_count := 1
	if kind == .Finished {
		if tr.last_walk_at > 0 && now - tr.last_walk_at < NOTIFY_WALK_RESET_SECS {
			tr.walk_step = (tr.walk_step + 1) % 4
		} else {
			tr.walk_step = 0
		}
		tr.last_walk_at = now
		walk_step = tr.walk_step
		burst_count = max(1, finished_sounds)
		if tr.bursts[0].count >= 2 && now - tr.bursts[0].last <= NOTIFY_BURST_SECS {
			burst_count = max(burst_count, tr.bursts[0].count)
		}
	}
	tr.play_seq += 1
	seed := (tr.play_seq * 2654435761) ~ u32(now * 1000.0)
	if seed == 0 do seed = 1
	return Alert_Sound_Cue{
		name        = name,
		kind        = kind,
		run_secs    = run_secs,
		pan         = agent_stereo_pan(app, agent_idx),
		walk_step   = walk_step,
		burst_count = burst_count,
		seed        = seed,
	}
}

// A finished run that ended in an error (chat error, or a terminal agent's non-zero exit).
alert_stopped :: proc(app: ^App_State, i: int) -> bool {
	if row_kind(&app.agents[i]) != .Chat do return false
	dt := app_store_thread_for_agent(app, i)
	return dt != nil && dt.stopped
}

alert_run_failed :: proc(app: ^App_State, i: int) -> bool {
	a := &app.agents[i]
	if a.status_failed_at > 0 do return true
	if row_kind(a) == .Chat {
		if dt := app_store_thread_for_agent(app, i); dt != nil && len(dt.last_error) > 0 do return true
	}
	return false
}

// A clicked notification: focus that session.
alerts_open_thread :: proc(app: ^App_State, thread_id: string) {
	if len(thread_id) == 0 do return
	for i in 0 ..< app.agent_count {
		if agent_id(&app.agents[i]) == thread_id {
			select_agent(app, i)
			return
		}
	}
}

// ── Tests ────────────────────────────────────────────────────────────────────────────────────

@(test)
test_alert_transition_rules :: proc(t: ^testing.T) {
	testing.expect_value(t, alert_transition(true, false, {running = false}), Alert_Kind.Finished)
	testing.expect_value(t, alert_transition(true, false, {running = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(false, false, {running = false}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(false, false, {running = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(true, false, {running = true, attention = true}), Alert_Kind.Needs_Input)
	testing.expect_value(t, alert_transition(true, false, {running = false, attention = true}), Alert_Kind.Needs_Input)
	testing.expect_value(t, alert_transition(false, true, {attention = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(true, true, {running = false, attention = true}), Alert_Kind.None)
	testing.expect_value(t, alert_transition(true, false, {running = false, silent = true}), Alert_Kind.None)
}

@(test)
test_alert_tracker_step_detects_once :: proc(t: ^testing.T) {
	tr := new(Alert_Tracker)
	defer free(tr)
	fires: [3]Alert_Kind

	ids := []string{"t-1", "t-2", "t-3"}
	// First sighting never fires, even for a thread that is already done or waiting.
	any := alert_tracker_step(tr, ids, []Alert_Obs{{running = true}, {}, {attention = true}}, fires[:])
	testing.expect(t, !any, "first sighting is silent")

	// t-1 finishes: fires exactly once.
	any = alert_tracker_step(tr, ids, []Alert_Obs{{}, {}, {attention = true}}, fires[:])
	testing.expect(t, any)
	testing.expect_value(t, fires[0], Alert_Kind.Finished)
	testing.expect_value(t, fires[2], Alert_Kind.None)
	any = alert_tracker_step(tr, ids, []Alert_Obs{{}, {}, {attention = true}}, fires[:])
	testing.expect(t, !any, "steady state never re-fires")

	// t-2 starts and needs approval.
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {running = true}, {}}, fires[:])
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {running = true, attention = true}, {}}, fires[:])
	testing.expect_value(t, fires[1], Alert_Kind.Needs_Input)
	// Approved, keeps running, then finishes: a completion follows.
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {running = true}, {}}, fires[:])
	testing.expect_value(t, fires[1], Alert_Kind.None)
	_ = alert_tracker_step(tr, ids, []Alert_Obs{{}, {}, {}}, fires[:])
	testing.expect_value(t, fires[1], Alert_Kind.Finished)
}

@(test)
test_alert_tracker_flapping_finishes_once :: proc(t: ^testing.T) {
	tr := new(Alert_Tracker)
	defer free(tr)
	fires: [1]Alert_Kind
	ids := []string{"t-1"}
	step :: proc(tr: ^Alert_Tracker, ids: []string, fires: []Alert_Kind, running: bool, now: f64) -> Alert_Kind {
		_ = alert_tracker_step(tr, ids, []Alert_Obs{{running = running}}, fires, now)
		return fires[0]
	}
	_ = step(tr, ids, fires[:], true, 1)
	testing.expect_value(t, step(tr, ids, fires[:], false, 20), Alert_Kind.Finished) // a real turn
	// The row then flips back to working for a frame every 205 ms, for a minute: no more alerts.
	n := 0
	for k in 0 ..< 300 {
		at := 20 + f64(k) * 0.205
		if step(tr, ids, fires[:], true, at + 0.05) != .None do n += 1
		if step(tr, ids, fires[:], false, at + 0.1) != .None do n += 1
	}
	testing.expect_value(t, n, 0)
	// A real turn afterwards alerts again, even right after the flapping.
	_ = step(tr, ids, fires[:], true, 90)
	testing.expect_value(t, step(tr, ids, fires[:], false, 95), Alert_Kind.Finished)
	// So does a short one once the session has been quiet for a while.
	_ = step(tr, ids, fires[:], true, 130)
	testing.expect_value(t, step(tr, ids, fires[:], false, 131), Alert_Kind.Finished)
	// A short one right after another finish is the flap again.
	_ = step(tr, ids, fires[:], true, 132)
	testing.expect_value(t, step(tr, ids, fires[:], false, 133), Alert_Kind.None)
}

@(test)
test_alert_tracker_survives_reorder :: proc(t: ^testing.T) {
	tr := new(Alert_Tracker)
	defer free(tr)
	fires: [3]Alert_Kind

	_ = alert_tracker_step(tr, []string{"a", "b"}, []Alert_Obs{{running = true}, {running = true}}, fires[:2])
	tr.slots[1].unread = true
	// Roster re-sorted, a new session appears, and "b" finishes in the same sync.
	any := alert_tracker_step(tr, []string{"c", "b", "a"}, []Alert_Obs{{}, {}, {running = true}}, fires[:])
	testing.expect(t, any)
	testing.expect_value(t, fires[0], Alert_Kind.None) // new: silent
	testing.expect_value(t, fires[1], Alert_Kind.Finished)
	testing.expect_value(t, fires[2], Alert_Kind.None)
	testing.expect(t, tr.slots[1].unread, "unread follows its id across a reorder")

	// A removed session drops out; its unread mark goes with it.
	_ = alert_tracker_step(tr, []string{"c", "a"}, []Alert_Obs{{}, {running = true}}, fires[:2])
	testing.expect_value(t, tr.count, 2)
	testing.expect(t, !tr.slots[0].unread && !tr.slots[1].unread)

	// Sessions with no id never alert.
	_ = alert_tracker_step(tr, []string{"", "a"}, []Alert_Obs{{running = true}, {running = true}}, fires[:2])
	any = alert_tracker_step(tr, []string{"", "a"}, []Alert_Obs{{}, {running = true}}, fires[:2])
	testing.expect(t, !any)
}

// The decision table: who gets a banner, a sound, a permission prompt.
@(test)
test_notify_decision_table :: proc(t: ^testing.T) {
	Row :: struct {
		v:    Notify_View,
		kind: Alert_Kind,
		want: Notify_Decision,
		why:  string,
	}
	auth := Notify_View{master = true, auth = .Authorized}
	with :: proc(v: Notify_View, active, key, visible: bool) -> Notify_View {
		r := v
		r.app_active = active
		r.window_key = key
		r.visible = visible
		return r
	}
	bg := auth
	bg.bg_only = true
	off := auth
	off.master = false
	undecided := auth
	undecided.auth = .Not_Determined
	denied := auth
	denied.auth = .Denied
	unknown := auth
	unknown.auth = .Unknown
	quiet := undecided
	quiet.quiet = true
	quiet_away, away, quiet_bg := quiet, auth, quiet
	quiet_away.away, away.away, quiet_bg.bg_only = true, true, true
	unavailable := auth
	unavailable.auth = .Unavailable
	rows := []Row{
		{quiet, .Failed, {summarize = true}, "quiet hours: no banner, sound or permission prompt"},
		{with(quiet, true, true, true), .Finished, {}, "nothing to summarize while looking at it"},
		{with(quiet_away, true, true, true), .Finished, {summarize = true}, "left in front overnight: nobody is looking"},
		{with(away, true, true, true), .Finished, {}, "away only matters during quiet hours"},
		{with(quiet_bg, true, true, false), .Finished, {summarize = true}, "where Diri is counts in the morning, not now"},
		{with(auth, true, true, true), .Finished, {}, "looking at it: nothing"},
		{with(auth, true, true, true), .Needs_Input, {}, "looking at it, even when it asks"},
		{with(auth, true, false, true), .Finished, {post = true, sound = true}, "visible but another window is key"},
		{with(auth, false, false, true), .Finished, {post = true, sound = true}, "visible but Diri in the background"},
		{with(auth, true, true, false), .Failed, {post = true, sound = true}, "another session"},
		{with(auth, false, false, false), .Needs_Input, {post = true, sound = true}, "background"},
		{with(bg, true, true, false), .Finished, {}, "background-only while active"},
		{with(bg, true, false, false), .Needs_Input, {}, "background-only while active, other window"},
		{with(bg, false, false, false), .Finished, {post = true, sound = true}, "background-only while away"},
		{with(off, false, false, false), .Needs_Input, {}, "master off"},
		{with(undecided, false, false, false), .Finished, {post = true, request_auth = true, sound = true}, "first alert asks"},
		{with(unknown, false, false, false), .Finished, {post = true, sound = true}, "status not read yet: platform decides"},
		{with(denied, false, false, false), .Finished, {sound = true}, "denied: sound only"},
		{with(unavailable, false, false, false), .Failed, {sound = true}, "dev binary: sound only"},
		{with(auth, false, false, false), .None, {}, "no event"},
	}
	for r in rows {
		got := notify_decide(r.v, r.kind)
		testing.expectf(t, got == r.want, "%s: got %v want %v", r.why, got, r.want)
	}
}

@(test)
test_notify_quiet_hours :: proc(t: ^testing.T) {
	q := QUIET_DEFAULT
	testing.expect(t, !notify_quiet_at(q, 0))
	q.enabled = true
	testing.expect(t, !notify_quiet_at(q, q.start - 1) && notify_quiet_at(q, q.start))
	testing.expect(t, notify_quiet_at(q, 0) && notify_quiet_at(q, q.end - 1) && !notify_quiet_at(q, q.end))
	q.start, q.end = 720, 765
	testing.expect(t, !notify_quiet_at(q, 719) && notify_quiet_at(q, 720) && !notify_quiet_at(q, 765))
	q.end = q.start
	testing.expect(t, !notify_quiet_at(q, 720))
}

@(test)
test_alert_quiet_summary :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fake := Fake_Notify{auth = .Not_Determined}
	defer fake_notify_destroy(&fake)
	g_fake_notify = &fake
	defer g_fake_notify = nil
	tr := new(Alert_Tracker)
	defer free(tr)
	tr.bridge, tr.has_bridge, tr.clock0 = fake_notify_bridge(), true, time.tick_now()
	app := new(App_State)
	defer free(app)
	app.alerts_on = true
	app.notify.sounds = NOTIFY_DEFAULT_SOUNDS
	app.agent_count = 4
	for id, i in ([]string{"done", "ask", "answered", "next"}) {
		a := &app.agents[i]
		a.data = Chat_Data{}
		a.id_len = copy(a.id_buf[:], id)
		a.turn = .Working
	}
	alerts_tick(app, true, tr)
	app.agents[0].turn = .Idle
	app.agents[1].needs_attention = true
	app.agents[2].needs_attention = true
	alerts_tick(app, true, tr)
	testing.expect_value(t, fake.badge, i32(2))
	app.agents[2].needs_attention = false
	alerts_tick(app, true, tr)
	testing.expect_value(t, fake.badge, i32(1))
	testing.expect(t, fake.asks == 0 && len(fake.posts) == 0 && len(fake.plays) == 0)

	// No new event is needed to deliver the summary, and the next tick stays quiet.
	fake.auth = .Authorized
	alerts_tick(app, false, tr)
	alerts_tick(app, false, tr)
	if !testing.expect_value(t, len(fake.posts), 1) do return
	testing.expect_value(t, fake.posts[0], "diri-quiet|ask|Quiet hours|1 session needs you, 1 session finished")
	testing.expect_value(t, len(fake.plays), 0)
	app.agents[3].turn = .Idle
	alerts_tick(app, false, tr)
	testing.expect_value(t, len(fake.posts), 2)
	testing.expect_value(t, len(fake.plays), 1)
}

// What was read before morning, or is being worked on again, isn't counted.
@(test)
test_alert_quiet_summary_skips_old_news :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fake := Fake_Notify{auth = .Authorized}
	defer fake_notify_destroy(&fake)
	g_fake_notify = &fake
	defer g_fake_notify = nil
	tr := new(Alert_Tracker)
	defer free(tr)
	tr.bridge, tr.has_bridge, tr.clock0 = fake_notify_bridge(), true, time.tick_now()
	app := new(App_State)
	defer free(app)
	app.alerts_on = true
	app.notify.sounds = NOTIFY_DEFAULT_SOUNDS
	app.active_agent = -1
	app.agent_count = 5
	for id, i in ([]string{"read", "phone", "again", "asked", "new"}) {
		a := &app.agents[i]
		a.data = Chat_Data{}
		a.id_len = copy(a.id_buf[:], id)
		a.turn = .Working
	}
	alerts_tick(app, true, tr)
	for &a in app.agents[:5] do a.turn = .Idle
	app.agents[3].needs_attention = true
	alerts_tick(app, true, tr)

	// Open on screen behind another app: not read yet.
	app.active_agent = 0
	alerts_tick(app, true, tr)
	testing.expect_value(t, tr.slots[0].quiet, Quiet_News.Finished)
	// Diri in front with nobody there: still not read.
	fake.active = true
	alerts_tick(app, true, tr)
	testing.expect_value(t, tr.slots[0].quiet, Quiet_News.Finished)
	alert_note_input(tr, {{kind = .Mouse_Move}})
	alerts_tick(app, true, tr)
	testing.expect_value(t, tr.slots[0].quiet, Quiet_News.None)
	app.active_agent = 3 // looked at, not answered
	alerts_tick(app, true, tr)
	app.active_agent, fake.active = -1, false
	alert_quiet_seen_id(tr, "phone")
	app.agents[2].turn = .Working
	alerts_tick(app, true, tr)

	alerts_tick(app, false, tr)
	if !testing.expect_value(t, len(fake.posts), 1) do return
	testing.expect_value(t, fake.posts[0], "diri-quiet|asked|Quiet hours|1 session needs you, 1 session finished")
}

@(private = "file")
quiet_test_app :: proc(tr: ^Alert_Tracker, ids: []string) -> ^App_State {
	tr.bridge, tr.has_bridge, tr.clock0 = fake_notify_bridge(), true, time.tick_now()
	app := new(App_State)
	app.alerts_on = true
	app.active_agent = -1
	app.agent_count = len(ids)
	for id, i in ids {
		a := &app.agents[i]
		a.data = Chat_Data{}
		a.id_len = copy(a.id_buf[:], id)
	}
	return app
}

// A question from before quiet hours and a usage limit count while they last. The summary goes
// once everything in it was opened, answered or went on.
@(test)
test_alert_quiet_summary_open_matters :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fake := Fake_Notify{auth = .Authorized}
	defer fake_notify_destroy(&fake)
	g_fake_notify = &fake
	defer g_fake_notify = nil
	tr := new(Alert_Tracker)
	defer free(tr)
	app := quiet_test_app(tr, {"old", "limit", "resumed", "done"})
	defer free(app)
	app.agents[0].needs_attention = true // asked before quiet hours
	app.agents[3].turn = .Working
	app.notify.quiet = {enabled = true}
	alerts_tick(app, false, tr)
	testing.expect(t, tr.quiet_watch && !tr.quiet_pending, "a waiting question keeps the clock watched until they start")
	app.agents[1].limit_resume_at = 1
	app.agents[2].limit_resume_at = 1
	app.agents[3].turn = .Idle
	alerts_tick(app, true, tr)
	app.agents[2].limit_resume_at = 0
	alerts_tick(app, true, tr)
	alerts_tick(app, false, tr)
	if !testing.expect_value(t, len(fake.posts), 1) do return
	testing.expect_value(t, fake.posts[0], "diri-quiet|old|Quiet hours|1 session needs you, 1 session paused for a usage limit, 1 session finished")

	alerts_tick(app, false, tr)
	app.agents[0].needs_attention = false
	app.agents[1].limit_resume_at = 0
	alerts_tick(app, false, tr)
	testing.expect_value(t, len(fake.removes), 0)
	app.active_agent, fake.active = 3, true
	alerts_tick(app, false, tr)
	testing.expect_value(t, len(fake.removes), 0) // in front, but nobody there
	alert_note_input(tr, {{kind = .Key_Down}})
	alerts_tick(app, false, tr)
	if testing.expect_value(t, len(fake.removes), 1) do testing.expect_value(t, fake.removes[0], "diri-quiet")
	alerts_tick(app, false, tr)
	testing.expect_value(t, len(fake.removes), 1)
	testing.expect_value(t, len(fake.posts), 1)
}

// Ended by hand in Settings: nothing is said. Changing the times within quiet hours keeps the summary.
@(test)
test_alert_quiet_ended_by_hand :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fake := Fake_Notify{auth = .Authorized}
	defer fake_notify_destroy(&fake)
	g_fake_notify = &fake
	defer g_fake_notify = nil
	for by_hand in ([2]bool{true, false}) {
		tr := new(Alert_Tracker)
		defer free(tr)
		app := quiet_test_app(tr, {"done"})
		defer free(app)
		app.agents[0].turn = .Working
		alerts_tick(app, true, tr)
		app.agents[0].turn = .Idle
		alerts_tick(app, true, tr)
		alert_quiet_changed(tr, !by_hand)
		alerts_tick(app, false, tr)
		testing.expect_value(t, len(fake.posts), by_hand ? 0 : 1)
	}
}

@(test)
test_notify_sound_gate :: proc(t: ^testing.T) {
	g: Notify_Sound_Gate
	testing.expect(t, notify_sound_gate_allow(&g, .Finished, 0))
	testing.expect(t, !notify_sound_gate_allow(&g, .Needs_Input, 0.5), "too close to the last sound")
	testing.expect(t, notify_sound_gate_allow(&g, .Needs_Input, 1.0))
	testing.expect(t, !notify_sound_gate_allow(&g, .Finished, 2.5), "same sound within 4 s")
	testing.expect(t, notify_sound_gate_allow(&g, .Failed, 2.5))
	testing.expect(t, notify_sound_gate_allow(&g, .Finished, 4.5))
	testing.expect(t, notify_sound_priority(.Needs_Input) > notify_sound_priority(.Failed))
	testing.expect(t, notify_sound_priority(.Failed) > notify_sound_priority(.Finished))
}

@(test)
test_notify_sound_prefs_roundtrip :: proc(t: ^testing.T) {
	d := NOTIFY_DEFAULT_SOUNDS
	testing.expect_value(t, notify_sound_name(d[0]), "Diri Glass")
	testing.expect_value(t, notify_sound_name(d[1]), "Diri Glass")
	testing.expect_value(t, notify_sound_name(d[2]), "Diri Glass")
	testing.expect_value(t, notify_sounds_encode(d), "Diri Glass,Diri Glass,Diri Glass")
	testing.expect_value(t, notify_sounds_decode("Diri Glass,Diri Glass,Diri Glass", true), d)
	// Existing saved macOS system sounds stay valid by name.
	legacy := notify_sounds_decode("Glass,Basso,Ping", true)
	testing.expect_value(t, notify_sound_name(legacy[0]), "Glass")
	testing.expect_value(t, notify_sound_name(legacy[1]), "Basso")
	testing.expect_value(t, notify_sound_name(legacy[2]), "Ping")
	testing.expect_value(t, notify_sounds_encode(legacy), "Glass,Basso,Ping")
	// Synthesized voices + empty ("None") + system sounds mix cleanly.
	mixed := notify_sounds_decode("Rosewood,,Ping", true)
	testing.expect_value(t, notify_sound_name(mixed[0]), "Rosewood")
	testing.expect_value(t, notify_sound_name(mixed[1]), "")
	testing.expect_value(t, notify_sound_name(mixed[2]), "Ping")
	testing.expect_value(t, notify_sounds_decode("", true), d)
	testing.expect_value(t, notify_sounds_decode("", false), [3]u8{}) // old "Completion sound: Off"
	bad := notify_sounds_decode("Nope,../x,Ping", true)
	testing.expect_value(t, bad[0], u8(0))
	testing.expect_value(t, bad[1], u8(0))
	testing.expect_value(t, notify_sound_name(bad[2]), "Ping")
	free_all(context.temp_allocator)
}

@(test)
test_alert_adaptive_sound_cue :: proc(t: ^testing.T) {
	tr := new(Alert_Tracker)
	defer free(tr)
	tr.count = 2
	tr.slots[0].run_from = 10.0
	tr.slots[1].run_from = 50.0

	c1 := alert_build_sound_cue(tr, nil, "Diri Glass", .Finished, 0, 1, 130.0)
	testing.expect_value(t, c1.run_secs, f32(120.0))
	testing.expect_value(t, c1.walk_step, 0)
	testing.expect_value(t, c1.burst_count, 1)
	testing.expect(t, c1.seed != 0, "non-zero drift seed")

	// Second completion within 5 min steps the harmonic walk forward; 2 finishing triggers burst chord.
	c2 := alert_build_sound_cue(tr, nil, "Diri Glass", .Finished, 1, 2, 160.0)
	testing.expect_value(t, c2.run_secs, f32(110.0))
	testing.expect_value(t, c2.walk_step, 1)
	testing.expect_value(t, c2.burst_count, 2)
	testing.expect(t, c2.seed != c1.seed, "each play gets a fresh seed")

	// After 5+ minutes of quiet, harmonic walk returns home to step 0.
	c3 := alert_build_sound_cue(tr, nil, "Diri Glass", .Finished, 0, 1, 500.0)
	testing.expect_value(t, c3.walk_step, 0)
}

// ── Fake bridge: the whole tick against a recording center ──

Fake_Notify :: struct {
	auth:      Notify_Auth,
	active:    bool,
	key:       bool,
	sound_off: bool,
	posts:     [dynamic]string, // "ident|thread|title|body"
	removes:   [dynamic]string,
	plays:     [dynamic]string,
	asks:      int,
	badge:     i32,
	hidden:    bool, // window hidden or minimised
	bounces:   int,
}

g_fake_notify: ^Fake_Notify

fake_notify_bridge :: proc() -> Notify_Bridge {
	return Notify_Bridge{
		post = proc(ident, thread_id, title, body: string) {
			append(&g_fake_notify.posts, strings.concatenate({ident, "|", thread_id, "|", title, "|", body}))
		},
		remove = proc(ident: string) { append(&g_fake_notify.removes, strings.clone(ident)) },
		play = proc(name: string) { append(&g_fake_notify.plays, strings.clone(name)) },
		request_auth = proc() { g_fake_notify.asks += 1 },
		auth = proc() -> Notify_Auth { return g_fake_notify.auth },
		sound_off = proc() -> bool { return g_fake_notify.sound_off },
		set_badge = proc(n: i32) { g_fake_notify.badge = n },
		app_active = proc() -> bool { return g_fake_notify.active },
		window_key = proc() -> bool { return g_fake_notify.key },
		window_shown = proc() -> bool { return !g_fake_notify.hidden },
		attention = proc() { g_fake_notify.bounces += 1 },
	}
}

fake_notify_destroy :: proc(f: ^Fake_Notify) {
	for s in f.posts do delete(s)
	for s in f.removes do delete(s)
	for s in f.plays do delete(s)
	delete(f.posts)
	delete(f.removes)
	delete(f.plays)
}

@(test)
test_alert_deliver_coalesces_burst :: proc(t: ^testing.T) {
	fake := Fake_Notify{auth = .Authorized}
	defer fake_notify_destroy(&fake)
	g_fake_notify = &fake
	defer g_fake_notify = nil
	tr := new(Alert_Tracker)
	defer free(tr)
	br := fake_notify_bridge()
	d := Notify_Decision{post = true, sound = true}

	alert_deliver(tr, &br, .EN, .Finished, d, 10.0, "t-1", "Fix login")
	alert_deliver(tr, &br, .EN, .Finished, d, 10.1, "t-2", "Docs pass")
	testing.expect_value(t, len(fake.posts), 2)
	testing.expect_value(t, fake.posts[0], "diri-thread-t-1|t-1|Fix login|Finished")
	// Third within the window: singles withdrawn, one summary instead.
	alert_deliver(tr, &br, .EN, .Finished, d, 10.2, "t-3", "Bench")
	alert_deliver(tr, &br, .EN, .Finished, d, 10.3, "t-4", "Lint")
	alert_deliver(tr, &br, .EN, .Finished, d, 10.4, "t-5", "Tests")
	testing.expect_value(t, len(fake.removes), 2)
	testing.expect_value(t, fake.removes[0], "diri-thread-t-1")
	testing.expect_value(t, fake.removes[1], "diri-thread-t-2")
	testing.expect_value(t, len(fake.posts), 5)
	testing.expect_value(t, fake.posts[2], "diri-batch-finished|t-1|3 sessions finished|Fix login, Docs pass, Bench")
	testing.expect_value(t, fake.posts[4], "diri-batch-finished|t-1|5 sessions finished|Fix login, Docs pass, Bench, …")
	// A failure in the same moment is its own kind, not folded into "finished".
	alert_deliver(tr, &br, .EN, .Failed, d, 10.5, "t-6", "Deploy")
	testing.expect_value(t, fake.posts[5], "diri-thread-t-6|t-6|Deploy|Failed")
	// After a quiet gap a new finish is a single banner again.
	alert_deliver(tr, &br, .EN, .Finished, d, 20.0, "t-7", "Later")
	testing.expect_value(t, fake.posts[6], "diri-thread-t-7|t-7|Later|Finished")

	// Not posting (denied): nothing reaches the center; undecided asks first.
	alert_deliver(tr, &br, .EN, .Finished, Notify_Decision{sound = true}, 30.0, "t-8", "x")
	testing.expect_value(t, len(fake.posts), 7)
	alert_deliver(tr, &br, .EN, .Needs_Input, Notify_Decision{post = true, request_auth = true, sound = true}, 31.0, "t-9", "Ask")
	testing.expect_value(t, fake.asks, 1)
	testing.expect_value(t, fake.posts[7], "diri-thread-t-9|t-9|Ask|Needs your input")

	// A row whose status flaps finishes again and again: one session, never "3 sessions finished".
	for k in 0 ..< 5 do alert_deliver(tr, &br, .EN, .Finished, d, 40.0 + f64(k) * 0.5, "t-10", "Odin")
	testing.expect_value(t, len(fake.posts), 13)
	testing.expect_value(t, fake.posts[12], "diri-thread-t-10|t-10|Odin|Finished")
	alert_deliver(tr, &br, .EN, .Finished, d, 42.5, "t-11", "Docs")
	alert_deliver(tr, &br, .EN, .Finished, d, 42.6, "t-12", "Bench")
	testing.expect_value(t, fake.posts[len(fake.posts) - 1], "diri-batch-finished|t-10|3 sessions finished|Odin, Docs, Bench")
	free_all(context.temp_allocator)
}

// The platform layer runs headless: no window means no center, every call is a safe no-op and
// the status reads "unavailable", so tests never touch the real Notification Center.
@(test)
test_notify_os_bridge_headless_is_inert :: proc(t: ^testing.T) {
	br := NOTIFY_OS_BRIDGE
	testing.expect_value(t, br.auth(), Notify_Auth.Unavailable)
	br.post("diri-thread-x", "x", "title", "body")
	br.remove("diri-thread-x")
	br.request_auth()
	br.play("Glass")
	notify_bridge_play_cue(&br, {name = "Diri Glass", kind = .Finished, run_secs = 45, seed = 7})
	diri_os_notify_refresh_status()
	testing.expect_value(t, br.auth(), Notify_Auth.Unavailable)
	free_all(context.temp_allocator)
}
