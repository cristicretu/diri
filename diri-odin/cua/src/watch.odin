package cua

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// EVENT-DRIVEN / REACTIVE COMPUTER USE (`cua_watch`)
//
// Turns any UI region across Browser (Extension + Headless CDP, including
// background tabs with zero focus steal), macOS Desktop (scoped AX + Reflex
// Metal ROI), and Mirrored iPhone / Device Hub (`mirror:` / `"phone"`) into a
// zero-idle-token, noise-filtered, background-safe UI Webhook.
// ═════════════════════════════════════════════════════════════════════════════

WATCH_RING_CAP        :: 64
WATCH_DEFAULT_SETTLE  :: 1500
WATCH_DEFAULT_POLL_MS :: 250
WATCH_MIRROR_POLL_MS  :: 200
WATCH_MAX_TIMEOUT_SEC :: 3600.0
WATCH_EVENTS_REL_PATH :: ".diri-odin/cua-events.jsonl"
WATCH_EVENTS_ENV      :: "DIRI_CUA_EVENTS_FILE"

Watch_Platform :: enum u8 {
	Browser_Ext,
	Browser_Cdp,
	Desktop_Ax,
	Desktop_Reflex,
	Iphone_Mirror,
	Ios_Simulator,
	Mock,
}

watch_platform_str :: proc(p: Watch_Platform) -> string {
	switch p {
	case .Browser_Ext:    return "browser_ext"
	case .Browser_Cdp:    return "browser_cdp"
	case .Desktop_Ax:     return "desktop_ax"
	case .Desktop_Reflex: return "desktop_reflex"
	case .Iphone_Mirror:  return "iphone_mirror"
	case .Ios_Simulator:  return "ios_simulator"
	case .Mock:           return "mock"
	}
	return "unknown"
}

Watch_Trigger :: enum u8 {
	New_Message,
	Text_Appeared,
	Text_Changed,
	Unread_Badge,
	State_Changed,
}

watch_trigger_str :: proc(tr: Watch_Trigger) -> string {
	switch tr {
	case .New_Message:   return "new_message"
	case .Text_Appeared: return "text_appeared"
	case .Text_Changed:  return "text_changed"
	case .Unread_Badge:  return "unread_badge"
	case .State_Changed: return "state_changed"
	}
	return "new_message"
}

watch_parse_trigger :: proc(s: string) -> Watch_Trigger {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "text_appeared", "appeared": return .Text_Appeared
	case "text_changed", "changed":   return .Text_Changed
	case "unread_badge", "badge":     return .Unread_Badge
	case "state_changed", "state":    return .State_Changed
	case:                             return .New_Message
	}
}

Watch_Mode :: enum u8 {
	Once,
	Stream,
	Webhook,
}

watch_mode_str :: proc(m: Watch_Mode) -> string {
	switch m {
	case .Once:    return "once"
	case .Stream:  return "stream"
	case .Webhook: return "webhook"
	}
	return "stream"
}

watch_parse_mode :: proc(s: string) -> Watch_Mode {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "once":    return .Once
	case "webhook": return .Webhook
	case:           return .Stream
	}
}

Watch_Preset :: enum u8 {
	None,
	Chat,
	Intercom,
	Slack,
	Bolt_Food,
	Unread_Badge,
}

watch_preset_str :: proc(p: Watch_Preset) -> string {
	switch p {
	case .None:         return ""
	case .Chat:         return "chat"
	case .Intercom:     return "intercom"
	case .Slack:        return "slack"
	case .Bolt_Food:    return "bolt_food"
	case .Unread_Badge: return "unread_badge"
	}
	return ""
}

watch_parse_preset :: proc(s: string) -> Watch_Preset {
	switch strings.to_lower(strings.trim_space(s), context.temp_allocator) {
	case "chat", "dm", "messages", "whatsapp", "tiktok": return .Chat
	case "intercom", "zendesk", "support":               return .Intercom
	case "slack":                                        return .Slack
	case "bolt_food", "boltfood", "delivery":            return .Bolt_Food
	case "unread_badge", "badge", "unread":              return .Unread_Badge
	case:                                                return .None
	}
}

watch_preset_uses_chat_noise_filter :: proc(p: Watch_Preset) -> bool {
	return p == .Chat || p == .Intercom || p == .Slack || p == .Bolt_Food
}

// Default phone-relative ROI [x, y, w, h] for mirrored iPhone presets:
//  - "chat":      [0.02, 0.09, 0.96, 0.77] (excludes iOS status bar & bottom composer/home bar)
//  - "bolt_food": [0.02, 0.34, 0.96, 0.52] (also excludes top live delivery map / ETA ticker!)
watch_preset_mirror_roi :: proc(p: Watch_Preset) -> (roi: Rect, has_roi: bool) {
	#partial switch p {
	case .Chat:      return Rect{x = 0.02, y = 0.09, w = 0.96, h = 0.77}, true
	case .Bolt_Food: return Rect{x = 0.02, y = 0.34, w = 0.96, h = 0.52}, true
	case .Intercom:  return Rect{x = 0.02, y = 0.12, w = 0.96, h = 0.74}, true
	case .Slack:     return Rect{x = 0.02, y = 0.11, w = 0.96, h = 0.76}, true
	}
	return {}, false
}

watch_preset_browser_selector :: proc(p: Watch_Preset) -> (selector: string, iframe_selector: string) {
	#partial switch p {
	case .Intercom:
		return `#intercom-container, [data-testid="intercom-messages"], .intercom-conversation-body, .chat-messages, [role="log"]`,
		       `iframe[name*="intercom" i], iframe[title*="intercom" i]`
	case .Slack:
		return `[role="list"], .c-virtual_list__scroll_container, .chat-messages, [data-qa="message_pane"]`, ""
	case .Chat, .Bolt_Food:
		return `.chat-messages, [role="log"], [role="list"], .messages`, ""
	}
	return "", ""
}

Watch_Region :: struct {
	selector:        string,
	iframe_selector: string,
	roi:             Rect,
	has_roi:         bool,
	spatial:         Spatial_Anchor,
	preset:          Watch_Preset,
}

Watch_Spec :: struct {
	surface:     string,
	label:       string,
	region:      Watch_Region,
	trigger:     Watch_Trigger,
	match_text:  string,
	ignore:      [dynamic]string,
	settle_ms:   int,
	poll_ms:     int,
	mode:        Watch_Mode,
	webhook_url: string,
	emit_event:  bool,
}

Watch_Event :: struct {
	event_type:          string,
	watch_id:            string,
	label:               string,
	surface:             string,
	platform:            string,
	title:               string,
	url:                 string,
	sender:              string,
	text:                string,
	added_lines:         [dynamic]string,
	channel:             string,
	timestamp_ms:        i64,
	waited_ms:           i64,
	noise_ignored_count: int,
	trigger:             string,
}

Watch_Entry :: struct {
	id:                  string,
	spec:                Watch_Spec,
	surface_id:          string,
	platform:            Watch_Platform,
	title:               string,
	url:                 string,
	active:              bool,
	created_ms:          i64,
	last_poll_ms:        i64,
	last_frame_hash:     u64,
	baseline_lines:      [dynamic]string,
	baseline_badge:      string,
	pending_active:      bool,
	pending_since_ms:    i64,
	pending_lines:       [dynamic]string,
	pending_badge:       string,
	noise_ignored_count: int,
	ext_watch_installed: bool,
	cdp_watch_installed: bool,
	window_id:           u32,
	pid:                 i32,
	ring:                [WATCH_RING_CAP]Watch_Event,
	ring_head:           int,
	ring_count:          int,
}

Watch_Registry :: struct {
	mu:       sync.Mutex,
	watches:  [dynamic]^Watch_Entry,
	next_seq: u64,
	// Deterministic test clock override (0 = real wall clock)
	now_ms_override: i64,
}

watch_now_ms :: proc(wr: ^Watch_Registry = nil) -> i64 {
	if wr != nil && wr.now_ms_override > 0 do return wr.now_ms_override
	return time.time_to_unix_nano(time.now()) / 1_000_000
}

watch_registry_init :: proc(wr: ^Watch_Registry) {
	if wr == nil do return
	wr.watches = make([dynamic]^Watch_Entry, 0, 8)
	wr.next_seq = 0
	wr.now_ms_override = 0
}

watch_event_destroy :: proc(ev: ^Watch_Event) {
	if ev == nil do return
	delete(ev.event_type)
	delete(ev.watch_id)
	delete(ev.label)
	delete(ev.surface)
	delete(ev.platform)
	delete(ev.title)
	delete(ev.url)
	delete(ev.sender)
	delete(ev.text)
	for s in ev.added_lines do delete(s)
	delete(ev.added_lines)
	delete(ev.channel)
	delete(ev.trigger)
	ev^ = {}
}

watch_event_clone :: proc(src: Watch_Event, allocator := context.allocator) -> Watch_Event {
	dst := Watch_Event{
		event_type          = strings.clone(src.event_type, allocator),
		watch_id            = strings.clone(src.watch_id, allocator),
		label               = strings.clone(src.label, allocator),
		surface             = strings.clone(src.surface, allocator),
		platform            = strings.clone(src.platform, allocator),
		title               = strings.clone(src.title, allocator),
		url                 = strings.clone(src.url, allocator),
		sender              = strings.clone(src.sender, allocator),
		text                = strings.clone(src.text, allocator),
		added_lines         = make([dynamic]string, 0, len(src.added_lines), allocator),
		channel             = strings.clone(src.channel, allocator),
		timestamp_ms        = src.timestamp_ms,
		waited_ms           = src.waited_ms,
		noise_ignored_count = src.noise_ignored_count,
		trigger             = strings.clone(src.trigger, allocator),
	}
	for l in src.added_lines {
		append(&dst.added_lines, strings.clone(l, allocator))
	}
	return dst
}

watch_spec_destroy :: proc(spec: ^Watch_Spec) {
	if spec == nil do return
	delete(spec.surface)
	delete(spec.label)
	delete(spec.region.selector)
	delete(spec.region.iframe_selector)
	delete(spec.region.spatial.same_row_as)
	delete(spec.region.spatial.right_of)
	delete(spec.region.spatial.left_of)
	delete(spec.region.spatial.below)
	delete(spec.region.spatial.above)
	delete(spec.region.spatial.inside)
	delete(spec.region.spatial.near)
	delete(spec.region.spatial.icon)
	delete(spec.match_text)
	for ig in spec.ignore do delete(ig)
	delete(spec.ignore)
	delete(spec.webhook_url)
	spec^ = {}
}

watch_entry_destroy :: proc(w: ^Watch_Entry) {
	if w == nil do return
	if w.ext_watch_installed {
		_ = ext_watch_remove(w.surface_id, w.id)
		w.ext_watch_installed = false
	}
	if w.cdp_watch_installed {
		_ = ab_watch_remove(w.surface_id, w.id)
		w.cdp_watch_installed = false
	}
	delete(w.id)
	watch_spec_destroy(&w.spec)
	delete(w.surface_id)
	delete(w.title)
	delete(w.url)
	for s in w.baseline_lines do delete(s)
	delete(w.baseline_lines)
	delete(w.baseline_badge)
	for s in w.pending_lines do delete(s)
	delete(w.pending_lines)
	delete(w.pending_badge)
	for i := 0; i < w.ring_count; i += 1 {
		idx := (w.ring_head + i) % WATCH_RING_CAP
		watch_event_destroy(&w.ring[idx])
	}
	free(w)
}

watch_registry_destroy :: proc(wr: ^Watch_Registry) {
	if wr == nil do return
	sync.mutex_lock(&wr.mu)
	for w in wr.watches {
		watch_entry_destroy(w)
	}
	delete(wr.watches)
	wr.watches = nil
	sync.mutex_unlock(&wr.mu)
}

