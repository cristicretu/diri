package diri

// Composer dictation + per-message read-aloud (T3 Code model).
//
// Idle: a plain ghost mic button beside Send. Dictating: the mic gives way to a pill
// [✕ | ● m:ss ▁▃▅ waveform | ✓] whose waveform is the real microphone level history and whose
// words stream live into the editable draft (Apple STT partials). ✓ keeps the text, ✕ / Esc
// restores the draft as it was before dictation. Read-aloud lives on each assistant message's
// hover row (message_actions.odin); auto-speak of finished replies is a Settings / ⌘K preference.

import "core:fmt"
import "core:strings"
import "core:testing"

DICT_WAVE_BARS :: 24
DICT_WAVE_STEP :: f32(0.05) // seconds of audio per waveform bar
DICT_SWAP_SECS :: f32(0.14) // mic <-> pill crossfade (ease-out, <= 150 ms)

Dictation_Phase :: enum {
	Idle,
	Confirm_Perm, // first-time framing before macOS asks for Microphone + Speech Recognition
	Starting,     // permission / audio engine spin-up; grey dot, frozen 0:00
	Recording,
	Transcribing, // ✓ pressed, waiting for the final transcript
	Error,
}

Dictation :: struct {
	phase:       Dictation_Phase,
	started_at:  f32, // app elapsed seconds when Recording began
	wave:        [DICT_WAVE_BARS]f32,
	wave_acc:    f32,
	wave_peak:   f32,
	base:        [FIELD_CAP]u8, // draft text before dictation started (restored on cancel)
	base_len:    int,
	written:     [FIELD_CAP]u8, // exact draft text we last wrote (detects user edits mid-dictation)
	written_len: int,
	err:         [256]u8,
	err_len:     int,
	denied_perm: i32, // 2 = Microphone, 3 = Speech Recognition (deep-link target for "Settings")
	last_tr:     [2048]u8, // latest cumulative transcript from the recognizer
	last_tr_len: int,
	consumed:    int, // transcript bytes already folded into `base` (user edited mid-dictation)
}

Composer_Voice :: struct {
	dict:        Dictation,
	swap:        f32, // 0 = mic shown, 1 = pill shown
	sim:         bool, // headless probes drive levels/transcripts without the OS bridge
	mic_r:       Rect, // last-frame rects for tooltips
	cancel_r:    Rect,
	done_r:      Rect,
	settings_r:  Rect,
	// Read-aloud: which assistant message is being spoken
	read_tid:    [64]u8,
	read_tid_len: int,
	read_mi:     int,
	read_quiet:  f32, // seconds TTS has reported idle (grace before clearing)
}

g_cvoice := Composer_Voice{read_mi = -1}

// ── Pure dictation model (tested) ───────────────────────────────────────────

dict_format_elapsed :: proc(secs: f32, buf: []u8) -> string {
	s := max(0, int(secs))
	return fmt.bprintf(buf, "%d:%02d", s / 60, s % 60)
}

dict_reset_wave :: proc(d: ^Dictation) {
	for i in 0 ..< DICT_WAVE_BARS do d.wave[i] = 0
	d.wave_acc = 0
	d.wave_peak = 0
}

// Feeds one frame of real input level; every DICT_WAVE_STEP seconds the loudest level seen in
// that window scrolls in from the right (T3 VoiceWaveform: copyWithin + push).
dict_push_level :: proc(d: ^Dictation, level: f32, dt: f32) -> (pushed: bool) {
	l := clamp(level, 0, 1)
	if l > d.wave_peak do d.wave_peak = l
	d.wave_acc += max(dt, 0)
	if d.wave_acc < DICT_WAVE_STEP do return false
	d.wave_acc -= DICT_WAVE_STEP
	if d.wave_acc > DICT_WAVE_STEP do d.wave_acc = 0 // long stall: don't burst-fill
	copy(d.wave[:DICT_WAVE_BARS - 1], d.wave[1:])
	d.wave[DICT_WAVE_BARS - 1] = d.wave_peak
	d.wave_peak = 0
	return true
}

dict_active :: proc(d: ^Dictation) -> bool {
	return d.phase != .Idle
}

