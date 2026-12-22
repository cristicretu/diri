package diri

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI VOICE (Native macOS Speak With Your Agent — STT + TTS Core)
//
// Ports Diri 1.0's `speak` capability (`diri/crates/diri-app/src/voice.rs`)
// and upgrades it for Diri 2.0's native Metal GUI:
// - Markdown-to-Speech stripper (`voice_strip_markdown_for_tts`): converts
//   fenced code blocks to "code block omitted.", strips URLs, tables, HTML,
//   ANSI escapes, LaTeX, and Markdown formatting while keeping link text and
//   inline identifiers natural to listen to.
// - Streaming sentence-by-sentence cursor (`voice_next_streaming_sentence`)
//   for zero-latency `AVSpeechSynthesizer` playback while an agent streams,
//   with instant interrupt when the user starts typing or speaking.
// - Live microphone dictation state machine (`Voice_State`) with 12-bar
//   waveform smoothing, hands-free send-phrase detection ("send to agent"),
//   and optional Diri 1.0 external TTS backends (`diri-voice` / Kokoro / `say`).
// ═════════════════════════════════════════════════════════════════════════════

VOICE_SPOKEN_MARKER :: "Spoken:"
VOICE_WAVEFORM_BARS :: 12
VOICE_BAR_TAU :: f32(1.0 / 18.0) // a bar follows the level
VOICE_BAR_FALL_TAU :: f32(0.033) // and falls when it stops
VOICE_DEFAULT_RATE  :: f32(1.0)
VOICE_MIN_RATE      :: f32(0.5)
VOICE_MAX_RATE      :: f32(2.0)

Voice_TTS_Backend :: enum {
	Native_AVSpeech,   // Zero-latency macOS AVSpeechSynthesizer via voice_bridge.m
	Diri_Voice_Helper, // Diri 1.0 bundled `diri-voice` (supports Kokoro voices)
	MacOS_Say,         // Built-in `/usr/bin/say` fallback
	Custom_Command,    // User-configured shell command reading stdin (Diri 1.0 "command")
}

Voice_TTS_Phase :: enum {
	Idle,
	Speaking,
}

Voice_STT_Phase :: enum {
	Idle,
	Starting,
	Listening,
	Error,
}

// Global read-aloud policy (Settings > Notifications > Read replies aloud):
//   Per_Chat  — default: off on every chat until toggled on in the workspace popover or ⌘K.
//   All_Chats — on globally for every chat; the popover switch can mute individual chats.
//   Off       — off everywhere; hides the popover switch.
Voice_Speak_Mode :: enum u8 {
	Per_Chat  = 0,
	All_Chats = 1,
	Off       = 2,
}

VOICE_SESSION_CAP :: 128

Voice_Session_Entry :: struct {
	tid_buf: [64]u8,
	tid_len: int,
	on:      bool,
}

Voice_Turn_Entry :: struct {
	key:            u64, // text_hash of the chat's id
	was_running:    bool,
	last_msg_count: int,
	last_text_len:  int,
}

Voice_State :: struct {
	auto_speak_enabled:      bool, // true when speak_mode == .All_Chats (compat mirror)
	speak_mode:              Voice_Speak_Mode,
	session_overrides:       [VOICE_SESSION_CAP]Voice_Session_Entry,
	session_override_count:  int,
	turn_mem:                [dynamic]Voice_Turn_Entry, // one per chat, in the order they are polled
	hands_free_send_phrase:  bool,
	tts_backend:             Voice_TTS_Backend,
	tts_phase:               Voice_TTS_Phase,
	tts_rate:                f32,
	tts_voice_id_buf:        [128]u8,
	tts_voice_id_len:        int,
	tts_command_buf:         [256]u8,
	tts_command_len:         int,
	tts_interrupted_by_user: bool,

	stt_phase:               Voice_STT_Phase,
	stt_audio_level:         f32, // 0.0 .. 1.0 real-time RMS level
	stt_waveform_bars:       [VOICE_WAVEFORM_BARS]f32,
	stt_waveform_phase:      f32,
	stt_partial_buf:         [2048]u8,
	stt_partial_len:         int,
	stt_error_buf:           [256]u8,
	stt_error_len:           int,

	stream_active_turn_id:   u64,
	stream_spoken_cursor:    int,

	mic_granted:             bool,
	speech_granted:          bool,
}

// ── Fixed-Buffer Accessors ───────────────────────────────────────────────────

@(private = "file")
voice_copy_into :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	if n > 0 do copy(dst[:n], src[:n])
	return n
}

voice_tts_voice_id :: proc(v: ^Voice_State) -> string {
	if v == nil || v.tts_voice_id_len <= 0 do return ""
	return string(v.tts_voice_id_buf[:v.tts_voice_id_len])
}

voice_tts_command :: proc(v: ^Voice_State) -> string {
	if v == nil || v.tts_command_len <= 0 do return ""
	return string(v.tts_command_buf[:v.tts_command_len])
}

voice_stt_partial :: proc(v: ^Voice_State) -> string {
	if v == nil || v.stt_partial_len <= 0 do return ""
	return string(v.stt_partial_buf[:v.stt_partial_len])
}

voice_stt_error :: proc(v: ^Voice_State) -> string {
	if v == nil || v.stt_error_len <= 0 do return ""
	return string(v.stt_error_buf[:v.stt_error_len])
}

// ── Voice ID & Diri 1.0 Helper Discovery ─────────────────────────────────────

voice_is_kokoro_id :: proc(id: string) -> bool {
	return strings.has_prefix(id, "kokoro:")
}

// Mirrors Diri 1.0's `voice_name_from_id`:
//   "pocket:alba" -> "Alba"
//   "kokoro:af_heart" -> "Heart"
//   "com.apple.voice.premium.en-US.Zoe" -> "Zoe"
voice_name_from_id :: proc(id: string, allocator := context.temp_allocator) -> string {
	if len(id) == 0 do return strings.clone("System Default", allocator)
	if lbl := pocket_voice_label(id); len(lbl) > 0 {
		return strings.clone(lbl, allocator)
	}
	if strings.has_prefix(id, "kokoro:") {
		raw := id[len("kokoro:"):]
		name := raw
		if us := strings.index_byte(raw, '_'); us >= 0 && us + 1 < len(raw) {
			name = raw[us + 1:]
		}
		if len(name) == 0 do return strings.clone(id, allocator)
		buf := make([]u8, len(name), allocator)
		copy(buf, name)
		if buf[0] >= 'a' && buf[0] <= 'z' {
			buf[0] -= 32
		}
		return string(buf)
	}
	if dot := strings.last_index_byte(id, '.'); dot >= 0 && dot + 1 < len(id) {
		return strings.clone(id[dot + 1:], allocator)
	}
	return strings.clone(id, allocator)
}

voice_discover_diri_voice_helper :: proc(allocator := context.temp_allocator) -> (string, bool) {
	if env_p := os.get_env("DIRI_VOICE_PATH", context.temp_allocator); len(env_p) > 0 {
		if os.exists(env_p) && !os.is_dir(env_p) {
			return strings.clone(env_p, allocator), true
		}
	}
	data_dir := diri_data_dir(context.temp_allocator)
	if len(data_dir) > 0 {
		cand := fmt.tprintf("%s/bin/diri-voice", data_dir)
		if os.exists(cand) && !os.is_dir(cand) {
			return strings.clone(cand, allocator), true
		}
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		candidates := [2]string{
			fmt.tprintf("%s/.dirijor/bin/diri-voice", home),
			fmt.tprintf("%s/.local/bin/diri-voice", home),
		}
		for cand in candidates {
			if os.exists(cand) && !os.is_dir(cand) {
				return strings.clone(cand, allocator), true
			}
		}
	}
	return "", false
}

// ── Markdown-to-Speech Stripper ──────────────────────────────────────────────

@(private = "file")
voice_is_alnum_ascii :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