// ═════════════════════════════════════════════════════════════════════════════
// 1. SMART SEMANTIC LINE-DIFF, NOISE FILTERING & OCR-JITTER TOLERANCE
// ═════════════════════════════════════════════════════════════════════════════

// Collapses whitespace & trims ends. Returns empty string for punctuation-only noise.
watch_normalize_line :: proc(raw: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return ""
	sb := strings.builder_make(0, len(trimmed), allocator)
	prev_ws := false
	has_alnum := false
	for i := 0; i < len(trimmed); i += 1 {
		b := trimmed[i]
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			if !prev_ws {
				strings.write_byte(&sb, ' ')
				prev_ws = true
			}
			continue
		}
		prev_ws = false
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b >= 0x80 {
			has_alnum = true
		}
		strings.write_byte(&sb, b)
	}
	out := strings.trim_space(strings.to_string(sb))
	if !has_alnum && len(out) <= 4 {
		// Pure short punctuation like "•", "...", "---", "|"
		if allocator == context.allocator do delete(out, allocator)
		return ""
	}
	return out
}

@(private = "file")
watch_is_digits :: proc(s: string) -> bool {
	if len(s) == 0 do return false
	for i := 0; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' do return false
	}
	return true
}

// Matches pure clock strings like "14:48", "9:05", "9:05 AM", "11:59 pm".
watch_is_clock_timestamp :: proc(s_low: string) -> bool {
	t := strings.trim_space(s_low)
	if len(t) < 4 || len(t) > 11 do return false
	if strings.has_suffix(t, " am") || strings.has_suffix(t, " pm") {
		t = strings.trim_space(t[:len(t) - 3])
	} else if strings.has_suffix(t, "am") || strings.has_suffix(t, "pm") {
		t = strings.trim_space(t[:len(t) - 2])
	}
	colon := strings.index_byte(t, ':')
	if colon < 1 || colon > 2 do return false
	hh := t[:colon]
	rest := t[colon + 1:]
	if len(rest) == 2 {
		return watch_is_digits(hh) && watch_is_digits(rest)
	}
	// HH:MM:SS
	if len(rest) == 5 && rest[2] == ':' {
		return watch_is_digits(hh) && watch_is_digits(rest[:2]) && watch_is_digits(rest[3:])
	}
	return false
}

// Matches pure relative timestamps like "1m ago", "2m", "45s", "3 min ago", "2 mins ago", "1h ago".
watch_is_relative_timestamp :: proc(s_low: string) -> bool {
	t := strings.trim_space(s_low)
	if len(t) == 0 || len(t) > 20 do return false
	if t == "just now" || t == "now" || t == "today" || t == "yesterday" do return true

	// Strip optional trailing " ago"
	if strings.has_suffix(t, " ago") {
		t = strings.trim_space(t[:len(t) - 4])
	}
	if len(t) < 2 do return false
	// Leading digits
	i := 0
	for i < len(t) && t[i] >= '0' && t[i] <= '9' do i += 1
	if i == 0 || i > 4 do return false
	unit := strings.trim_space(t[i:])
	switch unit {
	case "s", "sec", "secs", "second", "seconds",
	     "m", "min", "mins", "minute", "minutes",
	     "h", "hr", "hrs", "hour", "hours",
	     "d", "day", "days":
		return true
	}
	return false
}

// Matches pure typing dot / bullet strings like "•••", "...", "···", "…".
watch_is_typing_dots :: proc(raw: string) -> bool {
	t := strings.trim_space(raw)
	if len(t) == 0 do return false
	for r in t {
		if r != '.' && r != ' ' && r != 0x2022 && r != 0x00B7 && r != 0x2026 && r != 0x25CF && r != 0x25CB {
			return false
		}
	}
	return true
}

// Built-in chat/delivery noise patterns (case-insensitive substring checks).
WATCH_BUILTIN_CHAT_NOISE :: [?]string{
	"is typing",
	"are typing",
	"typing...",
	"typing…",
	"•••",
	"sending...",
	"sending…",
	"arriving in",
	"min away",
	"mins away",
	"minutes away",
	"just now",
}

// Exact/prefix delivery receipt noise lines (only matched when whole line or receipt+time).
WATCH_BUILTIN_RECEIPT_EXACT :: [?]string{
	"sending",
	"delivered",
	"seen",
	"read",
	"sent",
	"typing",
	"online",
	"active now",
	"5g",
	"lte",
	"wi-fi",
}

watch_is_noise_line :: proc(raw: string, use_chat_noise: bool, custom_ignore: []string) -> bool {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return true
	if watch_is_typing_dots(trimmed) do return true

	low := strings.to_lower(trimmed, context.temp_allocator)

	// Custom ignore substrings always apply.
	for pat in custom_ignore {
		p := strings.trim_space(pat)
		if len(p) == 0 do continue
		if strings.contains(low, strings.to_lower(p, context.temp_allocator)) do return true
	}

	if !use_chat_noise do return false

	for pat in WATCH_BUILTIN_CHAT_NOISE {
		if strings.contains(low, pat) do return true
	}
	for exact in WATCH_BUILTIN_RECEIPT_EXACT {
		if low == exact do return true
		// e.g. "delivered 14:48", "seen 2m ago"
		if strings.has_prefix(low, exact) && len(low) > len(exact) && low[len(exact)] == ' ' {
			rest := strings.trim_space(low[len(exact) + 1:])
			if watch_is_clock_timestamp(rest) || watch_is_relative_timestamp(rest) {
				return true
			}
		}
	}
	if watch_is_clock_timestamp(low) do return true
	if watch_is_relative_timestamp(low) do return true
	// Battery % like "98%" or "100%"
	if len(low) >= 2 && len(low) <= 4 && low[len(low) - 1] == '%' && watch_is_digits(low[:len(low) - 1]) {
		return true
	}
	return false
}

// Folds classic Vision OCR confusables (`0`/`O`, `l`/`1`/`I`/`|`, `$`/`S`/`5`, `8`/`B`) for fuzzy matching.
watch_fold_ocr_confusables :: proc(s: string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(s), allocator)
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b >= 'A' && b <= 'Z' do b += 32
		switch b {
		case '0':      b = 'o'
		case '1', '|': b = 'l'
		case 'i':      b = 'l'
		case '$':      b = 's'
		case '8':      b = 'b'
		}
		strings.write_byte(&sb, b)
	}
	return strings.to_string(sb)
}

@(private = "file")
watch_is_digit_byte :: proc(b: u8) -> bool {
	return b >= '0' && b <= '9'
}

// Returns true when `a` and `b` differ only in non-confusable numeric digits (e.g. "€24.50" vs "€25.50"
// or "#RF-84920" vs "#RF-84921") so real price/ID changes are NEVER masked as OCR jitter.
@(private = "file")
watch_differs_in_distinct_digits :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	diffs := 0
	digit_diff := false
	for i := 0; i < len(a); i += 1 {
		if a[i] != b[i] {
			diffs += 1
			if watch_is_digit_byte(a[i]) && watch_is_digit_byte(b[i]) {
				digit_diff = true
			}
		}
	}
	return diffs == 1 && digit_diff
}

// Fast bounded Levenshtein distance (exact up to max_dist; returns max_dist + 1 if exceeded).
watch_levenshtein_bounded :: proc(a, b: string, max_dist: int) -> int {
	na := len(a)
	nb := len(b)
	if na == 0 do return nb
	if nb == 0 do return na
	diff_len := na > nb ? na - nb : nb - na
	if diff_len > max_dist do return max_dist + 1

	// Stack buffer for typical chat lines (<= 256 bytes); heap fallback for very long lines.
	if nb <= 256 {
		prev: [257]int
		curr: [257]int
		for j := 0; j <= nb; j += 1 do prev[j] = j
		for i := 1; i <= na; i += 1 {
			curr[0] = i
			row_min := curr[0]
			for j := 1; j <= nb; j += 1 {
				cost := a[i - 1] == b[j - 1] ? 0 : 1
				v := prev[j] + 1
				if curr[j - 1] + 1 < v do v = curr[j - 1] + 1
				if prev[j - 1] + cost < v do v = prev[j - 1] + cost
				curr[j] = v
				if v < row_min do row_min = v
			}
			if row_min > max_dist do return max_dist + 1
			for j := 0; j <= nb; j += 1 do prev[j] = curr[j]
		}
		return prev[nb]
	}

	prev := make([]int, nb + 1, context.temp_allocator)
	curr := make([]int, nb + 1, context.temp_allocator)
	for j := 0; j <= nb; j += 1 do prev[j] = j
	for i := 1; i <= na; i += 1 {
		curr[0] = i
		row_min := curr[0]
		for j := 1; j <= nb; j += 1 {
			cost := a[i - 1] == b[j - 1] ? 0 : 1
			v := prev[j] + 1
			if curr[j - 1] + 1 < v do v = curr[j - 1] + 1
			if prev[j - 1] + cost < v do v = prev[j - 1] + cost
			curr[j] = v
			if v < row_min do row_min = v
		}
		if row_min > max_dist do return max_dist + 1
		copy(prev, curr)
	}
	return prev[nb]
}

// OCR-jitter tolerant equality:
//  - Exact match -> true
//  - Confusable-folded match (`0`/`O`, `l`/`1`/`I`/`|`, `$`/`S`, `8`/`B`) -> true (unless distinct digits only)
//  - Strings >= 6 chars with Levenshtein distance <= 1 (and not distinct digits) -> true
watch_ocr_fuzzy_equal :: proc(a, b: string) -> bool {
	if a == b do return true
	if watch_differs_in_distinct_digits(a, b) do return false
	fa := watch_fold_ocr_confusables(a, context.temp_allocator)
	fb := watch_fold_ocr_confusables(b, context.temp_allocator)
	if fa == fb do return true
	if len(fa) >= 6 && len(fb) >= 6 {
		if watch_levenshtein_bounded(fa, fb, 1) <= 1 do return true
	}
	return false
}

watch_lines_match :: proc(a, b: string, ocr_tolerant: bool) -> bool {
	if ocr_tolerant do return watch_ocr_fuzzy_equal(a, b)
	return a == b
}

// Filters raw lines into clean normalized lines, returning how many non-empty noise lines were dropped.
watch_filter_lines :: proc(
	raw_lines: []string,
	use_chat_noise: bool,
	custom_ignore: []string,
	allocator := context.temp_allocator,
) -> (clean: [dynamic]string, noise_count: int) {
	clean = make([dynamic]string, 0, len(raw_lines), allocator)
	for raw in raw_lines {
		trimmed := strings.trim_space(raw)
		if len(trimmed) == 0 do continue
		if watch_is_noise_line(trimmed, use_chat_noise, custom_ignore) {
			noise_count += 1
			continue
		}
		norm := watch_normalize_line(trimmed, allocator)
		if len(norm) == 0 {
			noise_count += 1
			continue
		}
		if watch_is_noise_line(norm, use_chat_noise, custom_ignore) {
			if allocator == context.allocator do delete(norm, allocator)
			noise_count += 1
			continue
		}
		append(&clean, norm)
	}
	return clean, noise_count
}

// Computes ONLY newly added lines relative to `baseline` (preserving multiplicity so a second
// identical message like "Thanks" is still detected as new, while OCR jitter is absorbed).
watch_compute_added_lines :: proc(
	baseline: []string,
	current: []string,
	ocr_tolerant: bool,
	allocator := context.temp_allocator,
) -> [dynamic]string {
	added := make([dynamic]string, 0, 8, allocator)
	used := make([]bool, len(baseline), context.temp_allocator)
	for line in current {
		matched := false
		for b, bi in baseline {
			if used[bi] do continue
			if watch_lines_match(b, line, ocr_tolerant) {
				used[bi] = true
				matched = true
				break
			}
		}
		if !matched {
			append(&added, strings.clone(line, allocator))
		}
	}
	return added
}