dict_begin :: proc(d: ^Dictation, draft: string) {
	d.phase = .Starting
	d.started_at = 0
	d.err_len = 0
	d.denied_perm = 0
	n := min(len(draft), len(d.base))
	copy(d.base[:n], draft[:n])
	d.base_len = n
	copy(d.written[:n], draft[:n])
	d.written_len = n
	d.last_tr_len = 0
	d.consumed = 0
	dict_reset_wave(d)
}

dict_on_listening :: proc(d: ^Dictation, now: f32) {
	if d.phase == .Starting {
		d.phase = .Recording
		d.started_at = now
	}
}

dict_elapsed :: proc(d: ^Dictation, now: f32) -> f32 {
	if d.phase != .Recording && d.phase != .Transcribing do return 0
	return max(0, now - d.started_at)
}

dict_fail :: proc(d: ^Dictation, msg: string) {
	d.phase = .Error
	m := len(msg) > 0 ? msg : "Dictation unavailable"
	n := min(len(m), len(d.err))
	copy(d.err[:n], m[:n])
	d.err_len = n
	dict_reset_wave(d)
}

dict_error :: proc(d: ^Dictation) -> string {
	return string(d.err[:d.err_len])
}

@(private = "file")
dict_field_set :: proc(f: ^Text_Field, parts: ..string) -> int {
	n := 0
	for p in parts {
		k := min(len(p), len(f.buf) - n)
		for k > 0 && k < len(p) && (p[k] & 0xC0) == 0x80 do k -= 1
		if k <= 0 do continue
		copy(f.buf[n:n + k], p[:k])
		n += k
	}
	f.len = n
	f.cursor = n
	f.sel_anchor = -1
	f.marked_len = 0
	f.select_all = false
	f.cursor_active = true
	f.stick_bottom = true
	return n
}

// Writes base + transcript into the draft. If the user edited the draft since our last write,
// their text (which already holds the words dictated so far) becomes the new base and only words
// recognised after that point are appended.
dict_apply_transcript :: proc(d: ^Dictation, f: ^Text_Field, transcript_in: string) {
	cur := field_str(f)
	if cur != string(d.written[:d.written_len]) {
		n := min(len(cur), len(d.base))
		copy(d.base[:n], cur[:n])
		d.base_len = n
		d.consumed = d.last_tr_len
	}
	tn := min(len(transcript_in), len(d.last_tr))
	copy(d.last_tr[:tn], transcript_in[:tn])
	d.last_tr_len = tn
	transcript := transcript_in
	if d.consumed > 0 {
		transcript = d.consumed <= len(transcript) ? strings.trim_left_space(transcript[d.consumed:]) : ""
	}
	base := string(d.base[:d.base_len])
	sep := ""
	if len(base) > 0 && len(transcript) > 0 {
		last := base[len(base) - 1]
		if last != ' ' && last != '\n' && last != '\t' do sep = " "
	}
	n := dict_field_set(f, base, sep, transcript)
	copy(d.written[:n], f.buf[:n])
	d.written_len = n
}

dict_finish :: proc(d: ^Dictation) {
	if d.phase == .Recording || d.phase == .Starting do d.phase = .Transcribing
}

dict_settle :: proc(d: ^Dictation) {
	d.phase = .Idle
	dict_reset_wave(d)
}

dict_cancel :: proc(d: ^Dictation, f: ^Text_Field) {
	if d.phase != .Error && d.phase != .Confirm_Perm {
		_ = dict_field_set(f, string(d.base[:d.base_len]))
	}
	d.phase = .Idle
	d.denied_perm = 0
	dict_reset_wave(d)
}

// ── App glue (OS bridge) ─────────────────────────────────────────────────────

@(private = "file")
cvoice_denied_copy :: proc(loc: Locale, perm: i32) -> (msg, btn: string) {
	if perm == 3 {
		switch loc {
		case .EN: return "Speech recognition is off", "Settings"
		case .ES: return "El reconocimiento de voz está desactivado", "Ajustes"
		case .ZH: return "语音识别未开启", "设置"
		}
	}
	switch loc {
	case .EN: return "Microphone is off", "Settings"
	case .ES: return "El micrófono está desactivado", "Ajustes"
	case .ZH: return "麦克风未开启", "设置"
	}
	return "Microphone is off", "Settings"
}