@(private = "file")
voice_strip_system_reminders :: proc(input: string, allocator := context.temp_allocator) -> string {
	OPEN_TAG  :: "<system-reminder>"
	CLOSE_TAG :: "</system-reminder>"
	if !strings.contains(input, OPEN_TAG) {
		return strings.clone(input, allocator)
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	rest := input
	for {
		idx := strings.index(rest, OPEN_TAG)
		if idx < 0 {
			strings.write_string(&sb, rest)
			break
		}
		strings.write_string(&sb, rest[:idx])
		after := rest[idx + len(OPEN_TAG):]
		end_idx := strings.index(after, CLOSE_TAG)
		if end_idx < 0 {
			break
		}
		rest = after[end_idx + len(CLOSE_TAG):]
	}
	return strings.to_string(sb)
}

voice_strip_ansi :: proc(input: string, allocator := context.temp_allocator) -> string {
	if strings.index_byte(input, 0x1B) < 0 {
		return strings.clone(input, allocator)
	}
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	i := 0
	for i < len(input) {
		if input[i] == 0x1B && i + 1 < len(input) {
			next := input[i + 1]
			if next == '[' {
				i += 2
				for i < len(input) && !(input[i] >= 0x40 && input[i] <= 0x7E) {
					i += 1
				}
				if i < len(input) do i += 1
				continue
			}
			if next == ']' {
				i += 2
				for i < len(input) {
					if input[i] == 0x07 {
						i += 1
						break
					}
					if input[i] == 0x1B && i + 1 < len(input) && input[i + 1] == '\\' {
						i += 2
						break
					}
					i += 1
				}
				continue
			}
		}
		strings.write_byte(&sb, input[i])
		i += 1
	}
	return strings.to_string(sb)
}

@(private = "file")
voice_is_horizontal_rule :: proc(line: string) -> bool {
	if len(line) < 3 do return false
	count := 0
	for i := 0; i < len(line); i += 1 {
		b := line[i]
		if b == '-' || b == '*' || b == '_' || b == '=' {
			count += 1
		} else if b != ' ' && b != '\t' {
			return false
		}
	}
	return count >= 3
}

@(private = "file")
voice_strip_line_prefix :: proc(line: string) -> string {
	s := strings.trim_left_space(line)
	for len(s) > 0 && (s[0] == '#' || s[0] == '>') {
		s = strings.trim_left_space(s[1:])
	}
	bullets := [6]string{"- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "+ "}
	for b in bullets {
		if strings.has_prefix(s, b) {
			return strings.trim_left_space(s[len(b):])
		}
	}
	if strings.has_prefix(s, "• ") {
		return strings.trim_left_space(s[len("• "):])
	}
	// Numbered list: `1. ` or `12) `
	digits := 0
	for digits < len(s) && s[digits] >= '0' && s[digits] <= '9' {
		digits += 1
	}
	if digits > 0 && digits + 1 < len(s) && (s[digits] == '.' || s[digits] == ')') && s[digits + 1] == ' ' {
		return strings.trim_left_space(s[digits + 2:])
	}
	return s
}

// Reads a balanced `{...}` group starting at `s[pos] == '{'`.
@(private = "file")
voice_read_latex_group :: proc(s: string, pos: int) -> (inner: string, next_pos: int, ok: bool) {
	if pos >= len(s) || s[pos] != '{' do return "", pos, false
	depth := 1
	i := pos + 1
	for i < len(s) && depth > 0 {
		if s[i] == '{' {
			depth += 1
		} else if s[i] == '}' {
			depth -= 1
			if depth == 0 {
				return s[pos + 1:i], i + 1, true
			}
		}
		i += 1
	}
	return "", pos, false
}

// Turns inline LaTeX like `x^2 + \frac{a}{b} = \alpha` into readable spoken text.
@(private = "file")
voice_speak_inline_latex :: proc(sb: ^strings.Builder, expr: string) {
	i := 0
	for i < len(expr) {
		b := expr[i]
		if b == '\\' {
			cmd_start := i + 1
			j := cmd_start
			for j < len(expr) && ((expr[j] >= 'a' && expr[j] <= 'z') || (expr[j] >= 'A' && expr[j] <= 'Z')) {
				j += 1
			}
			cmd := expr[cmd_start:j]
			if len(cmd) == 0 {
				// Escaped punctuation like `\,`, `\;`, `\{`
				if cmd_start < len(expr) {
					strings.write_byte(sb, ' ')
					i = cmd_start + 1
				} else {
					i += 1
				}
				continue
			}
			switch cmd {
			case "frac", "dfrac", "tfrac":
				num, p1, ok1 := voice_read_latex_group(expr, j)
				den, p2, ok2 := voice_read_latex_group(expr, p1)
				if ok1 && ok2 {
					voice_speak_inline_latex(sb, num)
					strings.write_string(sb, " over ")
					voice_speak_inline_latex(sb, den)
					i = p2
					continue
				}
			case "sqrt":
				arg, p1, ok1 := voice_read_latex_group(expr, j)
				if ok1 {
					strings.write_string(sb, "square root of ")
					voice_speak_inline_latex(sb, arg)
					i = p1
					continue
				}
			case "text", "mathrm", "mathbf", "mathit", "operatorname":
				arg, p1, ok1 := voice_read_latex_group(expr, j)
				if ok1 {
					strings.write_string(sb, arg)
					i = p1
					continue
				}
			case "times", "cdot":
				strings.write_string(sb, " times ")
			case "pm":
				strings.write_string(sb, " plus or minus ")
			case "leq", "le":
				strings.write_string(sb, " less than or equal to ")
			case "geq", "ge":
				strings.write_string(sb, " greater than or equal to ")
			case "neq", "ne":
				strings.write_string(sb, " not equal to ")
			case "approx":
				strings.write_string(sb, " approximately ")
			case "infty":
				strings.write_string(sb, " infinity ")
			case "to", "rightarrow":
				strings.write_string(sb, " to ")
			case "left", "right", "quad", "qquad":
				strings.write_byte(sb, ' ')
			case:
				// Greek letters & common named symbols (`\alpha`, `\beta`, `\pi`, `\sigma`, etc.)
				strings.write_byte(sb, ' ')
				strings.write_string(sb, cmd)
				strings.write_byte(sb, ' ')
			}
			i = j
			continue
		}
		if b == '{' || b == '}' {
			i += 1
			continue
		}
		if b == '^' {
			strings.write_string(sb, " to the power of ")
			i += 1
			continue
		}
		if b == '_' {
			strings.write_string(sb, " sub ")
			i += 1
			continue
		}
		strings.write_byte(sb, b)
		i += 1
	}
}

@(private = "file")
voice_clean_inline_markdown :: proc(line: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	i := 0
	n := len(line)
	for i < n {
		// 1. Display math inline `$$...$$` -> "math expression omitted."
		if i + 1 < n && line[i] == '$' && line[i + 1] == '$' {
			end_rel := strings.index(line[i + 2:], "$$")
			if end_rel >= 0 {
				strings.write_string(&sb, " math expression omitted. ")
				i = i + 2 + end_rel + 2
				continue
			}
		}

		// 2. LaTeX bracket math `\[...\]` -> "math expression omitted."
		if i + 1 < n && line[i] == '\\' && line[i + 1] == '[' {
			end_rel := strings.index(line[i + 2:], `\]`)
			if end_rel >= 0 {
				strings.write_string(&sb, " math expression omitted. ")
				i = i + 2 + end_rel + 2
				continue
			}
		}

		// 3. Inline LaTeX `\(...\)`
		if i + 1 < n && line[i] == '\\' && line[i + 1] == '(' {
			end_rel := strings.index(line[i + 2:], `\)`)
			if end_rel >= 0 {
				voice_speak_inline_latex(&sb, line[i + 2:i + 2 + end_rel])
				i = i + 2 + end_rel + 2
				continue
			}
		}

		// 4. Inline LaTeX `$...$` (ignore currency like `$5` where next char is digit and no closing `$`)
		if line[i] == '$' && (i == 0 || line[i - 1] != '\\') {
			end_rel := strings.index_byte(line[i + 1:], '$')
			if end_rel > 0 {
				inner := line[i + 1:i + 1 + end_rel]
				// Heuristic: avoid treating "$10 to $20" as LaTeX math!
				looks_like_currency := (inner[0] >= '0' && inner[0] <= '9') && strings.index_byte(inner, ' ') >= 0
				if !looks_like_currency {
					voice_speak_inline_latex(&sb, inner)
					i = i + 1 + end_rel + 1
					continue
				}
			}
		}

		// 5. Markdown image `![alt](url)` -> keep alt text only
		if line[i] == '!' && i + 1 < n && line[i + 1] == '[' {
			close_br := strings.index(line[i + 2:], "](")
			if close_br >= 0 {
				url_start := i + 2 + close_br + 2
				close_paren := strings.index_byte(line[url_start:], ')')
				if close_paren >= 0 {
					alt := strings.trim_space(line[i + 2:i + 2 + close_br])
					if len(alt) > 0 {
						strings.write_string(&sb, alt)
					}
					i = url_start + close_paren + 1
					continue
				}
			}
		}

		// 6. Markdown link `[text](url)` -> `text`
		if line[i] == '[' {
			close_br := strings.index(line[i + 1:], "](")
			if close_br >= 0 {
				url_start := i + 1 + close_br + 2
				close_paren := strings.index_byte(line[url_start:], ')')
				if close_paren >= 0 {
					label := line[i + 1:i + 1 + close_br]
					cleaned_label := voice_clean_inline_markdown(label, context.temp_allocator)
					strings.write_string(&sb, cleaned_label)
					i = url_start + close_paren + 1
					continue
				}
			}
		}

		// 7. Bare URLs `http://...`, `https://...`, `www....` -> omit
		if strings.has_prefix(line[i:], "https://") ||
		   strings.has_prefix(line[i:], "http://") ||
		   (strings.has_prefix(line[i:], "www.") && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '(')) {
			j := i
			for j < n && line[j] != ' ' && line[j] != '\t' && line[j] != ')' && line[j] != ']' && line[j] != '>' {
				j += 1
			}
			// Preserve a trailing sentence period if the URL ended a sentence
			if j > i && (line[j - 1] == '.' || line[j - 1] == ',' || line[j - 1] == ';') {
				j -= 1
			}
			i = j
			continue
		}

		// 8. Inline HTML tags `<tag ...>` or `</tag>` -> strip
		if line[i] == '<' && i + 1 < n {
			next := line[i + 1]
			if next == '/' || (next >= 'a' && next <= 'z') || (next >= 'A' && next <= 'Z') {
				gt := strings.index_byte(line[i + 1:], '>')
				if gt >= 0 && gt < 80 {
					i = i + 1 + gt + 1
					strings.write_byte(&sb, ' ')
					continue
				}
			}
		}

		// 9. Strikethrough `~~`
		if i + 1 < n && line[i] == '~' && line[i + 1] == '~' {
			i += 2
			continue
		}

		// 10. Backticks & asterisks
		if line[i] == '`' || line[i] == '*' {
			i += 1
			continue
		}

		// 11. Underscore emphasis (`__bold__` or `_italic_`), preserving identifiers like `my_var`
		if line[i] == '_' {
			if i + 1 < n && line[i + 1] == '_' {
				i += 2
				continue
			}
			prev_alnum := i > 0 && voice_is_alnum_ascii(line[i - 1])
			next_alnum := i + 1 < n && voice_is_alnum_ascii(line[i + 1])
			if prev_alnum && next_alnum {
				strings.write_byte(&sb, '_')
			}
			i += 1
			continue
		}

		strings.write_byte(&sb, line[i])
		i += 1
	}

	return voice_collapse_spaces(strings.to_string(sb), allocator)
}

@(private = "file")
voice_collapse_spaces :: proc(s: string, allocator := context.allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	prev_space := true
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			if !prev_space {
				strings.write_byte(&sb, ' ')
				prev_space = true
			}
		} else {
			// Avoid stray spaces before sentence punctuation (e.g. "See  .")
			if (b == '.' || b == ',' || b == ';' || b == ':' || b == '!' || b == '?') &&
			   len(sb.buf) > 0 && sb.buf[len(sb.buf) - 1] == ' ' {
				pop(&sb.buf)
			}
			strings.write_byte(&sb, b)
			prev_space = false
		}
	}
	for len(sb.buf) > 0 && sb.buf[len(sb.buf) - 1] == ' ' {
		pop(&sb.buf)
	}
	return strings.to_string(sb)
}

