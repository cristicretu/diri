package diri

// Composer dictation + per-message read-aloud.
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
	started_at:  f64, // app elapsed seconds when Recording began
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
	// Read-aloud: which assistant message is being spoken + per-chat header speaker button
	read_tid:     [64]u8,
	read_tid_len: int,
	read_mi:      int,
	read_spoke_at: f64, // app clock when TTS was last speaking (a moment's grace before clearing)
	hdr_btn_r:    Rect,
	hdr_btn_vis:  bool,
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
// that window scrolls in from the right.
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

dict_on_listening :: proc(d: ^Dictation, now: f64) {
	if d.phase == .Starting {
		d.phase = .Recording
		d.started_at = now
	}
}

dict_elapsed :: proc(d: ^Dictation, now: f64) -> f32 {
	if d.phase != .Recording && d.phase != .Transcribing do return 0
	return f32(max(0, now - d.started_at))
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
	if voice_begin_stt(&app.voice) do voice_stop_all(&app.voice)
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
			g_cvoice.read_spoke_at = app.elapsed_sec
		} else if app.elapsed_sec - g_cvoice.read_spoke_at > 0.35 {
			g_cvoice.read_mi = -1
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

cvoice_reading_thread :: proc(tid: string) -> bool {
	return g_cvoice.read_mi >= 0 && len(tid) > 0 && string(g_cvoice.read_tid[:g_cvoice.read_tid_len]) == tid
}

cvoice_mark_reading :: proc(tid: string, mi: int) {
	n := min(len(tid), len(g_cvoice.read_tid))
	copy(g_cvoice.read_tid[:n], tid[:n])
	g_cvoice.read_tid_len = n
	g_cvoice.read_mi = mi
	g_cvoice.read_spoke_at = g_app.elapsed_sec
}

// Speaks one reply, or stops it when it is the one being read.
cvoice_toggle_read_aloud :: proc(app: ^App_State, tid: string, mi: int, text: string) {
	if cvoice_reading(tid, mi) {
		voice_stop_all(&app.voice)
		app.voice.tts_interrupted_by_user = true
		g_cvoice.read_mi = -1
		return
	}
	spoken := voice_prepare_reply_for_tts(&app.voice, text, context.temp_allocator)
	if len(spoken) == 0 do return
	voice_speak(&app.voice, spoken)
	cvoice_mark_reading(tid, mi)
}

cvoice_set_speak_mode :: proc(app: ^App_State, mode: Voice_Speak_Mode) {
	if voice_set_speak_mode(&app.voice, mode) {
		voice_stop_all(&app.voice)
		g_cvoice.read_mi = -1
	}
	persist_prefs_to_daemon(app)
}

cvoice_cycle_speak_mode :: proc(app: ^App_State) {
	next: Voice_Speak_Mode
	switch app.voice.speak_mode {
	case .Per_Chat:  next = .All_Chats
	case .All_Chats: next = .Off
	case .Off:       next = .Per_Chat
	}
	cvoice_set_speak_mode(app, next)
}

cvoice_toggle_thread_speak :: proc(app: ^App_State, tid: string) -> bool {
	if len(tid) == 0 do return false
	now_on, should_stop := voice_toggle_thread_speak(&app.voice, tid)
	if !now_on && (should_stop || cvoice_reading_thread(tid)) {
		voice_stop_all(&app.voice)
		g_cvoice.read_mi = -1
	}
	return now_on
}

@(private = "file")
cvoice_hdr_tip :: proc(loc: Locale, on: bool) -> string {
	switch loc {
	case .EN: return on ? "Mute this chat" : "Read this chat aloud"
	case .ES: return on ? "Silenciar este chat" : "Leer este chat en voz alta"
	case .ZH: return on ? "静音此对话" : "朗读此对话"
	}
	return on ? "Mute this chat" : "Read this chat aloud"
}

// Per-chat speaker button in the chat header (mirrors Diri 1.0's title-bar read-aloud toggle).
// Hidden when Read replies aloud is set to Off. Returns the updated left edge for the header trail.
cvoice_draw_header_btn :: proc(
	dl: ^Draw_List,
	app: ^App_State,
	th: ^Theme,
	tid: string,
	right_edge, hdr_y, hdr_h, mx, my: f32,
	blocked: bool,
) -> f32 {
	g_cvoice.hdr_btn_vis = false
	g_cvoice.hdr_btn_r = {}
	when !HAS_VOICE do return right_edge
	if len(tid) == 0 || app.voice.speak_mode == .Off do return right_edge

	sz: f32 = 26.0
	r := Rect{right_edge - sz, hdr_y + (hdr_h - sz) * 0.5, sz, sz}
	g_cvoice.hdr_btn_r = r
	g_cvoice.hdr_btn_vis = true

	on := voice_thread_reads_aloud(&app.voice, tid)
	speaking := on && cvoice_reading_thread(tid) && app.voice.tts_phase == .Speaking
	hov := !blocked && rect_contains(r, mx, my)
	if speaking {
		draw_rect(dl, r, th.active_fill, 7.0, th.border, 1.0)
	} else if on {
		draw_rect(dl, r, hov ? th.active_fill : th.hover_fill, 7.0, th.border, 1.0)
	} else if hov {
		draw_rect(dl, r, th.hover_fill, 7.0)
	}
	col := (on || hov) ? th.text : th.text_muted
	draw_ui_icon(dl, .Volume_Max, r.x + sz * 0.5, r.y + sz * 0.5, 13.0, col)
	if !on {
		for k in 0 ..< 5 {
			f := f32(k) / 4.0
			sx := r.x + 7.5 + f * 11.0
			sy := r.y + 7.5 + f * 11.0
			draw_rect(dl, Rect{sx - 1.0, sy - 1.0, 2.0, 2.0}, col, 1.0)
		}
	}
	tip(r, cvoice_hdr_tip(app.locale, on), "", 67, blocked)
	return r.x - 6.0
}

cvoice_header_click :: proc(app: ^App_State, tid: string, x, y: f32) -> bool {
	when !HAS_VOICE do return false
	if !g_cvoice.hdr_btn_vis || !rect_contains(g_cvoice.hdr_btn_r, x, y) do return false
	_ = cvoice_toggle_thread_speak(app, tid)
	return true
}

cvoice_set_auto_speak :: proc(app: ^App_State, on: bool) {
	cvoice_set_speak_mode(app, on ? .All_Chats : .Per_Chat)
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

// How much of "+" still shows while dictation's ✕ takes its place: gone by halfway through the swap.
cvoice_plus_alpha :: proc() -> f32 {return clamp(1 - ease_out(g_cvoice.swap) * 2, 0, 1)}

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

DICT_TRACK_BARS :: 14 // bars in the composer's level track

// Draws the mic at `slot` on the meta row, or while dictating: ✓ in `slot` with a level track and
// timer sliding out to its left, and ✕ to the left of the track. The composer box above stays full
// width so streaming words never wrap or jump. Returns the new left edge of the voice controls.
draw_composer_voice :: proc(
	dl: ^Draw_List,
	hit: ^Composer_Voice_Hit,
	slot: Rect,
	min_x: f32,
	th: ^Theme,
	mx, my: f32,
	blocked: bool,
	now: f64,
) -> f32 {
	d := &g_cvoice.dict
	e := ease_out(g_cvoice.swap)
	g_cvoice.mic_r = {}
	g_cvoice.cancel_r = {}
	g_cvoice.done_r = {}
	g_cvoice.settings_r = {}
	hit.settings_r = {}

	when !HAS_VOICE do return slot.x + slot.w
	by, btn_h := slot.y, slot.h
	cx, cy := slot.x + btn_h * 0.5, slot.y + btn_h * 0.5
	// Icons swap in sequence, never overlapping: the old one is gone by halfway, then the new one
	// comes in (out_a / in_a); the track rides the whole swap.
	out_a := clamp(1 - e * 2, 0, 1)
	in_a := clamp(e * 2 - 1, 0, 1)
	// Idle mic: same ghost treatment, size and colour as the composer's "+" button.
	if out_a > 0.001 {
		a := out_a
		hov := !blocked && !dict_active(d) && rect_contains(slot, mx, my)
		if hov do draw_rect(dl, slot, fade(th.hover_fill, a), btn_h * 0.5)
		draw_ui_icon(dl, .Microphone_01, cx, cy, 14.0 * (0.85 + 0.15 * a), fade(hov ? th.text : th.text_secondary, a))
		if !dict_active(d) {
			hit.mic_r = slot
			g_cvoice.mic_r = slot
		}
	}
	if e <= 0.001 do return slot.x

	// ✓ in the mic's slot: tinted, not filled, so Send above stays the one primary button.
	starting := d.phase == .Starting
	is_err := d.phase == .Error
	is_confirm := d.phase == .Confirm_Perm
	if !is_err && !is_confirm {
		d_hov := !blocked && !starting && rect_contains(slot, mx, my)
		dbg := d_hov ? th.pressed_fill : th.hover_fill
		ds := btn_h * (0.85 + 0.15 * in_a)
		draw_rect(dl, Rect{cx - ds * 0.5, cy - ds * 0.5, ds, ds}, fade(dbg, in_a), ds * 0.5)
		if d.phase == .Transcribing || starting {
			draw_matrix_loader(dl, cx, cy, now, fade(th.text_muted, in_a), 1.6, 1.2)
		} else {
			draw_ui_icon(dl, .Check, cx, cy, 12.0, fade(th.text, in_a))
		}
		if !starting {
			hit.done_r = slot
			g_cvoice.done_r = slot
		}
	}

	// The track beside it slides out of the mic: 8 pt and a fade.
	right := ((is_err || is_confirm) ? slot.x + btn_h : slot.x) - 8.0 + (1 - e) * 8.0
	box := Rect{right - 200, by, 200, btn_h}
	track_left: f32
	if is_err || is_confirm {
		msg := dict_error(d)
		action := ""
		if is_confirm {
			msg, action = cvoice_confirm_copy(g_app.locale)
		} else if d.denied_perm != 0 {
			_, action = cvoice_denied_copy(g_app.locale, d.denied_perm)
		}
		left := min_x + btn_h + 6
		if len(action) > 0 {
			w := min(measure_text(action, 11.5, .Medium) + 16, max(0, right - left))
			sr := Rect{right - w, by + 1, w, btn_h - 2}
			hov := !blocked && rect_contains(sr, mx, my)
			draw_rect(dl, sr, fade(hov ? th.pressed_fill : th.hover_fill, e), sr.h * 0.5)
			draw_text_center(dl, action, sr, 11.5, fade(th.text, e), .Medium)
			hit.settings_r = sr
			g_cvoice.settings_r = sr
			right = sr.x - 8
		}
		w := min(measure_text(msg, 12.0, .Regular), max(0, right - left))
		if w > 0 do draw_text_ellipsized(dl, msg, right - w, box, w, 12.0, fade(is_err ? DICT_RED : th.text, e), .Regular)
		track_left = right - w - 4.0
	} else if d.phase == .Transcribing {
		lbl := "Transcribing…"
		w := measure_text(lbl, 12.0, .Regular)
		draw_text_centered_y(dl, lbl, right - w, box, 12.0, fade(th.text_muted, e))
		track_left = right - w - 4.0
	} else {
		bar_w: f32 = 2.0
		gap: f32 = 2.0
		wave_w := f32(DICT_TRACK_BARS) * (bar_w + gap) - gap
		tbuf: [16]u8
		ts := dict_format_elapsed(dict_elapsed(d, now), tbuf[:])
		tw := f32(len(ts)) * measure_text("0", 11.5, .Regular)
		x := right - wave_w - 8.0 - tw - 6.0 - 7.0
		track_left = x - 4.0
		draw_rect(dl, Rect{x, cy - 3.5, 7.0, 7.0}, fade(starting ? th.text_muted : DICT_RED, e), 3.5)
		x += 7.0 + 6.0
		x += draw_tabular(dl, ts, x, box, 11.5, fade(th.text_muted, e)) + 8.0
		full_h: f32 = 13.0
		for i in 0 ..< DICT_TRACK_BARS {
			lvl := starting ? f32(0) : d.wave[DICT_WAVE_BARS - DICT_TRACK_BARS + i]
			bh := max(3.0, max(0.2, lvl) * full_h)
			draw_rect(dl, Rect{right - wave_w + f32(i) * (bar_w + gap), cy - bh * 0.5, bar_w, bh}, fade(th.text, e * (0.3 + lvl * 0.55)), 1.0)
		}
	}

	// ✕ to the left of the track (the caller fades "+" out as dictation opens).
	cr := Rect{track_left - btn_h, by, btn_h, btn_h}
	c_hov := !blocked && rect_contains(cr, mx, my)
	if c_hov do draw_rect(dl, cr, fade(th.hover_fill, e), cr.h * 0.5)
	draw_ui_icon(dl, .X_Close, cr.x + cr.w * 0.5, cr.y + cr.h * 0.5, 12.0 * (0.85 + 0.15 * in_a), fade(c_hov ? th.text : th.text_secondary, in_a))
	hit.cancel_r = cr
	g_cvoice.cancel_r = cr
	return cr.x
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