// Heuristic sender extraction from chat line ("Alex: Can you confirm..." -> sender="Alex").
watch_extract_sender :: proc(lines: []string, fallback_label := "", allocator := context.temp_allocator) -> string {
	for l in lines {
		colon := strings.index_byte(l, ':')
		if colon > 0 && colon <= 28 && colon + 1 < len(l) && l[colon + 1] == ' ' {
			cand := strings.trim_space(l[:colon])
			if len(cand) > 0 && !strings.contains(cand, "http") && !strings.contains(cand, "€") && !strings.contains(cand, "$") {
				return strings.clone(cand, allocator)
			}
		}
	}
	return strings.clone(fallback_label, allocator)
}

watch_matches_filter_text :: proc(lines: []string, match_text: string) -> bool {
	q := strings.trim_space(match_text)
	if len(q) == 0 do return true
	q_low := strings.to_lower(q, context.temp_allocator)
	for l in lines {
		if strings.contains(strings.to_lower(l, context.temp_allocator), q_low) {
			return true
		}
	}
	return false
}

// ═════════════════════════════════════════════════════════════════════════════
// 2. RING BUFFER, JSONL EVENT BUS & LOCAL WEBHOOK EMISSION
// ═════════════════════════════════════════════════════════════════════════════

watch_ring_push :: proc(w: ^Watch_Entry, ev: Watch_Event) {
	if w == nil do return
	if w.ring_count == WATCH_RING_CAP {
		// Evict oldest slot cleanly (zero leaks)
		watch_event_destroy(&w.ring[w.ring_head])
		w.ring[w.ring_head] = ev
		w.ring_head = (w.ring_head + 1) % WATCH_RING_CAP
	} else {
		idx := (w.ring_head + w.ring_count) % WATCH_RING_CAP
		w.ring[idx] = ev
		w.ring_count += 1
	}
}

watch_ring_pop :: proc(w: ^Watch_Entry) -> (ev: Watch_Event, ok: bool) {
	if w == nil || w.ring_count == 0 do return {}, false
	ev = w.ring[w.ring_head]
	w.ring[w.ring_head] = {}
	w.ring_head = (w.ring_head + 1) % WATCH_RING_CAP
	w.ring_count -= 1
	return ev, true
}

watch_events_file_path :: proc(allocator := context.temp_allocator) -> string {
	if env := os.get_env(WATCH_EVENTS_ENV, context.temp_allocator); len(strings.trim_space(env)) > 0 {
		return strings.clone(strings.trim_space(env), allocator)
	}
	home := cua_home_dir(context.temp_allocator)
	if len(home) == 0 do return ""
	return fmt.aprintf("%s/%s", home, WATCH_EVENTS_REL_PATH, allocator = allocator)
}

watch_event_write_json :: proc(sb: ^strings.Builder, ev: ^Watch_Event, include_fired := false, pending_events := -1) {
	strings.write_byte(sb, '{')
	if include_fired {
		strings.write_string(sb, `"fired":true,`)
	}
	strings.write_string(sb, `"event":`)
	write_json_string(sb, len(ev.event_type) > 0 ? ev.event_type : "new_message")
	strings.write_string(sb, `,"watch_id":`)
	write_json_string(sb, ev.watch_id)
	strings.write_string(sb, `,"label":`)
	write_json_string(sb, ev.label)
	strings.write_string(sb, `,"surface":`)
	write_json_string(sb, ev.surface)
	if len(ev.platform) > 0 {
		strings.write_string(sb, `,"platform":`)
		write_json_string(sb, ev.platform)
	}
	strings.write_string(sb, `,"trigger":`)
	write_json_string(sb, len(ev.trigger) > 0 ? ev.trigger : ev.event_type)
	strings.write_string(sb, `,"title":`)
	write_json_string(sb, ev.title)
	strings.write_string(sb, `,"url":`)
	write_json_string(sb, ev.url)
	strings.write_string(sb, `,"sender":`)
	write_json_string(sb, ev.sender)
	strings.write_string(sb, `,"text":`)
	write_json_string(sb, ev.text)
	strings.write_string(sb, `,"new_text":`)
	write_json_string(sb, ev.text)
	strings.write_string(sb, `,"added_lines":[`)
	for l, i in ev.added_lines {
		if i > 0 do strings.write_byte(sb, ',')
		write_json_string(sb, l)
	}
	strings.write_string(sb, `],"channel":`)
	write_json_string(sb, ev.channel)
	fmt.sbprintf(sb, `,"timestamp_ms":%d,"waited_ms":%d,"noise_ignored_count":%d`,
		ev.timestamp_ms, ev.waited_ms, ev.noise_ignored_count)
	if pending_events >= 0 {
		fmt.sbprintf(sb, `,"pending_events":%d`, pending_events)
	}
	strings.write_byte(sb, '}')
}

// Atomically appends one structured JSONL event line to `~/.diri-odin/cua-events.jsonl`
// (or `DIRI_CUA_EVENTS_FILE` when set) with fields matching Diri's `diri_create_route` templates.
watch_emit_event_jsonl :: proc(ev: ^Watch_Event) -> bool {
	if ev == nil do return false
	path := watch_events_file_path(context.temp_allocator)
	if len(path) == 0 do return false
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		_ = os.make_directory_all(path[:slash], {.Read_User, .Write_User, .Execute_User})
	}
	sb := strings.builder_make(0, 512, context.temp_allocator)
	watch_event_write_json(&sb, ev)
	strings.write_byte(&sb, '\n')
	line := strings.to_string(sb)

	f, err := os.open(path, {.Write, .Create, .Append}, {.Read_User, .Write_User})
	if err != nil do return false
	defer os.close(f)
	_, werr := os.write(f, transmute([]u8)line)
	return werr == nil
}

// Best-effort local HTTP POST delivery to `webhook_url` (e.g. `http://127.0.0.1:7463/hooks/cua`).
watch_post_webhook :: proc(webhook_url: string, ev: ^Watch_Event) -> bool {
	u := strings.trim_space(webhook_url)
	if len(u) == 0 || ev == nil do return false
	if !strings.has_prefix(u, "http://") do return false
	rest := u[len("http://"):]
	path := "/"
	hostport := rest
	if slash := strings.index_byte(rest, '/'); slash >= 0 {
		hostport = rest[:slash]
		path = rest[slash:]
	}
	host := hostport
	port := 80
	if colon := strings.last_index_byte(hostport, ':'); colon >= 0 {
		host = hostport[:colon]
		if p, ok := strconv.parse_int(hostport[colon + 1:]); ok && p > 0 && p <= 65535 {
			port = p
		}
	}
	if host != "127.0.0.1" && host != "localhost" {
		// Restrict direct webhook posts to loopback by default for safety.
		return false
	}

	ep := net.Endpoint{address = net.IP4_Loopback, port = port}
	sock, derr := net.dial_tcp_from_endpoint(ep)
	if derr != nil do return false
	defer net.close(sock)
	_ = net.set_option(sock, .Receive_Timeout, 1500 * time.Millisecond)
	_ = net.set_option(sock, .Send_Timeout, 1500 * time.Millisecond)

	body_sb := strings.builder_make(0, 512, context.temp_allocator)
	watch_event_write_json(&body_sb, ev)
	body := strings.to_string(body_sb)

	req_sb := strings.builder_make(0, len(body) + 256, context.temp_allocator)
	fmt.sbprintf(
		&req_sb,
		"POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		path, port, len(body), body,
	)
	req := strings.to_string(req_sb)
	_, serr := net.send_tcp(sock, transmute([]u8)req)
	if serr != nil do return false
	resp_buf: [256]u8
	_, _ = net.recv_tcp(sock, resp_buf[:])
	return true
}

@(private = "file")
watch_dispatch_event_outputs :: proc(w: ^Watch_Entry, ev: ^Watch_Event) {
	if w.spec.emit_event {
		_ = watch_emit_event_jsonl(ev)
	}
	if len(w.spec.webhook_url) > 0 {
		_ = watch_post_webhook(w.spec.webhook_url, ev)
	}
}

// ═════════════════════════════════════════════════════════════════════════════
// 3. SHARED BROWSER IN-PAGE OBSERVER CONFIG & JS GENERATOR (CDP + EXTENSION)
// ═════════════════════════════════════════════════════════════════════════════

watch_build_browser_cfg_json :: proc(w: ^Watch_Entry, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, 512, allocator)
	strings.write_string(&sb, `{"watch_id":`)
	write_json_string(&sb, w.id)
	strings.write_string(&sb, `,"selector":`)
	write_json_string(&sb, w.spec.region.selector)
	strings.write_string(&sb, `,"iframe_selector":`)
	write_json_string(&sb, w.spec.region.iframe_selector)
	if w.spec.region.has_roi {
		fmt.sbprintf(&sb, `,"roi":[%.4f,%.4f,%.4f,%.4f]`,
			w.spec.region.roi.x, w.spec.region.roi.y, w.spec.region.roi.w, w.spec.region.roi.h)
	}
	strings.write_string(&sb, `,"trigger":`)
	write_json_string(&sb, watch_trigger_str(w.spec.trigger))
	strings.write_string(&sb, `,"preset":`)
	write_json_string(&sb, watch_preset_str(w.spec.region.preset))
	strings.write_string(&sb, `,"match_text":`)
	write_json_string(&sb, w.spec.match_text)
	fmt.sbprintf(&sb, `,"settle_ms":%d,"chat_noise":%s,"ignore":[`,
		w.spec.settle_ms, watch_preset_uses_chat_noise_filter(w.spec.region.preset) ? "true" : "false")
	for ig, i in w.spec.ignore {
		if i > 0 do strings.write_byte(&sb, ',')
		write_json_string(&sb, ig)
	}
	strings.write_string(&sb, `]}`)
	return strings.to_string(sb)
}