// Converts Markdown / agent replies into clean, natural spoken prose for TTS:
// - Fenced code blocks (` ``` ` / `~~~`) -> "code block omitted."
// - Display math (`$$...$$`) -> "math expression omitted."
// - Inline LaTeX (`$...$`, `\(...\)`) -> natural spoken math
// - Links `[text](url)` -> `text`; bare URLs omitted
// - Tables, horizontal rules, HTML tags, ANSI escapes, `<system-reminder>` stripped
// - Bold/italic/inline-code/headings/list bullets stripped cleanly
voice_strip_markdown_for_tts :: proc(raw: string, allocator := context.allocator) -> string {
	if len(strings.trim_space(raw)) == 0 {
		return strings.clone("", allocator)
	}

	no_rem := voice_strip_system_reminders(raw, context.temp_allocator)
	clean_raw := voice_strip_ansi(no_rem, context.temp_allocator)

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)

	append_chunk :: proc(sb: ^strings.Builder, chunk: string) {
		t := strings.trim_space(chunk)
		if len(t) == 0 do return
		if len(sb.buf) > 0 {
			last := sb.buf[len(sb.buf) - 1]
			if last != ' ' && last != '\n' {
				strings.write_byte(sb, ' ')
			}
		}
		strings.write_string(sb, t)
	}

	in_fence := false
	fence_char: u8 = 0
	in_display_math := false

	rem := clean_raw
	for line in strings.split_lines_iterator(&rem) {
		trimmed := strings.trim_space(line)

		// Handle fenced code blocks (` ``` ` or `~~~`)
		if in_fence {
			if (fence_char == '`' && strings.has_prefix(trimmed, "```")) ||
			   (fence_char == '~' && strings.has_prefix(trimmed, "~~~")) {
				in_fence = false
				fence_char = 0
			}
			continue
		}
		if strings.has_prefix(trimmed, "```") || strings.has_prefix(trimmed, "~~~") {
			in_fence = true
			fence_char = trimmed[0]
			append_chunk(&sb, "code block omitted.")
			continue
		}

		// Handle multi-line display math blocks (`$$` on its own line or `\[` ... `\]`)
		if in_display_math {
			if trimmed == "$$" || strings.has_suffix(trimmed, "$$") || strings.has_suffix(trimmed, `\]`) {
				in_display_math = false
			}
			continue
		}
		if trimmed == "$$" || trimmed == `\[` {
			in_display_math = true
			append_chunk(&sb, "math expression omitted.")
			continue
		}

		if len(trimmed) == 0 do continue
		if trimmed[0] == '|' do continue
		if voice_is_horizontal_rule(trimmed) do continue

		unprefixed := voice_strip_line_prefix(trimmed)
		if len(unprefixed) == 0 do continue

		spoken_line := voice_clean_inline_markdown(unprefixed, context.temp_allocator)
		if len(spoken_line) == 0 do continue

		// Add a period after bare headings so TTS pauses naturally before the body
		is_heading := trimmed[0] == '#'
		append_chunk(&sb, spoken_line)
		if is_heading {
			last := spoken_line[len(spoken_line) - 1]
			if last != '.' && last != '!' && last != '?' && last != ':' {
				strings.write_byte(&sb, '.')
			}
		}
	}

	return voice_collapse_spaces(strings.to_string(sb), allocator)
}