@(private = "file")
cvoice_confirm_copy :: proc(loc: Locale) -> (msg, btn: string) {
	switch loc {
	case .EN: return "Allow Microphone and Speech", "Continue"
	case .ES: return "Permite micrófono y voz", "Continuar"
	case .ZH: return "允许麦克风和语音识别", "继续"
	}
	return "Allow Microphone and Speech", "Continue"
}

@(private = "file")
cvoice_start_capture :: proc(app: ^App_State, animate := true) {
	d := &g_cvoice.dict
	if voice_begin_stt(&app.voice) do diri_os_tts_stop()
	dict_begin(d, field_str(&app.composer_field))
	if !animate do g_cvoice.swap = 1
	app.beh.focused_id = ID_COMPOSER_INPUT
	if g_cvoice.sim do return
	if !diri_os_stt_start() {
		mic_st, speech_st: i32
		diri_os_voice_permission_states(&mic_st, &speech_st)
		if mic_st == 2 {
			msg, _ := cvoice_denied_copy(app.locale, 2)
			voice_apply_stt_started(&app.voice, false, msg)
			dict_fail(d, msg)
			d.denied_perm = 2
			return
		}
		if speech_st == 2 {
			msg, _ := cvoice_denied_copy(app.locale, 3)
			voice_apply_stt_started(&app.voice, false, msg)
			dict_fail(d, msg)
			d.denied_perm = 3
			return
		}
		ebuf: [256]u8
		en := diri_os_stt_last_error(raw_data(ebuf[:]), i32(len(ebuf)))
		msg := en > 0 ? string(ebuf[:en]) : "Microphone unavailable"
		voice_apply_stt_started(&app.voice, false, msg)
		dict_fail(d, msg)
	}
}

cvoice_start :: proc(app: ^App_State, animate := true) {
	d := &g_cvoice.dict
	if !g_cvoice.sim {
		mic_st, speech_st: i32
		diri_os_voice_permission_states(&mic_st, &speech_st)
		if mic_st == 2 {
			dict_begin(d, field_str(&app.composer_field))
			msg, _ := cvoice_denied_copy(app.locale, 2)
			dict_fail(d, msg)
			d.denied_perm = 2
			if !animate do g_cvoice.swap = 1
			return
		}
		if speech_st == 2 {
			dict_begin(d, field_str(&app.composer_field))
			msg, _ := cvoice_denied_copy(app.locale, 3)
			dict_fail(d, msg)
			d.denied_perm = 3
			if !animate do g_cvoice.swap = 1
			return
		}
		// Either permission not yet requested: frame the two macOS dialogs before asking.
		if mic_st == 0 || speech_st == 0 {
			dict_begin(d, field_str(&app.composer_field))
			d.phase = .Confirm_Perm
			if !animate do g_cvoice.swap = 1
			return
		}
	}
	cvoice_start_capture(app, animate)
}

// ✓: stop listening, keep (and finalize) the transcript in the editable draft.
cvoice_done :: proc(app: ^App_State) {
	d := &g_cvoice.dict
	if d.phase == .Error {
		cvoice_cancel(app, false)
		return
	}
	dict_finish(d)
	if !g_cvoice.sim {
		diri_os_stt_stop()
		tbuf: [2048]u8
		fin := false
		if tn := diri_os_stt_poll_transcript(raw_data(tbuf[:]), i32(len(tbuf)), &fin); tn > 0 {
			dict_apply_transcript(d, &app.composer_field, string(tbuf[:tn]))
		}
	}
	dict_settle(d)
	voice_stop_stt(&app.voice)
	app.voice.stt_phase = .Idle
	app.beh.focused_id = ID_COMPOSER_INPUT
}

// ✕ / Esc: discard everything dictated, restore the draft.
cvoice_cancel :: proc(app: ^App_State, animate := true) {
	d := &g_cvoice.dict
	if !g_cvoice.sim && (d.phase == .Starting || d.phase == .Recording || d.phase == .Transcribing) {
		diri_os_stt_stop()
		tbuf: [64]u8
		fin := false
		_ = diri_os_stt_poll_transcript(raw_data(tbuf[:]), i32(len(tbuf)), &fin) // drain
	}
	dict_cancel(d, &app.composer_field)
	voice_stop_stt(&app.voice)
	app.voice.stt_phase = .Idle
	if !animate do g_cvoice.swap = 0
	app.beh.focused_id = ID_COMPOSER_INPUT
}