// Self-contained scoped MutationObserver script injected into CDP background tabs (`ab_watch_*`).
// Mirrors `pageWatchCreate` / `pageWatchPoll` / `pageWatchRemove` in `chrome-ext/background.js`.
WATCH_CDP_CREATE_JS_PREFIX :: `(function(cfg){
  const W = (window.__diriWatches = window.__diriWatches || {});
  const BUILTIN = ["is typing","are typing","typing...","typing\u2026","\u2022\u2022\u2022","sending...","sending\u2026","arriving in","min away","mins away","minutes away","just now"];
  const RECEIPT = new Set(["sending","delivered","seen","read","sent","typing","online","active now","5g","lte","wi-fi"]);
  const CUSTOM = (cfg.ignore || []).map(s => String(s || "").trim().toLowerCase()).filter(Boolean);
  const useChat = !!cfg.chat_noise;
  const norm = (s) => String(s || "").replace(/\s+/g, " ").trim();
  const isDots = (s) => /^[\s.\u2022\u00b7\u2026\u25cf\u25cb]+$/.test(s);
  const isClock = (l) => /^\d{1,2}:\d{2}(?::\d{2})?(?:\s*[ap]m)?$/i.test(l);
  const isRel = (l) => l === "just now" || l === "now" || l === "today" || l === "yesterday" || /^\d{1,4}\s*(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)(\s+ago)?$/i.test(l);
  const isNoise = (raw) => {
    const t = norm(raw);
    if (!t || isDots(t)) return true;
    const l = t.toLowerCase();
    for (const p of CUSTOM) { if (l.includes(p)) return true; }
    if (!useChat) return false;
    for (const p of BUILTIN) { if (l.includes(p)) return true; }
    if (RECEIPT.has(l)) return true;
    for (const r of RECEIPT) {
      if (l.startsWith(r + " ")) {
        const tail = l.slice(r.length + 1).trim();
        if (isClock(tail) || isRel(tail)) return true;
      }
    }
    if (isClock(l) || isRel(l)) return true;
    return false;
  };
  const resolveRoots = () => {
    let doc = document;
    if (cfg.iframe_selector) {
      const sels = cfg.iframe_selector.split(",").map(s => s.trim()).filter(Boolean);
      for (const s of sels) {
        try {
          const fr = document.querySelector(s);
          if (fr && fr.contentDocument) { doc = fr.contentDocument; break; }
        } catch {}
      }
    }
    if (cfg.selector) {
      const sels = cfg.selector.split(",").map(s => s.trim()).filter(Boolean);
      for (const s of sels) {
        try {
          const el = doc.querySelector(s);
          if (el) return { doc, root: el };
        } catch {}
      }
    }
    return { doc, root: doc.body || doc.documentElement };
  };
  const isVisible = (el) => {
    if (!el || el.nodeType !== 1) return true;
    if (el.hidden || el.getAttribute("aria-hidden") === "true") return false;
    const tag = el.tagName;
    if (tag === "SCRIPT" || tag === "STYLE" || tag === "NOSCRIPT" || tag === "TEMPLATE") return false;
    try {
      const cs = (el.ownerDocument.defaultView || window).getComputedStyle(el);
      if (cs && (cs.display === "none" || cs.visibility === "hidden" || cs.opacity === "0")) return false;
    } catch {}
    return true;
  };
  const inRoi = (el) => {
    if (!cfg.roi || cfg.roi.length !== 4) return true;
    try {
      const vw = Math.max(1, window.innerWidth || document.documentElement.clientWidth || 1280);
      const vh = Math.max(1, window.innerHeight || document.documentElement.clientHeight || 800);
      const r = el.getBoundingClientRect();
      if (r.width === 0 && r.height === 0) return false;
      const cx = (r.left + r.width * 0.5) / vw;
      const cy = (r.top + r.height * 0.5) / vh;
      return cx >= cfg.roi[0] && cx <= cfg.roi[0] + cfg.roi[2] && cy >= cfg.roi[1] && cy <= cfg.roi[1] + cfg.roi[3];
    } catch { return true; }
  };
  const extractLines = (root) => {
    const raw = [];
    if (!root) return { lines: [], noise: 0, senderMap: {} };
    const senderMap = {};
    if (cfg.roi && cfg.roi.length === 4) {
      const walker = (root.ownerDocument || document).createTreeWalker(root, NodeFilter.SHOW_TEXT);
      let n;
      while ((n = walker.nextNode())) {
        const p = n.parentElement;
        if (!p || !isVisible(p) || !inRoi(p)) continue;
        const t = norm(n.nodeValue);
        if (t) raw.push(t);
      }
    } else {
      const txt = typeof root.innerText === "string" ? root.innerText : (root.textContent || "");
      for (const line of txt.split(/\r?\n/)) {
        const t = norm(line);
        if (t) raw.push(t);
      }
    }
    try {
      const items = root.querySelectorAll("[data-sender], [data-author], .message, .msg, [role='listitem']");
      for (const it of items) {
        const snd = it.getAttribute("data-sender") || it.getAttribute("data-author") || (it.querySelector(".sender, .author, [data-qa='message_sender']")?.textContent || "");
        const st = norm(snd);
        if (st) {
          const body = norm(it.innerText || it.textContent || "");
          for (const bl of body.split(/\r?\n/)) {
            const nb = norm(bl);
            if (nb && nb !== st) senderMap[nb] = st;
          }
        }
      }
    } catch {}
    const lines = [];
    let noise = 0;
    for (const r of raw) {
      if (isNoise(r)) { noise++; continue; }
      lines.push(r);
    }
    return { lines, noise, senderMap };
  };
  const readBadge = (doc) => {
    const parts = [];
    const tm = String(document.title || "").match(/^\((\d+)\)/);
    if (tm) parts.push("title:" + tm[1]);
    try {
      const els = (doc || document).querySelectorAll('[aria-label*="unread" i], [data-qa*="unread" i], .unread-badge, .unread-count');
      for (const el of els) {
        if (!isVisible(el)) continue;
        const t = norm(el.getAttribute("aria-label") || el.textContent || "");
        if (t) parts.push(t);
      }
    } catch {}
    return parts.join(" | ");
  };
  const diffAdded = (base, cur) => {
    const used = new Array(base.length).fill(false);
    const added = [];
    for (const line of cur) {
      let ok = false;
      for (let i = 0; i < base.length; i++) {
        if (!used[i] && base[i] === line) { used[i] = true; ok = true; break; }
      }
      if (!ok) added.push(line);
    }
    return added;
  };
  const prev = W[cfg.watch_id];
  if (prev) {
    try { prev.mo && prev.mo.disconnect(); } catch {}
    try { prev.headMo && prev.headMo.disconnect(); } catch {}
    if (prev.timer) clearTimeout(prev.timer);
  }
  const { doc, root } = resolveRoots();
  const init = extractLines(root);
  const initBadge = readBadge(doc);
  const st = {
    cfg, doc, root,
    baseline: init.lines,
    baseBadge: initBadge,
    pending: false,
    pendingSince: 0,
    pendingSnapshot: null,
    pendingBadge: "",
    pendingSenderMap: {},
    noiseIgnored: 0,
    lastNoiseSeen: init.noise,
    lastRawNoiseSig: "",
    queue: [],
    timer: null,
    mo: null,
    headMo: null,
    checkAndSchedule: null,
    flushIfSettled: null,
  };
  const commitEvent = (added, badgeNow, senderMap) => {
    const mt = norm(cfg.match_text).toLowerCase();
    if (mt) {
      const hit = added.some(l => l.toLowerCase().includes(mt)) || (cfg.trigger === "unread_badge" && badgeNow.toLowerCase().includes(mt));
      if (!hit) return;
    }
    let sender = "";
    for (const l of added) {
      if (senderMap && senderMap[l]) { sender = senderMap[l]; break; }
      const ci = l.indexOf(": ");
      if (ci > 0 && ci <= 28 && !l.slice(0, ci).includes("http")) { sender = l.slice(0, ci).trim(); break; }
    }
    const text = cfg.trigger === "unread_badge" && added.length === 0 ? badgeNow : added.join("\n");
    const ev = {
      added_lines: cfg.trigger === "unread_badge" && added.length === 0 ? [badgeNow] : added,
      new_text: text,
      sender,
      title: document.title || "",
      url: location.href || "",
      timestamp_ms: Date.now(),
      noise_ignored: st.noiseIgnored,
    };
    if (st.queue.length >= 64) st.queue.shift();
    st.queue.push(ev);
  };
  const evaluateNow = () => {
    if (!st.root || !st.root.isConnected) {
      const r = resolveRoots();
      st.doc = r.doc; st.root = r.root;
    }
    const cur = extractLines(st.root);
    if (cur.noise > st.lastNoiseSeen) {
      st.noiseIgnored += (cur.noise - st.lastNoiseSeen);
    }
    st.lastNoiseSeen = cur.noise;
    const badge = readBadge(st.doc);
    if (cfg.trigger === "unread_badge") {
      if (badge !== st.baseBadge && badge.length > 0) {
        return { changed: true, added: [badge], clean: cur.lines, badge, senderMap: cur.senderMap, noiseOnly: false };
      }
      return { changed: false, added: [], clean: cur.lines, badge, senderMap: cur.senderMap, noiseOnly: false };
    }
    const added = diffAdded(st.baseline, cur.lines);
    let changed = added.length > 0;
    let outAdded = added;
    if (!changed && (cfg.trigger === "text_changed" || cfg.trigger === "state_changed")) {
      if (cur.lines.join("\n") !== st.baseline.join("\n")) {
        changed = true;
        outAdded = cur.lines.length > 0 ? cur.lines : ["(cleared)"];
      }
    }
    const noiseOnly = !changed && cur.noise > 0;
    return { changed, added: outAdded, clean: cur.lines, badge, senderMap: cur.senderMap, noiseOnly };
  };
  st.flushIfSettled = (forceCheck) => {
    const now = Date.now();
    if (st.pending) {
      if (now - st.pendingSince < Math.max(0, Number(cfg.settle_ms) || 0)) return;
      if (st.timer) { clearTimeout(st.timer); st.timer = null; }
      st.pending = false;
      const ev = evaluateNow();
      if (ev.changed) {
        st.baseline = ev.clean;
        st.baseBadge = ev.badge;
        commitEvent(ev.added, ev.badge, ev.senderMap);
      } else {
        st.noiseIgnored++;
      }
      return;
    }
    if (forceCheck) {
      const ev = evaluateNow();
      if (ev.changed) {
        const settle = Math.max(0, Number(cfg.settle_ms) || 0);
        if (settle === 0) {
          st.baseline = ev.clean;
          st.baseBadge = ev.badge;
          commitEvent(ev.added, ev.badge, ev.senderMap);
        } else {
          st.pending = true;
          st.pendingSince = now;
          st.timer = setTimeout(() => st.flushIfSettled(false), settle);
        }
      }
    }
  };
  st.checkAndSchedule = () => {
    const ev = evaluateNow();
    if (!ev.changed) {
      if (ev.noiseOnly) st.noiseIgnored++;
      if (st.pending) {
        if (st.timer) { clearTimeout(st.timer); st.timer = null; }
        st.pending = false;
        st.noiseIgnored++;
      }
      return;
    }
    const settle = Math.max(0, Number(cfg.settle_ms) || 0);
    if (settle === 0) {
      st.baseline = ev.clean;
      st.baseBadge = ev.badge;
      commitEvent(ev.added, ev.badge, ev.senderMap);
      return;
    }
    st.pending = true;
    st.pendingSince = Date.now();
    if (st.timer) clearTimeout(st.timer);
    st.timer = setTimeout(() => st.flushIfSettled(false), settle);
  };
  try {
    st.mo = new MutationObserver(() => st.checkAndSchedule());
    if (st.root) {
      st.mo.observe(st.root, { subtree: true, childList: true, characterData: true, attributes: cfg.trigger === "unread_badge" });
    }
    if (cfg.trigger === "unread_badge" && document.head) {
      st.headMo = new MutationObserver(() => st.checkAndSchedule());
      st.headMo.observe(document.head, { subtree: true, childList: true, characterData: true });
    }
  } catch {}
  W[cfg.watch_id] = st;
  return JSON.stringify({
    ok: true,
    title: document.title || "",
    url: location.href || "",
    baseline_lines: st.baseline,
    badge: st.baseBadge,
    matched_selector: !!(cfg.selector && st.root && st.root !== document.body && st.root !== document.documentElement),
  });
})(`

WATCH_CDP_POLL_JS_PREFIX :: `(function(id){
  const W = window.__diriWatches || {};
  const st = W[id];
  if (!st) return JSON.stringify({ok:false,alive:false,events:[],noise_ignored:0});
  st.flushIfSettled(true);
  const events = st.queue.splice(0, st.queue.length);
  return JSON.stringify({
    ok: true,
    alive: true,
    title: document.title || "",
    url: location.href || "",
    events,
    noise_ignored: st.noiseIgnored,
    pending: !!st.pending,
  });
})(`

WATCH_CDP_REMOVE_JS_PREFIX :: `(function(id){
  const W = window.__diriWatches || {};
  const st = W[id];
  if (!st) return JSON.stringify({ok:true});
  try { st.mo && st.mo.disconnect(); } catch {}
  try { st.headMo && st.headMo.disconnect(); } catch {}
  if (st.timer) clearTimeout(st.timer);
  delete W[id];
  return JSON.stringify({ok:true});
})(`