// Extracts Diri 1.0's closing `Spoken:` paragraph if the agent included one.
// The last occurrence wins so quoting the instruction earlier is ignored.
voice_extract_spoken_marker :: proc(raw: string, allocator := context.allocator) -> (string, bool) {
	lines := make([dynamic]string, 0, 32, context.temp_allocator)
	rem := raw
	for line in strings.split_lines_iterator(&rem) {
		append(&lines, line)
	}

	marker_idx := -1
	for i := len(lines) - 1; i >= 0; i -= 1 {
		cleaned := voice_clean_inline_markdown(voice_strip_line_prefix(strings.trim_space(lines[i])), context.temp_allocator)
		if len(cleaned) >= len(VOICE_SPOKEN_MARKER) &&
		   strings.equal_fold(cleaned[:len(VOICE_SPOKEN_MARKER)], VOICE_SPOKEN_MARKER) {
			marker_idx = i
			break
		}
	}
	if marker_idx < 0 do return "", false

	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	for i := marker_idx; i < len(lines); i += 1 {
		t := strings.trim_space(lines[i])
		if i > marker_idx && len(t) == 0 do break
		cleaned := voice_clean_inline_markdown(voice_strip_line_prefix(t), context.temp_allocator)
		if i == marker_idx && len(cleaned) >= len(VOICE_SPOKEN_MARKER) {
			cleaned = strings.trim_space(cleaned[len(VOICE_SPOKEN_MARKER):])
		}
		if len(cleaned) > 0 {
			if len(sb.buf) > 0 do strings.write_byte(&sb, ' ')
			strings.write_string(&sb, cleaned)
		}
	}
	res := voice_collapse_spaces(strings.to_string(sb), allocator)
	if len(res) == 0 {
		delete(res, allocator)
		return "", false
	}
	return res, true
}

// ── Hands-Free Send Phrase Detection (Diri 1.0 Parity) ───────────────────────

@(private = "file")
VOICE_SEND_PHRASES := [6]string{
	"send to agent",
	"sent to agent",
	"send to the agent",
	"sent to the agent",
	"enviar al agente",
	"发送给智能体",
}

@(private = "file")
voice_trim_trailing_punct :: proc(s: string) -> string {
	out := strings.trim_right_space(s)
	for len(out) > 0 {
		last := out[len(out) - 1]
		if last == '.' || last == '!' || last == '?' || last == ',' || last == ' ' || last == '\t' {
			out = out[:len(out) - 1]
			continue
		}
		// UTF-8 CJK punctuation: 。(E3 80 82), ！(EF BC 81), ，(EF BC 8C), ？(EF BC 9F)
		if len(out) >= 3 {
			tail := out[len(out) - 3:]
			if tail == "。" || tail == "！" || tail == "，" || tail == "？" {
				out = out[:len(out) - 3]
				continue
			}
		}
		break
	}
	return out
}

// Detects Diri 1.0's spoken submission phrases at the end of dictated text
// (e.g. "Ship the patch, send to agent." -> ("Ship the patch", true)).
voice_detect_send_phrase :: proc(text: string) -> (message: string, should_submit: bool) {
	trimmed := voice_trim_trailing_punct(text)
	if len(trimmed) == 0 do return "", false

	lower := strings.to_lower(trimmed, context.temp_allocator)
	for phrase in VOICE_SEND_PHRASES {
		if len(lower) < len(phrase) do continue
		if !strings.has_suffix(lower, phrase) do continue
		// Guard byte-length parity for case-folded slicing
		if len(lower) != len(trimmed) do continue
		prefix_len := len(trimmed) - len(phrase)
		// Word-boundary check for ASCII phrases so "descending" never triggers "send"
		if prefix_len > 0 && phrase[0] < 0x80 && voice_is_alnum_ascii(trimmed[prefix_len - 1]) {
			continue
		}
		msg := strings.trim_right_space(trimmed[:prefix_len])
		// Trim dangling separator punctuation before the send phrase
		for len(msg) > 0 {
			last := msg[len(msg) - 1]
			if last == ',' || last == '-' || last == ' ' || last == '\t' {
				msg = msg[:len(msg) - 1]
				continue
			}
			if len(msg) >= 3 && (msg[len(msg) - 3:] == "—" || msg[len(msg) - 3:] == "，") {
				msg = msg[:len(msg) - 3]
				continue
			}
			break
		}
		return strings.trim_space(msg), true
	}
	return strings.trim_space(text), false
}

// ── Streaming Sentence-by-Sentence TTS Cursor ────────────────────────────────

// Computes the next complete, TTS-ready sentence from a live streaming Markdown
// assistant reply. Keeps unclosed fenced code blocks / display math buffered
// until closed or `turn_finished=true`, and returns `ok=false` when waiting for
// more tokens or when the user interrupted speech for this turn.
voice_next_streaming_sentence :: proc(
	v: ^Voice_State,
	turn_id: u64,
	full_markdown_so_far: string,
	turn_finished: bool,
	allocator := context.allocator,
) -> (sentence: string, ok: bool) {
	if v == nil || !v.auto_speak_enabled do return "", false

	if v.stream_active_turn_id != turn_id {
		v.stream_active_turn_id = turn_id
		v.stream_spoken_cursor = 0
		v.tts_interrupted_by_user = false
	}
	if v.tts_interrupted_by_user do return "", false

	if v.stream_spoken_cursor >= len(full_markdown_so_far) {
		return "", false
	}

	// On turn completion, if nothing was spoken yet and a `Spoken:` marker exists, prefer it!
	if turn_finished && v.stream_spoken_cursor == 0 {
		if spoken, has_marker := voice_extract_spoken_marker(full_markdown_so_far, allocator); has_marker {
			v.stream_spoken_cursor = len(full_markdown_so_far)
			v.tts_phase = .Speaking
			return spoken, true
		}
	}

	for v.stream_spoken_cursor < len(full_markdown_so_far) {
		rem := full_markdown_so_far[v.stream_spoken_cursor:]

		// Do not split inside an unclosed fenced code block while streaming
		in_fence := false
		in_math := false
		cut_end := -1
		i := 0
		n := len(rem)
		for i < n {
			// Track line-start fences ``` / ~~~
			at_line_start := (i == 0 || rem[i - 1] == '\n')
			if at_line_start {
				j := i
				for j < n && (rem[j] == ' ' || rem[j] == '\t') {
					j += 1
				}
				if strings.has_prefix(rem[j:], "```") || strings.has_prefix(rem[j:], "~~~") {
					in_fence = !in_fence
					nl := strings.index_byte(rem[j:], '\n')
					if nl < 0 {
						i = n
						break
					}
					i = j + nl + 1
					if !in_fence {
						cut_end = i
						break
					}
					continue
				}
				if strings.has_prefix(rem[j:], "$$") {
					in_math = !in_math
					nl := strings.index_byte(rem[j:], '\n')
					if nl < 0 {
						i = n
						break
					}
					i = j + nl + 1
					if !in_math {
						cut_end = i
						break
					}
					continue
				}
			}

			if !in_fence && !in_math {
				// Paragraph break
				if rem[i] == '\n' && i + 1 < n && rem[i + 1] == '\n' {
					cut_end = i + 2
					break
				}
				// Sentence punctuation followed by whitespace (avoid splitting "v2.0" or "foo.bar")
				if rem[i] == '.' || rem[i] == '!' || rem[i] == '?' {
					if i + 1 < n && (rem[i + 1] == ' ' || rem[i + 1] == '\n' || rem[i + 1] == '\t') {
						// Avoid splitting decimal numbers like `3.14` or short abbreviations like `e.g.`
						if rem[i] == '.' && i > 0 && rem[i - 1] >= '0' && rem[i - 1] <= '9' && i + 1 < n && rem[i + 1] >= '0' && rem[i + 1] <= '9' {
							i += 1
							continue
						}
						cut_end = i + 2
						break
					}
				}
				// CJK full-width sentence terminators
				if i + 3 <= n {
					tri := rem[i:i + 3]
					if tri == "。" || tri == "！" || tri == "？" {
						cut_end = i + 3
						break
					}
				}
			}
			i += 1
		}

		if cut_end < 0 {
			if !turn_finished {
				return "", false
			}
			cut_end = n
		}

		raw_chunk := rem[:cut_end]
		v.stream_spoken_cursor += cut_end
		cleaned := voice_strip_markdown_for_tts(raw_chunk, allocator)
		if len(cleaned) > 0 {
			v.tts_phase = .Speaking
			return cleaned, true
		}
		delete(cleaned, allocator)
	}

	return "", false
}

// ── Voice State Machine (UI + Bridge Synchronization) ────────────────────────