cvoice_toggle :: proc(app: ^App_State) {
	if dict_active(&g_cvoice.dict) {
		cvoice_done(app)
	} else {
		cvoice_start(app)
	}
}

// Esc while dictating cancels without animation (keyboard actions never animate).
cvoice_escape :: proc(app: ^App_State) -> bool {
	if !dict_active(&g_cvoice.dict) do return false
	cvoice_cancel(app, false)
	return true
}

// Per-frame: polls the STT bridge, streams partials into the draft, advances the waveform and
// the crossfade. Returns true while anything is moving.
cvoice_tick :: proc(app: ^App_State, dt: f32) -> (animating: bool) {
	d := &g_cvoice.dict
	if !g_cvoice.sim && (d.phase == .Starting || d.phase == .Recording) {
		tbuf: [2048]u8
		fin := false
		tn := diri_os_stt_poll_transcript(raw_data(tbuf[:]), i32(len(tbuf)), &fin)
		ebuf: [256]u8
		en := diri_os_stt_last_error(raw_data(ebuf[:]), i32(len(ebuf)))
		lvl := diri_os_stt_audio_level()
		listening := diri_os_stt_is_listening()
		if listening {
			if d.phase == .Starting do voice_apply_stt_started(&app.voice, true)
			dict_on_listening(d, app.elapsed_sec)
			_ = dict_push_level(d, lvl, dt)
		}
		if tn > 0 {
			txt := string(tbuf[:tn])
			if app.voice.hands_free_send_phrase {
				if msg, submit := voice_detect_send_phrase(txt); submit {
					dict_apply_transcript(d, &app.composer_field, msg)
					diri_os_stt_stop()
					dict_settle(d)
					voice_stop_stt(&app.voice)
					app.voice.stt_phase = .Idle
					submit_prompt(app, field_str(&app.composer_field), false)
					return true
				}
			}
			dict_apply_transcript(d, &app.composer_field, txt)
		}
		if !listening {
			if fin || (d.phase == .Recording && en == 0) {
				// Recognizer ended on its own (final result / time limit): keep the text.
				dict_settle(d)
				voice_stop_stt(&app.voice)
				app.voice.stt_phase = .Idle
			} else if en > 0 {
				mic_st, speech_st: i32
				diri_os_voice_permission_states(&mic_st, &speech_st)
				if mic_st == 2 {
					msg, _ := cvoice_denied_copy(app.locale, 2)
					dict_fail(d, msg)
					d.denied_perm = 2
					voice_apply_stt_started(&app.voice, false, msg)
				} else if speech_st == 2 {
					msg, _ := cvoice_denied_copy(app.locale, 3)
					dict_fail(d, msg)
					d.denied_perm = 3
					voice_apply_stt_started(&app.voice, false, msg)
				} else {
					dict_fail(d, string(ebuf[:en]))
					voice_apply_stt_started(&app.voice, false, string(ebuf[:en]))
				}
			}
		}
	} else if !g_cvoice.sim && d.phase == .Error && d.denied_perm != 0 {
		// If the user just enabled the permission in System Settings and came back, clear the error.
		mic_st, speech_st: i32
		diri_os_voice_permission_states(&mic_st, &speech_st)
		if (d.denied_perm == 2 && mic_st == 1) || (d.denied_perm == 3 && speech_st == 1) {
			d.phase = .Idle
			d.denied_perm = 0
		}
	} else if g_cvoice.sim && d.phase == .Recording {
		// Probe-driven: callers feed levels with dict_push_level directly.
	}

	target: f32 = dict_active(d) ? 1 : 0
	if g_cvoice.swap != target {
		step := dt / DICT_SWAP_SECS
		g_cvoice.swap = target > g_cvoice.swap ? min(target, g_cvoice.swap + step) : max(target, g_cvoice.swap - step)
		animating = true
	}
	if d.phase == .Starting || d.phase == .Recording || d.phase == .Transcribing do animating = true

	// Read-aloud bookkeeping: forget the spoken message once TTS has been quiet for a moment.
	if g_cvoice.read_mi >= 0 {
		if app.voice.tts_phase == .Speaking {
			g_cvoice.read_quiet = 0
		} else {
			g_cvoice.read_quiet += dt
			if g_cvoice.read_quiet > 0.35 do g_cvoice.read_mi = -1
		}
	}
	return
}