// ═════════════════════════════════════════════════════════════════════════════
// 4. PLATFORM SAMPLING (BROWSER EXT, CDP, DESKTOP AX/REFLEX, MIRROR, MOCK)
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
watch_roi_contains_node :: proc(roi: Rect, n: Ui_Node) -> bool {
	cx, cy := rect_center(n.bounds)
	return cx >= roi.x && cx <= roi.x + roi.w && cy >= roi.y && cy <= roi.y + roi.h
}

@(private = "file")
watch_nodes_to_lines :: proc(
	nodes: []Ui_Node,
	roi: Rect,
	has_roi: bool,
	selector_filter := "",
	allocator := context.temp_allocator,
) -> [dynamic]string {
	type_node :: struct {
		y:    f32,
		x:    f32,
		text: string,
	}
	picked := make([dynamic]type_node, 0, len(nodes), context.temp_allocator)
	sel_low := strings.to_lower(strings.trim_space(selector_filter), context.temp_allocator)

	for n in nodes {
		if has_roi && !watch_roi_contains_node(roi, n) do continue
		lbl := strings.trim_space(n.label)
		val := strings.trim_space(n.value)
		text := ""
		if len(lbl) > 0 && len(val) > 0 && lbl != val {
			text = fmt.tprintf("%s: %s", lbl, val)
		} else if len(val) > 0 {
			text = val
		} else {
			text = lbl
		}
		if len(text) == 0 do continue
		if len(sel_low) > 0 && !has_roi {
			// Optional AX role/label substring filter when selector is passed on desktop
			role_s := node_role_short(n.role)
			if !strings.contains(strings.to_lower(text, context.temp_allocator), sel_low) &&
			   !strings.equal_fold(role_s, sel_low) {
				continue
			}
		}
		append(&picked, type_node{y = n.bounds.y, x = n.bounds.x, text = text})
	}
	slice.sort_by(picked[:], proc(a, b: type_node) -> bool {
		dy := a.y - b.y
		if dy < -0.012 do return true
		if dy > 0.012 do return false
		return a.x < b.x
	})
	out := make([dynamic]string, 0, len(picked), allocator)
	for p in picked {
		append(&out, strings.clone(p.text, allocator))
	}
	return out
}

@(private = "file")
watch_mirror_window_crop :: proc(info: Surface_Info, roi: Rect, has_roi: bool) -> (cx, cy, cw, ch: f32) {
	rx, ry, rw, rh: f32
	if !cua_hal_get_mirror_phone_rect(info.window_id, &rx, &ry, &rw, &rh) {
		cx0, cy0, cw0, ch0, _ := iphone_mirror_resolve_layout(info, .Tree, context.temp_allocator)
		rx, ry, rw, rh = cx0, cy0, cw0, ch0
	}
	if !has_roi {
		return rx, ry, rw, rh
	}
	cx = clamp(rx + clamp(roi.x, f32(0), f32(1)) * rw, f32(0), f32(0.99))
	cy = clamp(ry + clamp(roi.y, f32(0), f32(1)) * rh, f32(0), f32(0.99))
	cw = clamp(clamp(roi.w, f32(0.02), f32(1)) * rw, f32(0.02), f32(1) - cx)
	ch = clamp(clamp(roi.h, f32(0.02), f32(1)) * rh, f32(0.02), f32(1) - cy)
	return cx, cy, cw, ch
}

// Reads raw lines & optional visual hash for non-browser platforms (Desktop AX, Desktop Reflex, Mirror, Sim, Mock).
@(private = "file")
watch_sample_native :: proc(
	ctx: ^Mcp_Context,
	w: ^Watch_Entry,
	force_ocr := false,
	allocator := context.temp_allocator,
) -> (raw_lines: [dynamic]string, frame_hash: u64, hash_changed: bool, ok: bool) {
	if ctx == nil || ctx.reg == nil do return nil, 0, false, false

	#partial switch w.platform {
	case .Mock:
		for m in ctx.reg.mocks {
			if m.info.id == w.surface_id {
				w.title = len(w.title) > 0 ? w.title : strings.clone(m.info.title)
				w.url = len(w.url) > 0 ? w.url : strings.clone(m.info.app_or_url)
				lines := watch_nodes_to_lines(m.nodes[:], w.spec.region.roi, w.spec.region.has_roi, w.spec.region.selector, allocator)
				return lines, 0, true, true
			}
		}
		return nil, 0, false, false

	case .Desktop_Ax:
		info, found := registry_resolve_surface(ctx.reg, ctx.sm, w.surface_id, context.temp_allocator)
		if !found do return nil, 0, false, false
		w.window_id = info.window_id
		w.pid = info.pid
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cnt := cua_hal_read_ax_tree(info.pid, info.window_id, &raw_buf[0], MAX_NODES, 24, 350)
		nodes := raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)
		if count_content_nodes(nodes) < 3 && info.window_id != 0 {
			// Auto-upgrade sparse AX / Electron / canvas app to Reflex/Vision ROI watcher!
			w.platform = .Desktop_Reflex
			return watch_sample_native(ctx, w, true, allocator)
		}
		lines := watch_nodes_to_lines(nodes, w.spec.region.roi, w.spec.region.has_roi, w.spec.region.selector, allocator)
		return lines, 0, true, true

	case .Desktop_Reflex, .Iphone_Mirror:
		info, found := registry_resolve_surface(ctx.reg, ctx.sm, w.surface_id, context.temp_allocator)
		if !found do return nil, 0, false, false
		w.window_id = info.window_id
		w.pid = info.pid

		cx, cy, cw, ch: f32 = 0, 0, 1, 1
		if w.platform == .Iphone_Mirror {
			cx, cy, cw, ch = watch_mirror_window_crop(info, w.spec.region.roi, w.spec.region.has_roi)
		} else if w.spec.region.has_roi {
			cx = clamp(w.spec.region.roi.x, f32(0), f32(0.98))
			cy = clamp(w.spec.region.roi.y, f32(0), f32(0.98))
			cw = clamp(w.spec.region.roi.w, f32(0.02), f32(1) - cx)
			ch = clamp(w.spec.region.roi.h, f32(0.02), f32(1) - cy)
		}

		// 1. Prefer `diri-reflex` Metal GPU ROI watch (`<0.4ms`) when listening!
		if info.window_id != 0 && reflex_sidecar_daemon_listening() {
			rres := reflex_sidecar_watch_roi(info.window_id, info.pid, cx, cy, cw, ch, w.last_frame_hash, true, context.temp_allocator)
			if rres.ok {
				if !force_ocr && !rres.changed && w.last_frame_hash != 0 && rres.hash == w.last_frame_hash {
					return nil, rres.hash, false, true
				}
				if rres.has_nodes {
					lines := watch_nodes_to_lines(rres.nodes, {}, false, "", allocator)
					return lines, rres.hash, true, true
				}
				if dnodes, dok := reflex_sidecar_ocr_delta(info.window_id, info.pid, cx, cy, cw, ch, false, MAX_NODES, context.temp_allocator); dok {
					lines := watch_nodes_to_lines(dnodes, {}, false, "", allocator)
					return lines, rres.hash, true, true
				}
			}
		}

		// 2. Fallback: ROI-cropped `<0.3ms` HAL frame hash + Fast Vision OCR strictly inside ROI!
		fh := cua_hal_window_frame_hash(info.window_id, cx, cy, cw, ch)
		if !force_ocr && w.last_frame_hash != 0 && fh != 0 && fh == w.last_frame_hash {
			return nil, fh, false, true
		}
		ocr_buf: [MAX_NODES]Cua_Raw_Node
		ocr_cnt := cua_hal_capture_window_ocr_region_fast(info.window_id, 2200, 2000, cx, cy, cw, ch, &ocr_buf[0], MAX_NODES)
		ocr_nodes := raw_nodes_to_ui(ocr_buf[:ocr_cnt], context.temp_allocator)
		if w.platform == .Iphone_Mirror {
			ocr_nodes = mirror_filter_soft_keyboard(ocr_nodes, context.temp_allocator)
		}
		lines := watch_nodes_to_lines(ocr_nodes, {}, false, "", allocator)
		return lines, fh, true, true

	case .Ios_Simulator:
		info, found := registry_resolve_surface(ctx.reg, ctx.sm, w.surface_id, context.temp_allocator)
		if !found do return nil, 0, false, false
		raw_buf: [MAX_NODES]Cua_Raw_Node
		cudid := strings.clone_to_cstring(info.udid, context.temp_allocator)
		cnt := cua_sim_observe_ocr(cudid, &raw_buf[0], MAX_NODES)
		nodes := raw_nodes_to_ui(raw_buf[:cnt], context.temp_allocator)
		lines := watch_nodes_to_lines(nodes, w.spec.region.roi, w.spec.region.has_roi, "", allocator)
		return lines, 0, true, true
	}

	return nil, 0, false, false
}

// ═════════════════════════════════════════════════════════════════════════════
// 5. WATCH LIFECYCLE: SPEC PARSING, CREATE, POLL, WAIT, LIST, REMOVE, CLEAR
// ═════════════════════════════════════════════════════════════════════════════

watch_parse_spec :: proc(args: json.Object, default_surface := "", allocator := context.allocator) -> Watch_Spec {
	spec := Watch_Spec{
		surface     = strings.clone(strings.trim_space(jstr(args, "surface", default_surface)), allocator),
		label       = strings.clone(strings.trim_space(jstr(args, "label")), allocator),
		trigger     = .New_Message,
		match_text  = strings.clone(strings.trim_space(jstr(args, "match_text")), allocator),
		ignore      = make([dynamic]string, 0, 4, allocator),
		settle_ms   = jint(args, "settle_ms", WATCH_DEFAULT_SETTLE),
		poll_ms     = jint(args, "poll_ms", 0),
		mode        = watch_parse_mode(jstr(args, "mode", "stream")),
		webhook_url = strings.clone(strings.trim_space(jstr(args, "webhook_url")), allocator),
	}
	if spec.settle_ms < 0 do spec.settle_ms = 0

	// Support `region` as an object OR flat top-level keys (`selector`, `iframe_selector`, `roi`, `preset`, spatial anchors)
	reg_obj := args
	if rv, has_r := args["region"]; has_r {
		if ro, ok_r := rv.(json.Object); ok_r {
			reg_obj = ro
		} else if rs, ok_s := rv.(json.String); ok_s {
			// Shorthand: `region: "bolt_food"` or `region: "#chat-messages"`
			trimmed := strings.trim_space(rs)
			if p := watch_parse_preset(trimmed); p != .None {
				spec.region.preset = p
			} else if len(trimmed) > 0 {
				spec.region.selector = strings.clone(trimmed, allocator)
			}
		}
	}

	if len(spec.region.selector) == 0 {
		sel := strings.trim_space(jstr(reg_obj, "selector", jstr(args, "selector")))
		if len(sel) > 0 do spec.region.selector = strings.clone(sel, allocator)
	}
	if sel_if := strings.trim_space(jstr(reg_obj, "iframe_selector", jstr(args, "iframe_selector"))); len(sel_if) > 0 {
		spec.region.iframe_selector = strings.clone(sel_if, allocator)
	}
	if spec.region.preset == .None {
		spec.region.preset = watch_parse_preset(jstr(reg_obj, "preset", jstr(args, "preset")))
	}

	// Parse normalized ROI `[x, y, w, h]`
	roi_v, has_roi_v := reg_obj["roi"]
	if !has_roi_v do roi_v, has_roi_v = args["roi"]
	if has_roi_v {
		if rarr, is_arr := roi_v.(json.Array); is_arr && len(rarr) == 4 {
			vals: [4]f32
			for i in 0 ..< 4 {
				#partial switch it in rarr[i] {
				case json.Float:   vals[i] = f32(it)
				case json.Integer: vals[i] = f32(it)
				}
			}
			if vals[2] > 0.001 && vals[3] > 0.001 {
				spec.region.roi = Rect{x = vals[0], y = vals[1], w = vals[2], h = vals[3]}
				spec.region.has_roi = true
			}
		}
	}

	// Spatial anchor (inside `region` or top-level)
	sp := parse_spatial_anchor(reg_obj, allocator)
	if !spatial_anchor_active(sp) {
		sp = parse_spatial_anchor(args, allocator)
	}
	spec.region.spatial = sp

	// Trigger (default `unread_badge` if preset is `unread_badge` and trigger omitted)
	if trig_s := strings.trim_space(jstr(args, "trigger")); len(trig_s) > 0 {
		spec.trigger = watch_parse_trigger(trig_s)
	} else if spec.region.preset == .Unread_Badge {
		spec.trigger = .Unread_Badge
	}

	// Custom ignore list
	if iv, has_i := args["ignore"]; has_i {
		#partial switch iv_t in iv {
		case json.Array:
			for it in iv_t {
				if s, ok_s := it.(json.String); ok_s && len(strings.trim_space(s)) > 0 {
					append(&spec.ignore, strings.clone(strings.trim_space(s), allocator))
				}
			}
		case json.String:
			for part in strings.split(iv_t, "|", context.temp_allocator) {
				if p := strings.trim_space(part); len(p) > 0 {
					append(&spec.ignore, strings.clone(p, allocator))
				}
			}
		}
	}

	// emit_event defaults to true when mode == "webhook" or webhook_url != ""
	default_emit := spec.mode == .Webhook || len(spec.webhook_url) > 0
	spec.emit_event = jbool(args, "emit_event", default_emit)
	return spec
}