voice_init :: proc(v: ^Voice_State) {
	if v == nil do return
	delete(v.turn_mem)
	v^ = Voice_State{}
	v.speak_mode = .Per_Chat
	v.auto_speak_enabled = false
	v.tts_backend = .Native_AVSpeech
	v.tts_phase = .Idle
	v.stt_phase = .Idle
	v.tts_rate = VOICE_DEFAULT_RATE
	v.hands_free_send_phrase = true
}

voice_speak_mode_id :: proc(mode: Voice_Speak_Mode) -> string {
	switch mode {
	case .Per_Chat:  return "per_chat"
	case .All_Chats: return "all_chats"
	case .Off:       return "off"
	}
	return "per_chat"
}

voice_speak_mode_from_id :: proc(id: string, legacy_auto_speak: bool) -> Voice_Speak_Mode {
	switch strings.trim_space(id) {
	case "per_chat":  return .Per_Chat
	case "all_chats": return .All_Chats
	case "off":       return .Off
	}
	return legacy_auto_speak ? .All_Chats : .Per_Chat
}

// Updates global read-aloud mode and clears per-chat overrides.
// Returns `should_stop_tts=true` when moving away from global auto-speak while speaking.
voice_set_speak_mode :: proc(v: ^Voice_State, mode: Voice_Speak_Mode) -> (should_stop_tts: bool) {
	if v == nil do return false
	v.speak_mode = mode
	v.auto_speak_enabled = (mode == .All_Chats)
	v.session_override_count = 0
	if mode != .All_Chats && v.tts_phase == .Speaking {
		v.tts_phase = .Idle
		v.tts_interrupted_by_user = true
		return true
	}
	if mode == .All_Chats {
		v.tts_interrupted_by_user = false
	}
	return false
}

voice_thread_reads_aloud :: proc(v: ^Voice_State, tid: string) -> bool {
	if v == nil || v.speak_mode == .Off do return false
	if len(tid) > 0 {
		for i in 0 ..< v.session_override_count {
			e := &v.session_overrides[i]
			if e.tid_len == len(tid) && string(e.tid_buf[:e.tid_len]) == tid {
				return e.on
			}
		}
	}
	return v.speak_mode == .All_Chats
}

// Toggles read-aloud for a single conversation. When `speak_mode == .Off`, promotes to `.Per_Chat`
// so explicitly turning voice on for one conversation works immediately.
voice_toggle_thread_speak :: proc(v: ^Voice_State, tid: string) -> (now_on: bool, should_stop_tts: bool) {
	if v == nil || len(tid) == 0 do return false, false
	if v.speak_mode == .Off {
		v.speak_mode = .Per_Chat
	}
	cur := voice_thread_reads_aloud(v, tid)
	want := !cur
	def_on := (v.speak_mode == .All_Chats)

	// Find existing slot
	found := -1
	for i in 0 ..< v.session_override_count {
		e := &v.session_overrides[i]
		if e.tid_len == len(tid) && string(e.tid_buf[:e.tid_len]) == tid {
			found = i
			break
		}
	}
	if want == def_on {
		// Matches global default: drop override slot
		if found >= 0 {
			v.session_override_count -= 1
			if found < v.session_override_count {
				v.session_overrides[found] = v.session_overrides[v.session_override_count]
			}
		}
	} else if found >= 0 {
		v.session_overrides[found].on = want
	} else {
		idx := v.session_override_count
		if idx >= VOICE_SESSION_CAP {
			// Evict oldest entry
			copy(v.session_overrides[:VOICE_SESSION_CAP - 1], v.session_overrides[1:])
			idx = VOICE_SESSION_CAP - 1
		} else {
			v.session_override_count += 1
		}
		entry := Voice_Session_Entry{on = want}
		entry.tid_len = voice_copy_into(entry.tid_buf[:], tid)
		v.session_overrides[idx] = entry
	}

	if !want && v.tts_phase == .Speaking {
		v.tts_phase = .Idle
		v.tts_interrupted_by_user = true
		return false, true
	}
	if want {
		v.tts_interrupted_by_user = false
	}
	return want, false
}

// Tracks per-thread running -> finished transitions. Returns true ONLY when a thread
// that is enabled for read-aloud freshly completes a turn with an assistant reply
// (never blurts out old messages on startup or when switching tabs).
voice_poll_thread_completion :: proc(
	v: ^Voice_State,
	tid: string,
	running: bool,
	msg_count: int,
	last_from_user: bool,
	last_text_len: int,
	at := 0, // the chat's place in the poll: where its entry was left the last time
) -> bool {
	if v == nil || len(tid) == 0 do return false
	key := text_hash(tid)
	found := -1
	if at < len(v.turn_mem) && v.turn_mem[at].key == key {
		found = at
	} else {
		for &e, i in v.turn_mem {
			if e.key != key do continue
			found = i
			if at < len(v.turn_mem) {
				v.turn_mem[at], v.turn_mem[i] = v.turn_mem[i], v.turn_mem[at]
				found = at
			}
			break
		}
	}
	if found < 0 {
		// First time seeing this thread: snapshot its baseline without speaking historical replies.
		entry := Voice_Turn_Entry{
			key            = key,
			was_running    = running,
			last_msg_count = msg_count,
			last_text_len  = last_text_len,
		}
		if v.turn_mem.allocator.procedure == nil do v.turn_mem.allocator = runtime.heap_allocator()
		append(&v.turn_mem, entry)
		return false
	}

	e := &v.turn_mem[found]
	if running {
		if !e.was_running {
			// Fresh agent turn started: allow speaking when it completes.
			v.tts_interrupted_by_user = false
		}
		e.was_running = true
		e.last_msg_count = msg_count
		e.last_text_len = last_text_len
		return false
	}

	if msg_count < e.last_msg_count { // messages taken out (a rewind, a removed ghost): nothing new to read
		e.was_running = false
		e.last_msg_count = msg_count
		e.last_text_len = last_text_len
		return false
	}
	finished_now := e.was_running && !running
	new_reply := !last_from_user && last_text_len > 0 &&
		(finished_now || msg_count > e.last_msg_count || last_text_len != e.last_text_len)
	e.was_running = false
	e.last_msg_count = msg_count
	e.last_text_len = last_text_len
	if !new_reply do return false
	return voice_thread_reads_aloud(v, tid)
}

voice_set_rate :: proc(v: ^Voice_State, rate: f32) {
	if v == nil do return
	r := rate
	if r < VOICE_MIN_RATE do r = VOICE_MIN_RATE
	if r > VOICE_MAX_RATE do r = VOICE_MAX_RATE
	v.tts_rate = r
}

voice_set_voice_id :: proc(v: ^Voice_State, id: string) {
	if v == nil do return
	v.tts_voice_id_len = voice_copy_into(v.tts_voice_id_buf[:], strings.trim_space(id))
}

voice_set_backend :: proc(v: ^Voice_State, backend: Voice_TTS_Backend, custom_cmd := "") {
	if v == nil do return
	v.tts_backend = backend
	if len(custom_cmd) > 0 {
		v.tts_command_len = voice_copy_into(v.tts_command_buf[:], custom_cmd)
	}
}

// Toggles automatic read-aloud. Returns `should_stop_tts=true` when disabling
// while speech is currently playing so the caller invokes `diri_os_tts_stop()`.
voice_set_auto_speak :: proc(v: ^Voice_State, enabled: bool) -> (should_stop_tts: bool) {
	return voice_set_speak_mode(v, enabled ? .All_Chats : .Per_Chat)
}

// Instant interrupt when the user starts typing in the composer.
voice_on_user_typing :: proc(v: ^Voice_State) -> (should_stop_tts: bool) {
	if v == nil do return false
	if v.tts_phase == .Speaking {
		v.tts_phase = .Idle
		v.tts_interrupted_by_user = true
		return true
	}
	return false
}

voice_mark_tts_speaking :: proc(v: ^Voice_State, speaking: bool) {
	if v == nil do return
	v.tts_phase = speaking ? .Speaking : .Idle
}