cvoice_tooltip :: proc(tt: ^Tooltip_State, mx, my: f32, blocked: bool) {
	if blocked || tt.active do return
	if g_cvoice.mic_r.w > 0 && rect_contains(g_cvoice.mic_r, mx, my) {
		tt.text = "Dictate"
		tt.anchor = g_cvoice.mic_r
		tt.active = true
	} else if g_cvoice.cancel_r.w > 0 && rect_contains(g_cvoice.cancel_r, mx, my) {
		tt.text = "Cancel dictation (Esc)"
		tt.anchor = g_cvoice.cancel_r
		tt.active = true
	} else if g_cvoice.done_r.w > 0 && rect_contains(g_cvoice.done_r, mx, my) {
		tt.text = "Insert dictation"
		tt.anchor = g_cvoice.done_r
		tt.active = true
	}
}

// Click routing for the composer voice controls. Returns true when consumed.
cvoice_click :: proc(app: ^App_State, hit: ^Composer_Voice_Hit, x, y: f32) -> bool {
	if hit.cancel_r.w > 0 && rect_contains(hit.cancel_r, x, y) {
		cvoice_cancel(app)
		return true
	}
	if hit.settings_r.w > 0 && rect_contains(hit.settings_r, x, y) {
		d := &g_cvoice.dict
		if d.phase == .Confirm_Perm {
			cvoice_start_capture(app, false)
		} else if d.denied_perm != 0 {
			diri_os_open_privacy_settings(d.denied_perm)
		}
		return true
	}
	if hit.done_r.w > 0 && rect_contains(hit.done_r, x, y) {
		cvoice_done(app)
		return true
	}
	if hit.mic_r.w > 0 && rect_contains(hit.mic_r, x, y) {
		cvoice_toggle(app)
		return true
	}
	return false
}

// ── Read aloud (per assistant message) ───────────────────────────────────────

cvoice_reading :: proc(tid: string, mi: int) -> bool {
	return g_cvoice.read_mi == mi && mi >= 0 && string(g_cvoice.read_tid[:g_cvoice.read_tid_len]) == tid
}

cvoice_mark_reading :: proc(tid: string, mi: int) {
	n := min(len(tid), len(g_cvoice.read_tid))
	copy(g_cvoice.read_tid[:n], tid[:n])
	g_cvoice.read_tid_len = n
	g_cvoice.read_mi = mi
	g_cvoice.read_quiet = 0
}

// Speaks one reply, or stops it when it is the one being read.
cvoice_toggle_read_aloud :: proc(app: ^App_State, tid: string, mi: int, text: string) {
	if cvoice_reading(tid, mi) {
		diri_os_tts_stop()
		voice_mark_tts_speaking(&app.voice, false)
		app.voice.tts_interrupted_by_user = true
		g_cvoice.read_mi = -1
		return
	}
	spoken := voice_prepare_reply_for_tts(&app.voice, text, context.temp_allocator)
	if len(spoken) == 0 do return
	diri_os_tts_stop()
	diri_os_tts_speak(fmt.ctprintf("%s", spoken), app.voice.tts_rate)
	voice_mark_tts_speaking(&app.voice, true)
	cvoice_mark_reading(tid, mi)
}

cvoice_set_auto_speak :: proc(app: ^App_State, on: bool) {
	if voice_set_auto_speak(&app.voice, on) do diri_os_tts_stop()
	persist_prefs_to_daemon(app)
}

// ── Drawing ──────────────────────────────────────────────────────────────────

@(private = "file")
fade :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}

@(private = "file")
ease_out :: proc(t: f32) -> f32 {
	u := 1 - clamp(t, 0, 1)
	return 1 - u * u * u
}