@(private = "file")
watch_apply_platform_defaults :: proc(w: ^Watch_Entry) {
	if w.spec.poll_ms <= 0 {
		if w.platform == .Iphone_Mirror || w.platform == .Desktop_Reflex {
			w.spec.poll_ms = WATCH_MIRROR_POLL_MS
		} else {
			w.spec.poll_ms = WATCH_DEFAULT_POLL_MS
		}
	}
	w.spec.poll_ms = clamp(w.spec.poll_ms, 50, 5000)

	if w.platform == .Iphone_Mirror || w.platform == .Ios_Simulator {
		if !w.spec.region.has_roi {
			if proi, ok := watch_preset_mirror_roi(w.spec.region.preset); ok {
				w.spec.region.roi = proi
				w.spec.region.has_roi = true
			}
		}
	}
	if w.platform == .Browser_Ext || w.platform == .Browser_Cdp {
		if len(w.spec.region.selector) == 0 && len(w.spec.region.iframe_selector) == 0 {
			psel, pif := watch_preset_browser_selector(w.spec.region.preset)
			if len(psel) > 0 do w.spec.region.selector = strings.clone(psel)
			if len(pif) > 0 do w.spec.region.iframe_selector = strings.clone(pif)
		}
	}
}

@(private = "file")
watch_resolve_spatial_roi_once :: proc(ctx: ^Mcp_Context, w: ^Watch_Entry) {
	if !spatial_anchor_active(w.spec.region.spatial) || w.spec.region.has_roi do return
	if ctx == nil || ctx.reg == nil || ctx.sm == nil do return

	#partial switch w.platform {
	case .Browser_Ext:
		if r, rok := ext_watch_resolve_spatial_roi(w.surface_id, w.spec.region.spatial); rok {
			w.spec.region.roi = r
			w.spec.region.has_roi = true
		}
	case .Browser_Cdp:
		if t := ab_tab_for_surface(w.surface_id); t != nil {
			if g, gok := ab_capture_scene_graph(t, context.temp_allocator); gok {
				matches := scene_graph_query_all(&g, Scene_Query{spatial = w.spec.region.spatial}, 1, context.temp_allocator)
				if len(matches) > 0 && matches[0].node.bounds.w > 0.01 && matches[0].node.bounds.h > 0.01 {
					w.spec.region.roi = matches[0].node.bounds
					w.spec.region.has_roi = true
				}
			}
		}
	case .Desktop_Ax, .Desktop_Reflex, .Iphone_Mirror, .Ios_Simulator, .Mock:
		_, err := registry_observe(ctx.reg, ctx.sm, w.surface_id, DEFAULT_AGENT_ID, .Tree, MAX_NODES, context.temp_allocator)
		if len(err) == 0 {
			if sess := session_find_by_surface(ctx.sm, w.surface_id); sess != nil {
				if snap := session_curr_snapshot(sess); snap != nil {
					g := scene_graph_from_snapshot(snap, context.temp_allocator)
					matches := scene_graph_query_all(&g, Scene_Query{spatial = w.spec.region.spatial}, 1, context.temp_allocator)
					if len(matches) > 0 && matches[0].node.bounds.w > 0.01 && matches[0].node.bounds.h > 0.01 {
						w.spec.region.roi = matches[0].node.bounds
						w.spec.region.has_roi = true
					}
				}
			}
		}
	}
}

@(private = "file")
watch_detect_platform :: proc(ctx: ^Mcp_Context, surface_id: string) -> (plat: Watch_Platform, title: string, url: string, ok: bool) {
	if ext_is_surface(surface_id) {
		return .Browser_Ext, "", "", true
	}
	pref := surface_id_prefix(surface_id)
	if pref == "tab" {
		return .Browser_Cdp, "", "", true
	}
	if pref == "mock" {
		if ctx != nil && ctx.reg != nil {
			for m in ctx.reg.mocks {
				if m.info.id == surface_id {
					return .Mock, m.info.title, m.info.app_or_url, true
				}
			}
		}
		return .Mock, "", "", false
	}
	if ctx != nil && ctx.reg != nil {
		if info, found := registry_resolve_surface(ctx.reg, ctx.sm, surface_id, context.temp_allocator); found {
			switch info.kind {
			case .Browser_Tab:    return .Browser_Cdp, info.title, info.app_or_url, true
			case .Desktop_Window: return .Desktop_Ax, info.title, info.app_or_url, true
			case .Iphone_Mirror:  return .Iphone_Mirror, info.title, info.app_or_url, true
			case .Ios_Simulator:  return .Ios_Simulator, info.title, info.app_or_url, true
			case .Mock_Surface:   return .Mock, info.title, info.app_or_url, true
			case .Remote_Proxy:   return .Desktop_Ax, info.title, info.app_or_url, true
			}
		}
	}
	if pref == "mirror" do return .Iphone_Mirror, "", "", true
	if pref == "sim" do return .Ios_Simulator, "", "", true
	if pref == "win" do return .Desktop_Ax, "", "", true
	return .Desktop_Ax, "", "", false
}

@(private = "file")
watch_parse_browser_init_json :: proc(w: ^Watch_Entry, raw_json: string) -> bool {
	val, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	if perr != .None do return false
	obj, is_o := val.(json.Object)
	if !is_o || !jbool(obj, "ok", false) do return false
	if t := jstr(obj, "title"); len(t) > 0 {
		delete(w.title)
		w.title = strings.clone(t)
	}
	if u := jstr(obj, "url"); len(u) > 0 {
		delete(w.url)
		w.url = strings.clone(u)
	}
	if b := jstr(obj, "badge"); len(b) > 0 {
		delete(w.baseline_badge)
		w.baseline_badge = strings.clone(b)
	}
	if blv, has_bl := obj["baseline_lines"]; has_bl {
		if arr, is_arr := blv.(json.Array); is_arr {
			for item in arr {
				if s, ok_s := item.(json.String); ok_s && len(s) > 0 {
					append(&w.baseline_lines, strings.clone(s))
				}
			}
		}
	}
	return true
}

watch_create :: proc(
	ctx: ^Mcp_Context,
	wr: ^Watch_Registry,
	spec_in: Watch_Spec,
	allocator := context.allocator,
) -> (watch_id: string, summary_json: string, err: string) {
	if wr == nil {
		s := spec_in
		watch_spec_destroy(&s)
		return "", "", strings.clone("watch registry is not initialized", allocator)
	}

	spec := spec_in
	raw_surface := strings.trim_space(spec.surface)
	if len(raw_surface) == 0 && ctx != nil {
		raw_surface = ctx.last_surface
	}
	if len(raw_surface) == 0 {
		watch_spec_destroy(&spec)
		return "", "", strings.clone("surface is required (e.g. \"phone\", \"mac:Slack\", \"web:intercom\", or tab:/win:/mirror: ID)", allocator)
	}

	resolved_sid := raw_surface
	if ctx != nil && ctx.reg != nil && continuity_is_logical_alias(raw_surface) {
		if rsid, rok, rerr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_surface, context.temp_allocator); rok {
			resolved_sid = rsid
		} else {
			watch_spec_destroy(&spec)
			return "", "", strings.clone(len(rerr) > 0 ? rerr : "could not resolve surface alias", allocator)
		}
	}

	plat, title, url, pok := watch_detect_platform(ctx, resolved_sid)
	if !pok {
		watch_spec_destroy(&spec)
		return "", "", fmt.aprintf("surface not found: %s", resolved_sid, allocator = allocator)
	}

	sync.mutex_lock(&wr.mu)
	wr.next_seq += 1
	seq := wr.next_seq
	sync.mutex_unlock(&wr.mu)

	w := new(Watch_Entry)
	w.id = fmt.aprintf("w_%d", seq)
	w.spec = spec
	w.surface_id = strings.clone(resolved_sid)
	w.platform = plat
	w.title = strings.clone(title)
	w.url = strings.clone(url)
	w.active = true
	w.created_ms = watch_now_ms(wr)
	w.last_poll_ms = w.created_ms
	w.baseline_lines = make([dynamic]string, 0, 16)
	w.pending_lines = make([dynamic]string, 0, 16)

	watch_apply_platform_defaults(w)
	watch_resolve_spatial_roi_once(ctx, w)

	// Capture platform-specific baseline & install in-page observer on browsers.
	init_ok := false
	init_err := ""
	switch w.platform {
	case .Browser_Ext:
		cfg_json := watch_build_browser_cfg_json(w, context.temp_allocator)
		res_json, berr := ext_watch_create(w.surface_id, cfg_json, context.temp_allocator)
		if len(berr) == 0 && watch_parse_browser_init_json(w, res_json) {
			w.ext_watch_installed = true
			init_ok = true
		} else {
			init_err = len(berr) > 0 ? berr : "failed to install browser extension watch"
		}

	case .Browser_Cdp:
		cfg_json := watch_build_browser_cfg_json(w, context.temp_allocator)
		res_json, berr := ab_watch_create(w.surface_id, cfg_json, context.temp_allocator)
		if len(berr) == 0 && watch_parse_browser_init_json(w, res_json) {
			w.cdp_watch_installed = true
			init_ok = true
		} else {
			init_err = len(berr) > 0 ? berr : "failed to install CDP watch on tab"
		}

	case .Desktop_Ax, .Desktop_Reflex, .Iphone_Mirror, .Ios_Simulator, .Mock:
		raw_lines, fh, _, sok := watch_sample_native(ctx, w, true, context.temp_allocator)
		if sok {
			use_chat := watch_preset_uses_chat_noise_filter(w.spec.region.preset)
			clean, _ := watch_filter_lines(raw_lines[:], use_chat, w.spec.ignore[:], context.allocator)
			for s in w.baseline_lines do delete(s)
			delete(w.baseline_lines)
			w.baseline_lines = clean
			w.last_frame_hash = fh
			init_ok = true
		} else {
			init_err = fmt.tprintf("failed to capture baseline on surface %s", w.surface_id)
		}
	}

	if !init_ok {
		watch_entry_destroy(w)
		return "", "", strings.clone(init_err, allocator)
	}

	sync.mutex_lock(&wr.mu)
	append(&wr.watches, w)
	sync.mutex_unlock(&wr.mu)

	sb := strings.builder_make(0, 512, allocator)
	strings.write_string(&sb, `{"watch_id":`)
	write_json_string(&sb, w.id)
	strings.write_string(&sb, `,"surface":`)
	write_json_string(&sb, w.surface_id)
	strings.write_string(&sb, `,"platform":`)
	write_json_string(&sb, watch_platform_str(w.platform))
	if len(w.spec.label) > 0 {
		strings.write_string(&sb, `,"label":`)
		write_json_string(&sb, w.spec.label)
	}
	strings.write_string(&sb, `,"trigger":`)
	write_json_string(&sb, watch_trigger_str(w.spec.trigger))
	strings.write_string(&sb, `,"mode":`)
	write_json_string(&sb, watch_mode_str(w.spec.mode))
	strings.write_string(&sb, `,"region":{`)
	first_r := true
	if len(w.spec.region.selector) > 0 {
		strings.write_string(&sb, `"selector":`)
		write_json_string(&sb, w.spec.region.selector)
		first_r = false
	}
	if len(w.spec.region.iframe_selector) > 0 {
		if !first_r do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"iframe_selector":`)
		write_json_string(&sb, w.spec.region.iframe_selector)
		first_r = false
	}
	if w.spec.region.has_roi {
		if !first_r do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `"roi":[%.4f,%.4f,%.4f,%.4f]`,
			w.spec.region.roi.x, w.spec.region.roi.y, w.spec.region.roi.w, w.spec.region.roi.h)
		first_r = false
	}
	if w.spec.region.preset != .None {
		if !first_r do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"preset":`)
		write_json_string(&sb, watch_preset_str(w.spec.region.preset))
	}
	fmt.sbprintf(&sb, `},"settle_ms":%d,"poll_ms":%d,"baseline_lines":%d,"status":"watching"}`,
		w.spec.settle_ms, w.spec.poll_ms, len(w.baseline_lines))

	return strings.clone(w.id, allocator), strings.to_string(sb), ""
}