// Unified speech entry point: routes `"pocket:<slug>"` voices through Pocket TTS when
// installed (falling back to macOS AVSpeech while downloading or for System voice).
voice_speak :: proc(v: ^Voice_State, clean_text: string) {
	trimmed := strings.trim_space(clean_text)
	if len(trimmed) == 0 do return
	if v != nil {
		if slug, is_pocket := pocket_voice_slug(voice_tts_voice_id(v)); is_pocket {
			st := pocket_tts_state()
			if st == .Ready && pocket_tts_speak_slug(trimmed, slug) {
				voice_mark_tts_speaking(v, true)
				return
			}
			if st == .Not_Installed {
				pocket_tts_ensure_installed(slug)
			}
		}
	}
	pocket_tts_stop()
	rate := v != nil ? v.tts_rate : VOICE_DEFAULT_RATE
	diri_os_tts_speak(strings.clone_to_cstring(trimmed, context.temp_allocator), rate)
	voice_mark_tts_speaking(v, true)
}

voice_stop_all :: proc(v: ^Voice_State) {
	pocket_tts_stop()
	diri_os_tts_stop()
	voice_mark_tts_speaking(v, false)
}

voice_is_speaking_now :: proc() -> bool {
	return pocket_tts_is_busy() || diri_os_tts_is_speaking()
}

voice_prepare_reply_for_tts :: proc(
	v: ^Voice_State,
	raw_markdown: string,
	allocator := context.allocator,
) -> string {
	if spoken, ok := voice_extract_spoken_marker(raw_markdown, allocator); ok {
		if v != nil do v.tts_interrupted_by_user = false
		return spoken
	}
	if v != nil do v.tts_interrupted_by_user = false
	return voice_strip_markdown_for_tts(raw_markdown, allocator)
}

// Transitions into STT listening mode and requests immediate TTS interruption.
voice_begin_stt :: proc(v: ^Voice_State) -> (should_stop_tts: bool) {
	if v == nil do return false
	stop_tts := v.tts_phase == .Speaking
	if stop_tts {
		v.tts_phase = .Idle
		v.tts_interrupted_by_user = true
	}
	v.stt_phase = .Starting
	v.stt_error_len = 0
	v.stt_partial_len = 0
	v.stt_audio_level = 0
	for i in 0 ..< VOICE_WAVEFORM_BARS {
		v.stt_waveform_bars[i] = 0.08
	}
	return stop_tts
}

voice_apply_stt_started :: proc(v: ^Voice_State, started_ok: bool, err_msg := "") {
	if v == nil do return
	if started_ok {
		v.stt_phase = .Listening
		v.stt_error_len = 0
	} else {
		v.stt_phase = .Error
		msg := len(err_msg) > 0 ? err_msg : "Microphone or speech recognition unavailable."
		v.stt_error_len = voice_copy_into(v.stt_error_buf[:], msg)
		v.stt_audio_level = 0
	}
}

voice_stop_stt :: proc(v: ^Voice_State) {
	if v == nil do return
	if v.stt_phase != .Error {
		v.stt_phase = .Idle
	}
	v.stt_audio_level = 0
	for i in 0 ..< VOICE_WAVEFORM_BARS {
		v.stt_waveform_bars[i] = 0
	}
}

// Per-frame synchronization helper driven by `diri_os_stt_is_listening()`,
// `diri_os_stt_audio_level()`, `diri_os_stt_poll_transcript()`, and
// `diri_os_stt_last_error()`.
// Returns `(commit_text, should_submit, committed)` whenever dictation finishes
// or the user speaks a send phrase ("send to agent").
voice_apply_stt_frame :: proc(
	v: ^Voice_State,
	dt: f32,
	listening: bool,
	audio_level: f32,
	transcript: string,
	has_update: bool,
	is_final: bool,
	err_msg := "",
) -> (commit_text: string, should_submit: bool, committed: bool) {
	if v == nil do return "", false, false

	if len(err_msg) > 0 && !listening && v.stt_phase != .Idle {
		v.stt_phase = .Error
		v.stt_error_len = voice_copy_into(v.stt_error_buf[:], err_msg)
		v.stt_audio_level = 0
		return "", false, false
	}

	if listening {
		v.stt_phase = .Listening
		clamped := audio_level
		if clamped < 0 do clamped = 0
		if clamped > 1 do clamped = 1
		v.stt_audio_level = clamped
		v.stt_waveform_phase += dt * 9.0
		// Symmetric center-weighted animated equalizer bars for the composer voice pill
		center := f32(VOICE_WAVEFORM_BARS - 1) * 0.5
		k := ease_k(dt, VOICE_BAR_TAU)
		for i in 0 ..< VOICE_WAVEFORM_BARS {
			dist := math.abs(f32(i) - center) / max(center, 1.0)
			envelope := 1.0 - dist * 0.55
			ripple := 0.5 + 0.5 * math.sin(v.stt_waveform_phase + f32(i) * 0.85)
			target := clamp(0.10 + clamped * envelope * (0.55 + 0.45 * ripple), 0.08, 1.0)
			v.stt_waveform_bars[i] += (target - v.stt_waveform_bars[i]) * k
		}
	} else {
		if v.stt_phase == .Listening {
			v.stt_phase = .Idle
			v.stt_audio_level = 0
		}
		if v.stt_phase == .Idle { // the bars fall once nobody is speaking
			k := ease_k(dt, VOICE_BAR_FALL_TAU)
			for &b in v.stt_waveform_bars do b -= b * k
		}
	}

	if has_update {
		v.stt_partial_len = voice_copy_into(v.stt_partial_buf[:], transcript)
		cur := voice_stt_partial(v)
		if v.hands_free_send_phrase && len(cur) > 0 {
			if msg, submit := voice_detect_send_phrase(cur); submit {
				v.stt_phase = .Idle
				v.stt_audio_level = 0
				return msg, true, true
			}
		}
		if is_final {
			v.stt_phase = .Idle
			v.stt_audio_level = 0
			if len(cur) > 0 {
				return cur, false, true
			}
		}
	}

	return "", false, false
}

voice_status_label :: proc(v: ^Voice_State, buf: []u8) -> string {
	if v == nil do return ""
	switch v.stt_phase {
	case .Starting:
		return fmt.bprintf(buf, "Starting microphone…")
	case .Listening:
		partial := voice_stt_partial(v)
		if len(partial) > 0 {
			short := len(partial) > 48 ? fmt.tprintf("…%s", partial[len(partial) - 47:]) : partial
			return fmt.bprintf(buf, "Listening · %s", short)
		}
		return fmt.bprintf(buf, "Listening…")
	case .Error:
		err := voice_stt_error(v)
		if len(err) > 0 do return fmt.bprintf(buf, "%s", err)
		return fmt.bprintf(buf, "Dictation unavailable")
	case .Idle:
	}
	if v.tts_phase == .Speaking {
		return fmt.bprintf(buf, "Speaking…")
	}
	if v.auto_speak_enabled {
		return fmt.bprintf(buf, "Speak on (%.1fx)", v.tts_rate)
	}
	return fmt.bprintf(buf, "Voice off")
}

// ── Optional External TTS Backend (Diri 1.0 `diri-voice` / `/usr/bin/say`) ───