// Tabular m:ss: every glyph sits in a fixed cell so the timer never jitters.
@(private = "file")
draw_tabular :: proc(dl: ^Draw_List, s: string, x: f32, box: Rect, pt: f32, col: Color) -> f32 {
	cell := measure_text("0", pt, .Regular)
	cx := x
	for i in 0 ..< len(s) {
		ch := s[i:i + 1]
		w := ch == ":" ? measure_text(":", pt, .Regular) : cell
		gw := measure_text(ch, pt, .Regular)
		draw_text_centered_y(dl, ch, cx + (w - gw) * 0.5, box, pt, col, .Regular)
		cx += w
	}
	return cx - x
}

DICT_RED :: Color{0.93, 0.27, 0.27, 1.0}

// Draws the mic button or the dictation pill right-to-left from `right_x`; returns the new left edge.
draw_composer_voice :: proc(
	dl: ^Draw_List,
	hit: ^Composer_Voice_Hit,
	right_x, by, btn_h, min_x: f32,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	now: f32,
) -> f32 {
	d := &g_cvoice.dict
	e := ease_out(g_cvoice.swap)
	left := right_x
	g_cvoice.mic_r = {}
	g_cvoice.cancel_r = {}
	g_cvoice.done_r = {}
	g_cvoice.settings_r = {}
	hit.settings_r = {}

	when !HAS_VOICE do return left
	// Idle mic: same ghost treatment, size and colour as the composer's "+" button.
	if e < 0.999 {
		mic_r := Rect{right_x - 6.0 - btn_h, by, btn_h, btn_h}
		a := 1 - e
		hov := !blocked && !dict_active(d) && rect_contains(mic_r, mx, my)
		if hov do draw_rect(dl, mic_r, fade(th.hover_fill, a), btn_h * 0.5)
		draw_ui_icon(dl, .Microphone_01, mic_r.x + btn_h * 0.5, mic_r.y + btn_h * 0.5, 15.5, fade(hov ? th.text : th.text_secondary, a))
		if !dict_active(d) {
			hit.mic_r = mic_r
			g_cvoice.mic_r = mic_r
		}
		left = mic_r.x
	}
	if e <= 0.001 do return left

	// Pill: [✕][● m:ss waveform][✓] — or a permission framing / denial capsule with inline action.
	inner := btn_h - 4.0
	pad: f32 = 2.0
	is_err := d.phase == .Error
	is_confirm := d.phase == .Confirm_Perm
	action_lbl := ""
	pill_msg := ""
	if is_confirm {
		pill_msg, action_lbl = cvoice_confirm_copy(g_app.locale)
	} else if is_err {
		pill_msg = dict_error(d)
		if d.denied_perm != 0 {
			_, action_lbl = cvoice_denied_copy(g_app.locale, d.denied_perm)
		}
	}
	action_w: f32 = len(action_lbl) > 0 ? (measure_text(action_lbl, 11.5, .Medium) + 18.0) : 0
	want_w: f32
	if is_err || is_confirm {
		want_w = min(380.0, measure_text(pill_msg, 12.0, .Regular) + inner + (action_w > 0 ? action_w + 26.0 : 26.0))
	} else {
		want_w = pad * 2 + inner * 2 + 8 + 8 + 6 + 30 + 8 + f32(DICT_WAVE_BARS) * 4.0 + 6
	}
	avail := max(btn_h * 2 + 40, right_x - 6.0 - min_x)
	pw := min(want_w, avail)
	pr := Rect{right_x - 6.0 - pw, by, pw, btn_h}
	if is_err {
		draw_rect(dl, pr, fade(Color{DICT_RED[0], DICT_RED[1], DICT_RED[2], 0.08}, e), btn_h * 0.5, fade(Color{DICT_RED[0], DICT_RED[1], DICT_RED[2], 0.28}, e), 1.0)
	} else {
		draw_rect(dl, pr, fade(th.hover_fill, e), btn_h * 0.5, fade(th.border, e), 1.0)
	}

	// ✕ cancel (ghost)
	cr := Rect{pr.x + pad, pr.y + pad, inner, inner}
	c_hov := !blocked && rect_contains(cr, mx, my)
	if c_hov do draw_rect(dl, cr, fade(th.active_fill, e), inner * 0.5)
	draw_ui_icon(dl, .X_Close, cr.x + inner * 0.5, cr.y + inner * 0.5, 12.5, fade(c_hov ? th.text : th.text_secondary, e))
	hit.cancel_r = cr
	g_cvoice.cancel_r = cr

	if is_err || is_confirm {
		tx := cr.x + cr.w + 4.0
		text_right := pr.x + pr.w - 10.0
		if action_w > 0 {
			sr := Rect{pr.x + pr.w - pad - action_w, pr.y + pad, action_w, inner}
			s_hov := !blocked && rect_contains(sr, mx, my)
			if is_confirm {
				sbg := s_hov ? mix_rgb(th.primary_bg, th.surfaces[2], 0.12, th.primary_bg[3]) : th.primary_bg
				draw_rect(dl, sr, fade(sbg, e), inner * 0.5)
				draw_text_center(dl, action_lbl, sr, 11.5, fade(th.primary_fg, e), .Medium)
			} else {
				sbg := s_hov ? th.active_fill : th.surfaces[2]
				draw_rect(dl, sr, fade(sbg, e), inner * 0.5, fade(th.border, e), 1.0)
				draw_text_center(dl, action_lbl, sr, 11.5, fade(th.text, e), .Medium)
			}
			hit.settings_r = sr
			g_cvoice.settings_r = sr
			text_right = sr.x - 8.0
		}
		draw_text_ellipsized(dl, pill_msg, tx, pr, max(10, text_right - tx), 12.0, fade(is_err ? DICT_RED : th.text, e), .Regular)
		return pr.x
	}

	// ✓ done (primary)
	dr := Rect{pr.x + pr.w - pad - inner, pr.y + pad, inner, inner}
	starting := d.phase == .Starting
	d_hov := !blocked && !starting && rect_contains(dr, mx, my)
	dbg := starting ? th.active_fill : th.primary_bg
	if d_hov do dbg = mix_rgb(th.primary_bg, th.surfaces[2], 0.12, th.primary_bg[3])
	draw_rect(dl, dr, fade(dbg, e), inner * 0.5)
	if d.phase == .Transcribing || starting {
		draw_matrix_loader(dl, dr.x + inner * 0.5, dr.y + inner * 0.5, now, fade(starting ? th.text_muted : th.primary_fg, e), 1.8, 1.3)
	} else {
		draw_ui_icon(dl, .Check, dr.x + inner * 0.5, dr.y + inner * 0.5, 13.0, fade(th.primary_fg, e))
	}
	if !starting {
		hit.done_r = dr
		g_cvoice.done_r = dr
	}

	// ● m:ss
	x := cr.x + cr.w + 6.0
	dot_c := starting ? th.text_muted : DICT_RED
	draw_rect(dl, Rect{x, pr.y + btn_h * 0.5 - 4.0, 8.0, 8.0}, fade(dot_c, e), 4.0)
	x += 8.0 + 6.0
	if d.phase == .Transcribing {
		draw_text_ellipsized(dl, "Transcribing…", x, pr, max(10, dr.x - 6 - x), 12.0, fade(th.text_muted, e), .Regular)
		return pr.x
	}
	tbuf: [16]u8
	tw := draw_tabular(dl, dict_format_elapsed(dict_elapsed(d, now), tbuf[:]), x, pr, 11.5, fade(th.text_muted, e))
	x += tw + 8.0

	// Live waveform, newest bar on the right; as many bars as fit.
	wave_r := dr.x - 8.0
	bar_w: f32 = 2.0
	gap: f32 = 2.0
	n := min(DICT_WAVE_BARS, int((wave_r - x) / (bar_w + gap)))
	if n > 0 {
		bx := wave_r - f32(n) * (bar_w + gap) + gap
		full_h: f32 = 16.0
		cy := pr.y + btn_h * 0.5
		for i in 0 ..< n {
			lvl := starting ? f32(0) : d.wave[DICT_WAVE_BARS - n + i]
			bh := max(0.2, lvl) * full_h
			bh = max(bh, 3.0)
			col := fade(th.text, e * (0.3 + lvl * 0.55))
			draw_rect(dl, Rect{bx + f32(i) * (bar_w + gap), cy - bh * 0.5, bar_w, bh}, col, 1.0)
		}
	}
	return pr.x
}