// Polls one browser watch (Extension or CDP) and ingests any newly settled events into its ring buffer.
@(private = "file")
watch_poll_browser_entry :: proc(wr: ^Watch_Registry, w: ^Watch_Entry, now_ms: i64, wait_start_ms: i64) -> int {
	raw_json := ""
	berr := ""
	if w.platform == .Browser_Ext {
		raw_json, berr = ext_watch_poll(w.surface_id, w.id, context.temp_allocator)
	} else {
		raw_json, berr = ab_watch_poll(w.surface_id, w.id, context.temp_allocator)
	}
	if len(berr) > 0 || len(raw_json) == 0 do return 0

	val, perr := json.parse(transmute([]u8)raw_json, allocator = context.temp_allocator)
	if perr != .None do return 0
	obj, is_o := val.(json.Object)
	if !is_o do return 0

	// If page navigated and wiped `window.__diriWatches`, re-install observer automatically.
	if !jbool(obj, "alive", true) {
		cfg_json := watch_build_browser_cfg_json(w, context.temp_allocator)
		if w.platform == .Browser_Ext {
			_, _ = ext_watch_create(w.surface_id, cfg_json, context.temp_allocator)
		} else {
			_, _ = ab_watch_create(w.surface_id, cfg_json, context.temp_allocator)
		}
		return 0
	}

	if t := jstr(obj, "title"); len(t) > 0 {
		delete(w.title)
		w.title = strings.clone(t)
	}
	if u := jstr(obj, "url"); len(u) > 0 {
		delete(w.url)
		w.url = strings.clone(u)
	}
	if ni := jint(obj, "noise_ignored", w.noise_ignored_count); ni > w.noise_ignored_count {
		w.noise_ignored_count = ni
	}

	ev_arr, has_evs := obj["events"].(json.Array)
	if !has_evs || len(ev_arr) == 0 do return 0

	pushed := 0
	for item in ev_arr {
		eo, is_eo := item.(json.Object)
		if !is_eo do continue
		added := make([dynamic]string, 0, 8)
		if alv, has_al := eo["added_lines"].(json.Array); has_al {
			for li in alv {
				if ls, ok_s := li.(json.String); ok_s && len(ls) > 0 {
					append(&added, strings.clone(ls))
				}
			}
		}
		new_txt := jstr(eo, "new_text")
		if len(new_txt) == 0 && len(added) > 0 {
			new_txt = strings.join(added[:], "\n", context.temp_allocator)
		}
		if len(new_txt) == 0 && len(added) == 0 {
			delete(added)
			continue
		}
		snd := jstr(eo, "sender")
		if len(snd) == 0 {
			snd = watch_extract_sender(added[:], w.spec.label, context.temp_allocator)
		}
		chan := len(w.spec.label) > 0 ? w.spec.label : (len(w.title) > 0 ? w.title : w.surface_id)
		trig_s := watch_trigger_str(w.spec.trigger)
		waited := wait_start_ms > 0 ? max(i64(0), now_ms - wait_start_ms) : max(i64(0), now_ms - w.created_ms)
		ev := Watch_Event{
			event_type          = strings.clone(trig_s),
			watch_id            = strings.clone(w.id),
			label               = strings.clone(w.spec.label),
			surface             = strings.clone(w.surface_id),
			platform            = strings.clone(watch_platform_str(w.platform)),
			title               = strings.clone(jstr(eo, "title", w.title)),
			url                 = strings.clone(jstr(eo, "url", w.url)),
			sender              = strings.clone(snd),
			text                = strings.clone(new_txt),
			added_lines         = added,
			channel             = strings.clone(chan),
			timestamp_ms        = now_ms,
			waited_ms           = waited,
			noise_ignored_count = w.noise_ignored_count,
			trigger             = strings.clone(trig_s),
		}
		watch_dispatch_event_outputs(w, &ev)
		watch_ring_push(w, ev)
		pushed += 1
		if w.spec.mode == .Once {
			w.active = false
		}
	}
	return pushed
}

// Polls one native watch (Desktop AX, Desktop Reflex, Mirror, Simulator, Mock) with noise filter,
// OCR-jitter tolerance, and settle_ms debounce.
@(private = "file")
watch_poll_native_entry :: proc(ctx: ^Mcp_Context, wr: ^Watch_Registry, w: ^Watch_Entry, now_ms: i64, wait_start_ms: i64) -> int {
	// If already pending and settled, force an OCR/AX confirmation read to verify change persisted!
	force_read := w.pending_active && (now_ms - w.pending_since_ms >= i64(w.spec.settle_ms))
	raw_lines, fh, hash_changed, sok := watch_sample_native(ctx, w, force_read, context.temp_allocator)
	if !sok do return 0

	if !hash_changed && !force_read {
		return 0
	}
	if fh != 0 {
		w.last_frame_hash = fh
	}

	use_chat := watch_preset_uses_chat_noise_filter(w.spec.region.preset)
	ocr_tolerant := w.platform == .Iphone_Mirror || w.platform == .Ios_Simulator || w.platform == .Desktop_Reflex
	clean, noise_cnt := watch_filter_lines(raw_lines[:], use_chat, w.spec.ignore[:], context.temp_allocator)

	added := watch_compute_added_lines(w.baseline_lines[:], clean[:], ocr_tolerant, context.temp_allocator)
	changed := len(added) > 0

	if !changed && (w.spec.trigger == .Text_Changed || w.spec.trigger == .State_Changed) {
		if len(clean) != len(w.baseline_lines) {
			changed = true
		} else {
			for i := 0; i < len(clean); i += 1 {
				if !watch_lines_match(w.baseline_lines[i], clean[i], ocr_tolerant) {
					changed = true
					break
				}
			}
		}
		if changed && len(added) == 0 {
			for l in clean do append(&added, l)
		}
	}

	if changed && !watch_matches_filter_text(added[:], w.spec.match_text) {
		// Added text doesn't match `match_text` filter: update baseline silently or ignore?
		// Keep baseline updated so non-matching messages don't re-trigger later, and count as ignored!
		w.noise_ignored_count += len(added)
		for s in w.baseline_lines do delete(s)
		clear(&w.baseline_lines)
		for c in clean do append(&w.baseline_lines, strings.clone(c))
		w.pending_active = false
		return 0
	}

	if !changed {
		// If a visual/DOM change occurred with ONLY noise lines (e.g. typing indicator, clock tick,
		// live map ETA, or OCR wobble), count it as ignored noise and cancel any pending debounce!
		if noise_cnt > 0 || hash_changed {
			if w.pending_active {
				w.pending_active = false
				w.noise_ignored_count += 1
			} else if noise_cnt > 0 {
				w.noise_ignored_count += noise_cnt
			}
		}
		return 0
	}

	// Real semantic change detected! Apply `settle_ms` debounce.
	if w.spec.settle_ms > 0 {
		if !w.pending_active {
			w.pending_active = true
			w.pending_since_ms = now_ms
			for s in w.pending_lines do delete(s)
			clear(&w.pending_lines)
			for c in clean do append(&w.pending_lines, strings.clone(c))
			return 0
		}
		// Check if content changed again while settling -> reset settle timer!
		still_changing := len(clean) != len(w.pending_lines)
		if !still_changing {
			for i := 0; i < len(clean); i += 1 {
				if !watch_lines_match(w.pending_lines[i], clean[i], ocr_tolerant) {
					still_changing = true
					break
				}
			}
		}
		if still_changing {
			w.pending_since_ms = now_ms
			for s in w.pending_lines do delete(s)
			clear(&w.pending_lines)
			for c in clean do append(&w.pending_lines, strings.clone(c))
			return 0
		}
		if now_ms - w.pending_since_ms < i64(w.spec.settle_ms) {
			return 0
		}
	}

	// Settled! Commit new baseline and emit event.
	w.pending_active = false
	for s in w.baseline_lines do delete(s)
	clear(&w.baseline_lines)
	for c in clean do append(&w.baseline_lines, strings.clone(c))

	ev_added := make([dynamic]string, 0, len(added))
	for l in added do append(&ev_added, strings.clone(l))
	new_txt := strings.join(ev_added[:], "\n")
	snd := watch_extract_sender(ev_added[:], w.spec.label, context.allocator)
	chan := len(w.spec.label) > 0 ? w.spec.label : (len(w.title) > 0 ? w.title : w.surface_id)
	trig_s := watch_trigger_str(w.spec.trigger)
	waited := wait_start_ms > 0 ? max(i64(0), now_ms - wait_start_ms) : max(i64(0), now_ms - w.created_ms)

	ev := Watch_Event{
		event_type          = strings.clone(trig_s),
		watch_id            = strings.clone(w.id),
		label               = strings.clone(w.spec.label),
		surface             = strings.clone(w.surface_id),
		platform            = strings.clone(watch_platform_str(w.platform)),
		title               = strings.clone(w.title),
		url                 = strings.clone(w.url),
		sender              = snd,
		text                = new_txt,
		added_lines         = ev_added,
		channel             = strings.clone(chan),
		timestamp_ms        = now_ms,
		waited_ms           = waited,
		noise_ignored_count = w.noise_ignored_count,
		trigger             = strings.clone(trig_s),
	}
	watch_dispatch_event_outputs(w, &ev)
	watch_ring_push(w, ev)
	if w.spec.mode == .Once {
		w.active = false
	}
	return 1
}