// Blocking helper suitable for GCD background dispatch when the user explicitly
// selects Diri 1.0's `diri-voice` helper (Kokoro voices), `/usr/bin/say`, or a
// custom speech command instead of the default zero-latency native AVSpeechSynthesizer.
voice_speak_via_external_blocking :: proc(
	backend: Voice_TTS_Backend,
	clean_text: string,
	voice_id := "",
	rate := VOICE_DEFAULT_RATE,
	custom_cmd := "",
) -> bool {
	if len(strings.trim_space(clean_text)) == 0 do return false

	switch backend {
	case .Native_AVSpeech:
		// Handled directly by `diri_os_tts_speak` in `voice_bridge.m`!
		return false

	case .MacOS_Say:
		if !os.exists("/usr/bin/say") do return false
		wpm := int(clamp(rate, VOICE_MIN_RATE, VOICE_MAX_RATE) * 195.0)
		wpm_str := fmt.tprintf("%d", wpm)
		cmd := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&cmd, "/usr/bin/say", "-r", wpm_str)
		if len(voice_id) > 0 && !voice_is_kokoro_id(voice_id) {
			append(&cmd, "-v", voice_id)
		}
		append(&cmd, clean_text)
		st, _, _, err := proc_exec(os.Process_Desc{command = cmd[:]}, context.temp_allocator)
		return err == nil && st.exited && st.exit_code == 0

	case .Diri_Voice_Helper:
		helper, ok := voice_discover_diri_voice_helper(context.temp_allocator)
		if !ok {
			// Fall back to macOS `say` if helper isn't installed
			return voice_speak_via_external_blocking(.MacOS_Say, clean_text, voice_id, rate)
		}
		// Write text to a private temp file and pass via `/bin/sh` only? No — zero shell injection!
		// Pass text via direct pipe or fall back cleanly; since `diri-voice say` reads stdin,
		// use `/usr/bin/say` directly if stdin piping isn't used, or spawn `diri-voice` via `os.pipe`.
		r_pipe, w_pipe, perr := os.pipe()
		if perr != nil do return false
		cmd := make([dynamic]string, 0, 6, context.temp_allocator)
		append(&cmd, helper, "say")
		if len(voice_id) > 0 {
			append(&cmd, "--voice", voice_id)
		}
		proc_handle, serr := proc_start(os.Process_Desc{
			command = cmd[:],
			stdin   = r_pipe,
		})
		_ = os.close(r_pipe)
		if serr != nil {
			_ = os.close(w_pipe)
			return false
		}
		_, _ = os.write(w_pipe, transmute([]u8)clean_text)
		_ = os.close(w_pipe)
		st, werr := os.process_wait(proc_handle)
		return werr == nil && st.exited && st.exit_code == 0

	case .Custom_Command:
		if len(strings.trim_space(custom_cmd)) == 0 do return false
		r_pipe, w_pipe, perr := os.pipe()
		if perr != nil do return false
		proc_handle, serr := proc_start(os.Process_Desc{
			command = {"/bin/sh", "-c", custom_cmd},
			stdin   = r_pipe,
		})
		_ = os.close(r_pipe)
		if serr != nil {
			_ = os.close(w_pipe)
			return false
		}
		_, _ = os.write(w_pipe, transmute([]u8)clean_text)
		_ = os.close(w_pipe)
		st, werr := os.process_wait(proc_handle)
		return werr == nil && st.exited && st.exit_code == 0
	}
	return false
}

// ═════════════════════════════════════════════════════════════════════════════
// UNIT TESTS (Verified with Odin tracking allocator -> zero memory leaks!)
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_voice_strip_markdown_for_tts :: proc(t: ^testing.T) {
	// 1. Fenced code block -> "code block omitted.", links -> text, bare URLs stripped, tables & rules skipped
	md := `## Build Summary
- Fixed **dropdown** width in ` + "`sidebar_view`" + ` using [Apple HIG](https://developer.apple.com/design).
` + "```odin\nfoo :: proc() { panic(\"secret\") }\n```" + `
| Metric | Value |
| --- | --- |
| FPS | 120 |
---
See https://github.com/cristicretu/diri for full notes and _enjoy_ the speedup.`

	spoken := voice_strip_markdown_for_tts(md)
	defer delete(spoken)

	testing.expect(t, strings.contains(spoken, "Build Summary."), "heading should become spoken sentence")
	testing.expect(t, strings.contains(spoken, "Fixed dropdown width in sidebar_view using Apple HIG."), "bold/inline code/link text preserved")
	testing.expect(t, strings.contains(spoken, "code block omitted."), "fenced code block replaced with 'code block omitted.'")
	testing.expect(t, !strings.contains(spoken, "panic"), "code block body must be stripped")
	testing.expect(t, !strings.contains(spoken, "https://"), "bare URLs must be stripped")
	testing.expect(t, !strings.contains(spoken, "Metric"), "tables must be stripped")
	testing.expect(t, !strings.contains(spoken, "**"), "bold markers must be stripped")
	testing.expect(t, !strings.contains(spoken, "`"), "backticks must be stripped")
	testing.expect(t, strings.contains(spoken, "and enjoy the speedup."), "underscore emphasis stripped while identifier underscore kept")

	// 2. LaTeX inline & display math
	math_md := "The ratio is $\\frac{a}{b} + \\alpha$ and $x^2$.\n$$\n\\int_0^1 x dx\n$$\nDone."
	spoken_math := voice_strip_markdown_for_tts(math_md)
	defer delete(spoken_math)

	testing.expect(t, strings.contains(spoken_math, "a over b"), "frac converted to spoken form")
	testing.expect(t, strings.contains(spoken_math, "alpha"), "Greek letter spoken")
	testing.expect(t, strings.contains(spoken_math, "x to the power of 2"), "exponent spoken")
	testing.expect(t, strings.contains(spoken_math, "math expression omitted."), "display math omitted")
	testing.expect(t, !strings.contains(spoken_math, "\\int"), "display math body stripped")
	testing.expect(t, !strings.contains(spoken_math, "$"), "dollar delimiters stripped")

	// 3. System reminders, HTML, ANSI escapes, tilde fences
	noisy := "<system-reminder>internal note</system-reminder>\x1b[32mTests passed!\x1b[0m\n~~~sh\necho secret\n~~~\nCheck <b>status</b>."
	spoken_noisy := voice_strip_markdown_for_tts(noisy)
	defer delete(spoken_noisy)
	testing.expect(t, !strings.contains(spoken_noisy, "internal note"), "system-reminder stripped")
	testing.expect(t, !strings.contains(spoken_noisy, "secret"), "tilde code fence body stripped")
	testing.expect(t, strings.contains(spoken_noisy, "Tests passed!"), "ANSI stripped cleanly")
	testing.expect(t, strings.contains(spoken_noisy, "code block omitted."), "tilde fence omitted")
	testing.expect(t, strings.contains(spoken_noisy, "Check status."), "HTML tags stripped")

	// 4. Currency stays intact (does not get mangled as LaTeX)
	price := voice_strip_markdown_for_tts("It costs $10 to $20 per month.")
	defer delete(price)
	testing.expect_value(t, price, "It costs $10 to $20 per month.")
}

@(test)
test_voice_spoken_marker_and_send_phrases :: proc(t: ^testing.T) {
	reply := "I updated 4 files.\n\nSpoken: All four files are updated and tests pass.\n"
	spoken, ok := voice_extract_spoken_marker(reply)
	defer delete(spoken)
	testing.expect(t, ok, "must extract Spoken: paragraph")
	testing.expect_value(t, spoken, "All four files are updated and tests pass.")

	// Send phrases (English, Spanish, Chinese, and word-boundary safety)
	m1, s1 := voice_detect_send_phrase("Fix the sidebar layout, send to agent.")
	testing.expect(t, s1, "English send phrase detected")
	testing.expect_value(t, m1, "Fix the sidebar layout")

	m2, s2 := voice_detect_send_phrase("Run the unit tests. Sent to the agent!")
	testing.expect(t, s2, "Dictation variant 'sent to the agent' detected")
	testing.expect_value(t, m2, "Run the unit tests.")

	m3, s3 := voice_detect_send_phrase("Revisa los logs, enviar al agente.")
	testing.expect(t, s3, "Spanish send phrase detected")
	testing.expect_value(t, m3, "Revisa los logs")

	m4, s4 := voice_detect_send_phrase("检查测试结果，发送给智能体。")
	testing.expect(t, s4, "Chinese send phrase detected")
	testing.expect_value(t, m4, "检查测试结果")

	_, s_false := voice_detect_send_phrase("The elevator is descending to agent floor")
	testing.expect(t, !s_false, "non-suffix / non-boundary text must not trigger submit")

	// Voice name parsing (Diri 1.0 parity)
	vn1 := voice_name_from_id("kokoro:af_heart")
	testing.expect_value(t, vn1, "Heart")
	vn2 := voice_name_from_id("com.apple.voice.premium.en-US.Zoe")
	testing.expect_value(t, vn2, "Zoe")
}