// ── Tests ────────────────────────────────────────────────────────────────────

@(test)
test_dict_format_elapsed :: proc(t: ^testing.T) {
	b: [16]u8
	testing.expect_value(t, dict_format_elapsed(0, b[:]), "0:00")
	testing.expect_value(t, dict_format_elapsed(9.9, b[:]), "0:09")
	testing.expect_value(t, dict_format_elapsed(61, b[:]), "1:01")
	testing.expect_value(t, dict_format_elapsed(600, b[:]), "10:00")
	testing.expect_value(t, dict_format_elapsed(-3, b[:]), "0:00")
}

@(test)
test_dict_wave_buffer :: proc(t: ^testing.T) {
	d: Dictation
	// Below one step: nothing scrolls in, but the peak is remembered.
	testing.expect(t, !dict_push_level(&d, 0.9, 0.02), "no bar before 50 ms")
	testing.expect(t, !dict_push_level(&d, 0.1, 0.02), "still accumulating")
	testing.expect(t, dict_push_level(&d, 0.2, 0.02), "bar after 60 ms")
	testing.expect_value(t, d.wave[DICT_WAVE_BARS - 1], f32(0.9)) // loudest in the window
	testing.expect(t, dict_push_level(&d, 1.7, 0.05), "next bar")
	testing.expect_value(t, d.wave[DICT_WAVE_BARS - 1], f32(1.0)) // clamped
	testing.expect_value(t, d.wave[DICT_WAVE_BARS - 2], f32(0.9)) // scrolled left
	// A long stall pushes one bar, not a burst.
	_ = dict_push_level(&d, 0.5, 2.0)
	testing.expect(t, d.wave_acc <= DICT_WAVE_STEP, "stall does not bank time")
	for i in 0 ..< DICT_WAVE_BARS - 3 do testing.expect_value(t, d.wave[i], f32(0))
}