@(private = "file")
watch_poll_entry :: proc(ctx: ^Mcp_Context, wr: ^Watch_Registry, w: ^Watch_Entry, now_ms: i64, wait_start_ms: i64) -> int {
	if w == nil || !w.active do return 0
	w.last_poll_ms = now_ms
	if w.platform == .Browser_Ext || w.platform == .Browser_Cdp {
		return watch_poll_browser_entry(wr, w, now_ms, wait_start_ms)
	}
	return watch_poll_native_entry(ctx, wr, w, now_ms, wait_start_ms)
}

@(private = "file")
watch_matches_id_filter :: proc(id: string, filter_ids: []string) -> bool {
	if len(filter_ids) == 0 do return true
	for f in filter_ids {
		if f == id do return true
	}
	return false
}

// Non-blocking poll & drain across specified watch_ids (or all active watches when empty).
watch_poll :: proc(
	ctx: ^Mcp_Context,
	wr: ^Watch_Registry,
	watch_ids: []string,
	allocator := context.allocator,
) -> (events: [dynamic]Watch_Event, total_noise_ignored: int) {
	events = make([dynamic]Watch_Event, 0, 8, allocator)
	if wr == nil do return events, 0
	now_ms := watch_now_ms(wr)

	sync.mutex_lock(&wr.mu)
	defer sync.mutex_unlock(&wr.mu)

	for w in wr.watches {
		if !watch_matches_id_filter(w.id, watch_ids) do continue
		_ = watch_poll_entry(ctx, wr, w, now_ms, 0)
		total_noise_ignored += w.noise_ignored_count
		for {
			ev, ok := watch_ring_pop(w)
			if !ok do break
			append(&events, watch_event_clone(ev, allocator))
			watch_event_destroy(&ev)
		}
	}
	return events, total_noise_ignored
}

// Multi-surface multiplexed wait across one or more watches (up to 3600s, $0 LLM cost while sleeping).
// Wakes the instant ANY watched surface produces a real settled event.
watch_wait :: proc(
	ctx: ^Mcp_Context,
	wr: ^Watch_Registry,
	watch_ids: []string,
	timeout_ms: i64,
	allocator := context.allocator,
) -> (fired: bool, ev: Watch_Event, waited_ms: i64, total_noise: int, pending_events: int, err: string) {
	if wr == nil do return false, {}, 0, 0, 0, strings.clone("watch registry is not initialized", allocator)

	cap_ms := clamp(timeout_ms, i64(50), i64(WATCH_MAX_TIMEOUT_SEC * 1000.0))
	start_ms := watch_now_ms(wr)
	t0 := time.now()

	// Verify at least one matching watch exists
	min_poll_ms := WATCH_DEFAULT_POLL_MS
	matched_cnt := 0
	sync.mutex_lock(&wr.mu)
	for w in wr.watches {
		if !watch_matches_id_filter(w.id, watch_ids) do continue
		matched_cnt += 1
		if w.spec.poll_ms > 0 && w.spec.poll_ms < min_poll_ms {
			min_poll_ms = w.spec.poll_ms
		}
	}
	sync.mutex_unlock(&wr.mu)

	if matched_cnt == 0 {
		return false, {}, 0, 0, 0, strings.clone("no matching active watches found (call cua_watch action:\"create\" first or pass inline surface)", allocator)
	}

	for {
		now_ms := watch_now_ms(wr)
		elapsed := wr.now_ms_override > 0 ? (now_ms - start_ms) : i64(time.duration_milliseconds(time.since(t0)))

		found_ev := false
		popped_ev: Watch_Event
		noise_sum := 0
		rem_pending := 0

		{
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			sync.mutex_lock(&wr.mu)
			// Poll all matching watches on this tick so events arriving simultaneously on multiple
			// surfaces are captured into their ring buffers and never dropped!
			for w in wr.watches {
				if !watch_matches_id_filter(w.id, watch_ids) do continue
				_ = watch_poll_entry(ctx, wr, w, now_ms, start_ms)
				noise_sum += w.noise_ignored_count
			}
			for w in wr.watches {
				if !watch_matches_id_filter(w.id, watch_ids) do continue
				if !found_ev && w.ring_count > 0 {
					if popped, pok := watch_ring_pop(w); pok {
						popped_ev = popped
						found_ev = true
					}
				}
				rem_pending += w.ring_count
			}
			sync.mutex_unlock(&wr.mu)
		}

		if found_ev {
			out_ev := watch_event_clone(popped_ev, allocator)
			out_ev.waited_ms = elapsed
			watch_event_destroy(&popped_ev)
			return true, out_ev, elapsed, noise_sum, rem_pending, ""
		}

		if elapsed >= cap_ms {
			return false, {}, elapsed, noise_sum, 0, ""
		}
		sleep_ms := min(i64(min_poll_ms), max(i64(15), cap_ms - elapsed))
		time.sleep(time.Duration(sleep_ms) * time.Millisecond)
	}
}

watch_remove :: proc(wr: ^Watch_Registry, watch_id: string) -> bool {
	if wr == nil || len(watch_id) == 0 do return false
	sync.mutex_lock(&wr.mu)
	defer sync.mutex_unlock(&wr.mu)
	for i := 0; i < len(wr.watches); i += 1 {
		if wr.watches[i].id == watch_id {
			watch_entry_destroy(wr.watches[i])
			ordered_remove(&wr.watches, i)
			return true
		}
	}
	return false
}

watch_clear :: proc(wr: ^Watch_Registry) -> int {
	if wr == nil do return 0
	sync.mutex_lock(&wr.mu)
	defer sync.mutex_unlock(&wr.mu)
	cnt := len(wr.watches)
	for w in wr.watches {
		watch_entry_destroy(w)
	}
	clear(&wr.watches)
	return cnt
}

// ═════════════════════════════════════════════════════════════════════════════
// 6. MCP TOOL DISPATCHER (`cua_watch`) & SCRIPT OP (`op: "watch"`)
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
watch_parse_ids_arg :: proc(args: json.Object, allocator := context.temp_allocator) -> [dynamic]string {
	ids := make([dynamic]string, 0, 4, allocator)
	if wid := strings.trim_space(jstr(args, "watch_id")); len(wid) > 0 {
		append(&ids, wid)
	}
	if wv, has_w := args["watch_ids"]; has_w {
		if arr, ok_a := wv.(json.Array); ok_a {
			for it in arr {
				if s, ok_s := it.(json.String); ok_s && len(strings.trim_space(s)) > 0 {
					append(&ids, strings.trim_space(s))
				}
			}
		}
	}
	return ids
}

watch_dispatch_mcp :: proc(
	ctx: ^Mcp_Context,
	args: json.Object,
	allocator := context.allocator,
) -> (payload: string, is_err: bool) {
	if ctx == nil || ctx.watches == nil {
		return strings.clone("watch registry is not available", allocator), true
	}
	wr := ctx.watches
	action := strings.to_lower(strings.trim_space(jstr(args, "action", "wait")), context.temp_allocator)

	switch action {
	case "create", "add", "start":
		spec := watch_parse_spec(args, ctx.last_surface, context.allocator)
		_, summary, err := watch_create(ctx, wr, spec, allocator)
		if len(err) > 0 do return err, true
		return summary, false

	case "wait":
		ids := watch_parse_ids_arg(args, context.temp_allocator)
		ephemeral_id := ""
		// Inline one-shot watch: when no watch_id/watch_ids given AND caller specified surface/region/match_text
		_, has_surface := args["surface"]
		_, has_region := args["region"]
		_, has_selector := args["selector"]
		_, has_preset := args["preset"]
		if len(ids) == 0 && (has_surface || has_region || has_selector || has_preset) {
			spec := watch_parse_spec(args, ctx.last_surface, context.allocator)
			spec.mode = .Once
			wid, summary, cerr := watch_create(ctx, wr, spec, context.temp_allocator)
			if len(cerr) > 0 do return strings.clone(cerr, allocator), true
			_ = summary
			ephemeral_id = wid
			append(&ids, wid)
		}
		defer if len(ephemeral_id) > 0 {
			_ = watch_remove(wr, ephemeral_id)
		}

		timeout_ms: i64 = 30_000
		if _, has_tms := args["timeout_ms"]; has_tms {
			timeout_ms = i64(max(50, jint(args, "timeout_ms", 30_000)))
		} else if _, has_ms := args["ms"]; has_ms {
			timeout_ms = i64(max(50, jint(args, "ms", 30_000)))
		} else {
			tsec := jf32(args, "timeout_sec", 30.0)
			if tsec <= 0 do tsec = 30.0
			if tsec > f32(WATCH_MAX_TIMEOUT_SEC) do tsec = f32(WATCH_MAX_TIMEOUT_SEC)
			timeout_ms = i64(tsec * 1000.0)
		}

		fired, ev, waited, noise_sum, pending, werr := watch_wait(ctx, wr, ids[:], timeout_ms, context.temp_allocator)
		if len(werr) > 0 do return strings.clone(werr, allocator), true

		sb := strings.builder_make(0, 512, allocator)
		if fired {
			watch_event_write_json(&sb, &ev, include_fired = true, pending_events = pending)
		} else {
			fmt.sbprintf(&sb, `{{"fired":false,"timed_out":true,"waited_ms":%d,"noise_ignored_count":%d,"pending_events":0}}`,
				waited, noise_sum)
		}
		return strings.to_string(sb), false

	case "poll", "drain":
		ids := watch_parse_ids_arg(args, context.temp_allocator)
		evs, noise_sum := watch_poll(ctx, wr, ids[:], context.temp_allocator)
		sb := strings.builder_make(0, 512, allocator)
		strings.write_string(&sb, `{"events":[`)
		for &ev, i in evs {
			if i > 0 do strings.write_byte(&sb, ',')
			watch_event_write_json(&sb, &ev)
		}
		fmt.sbprintf(&sb, `],"count":%d,"noise_ignored_count":%d}`, len(evs), noise_sum)
		return strings.to_string(sb), false

	case "list":
		sync.mutex_lock(&wr.mu)
		defer sync.mutex_unlock(&wr.mu)
		sb := strings.builder_make(0, 512, allocator)
		strings.write_string(&sb, `{"watches":[`)
		for w, i in wr.watches {
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"watch_id":`)
			write_json_string(&sb, w.id)
			strings.write_string(&sb, `,"label":`)
			write_json_string(&sb, w.spec.label)
			strings.write_string(&sb, `,"surface":`)
			write_json_string(&sb, w.surface_id)
			strings.write_string(&sb, `,"platform":`)
			write_json_string(&sb, watch_platform_str(w.platform))
			strings.write_string(&sb, `,"trigger":`)
			write_json_string(&sb, watch_trigger_str(w.spec.trigger))
			strings.write_string(&sb, `,"mode":`)
			write_json_string(&sb, watch_mode_str(w.spec.mode))
			fmt.sbprintf(&sb, `,"active":%s,"pending_events":%d,"noise_ignored_count":%d}`,
				w.active ? "true" : "false", w.ring_count, w.noise_ignored_count)
		}
		fmt.sbprintf(&sb, `],"count":%d}`, len(wr.watches))
		return strings.to_string(sb), false

	case "remove", "delete", "stop":
		wid := strings.trim_space(jstr(args, "watch_id"))
		if len(wid) == 0 do return strings.clone("watch_id is required for remove", allocator), true
		ok := watch_remove(wr, wid)
		return fmt.aprintf(`{{"removed":%s,"watch_id":%q}}`, ok ? "true" : "false", wid, allocator = allocator), false

	case "clear":
		cnt := watch_clear(wr)
		return fmt.aprintf(`{{"cleared":%d}}`, cnt, allocator = allocator), false
	}

	return fmt.aprintf("unknown cua_watch action: %s (expected create|wait|poll|list|remove|clear)", action, allocator = allocator), true
}