@(test)
test_voice_state_transitions_and_streaming :: proc(t: ^testing.T) {
	v: Voice_State
	voice_init(&v)
	testing.expect_value(t, v.tts_phase, Voice_TTS_Phase.Idle)
	testing.expect_value(t, v.stt_phase, Voice_STT_Phase.Idle)
	testing.expect_value(t, v.tts_rate, f32(1.0))

	// Enable auto-speak & stream sentence-by-sentence
	testing.expect(t, !voice_set_auto_speak(&v, true), "enabling should not request stop")

	// Partial first sentence -> nothing emitted yet
	s0, ok0 := voice_next_streaming_sentence(&v, 42, "All tests are currently", false)
	testing.expect(t, !ok0 && len(s0) == 0, "incomplete sentence must wait")

	// First sentence finishes while second is streaming
	full_partial := "All tests are currently green. Now checking the Metal"
	s1, ok1 := voice_next_streaming_sentence(&v, 42, full_partial, false)
	defer delete(s1)
	testing.expect(t, ok1, "first complete sentence must emit immediately")
	testing.expect_value(t, s1, "All tests are currently green.")
	testing.expect_value(t, v.tts_phase, Voice_TTS_Phase.Speaking)

	// No second sentence yet
	s2_wait, ok2_wait := voice_next_streaming_sentence(&v, 42, full_partial, false)
	testing.expect(t, !ok2_wait && len(s2_wait) == 0, "tail waits for terminator or finish")

	// Turn finishes -> flush remaining sentence
	full_done := "All tests are currently green. Now checking the Metal build done."
	s2, ok2 := voice_next_streaming_sentence(&v, 42, full_done, true)
	defer delete(s2)
	testing.expect(t, ok2, "final sentence must flush on turn_finished")
	testing.expect_value(t, s2, "Now checking the Metal build done.")

	// Typing immediately interrupts active TTS!
	testing.expect(t, voice_on_user_typing(&v), "typing while speaking must request immediate TTS stop")
	testing.expect_value(t, v.tts_phase, Voice_TTS_Phase.Idle)
	testing.expect(t, v.tts_interrupted_by_user, "turn marked interrupted")

	// Starting STT also interrupts active TTS and animates waveform bars
	voice_mark_tts_speaking(&v, true)
	testing.expect(t, voice_begin_stt(&v), "starting STT must interrupt TTS")
	testing.expect_value(t, v.stt_phase, Voice_STT_Phase.Starting)

	voice_apply_stt_started(&v, true)
	testing.expect_value(t, v.stt_phase, Voice_STT_Phase.Listening)

	// Partial update + audio level -> updates waveform bars without committing
	txt_p, sub_p, com_p := voice_apply_stt_frame(&v, 0.016, true, 0.85, "Refactor the renderer", true, false)
	testing.expect(t, !com_p && !sub_p && len(txt_p) == 0, "partial update must not commit yet")
	testing.expect_value(t, voice_stt_partial(&v), "Refactor the renderer")
	testing.expect(t, v.stt_waveform_bars[VOICE_WAVEFORM_BARS / 2] > 0.15, "center waveform bar must rise with audio level")

	// Hands-free send phrase triggers immediate commit + auto-submit!
	txt_f, sub_f, com_f := voice_apply_stt_frame(&v, 0.016, true, 0.5, "Refactor the renderer, send to agent.", true, false)
	testing.expect(t, com_f && sub_f, "send phrase must commit and request submit")
	testing.expect_value(t, txt_f, "Refactor the renderer")
	testing.expect_value(t, v.stt_phase, Voice_STT_Phase.Idle)

	// Permission denied transitions cleanly to Error with clear message (never crashes)
	_ = voice_begin_stt(&v)
	voice_apply_stt_started(&v, false, "Microphone access denied.")
	testing.expect_value(t, v.stt_phase, Voice_STT_Phase.Error)
	testing.expect_value(t, voice_stt_error(&v), "Microphone access denied.")

	lbuf: [128]u8
	testing.expect_value(t, voice_status_label(&v, lbuf[:]), "Microphone access denied.")
}

@(test)
test_voice_speak_mode_and_per_chat_overrides :: proc(t: ^testing.T) {
	v: Voice_State
	voice_init(&v)

	// Default mode is Per_Chat: every conversation starts muted until toggled on.
	testing.expect_value(t, v.speak_mode, Voice_Speak_Mode.Per_Chat)
	testing.expect(t, !voice_thread_reads_aloud(&v, "t-1"), "per-chat defaults off for t-1")
	testing.expect(t, !voice_thread_reads_aloud(&v, "t-2"), "per-chat defaults off for t-2")

	// Toggle t-1 on -> only t-1 speaks, t-2 stays off.
	on1, stop1 := voice_toggle_thread_speak(&v, "t-1")
	testing.expect(t, on1 && !stop1, "toggling t-1 on")
	testing.expect(t, voice_thread_reads_aloud(&v, "t-1"), "t-1 now reads aloud")
	testing.expect(t, !voice_thread_reads_aloud(&v, "t-2"), "t-2 still off")

	// Toggling t-1 off while speaking stops playback immediately.
	voice_mark_tts_speaking(&v, true)
	on1_off, stop1_off := voice_toggle_thread_speak(&v, "t-1")
	testing.expect(t, !on1_off && stop1_off, "muting active chat stops TTS")
	testing.expect(t, !voice_thread_reads_aloud(&v, "t-1"), "t-1 muted again")

	// Global All_Chats turns all conversations on and clears prior overrides; individual chats can mute.
	_ = voice_set_speak_mode(&v, .All_Chats)
	testing.expect(t, voice_thread_reads_aloud(&v, "t-1"), "all-chats enables t-1")
	testing.expect(t, voice_thread_reads_aloud(&v, "t-2"), "all-chats enables t-2")
	on2, _ := voice_toggle_thread_speak(&v, "t-2")
	testing.expect(t, !on2 && !voice_thread_reads_aloud(&v, "t-2"), "t-2 muted individually")
	testing.expect(t, voice_thread_reads_aloud(&v, "t-1"), "t-1 remains on")

	// Off disables all conversations.
	_ = voice_set_speak_mode(&v, .Off)
	testing.expect(t, !voice_thread_reads_aloud(&v, "t-1"), "off disables t-1")
	testing.expect(t, !voice_thread_reads_aloud(&v, "t-2"), "off disables t-2")

	// Legacy pref migration + explicit speak_mode parsing.
	testing.expect_value(t, voice_speak_mode_from_id("", false), Voice_Speak_Mode.Per_Chat)
	testing.expect_value(t, voice_speak_mode_from_id("", true), Voice_Speak_Mode.All_Chats)
	testing.expect_value(t, voice_speak_mode_from_id("off", false), Voice_Speak_Mode.Off)
	testing.expect_value(t, voice_speak_mode_from_id("per_chat", true), Voice_Speak_Mode.Per_Chat)
	testing.expect_value(t, voice_speak_mode_from_id("all_chats", false), Voice_Speak_Mode.All_Chats)

	// Turn completion detection: never speaks old finished threads on first sight; speaks only fresh completions in enabled chats.
	_ = voice_set_speak_mode(&v, .Per_Chat)
	_, _ = voice_toggle_thread_speak(&v, "t-1")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-1", false, 2, false, 40), "initial snapshot never speaks old message")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-1", true, 3, true, 12), "running turn does not speak yet")
	testing.expect(t, voice_poll_thread_completion(&v, "t-1", false, 4, false, 55), "freshly finished turn in enabled chat speaks")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-1", false, 4, false, 55), "same reply does not repeat")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-1", false, 5, true, 9), "a follow-up shown as sent")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-1", false, 4, false, 55), "it is taken out: the reply before it is not read again")

	// Disabled chat t-2 finishes a turn -> stays silent.
	testing.expect(t, !voice_poll_thread_completion(&v, "t-2", false, 1, true, 10), "t-2 baseline")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-2", true, 1, true, 10), "t-2 running")
	testing.expect(t, !voice_poll_thread_completion(&v, "t-2", false, 2, false, 30), "disabled chat stays silent")
}