@(test)
test_dict_state_transitions :: proc(t: ^testing.T) {
	d: Dictation
	f: Text_Field
	_ = field_append_text(&f, "Fix the")
	testing.expect(t, !dict_active(&d), "idle")

	// idle -> starting -> recording
	dict_begin(&d, field_str(&f))
	testing.expect_value(t, d.phase, Dictation_Phase.Starting)
	testing.expect_value(t, dict_elapsed(&d, 50), f32(0))
	dict_on_listening(&d, 10)
	testing.expect_value(t, d.phase, Dictation_Phase.Recording)
	testing.expect_value(t, dict_elapsed(&d, 12.5), f32(2.5))

	// live partials replace each other after the base text
	dict_apply_transcript(&d, &f, "renderer")
	testing.expect_value(t, field_str(&f), "Fix the renderer")
	dict_apply_transcript(&d, &f, "renderer tearing")
	testing.expect_value(t, field_str(&f), "Fix the renderer tearing")

	// user types mid-dictation: their edit survives the next partial
	_ = field_append_text(&f, "!")
	dict_apply_transcript(&d, &f, "renderer tearing now")
	testing.expect_value(t, field_str(&f), "Fix the renderer tearing! now")

	// recording -> transcribing -> idle keeps the text
	dict_finish(&d)
	testing.expect_value(t, d.phase, Dictation_Phase.Transcribing)
	dict_settle(&d)
	testing.expect_value(t, d.phase, Dictation_Phase.Idle)
	testing.expect_value(t, field_str(&f), "Fix the renderer tearing! now")

	// cancel restores the draft from before dictation
	field_clear(&f)
	_ = field_append_text(&f, "Draft")
	dict_begin(&d, field_str(&f))
	dict_on_listening(&d, 0)
	dict_apply_transcript(&d, &f, "spoken words")
	testing.expect_value(t, field_str(&f), "Draft spoken words")
	dict_cancel(&d, &f)
	testing.expect_value(t, d.phase, Dictation_Phase.Idle)
	testing.expect_value(t, field_str(&f), "Draft")

	// errors keep the draft and surface the reason
	dict_begin(&d, "")
	dict_fail(&d, "Microphone access denied.")
	testing.expect_value(t, d.phase, Dictation_Phase.Error)
	testing.expect_value(t, dict_error(&d), "Microphone access denied.")
	dict_cancel(&d, &f)
	testing.expect_value(t, field_str(&f), "Draft")
}
