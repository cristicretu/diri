package cua

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"

// ═════════════════════════════════════════════════════════════════════════════
// CROSS-DEVICE PHONE <-> MAC CONTINUITY ENGINE
//
// Zero AirDrop, zero copy-paste, zero LLM tokens for data transfer:
//   1. Logical Cross-Device Surface Aliases (`"phone"` / `"iphone"`,
//      `"mac:<AppName>"`, `"web:<domain_or_title>"`) with explicit ID passthrough.
//   2. Native Odin Structured Extractors (`otp`/`2fa`, `url`, `email`,
//      `phone_number`, `invoice`/`kv`, `rows`, `text`).
//   3. 1-call `"op": "handoff"` / `"op": "continuity"` bridging Phone -> Mac,
//      Phone -> @pipe:<name> -> Mac (TSV/CSV/Markdown/JSON), and @pipe: -> Phone.
// ═════════════════════════════════════════════════════════════════════════════

Continuity_Extract_Result :: struct {
	kind:    string,
	primary: string,
	matches: []string,
	kv:      Pipe_Row,
	rows:    []Pipe_Row,
}

Continuity_Handoff_Outcome :: struct {
	receipt_json:    string,
	resolved_from:   string,
	resolved_to:     string,
	extracted_value: string, // single extracted value (empty on bulk transfers)
	pipe_summary:    string,
	delivered:       bool,
	row_count:       int,
}

// ── 1. Logical Cross-Device Surface Alias Resolution ─────────────────────────

continuity_is_logical_alias :: proc(spec: string) -> bool {
	s := strings.to_lower(strings.trim_space(spec), context.temp_allocator)
	if len(s) == 0 do return false
	if s == "phone" || s == "iphone" do return true
	if strings.has_prefix(s, "phone:") || strings.has_prefix(s, "iphone:") do return true
	if strings.has_prefix(s, "mac:") || strings.has_prefix(s, "web:") do return true
	return false
}

@(private = "file")
continuity_has_explicit_prefix :: proc(spec: string) -> bool {
	pref := surface_id_prefix(spec)
	switch pref {
	case "mirror", "win", "tab", "sim", "mock", "r":
		return true
	}
	return false
}

@(private = "file")
continuity_bundle_tail :: proc(app_or_url: string) -> string {
	s := strings.trim_space(app_or_url)
	if dot := strings.last_index_byte(s, '.'); dot >= 0 && dot + 1 < len(s) {
		return s[dot + 1:]
	}
	return s
}

@(private = "file")
continuity_is_mock_phone :: proc(info: Surface_Info) -> bool {
	id_l := strings.to_lower(info.id, context.temp_allocator)
	t_l := strings.to_lower(info.title, context.temp_allocator)
	a_l := strings.to_lower(info.app_or_url, context.temp_allocator)
	return strings.contains(id_l, "iphone") ||
		strings.contains(id_l, "phone") ||
		strings.contains(id_l, "mirror") ||
		strings.contains(id_l, "sim") ||
		strings.contains(t_l, "iphone") ||
		strings.contains(a_l, "iphone") ||
		strings.contains(a_l, "mirror") ||
		strings.contains(a_l, "com.apple.dt.devices") ||
		strings.contains(t_l, "device hub")
}

@(private = "file")
continuity_is_mock_web :: proc(info: Surface_Info) -> bool {
	id_l := strings.to_lower(info.id, context.temp_allocator)
	a_l := strings.to_lower(info.app_or_url, context.temp_allocator)
	return strings.has_prefix(a_l, "http://") ||
		strings.has_prefix(a_l, "https://") ||
		strings.contains(id_l, "web") ||
		strings.contains(id_l, "tab")
}

@(private = "file")
continuity_match_ext_web_tab :: proc(query_low: string, allocator := context.temp_allocator) -> (sid: string, found: bool) {
	if !ext_connect() do return "", false
	sb := strings.builder_make(0, 512, context.temp_allocator)
	strings.write_byte(&sb, '[')
	cnt := ext_list_surfaces_json(&sb, "", true)
	strings.write_byte(&sb, ']')
	if cnt <= 0 do return "", false

	val, perr := json.parse(transmute([]u8)strings.to_string(sb), allocator = context.temp_allocator)
	if perr != .None do return "", false
	arr, ok_a := val.(json.Array)
	if !ok_a do return "", false

	best_id := ""
	best_score := -1
	for item in arr {
		obj, ok_o := item.(json.Object)
		if !ok_o do continue
		id := jstr(obj, "id")
		if len(id) == 0 do continue
		url_l := strings.to_lower(jstr(obj, "app_or_url"), context.temp_allocator)
		title_l := strings.to_lower(jstr(obj, "title"), context.temp_allocator)
		score := -1
		if strings.contains(url_l, query_low) {
			score = 100
		} else if strings.contains(title_l, query_low) {
			score = 70
		}
		if score > best_score {
			best_score = score
			best_id = id
		}
	}
	if len(best_id) > 0 {
		return strings.clone(best_id, allocator), true
	}
	return "", false
}

// Resolves a logical cross-device alias or explicit surface ID:
//   - `"phone"` / `"iphone"` (or `"phone:<filter>"`) -> active `mirror:` physical iPhone
//     (preferring `"iPhone"` in title), falling back to active `sim:` iOS Simulator,
//     or mock phone surfaces in test mode.
//   - `"mac:<AppName>"` -> matching open desktop `win:` (or matching mock desktop surface).
//   - `"web:<domain_or_title>"` -> matching open `tab:` (CDP, browser extension, or mock web).
//   - Explicit IDs (`mirror:...`, `win:...`, `tab:...`, `sim:...`, `mock:...`, `r:...`)
//     pass straight through unchanged.
continuity_resolve_surface :: proc(
	reg: ^Surface_Registry,
	sm: ^Session_Manager,
	spec: string,
	allocator := context.temp_allocator,
) -> (surface_id: string, ok: bool, err: string) {
	trimmed := strings.trim_space(spec)
	if len(trimmed) == 0 {
		return "", false, strings.clone("empty surface specifier", allocator)
	}
	if continuity_has_explicit_prefix(trimmed) || !continuity_is_logical_alias(trimmed) {
		return strings.clone(trimmed, allocator), true, ""
	}
	if reg == nil {
		return "", false, strings.clone("surface registry is not initialized", allocator)
	}

	low := strings.to_lower(trimmed, context.temp_allocator)

	// 1. `"phone"` / `"iphone"` / `"phone:<filter>"` / `"iphone:<filter>"`
	if low == "phone" || low == "iphone" || strings.has_prefix(low, "phone:") || strings.has_prefix(low, "iphone:") {
		filter_q := ""
		if colon := strings.index_byte(low, ':'); colon >= 0 {
			filter_q = strings.trim_space(low[colon + 1:])
		}
		// Check physical mirror + mocks first (avoids CDP tab enumeration & simctl when mirror is active).
		all := registry_list_surfaces(reg, sm, "", context.temp_allocator, only_prefix = "mirror")
		if !reg.mock_only {
			has_mirror := false
			for info in all {
				if info.kind == .Iphone_Mirror || surface_id_prefix(info.id) == "mirror" {
					has_mirror = true
					break
				}
			}
			if !has_mirror {
				sims := registry_list_surfaces(reg, sm, "", context.temp_allocator, only_prefix = "sim")
				for sinfo in sims do append(&all, sinfo)
			}
		}

		best_id := ""
		best_score := -1
		for info in all {
			id_l := strings.to_lower(info.id, context.temp_allocator)
			t_l := strings.to_lower(info.title, context.temp_allocator)
			a_l := strings.to_lower(info.app_or_url, context.temp_allocator)

			if len(filter_q) > 0 {
				if !strings.contains(t_l, filter_q) && !strings.contains(a_l, filter_q) && !strings.contains(id_l, filter_q) {
					continue
				}
			}

			score := -1
			pref := surface_id_prefix(info.id)
			if info.kind == .Iphone_Mirror || pref == "mirror" {
				score = 300
				if strings.contains(t_l, "iphone") do score += 40
				if !info.is_off_space do score += 10
			} else if info.kind == .Ios_Simulator || pref == "sim" {
				score = 200
				if strings.contains(t_l, "iphone") do score += 20
			} else if info.kind == .Mock_Surface && continuity_is_mock_phone(info) {
				is_sim_mock := strings.contains(id_l, "sim") || strings.contains(t_l, "simulator")
				score = is_sim_mock ? 120 : 180
				if strings.contains(t_l, "iphone") || strings.contains(id_l, "iphone") do score += 25
			}
			if score > best_score {
				best_score = score
				best_id = info.id
			}
		}
		if len(best_id) > 0 {
			return strings.clone(best_id, allocator), true, ""
		}
		if len(filter_q) > 0 {
			return "", false, fmt.aprintf("no active phone surface matching %q (open iPhone Mirroring, Device Hub, or boot an iOS Simulator)", filter_q, allocator = allocator)
		}
		return "", false, strings.clone("no active phone surface found (open iPhone Mirroring, Device Hub, or boot an iOS Simulator)", allocator)
	}

	// 2. `"mac:<AppName>"`
	if strings.has_prefix(low, "mac:") {
		q := strings.trim_space(trimmed[4:])
		if len(q) == 0 {
			return "", false, strings.clone("mac: surface alias requires an app name (e.g. mac:Numbers)", allocator)
		}
		q_low := strings.to_lower(q, context.temp_allocator)
		all := registry_list_surfaces(reg, sm, "", context.temp_allocator, only_prefix = "win")

		best_id := ""
		best_score := -1
		for info in all {
			pref := surface_id_prefix(info.id)
			if info.kind == .Iphone_Mirror || info.kind == .Ios_Simulator || info.kind == .Browser_Tab {
				continue
			}
			if pref == "mirror" || pref == "sim" || pref == "tab" {
				continue
			}
			is_real_win := info.kind == .Desktop_Window || pref == "win"
			if !is_real_win && info.kind != .Mock_Surface {
				continue
			}
			if info.kind == .Mock_Surface && (continuity_is_mock_phone(info) || continuity_is_mock_web(info)) {
				continue
			}

			a_l := strings.to_lower(info.app_or_url, context.temp_allocator)
			tail_l := strings.to_lower(continuity_bundle_tail(info.app_or_url), context.temp_allocator)
			t_l := strings.to_lower(info.title, context.temp_allocator)
			id_l := strings.to_lower(info.id, context.temp_allocator)

			score := -1
			if a_l == q_low || tail_l == q_low {
				score = 200
			} else if strings.contains(a_l, q_low) {
				score = 160
			} else if t_l == q_low {
				score = 140
			} else if strings.contains(t_l, q_low) {
				score = 110
			} else if info.kind == .Mock_Surface && strings.contains(id_l, q_low) {
				score = 90
			}
			if score < 0 do continue
			if is_real_win do score += 50
			if !info.is_off_space do score += 10
			if score > best_score {
				best_score = score
				best_id = info.id
			}
		}
		if len(best_id) > 0 {
			return strings.clone(best_id, allocator), true, ""
		}
		return "", false, fmt.aprintf("no open Mac window matched %q (open %s first)", trimmed, q, allocator = allocator)
	}

	// 3. `"web:<domain_or_title>"`
	if strings.has_prefix(low, "web:") {
		q := strings.trim_space(trimmed[4:])
		if len(q) == 0 {
			return "", false, strings.clone("web: surface alias requires a domain or title (e.g. web:linear.app)", allocator)
		}
		q_low := strings.to_lower(q, context.temp_allocator)
		all := registry_list_surfaces(reg, sm, "", context.temp_allocator, only_prefix = "tab")

		best_id := ""
		best_score := -1
		for info in all {
			pref := surface_id_prefix(info.id)
			is_tab := info.kind == .Browser_Tab || pref == "tab"
			if !is_tab && info.kind != .Mock_Surface {
				continue
			}
			if info.kind == .Mock_Surface && continuity_is_mock_phone(info) {
				continue
			}

			u_l := strings.to_lower(info.app_or_url, context.temp_allocator)
			t_l := strings.to_lower(info.title, context.temp_allocator)
			id_l := strings.to_lower(info.id, context.temp_allocator)

			score := -1
			if strings.contains(u_l, q_low) {
				score = 200
			} else if strings.contains(t_l, q_low) {
				score = 150
			} else if info.kind == .Mock_Surface && strings.contains(id_l, q_low) {
				score = 100
			}
			if score < 0 do continue
			if is_tab {
				score += 60
			} else if continuity_is_mock_web(info) {
				score += 30
			}
			if score > best_score {
				best_score = score
				best_id = info.id
			}
		}

		// Also inspect tracked agent-browser tabs and live browser extension tabs when not in mock_only mode.
		if !reg.mock_only {
			for &tb in g_ab.tabs {
				if len(tb.surface_id) == 0 do continue
				u_l := strings.to_lower(tb.last_url, context.temp_allocator)
				p_l := strings.to_lower(tb.profile_info, context.temp_allocator)
				score := -1
				if strings.contains(u_l, q_low) {
					score = 250
				} else if strings.contains(p_l, q_low) {
					score = 180
				}
				if score > best_score {
					best_score = score
					best_id = tb.surface_id
				}
			}
			if best_score < 200 {
				if ext_id, ext_ok := continuity_match_ext_web_tab(q_low, context.temp_allocator); ext_ok {
					best_id = ext_id
					best_score = 240
				}
			}
		}

		if len(best_id) > 0 {
			return strings.clone(best_id, allocator), true, ""
		}
		return "", false, fmt.aprintf("no open browser tab matched %q (open it first with cua_open)", trimmed, allocator = allocator)
	}

	return strings.clone(trimmed, allocator), true, ""
}

// ── 2. Built-In Structured Extractors (Zero-LLM Parsers) ────────────────────

continuity_parse_extract_kind :: proc(raw: string) -> Continuity_Extract_Kind {
	switch strings.to_lower(strings.trim_space(raw), context.temp_allocator) {
	case "", "auto":                                 return .Auto
	case "text", "raw":                              return .Text
	case "otp", "2fa", "code", "verification_code":  return .Otp
	case "url", "link", "links":                     return .Url
	case "email", "emails", "mail":                  return .Email
	case "phone_number", "phone", "tel", "telephone": return .Phone_Number
	case "invoice", "kv", "amount", "currency", "receipt": return .Invoice
	case "rows", "list", "table", "items":           return .Rows
	}
	return .Text
}

continuity_extract_kind_str :: proc(k: Continuity_Extract_Kind) -> string {
	switch k {
	case .Auto:         return "auto"
	case .Text:         return "text"
	case .Otp:          return "otp"
	case .Url:          return "url"
	case .Email:        return "email"
	case .Phone_Number: return "phone_number"
	case .Invoice:      return "invoice"
	case .Rows:         return "rows"
	}
	return "text"
}

continuity_parse_format :: proc(raw: string) -> Continuity_Format {
	switch strings.to_lower(strings.trim_space(raw), context.temp_allocator) {
	case "":               return .Auto
	case "raw":            return .Raw
	case "tsv":            return .Tsv
	case "csv":            return .Csv
	case "markdown", "md": return .Markdown
	case "json":           return .Json
	case "lines", "text":  return .Lines
	}
	return .Auto
}

continuity_format_str :: proc(f: Continuity_Format) -> string {
	switch f {
	case .Auto:     return "auto"
	case .Raw:      return "raw"
	case .Tsv:      return "tsv"
	case .Csv:      return "csv"
	case .Markdown: return "markdown"
	case .Json:     return "json"
	case .Lines:    return "lines"
	}
	return "raw"
}

@(private = "file")
c_is_digit :: proc(b: u8) -> bool {
	return b >= '0' && b <= '9'
}

@(private = "file")
c_is_alpha :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

@(private = "file")
c_is_alnum :: proc(b: u8) -> bool {
	return c_is_alpha(b) || c_is_digit(b)
}

@(private = "file")
c_is_url_char :: proc(b: u8) -> bool {
	if c_is_alnum(b) do return true
	switch b {
	case '-', '_', '.', '~', ':', '/', '?', '#', '[', ']', '@', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '%':
		return true
	}
	return false
}

@(private = "file")
c_trim_url_trailing :: proc(raw: string) -> string {
	s := raw
	for len(s) > 0 {
		last := s[len(s) - 1]
		switch last {
		case '.', ',', ';', ':', '!', '?', '"', '\'', '>', '}':
			s = s[:len(s) - 1]
		case ')':
			if strings.count(s, "(") < strings.count(s, ")") {
				s = s[:len(s) - 1]
			} else {
				return s
			}
		case ']':
			if strings.count(s, "[") < strings.count(s, "]") {
				s = s[:len(s) - 1]
			} else {
				return s
			}
		case:
			return s
		}
	}
	return s
}

@(private = "file")
c_contains_any_word :: proc(low: string, words: []string) -> (matched: bool, first_pos: int) {
	best := -1
	for w in words {
		if idx := strings.index(low, w); idx >= 0 {
			// Guard short words like "cod" / "pin" / "otp" with non-alpha boundaries so "decode" or "spin" doesn't false-match.
			if len(w) <= 4 {
				left_ok := idx == 0 || !c_is_alpha(low[idx - 1])
				right_i := idx + len(w)
				right_ok := right_i >= len(low) || !c_is_alpha(low[right_i])
				if !left_ok || !right_ok do continue
			}
			if best < 0 || idx < best do best = idx
		}
	}
	return best >= 0, best
}

@(private = "file")
c_is_status_bar_line :: proc(line: string) -> bool {
	low := strings.to_lower(strings.trim_space(line), context.temp_allocator)
	if len(low) == 0 do return false
	has_clock := false
	for i := 0; i + 4 <= len(low); i += 1 {
		if c_is_digit(low[i]) && low[i + 1] == ':' && i + 3 < len(low) && c_is_digit(low[i + 2]) && c_is_digit(low[i + 3]) {
			has_clock = true
			break
		}
		if i + 4 < len(low) && c_is_digit(low[i]) && c_is_digit(low[i + 1]) && low[i + 2] == ':' && c_is_digit(low[i + 3]) && c_is_digit(low[i + 4]) {
			has_clock = true
			break
		}
	}
	if has_clock && (strings.contains(low, "5g") || strings.contains(low, "lte") || strings.contains(low, "wi-fi") || strings.contains(low, "wifi") || strings.contains(low, "%") || len(low) <= 24) {
		return true
	}
	return false
}

@(private = "file")
c_extract_otp :: proc(text: string, allocator := context.temp_allocator) -> (res: Continuity_Extract_Result, ok: bool) {
	OTP_KEYWORDS := [?]string{
		"verification", "verify", "otp", "passcode", "security code", "login code",
		"2fa", "one-time", "one time", "código", "codigo", "verificación", "verificacion",
		"verificare", "code", "cod", "pin", "auth", "confirm", "token", "enter",
	}

	Otp_Cand :: struct {
		code:  string,
		score: int,
		order: int,
	}

	lines := strings.split_lines(text, context.temp_allocator)
	line_has_kw := make([]bool, len(lines), context.temp_allocator)
	line_kw_pos := make([]int, len(lines), context.temp_allocator)
	for line, li in lines {
		low := strings.to_lower(line, context.temp_allocator)
		has_kw, pos := c_contains_any_word(low, OTP_KEYWORDS[:])
		line_has_kw[li] = has_kw
		line_kw_pos[li] = pos
	}

	cands := make([dynamic]Otp_Cand, 0, 8, context.temp_allocator)
	order_seq := 0

	for line, li in lines {
		n := len(line)
		if n == 0 do continue
		low := strings.to_lower(line, context.temp_allocator)
		is_status := c_is_status_bar_line(line)
		is_sender := strings.has_prefix(strings.trim_space(low), "from:") || strings.has_prefix(strings.trim_space(low), "from ")

		i := 0
		for i < n {
			if !c_is_digit(line[i]) {
				i += 1
				continue
			}
			start := i
			for i < n && c_is_digit(line[i]) do i += 1
			end := i
			dlen := end - start

			// Check for grouped OTPs like "482 913", "482-913", "1234 5678", "1234-5678".
			grouped_code := ""
			grouped_end := end
			if (dlen == 3 || dlen == 4) && end + 1 < n && (line[end] == ' ' || line[end] == '-') {
				j := end + 1
				if j < n && c_is_digit(line[j]) {
					g2_start := j
					for j < n && c_is_digit(line[j]) do j += 1
					g2_len := j - g2_start
					// Reject YYYY-MM-DD (4-2-2) and phone chains (3-3-4)
					is_chain := j < n && (line[j] == '-' || line[j] == ' ' || line[j] == '/' || line[j] == ':') && (j + 1 < n && c_is_digit(line[j + 1]))
					if g2_len == dlen && !is_chain {
						grouped_code = strings.concatenate({line[start:end], line[g2_start:j]}, context.temp_allocator)
						grouped_end = j
						i = j
					}
				}
			}

			code := len(grouped_code) > 0 ? grouped_code : line[start:end]
			clen := len(code)
			if clen < 4 || clen > 8 do continue

			// Boundary rejections: timestamps (13:34), decimals (1250.00), currency ($1250),
			// percentages (1000%), dates (2026-12-16, 12/16/2026), phone prefixes (+1415).
			left_b := start > 0 ? line[start - 1] : u8(0)
			right_b := grouped_end < n ? line[grouped_end] : u8(0)
			if left_b == ':' || right_b == ':' do continue
			if left_b == '/' || right_b == '/' do continue
			if right_b == '%' do continue
			if left_b == '$' || left_b == '+' || left_b == '(' do continue
			if left_b == '.' && start >= 2 && c_is_digit(line[start - 2]) do continue
			if right_b == '.' && grouped_end + 1 < n && c_is_digit(line[grouped_end + 1]) do continue
			if right_b == ',' && grouped_end + 1 < n && c_is_digit(line[grouped_end + 1]) do continue
			if left_b == ',' && start >= 2 && c_is_digit(line[start - 2]) do continue
			// UTF-8 € (0xE2 0x82 0xAC) or £ (0xC2 0xA3) directly before number
			if start >= 3 && line[start - 3] == 0xE2 && line[start - 2] == 0x82 && line[start - 1] == 0xAC do continue
			if start >= 2 && line[start - 2] == 0xC2 && line[start - 1] == 0xA3 do continue
			// Reject date YYYY-MM
			if clen == 4 && right_b == '-' && grouped_end + 2 < n && c_is_digit(line[grouped_end + 1]) && c_is_digit(line[grouped_end + 2]) do continue
			// Reject alphanumeric token glued to digits unless it's a known prefix like "G-591024" or "#482913"
			has_good_prefix := false
			if left_b == '-' && start >= 2 && (line[start - 2] == 'G' || line[start - 2] == 'g') && (start == 2 || !c_is_alnum(line[start - 3])) {
				has_good_prefix = true
			} else if left_b == '#' {
				has_good_prefix = true
			} else if c_is_alpha(left_b) || c_is_alpha(right_b) {
				continue
			}

			score := 0
			switch clen {
			case 6: score += 45
			case 8: score += 28
			case 5: score += 22
			case 4: score += 18
			case 7: score += 15
			}
			if len(grouped_code) > 0 do score += 18
			if has_good_prefix do score += 25

			if line_has_kw[li] {
				score += 100
				dist := start - line_kw_pos[li]
				if dist >= 0 && dist <= 32 do score += 20
			} else if li > 0 && line_has_kw[li - 1] {
				score += 75
			} else if li + 1 < len(lines) && line_has_kw[li + 1] {
				score += 50
			}

			// Penalize calendar years (1990..2039) when not on a keyword line.
			if clen == 4 && !line_has_kw[li] {
				if yr, yrok := strconv.parse_int(code); yrok && yr >= 1990 && yr <= 2039 {
					score -= 65
				}
			}
			if is_status do score -= 80
			if is_sender && !line_has_kw[li] do score -= 45
			if strings.contains(low, "battery") || strings.contains(low, "charging") do score -= 90

			if score <= 0 do continue
			append(&cands, Otp_Cand{code = code, score = score, order = order_seq})
			order_seq += 1
		}
	}

	if len(cands) == 0 do return {}, false

	slice.sort_by(cands[:], proc(a, b: Otp_Cand) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.order < b.order
	})

	seen := make(map[string]bool, len(cands), context.temp_allocator)
	matches := make([dynamic]string, 0, len(cands), allocator)
	for c in cands {
		if seen[c.code] do continue
		seen[c.code] = true
		append(&matches, strings.clone(c.code, allocator))
	}
	if len(matches) == 0 do return {}, false

	kv := make(Pipe_Row, 2, allocator)
	kv[strings.clone("otp", allocator)] = strings.clone(matches[0], allocator)
	kv[strings.clone("code", allocator)] = strings.clone(matches[0], allocator)

	return Continuity_Extract_Result{
		kind    = "otp",
		primary = strings.clone(matches[0], allocator),
		matches = matches[:],
		kv      = kv,
	}, true
}

@(private = "file")
c_is_known_tld :: proc(tld_low: string) -> bool {
	switch tld_low {
	case "com", "io", "co", "app", "dev", "ai", "ee", "me", "org", "net", "sh", "gg", "tv",
	     "xyz", "ly", "to", "ro", "es", "uk", "de", "fr", "ca", "us", "sa", "ae", "it", "nl",
	     "page", "link", "bio", "store", "shop", "site", "tech", "studio", "agency", "cloud",
	     "edu", "gov", "info", "biz", "so", "fm", "vc", "cc", "is", "be", "ch", "se", "no":
		return true
	}
	return false
}

@(private = "file")
c_extract_url :: proc(text: string, allocator := context.temp_allocator) -> (res: Continuity_Extract_Result, ok: bool) {
	Url_Cand :: struct {
		val:   string,
		score: int,
		order: int,
	}
	cands := make([dynamic]Url_Cand, 0, 8, context.temp_allocator)
	seq := 0
	n := len(text)

	// Pass 1: Explicit http:// and https:// URLs
	i := 0
	for i < n {
		if (i + 8 <= n && strings.equal_fold(text[i:i + 8], "https://")) ||
		   (i + 7 <= n && strings.equal_fold(text[i:i + 7], "http://")) {
			start := i
			for i < n && c_is_url_char(text[i]) do i += 1
			cleaned := c_trim_url_trailing(text[start:i])
			if len(cleaned) > 10 {
				append(&cands, Url_Cand{val = cleaned, score = 100, order = seq})
				seq += 1
			}
			continue
		}
		i += 1
	}

	// Pass 2: Bare domain links (linktr.ee/..., instagram.com/..., www.example.com/...)
	i = 0
	for i < n {
		if !c_is_alnum(text[i]) {
			i += 1
			continue
		}
		// Skip if preceded by URL scheme, @ (email domain), /, ., or alnum
		if i > 0 {
			pb := text[i - 1]
			if pb == '@' || pb == '/' || pb == '.' || c_is_alnum(pb) || pb == '_' || pb == '-' {
				i += 1
				continue
			}
		}
		start := i
		for i < n && c_is_url_char(text[i]) do i += 1
		tok := c_trim_url_trailing(text[start:i])
		if strings.contains(tok, "://") || strings.contains(tok, "@") {
			// Full URL already handled in Pass 1 (or email like foo@bar.com)
			// Note: allow paths containing @ like tiktok.com/@handle!
			at_pos := strings.index_byte(tok, '@')
			slash_pos := strings.index_byte(tok, '/')
			if strings.contains(tok, "://") || (at_pos >= 0 && (slash_pos < 0 || at_pos < slash_pos)) {
				continue
			}
		}
		host := tok
		if slash := strings.index_byte(tok, '/'); slash >= 0 {
			host = tok[:slash]
		}
		dot := strings.last_index_byte(host, '.')
		if dot <= 0 || dot + 1 >= len(host) do continue
		tld := strings.to_lower(host[dot + 1:], context.temp_allocator)
		if !c_is_known_tld(tld) do continue
		// Verify host labels look valid
		valid_host := true
		for bi := 0; bi < len(host); bi += 1 {
			hb := host[bi]
			if !(c_is_alnum(hb) || hb == '-' || hb == '.') {
				valid_host = false
				break
			}
		}
		if !valid_host do continue
		score := strings.index_byte(tok, '/') >= 0 ? 85 : 75
		append(&cands, Url_Cand{val = tok, score = score, order = seq})
		seq += 1
	}

	// Pass 3: Social @handles (when not part of an email address)
	i = 0
	for i < n {
		if text[i] != '@' {
			i += 1
			continue
		}
		// Must not be preceded by email local-part char or slash (already in URL like tiktok.com/@user)
		if i > 0 {
			pb := text[i - 1]
			if c_is_alnum(pb) || pb == '.' || pb == '_' || pb == '-' || pb == '+' || pb == '/' {
				i += 1
				continue
			}
		}
		start := i
		i += 1
		for i < n && (c_is_alnum(text[i]) || text[i] == '_' || text[i] == '.') do i += 1
		h := strings.trim_right(text[start:i], ".")
		if len(h) >= 3 {
			// Skip internal `@pipe:...` and `@1` snapshot refs
			if strings.has_prefix(h, "@pipe:") do continue
			all_digits := true
			for bi := 1; bi < len(h); bi += 1 {
				if !c_is_digit(h[bi]) { all_digits = false; break }
			}
			if all_digits do continue
			// Skip `@e12` browser refs
			if len(h) >= 3 && (h[1] == 'e' || h[1] == 'E') {
				rest_digits := true
				for bi := 2; bi < len(h); bi += 1 {
					if !c_is_digit(h[bi]) { rest_digits = false; break }
				}
				if rest_digits do continue
			}
			append(&cands, Url_Cand{val = h, score = 50, order = seq})
			seq += 1
		}
	}

	if len(cands) == 0 do return {}, false
	slice.sort_by(cands[:], proc(a, b: Url_Cand) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.order < b.order
	})

	seen := make(map[string]bool, len(cands), context.temp_allocator)
	matches := make([dynamic]string, 0, len(cands), allocator)
	for c in cands {
		key := strings.to_lower(c.val, context.temp_allocator)
		if seen[key] do continue
		seen[key] = true
		append(&matches, strings.clone(c.val, allocator))
	}
	if len(matches) == 0 do return {}, false

	kv := make(Pipe_Row, 2, allocator)
	kv[strings.clone("url", allocator)] = strings.clone(matches[0], allocator)
	return Continuity_Extract_Result{
		kind    = "url",
		primary = strings.clone(matches[0], allocator),
		matches = matches[:],
		kv      = kv,
	}, true
}

@(private = "file")
c_is_email_local :: proc(b: u8) -> bool {
	return c_is_alnum(b) || b == '.' || b == '_' || b == '%' || b == '+' || b == '-'
}

@(private = "file")
c_extract_email :: proc(text: string, allocator := context.temp_allocator) -> (res: Continuity_Extract_Result, ok: bool) {
	seen := make(map[string]bool, 8, context.temp_allocator)
	matches := make([dynamic]string, 0, 8, allocator)
	n := len(text)
	for i := 0; i < n; i += 1 {
		if text[i] != '@' do continue
		l := i
		for l > 0 && c_is_email_local(text[l - 1]) do l -= 1
		r := i + 1
		for r < n && (c_is_alnum(text[r]) || text[r] == '.' || text[r] == '-') do r += 1
		local := strings.trim(text[l:i], ".")
		dom := strings.trim(text[i + 1:r], ".-")
		if len(local) == 0 || len(dom) < 4 do continue
		dot := strings.last_index_byte(dom, '.')
		if dot <= 0 || dot + 2 >= len(dom) do continue
		tld := dom[dot + 1:]
		if len(tld) < 2 || len(tld) > 12 do continue
		tld_alpha := true
		for bi := 0; bi < len(tld); bi += 1 {
			if !c_is_alpha(tld[bi]) { tld_alpha = false; break }
		}
		if !tld_alpha do continue
		email := fmt.tprintf("%s@%s", local, dom)
		low := strings.to_lower(email, context.temp_allocator)
		if seen[low] do continue
		seen[low] = true
		append(&matches, strings.clone(email, allocator))
	}
	if len(matches) == 0 do return {}, false

	kv := make(Pipe_Row, 2, allocator)
	kv[strings.clone("email", allocator)] = strings.clone(matches[0], allocator)
	return Continuity_Extract_Result{
		kind    = "email",
		primary = strings.clone(matches[0], allocator),
		matches = matches[:],
		kv      = kv,
	}, true
}

@(private = "file")
c_extract_phone_number :: proc(text: string, allocator := context.temp_allocator) -> (res: Continuity_Extract_Result, ok: bool) {
	Phone_Cand :: struct {
		val:   string,
		norm:  string,
		score: int,
		order: int,
	}
	cands := make([dynamic]Phone_Cand, 0, 8, context.temp_allocator)
	seq := 0
	n := len(text)

	i := 0
	for i < n {
		b := text[i]
		is_start := b == '+' || b == '(' || c_is_digit(b)
		if !is_start {
			i += 1
			continue
		}
		if i > 0 && (c_is_alnum(text[i - 1]) || text[i - 1] == '$' || text[i - 1] == ':') {
			i += 1
			continue
		}
		start := i
		j := i
		if text[j] == '+' do j += 1
		digits := 0
		seps := 0
		has_paren := false
		for j < n {
			ch := text[j]
			if c_is_digit(ch) {
				digits += 1
				j += 1
			} else if ch == ' ' || ch == '-' || ch == '.' || ch == '(' || ch == ')' {
				if ch == '(' || ch == ')' do has_paren = true
				// Don't swallow trailing separators without following digit/paren
				if j + 1 < n && (c_is_digit(text[j + 1]) || text[j + 1] == '(' || (ch == ')' && text[j + 1] == ' ')) {
					seps += 1
					j += 1
				} else if ch == ')' && has_paren {
					j += 1
				} else {
					break
				}
			} else {
				break
			}
		}

		raw := strings.trim_space(strings.trim_right(text[start:j], "-. "))
		i = max(j, start + 1)

		if digits < 7 || digits > 15 do continue
		has_plus := len(raw) > 0 && raw[0] == '+'
		// Reject ISO dates like 2026-12-16 (8 digits, 2 dashes, starts with 19/20, no +/parens)
		if !has_plus && !has_paren && digits == 8 && strings.count(raw, "-") == 2 {
			if strings.has_prefix(raw, "19") || strings.has_prefix(raw, "20") do continue
		}
		// Require international `+`, parentheses, or at least one phone separator (avoid raw 8-digit order IDs / OTPs)
		if !has_plus && !has_paren && seps == 0 && digits < 10 do continue
		if strings.contains(raw, ":") do continue

		// Build canonical digit-only key (keeping leading +) for dedupe
		nb := strings.builder_make(0, len(raw), context.temp_allocator)
		if has_plus do strings.write_byte(&nb, '+')
		for bi := 0; bi < len(raw); bi += 1 {
			if c_is_digit(raw[bi]) do strings.write_byte(&nb, raw[bi])
		}
		score := has_plus ? 100 : (has_paren ? 80 : 60)
		append(&cands, Phone_Cand{val = raw, norm = strings.to_string(nb), score = score, order = seq})
		seq += 1
	}

	if len(cands) == 0 do return {}, false
	slice.sort_by(cands[:], proc(a, b: Phone_Cand) -> bool {
		if a.score != b.score do return a.score > b.score
		return a.order < b.order
	})

	seen := make(map[string]bool, len(cands), context.temp_allocator)
	matches := make([dynamic]string, 0, len(cands), allocator)
	for c in cands {
		if seen[c.norm] do continue
		seen[c.norm] = true
		append(&matches, strings.clone(c.val, allocator))
	}
	if len(matches) == 0 do return {}, false

	kv := make(Pipe_Row, 2, allocator)
	kv[strings.clone("phone_number", allocator)] = strings.clone(matches[0], allocator)
	return Continuity_Extract_Result{
		kind    = "phone_number",
		primary = strings.clone(matches[0], allocator),
		matches = matches[:],
		kv      = kv,
	}, true
}

@(private = "file")
c_is_currency_code :: proc(tok: string) -> bool {
	switch strings.to_upper(tok, context.temp_allocator) {
	case "USD", "EUR", "GBP", "SAR", "AED", "RON", "CHF", "CAD", "AUD", "JPY", "INR", "LEI", "PLN", "SEK", "NOK", "DKK", "SGD", "HKD", "NZD", "MXN", "BRL", "QAR", "KWD":
		return true
	}
	return false
}

@(private = "file")
c_scan_number_with_mag :: proc(s: string, pos: int) -> (end: int, ok: bool) {
	i := pos
	n := len(s)
	if i >= n || !c_is_digit(s[i]) do return pos, false
	for i < n && (c_is_digit(s[i]) || s[i] == ',' || s[i] == '.') {
		// Stop before trailing punctuation not followed by a digit
		if (s[i] == ',' || s[i] == '.') && (i + 1 >= n || !c_is_digit(s[i + 1])) {
			break
		}
		i += 1
	}
	// Optional magnitude suffix: K, M, B, T
	if i < n {
		m := s[i]
		if m == 'K' || m == 'k' || m == 'M' || m == 'm' || m == 'B' || m == 'b' {
			if i + 1 >= n || !c_is_alpha(s[i + 1]) {
				i += 1
			}
		}
	}
	return i, i > pos
}

@(private = "file")
c_extract_currency_in_line :: proc(line: string, allocator := context.temp_allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 4, allocator)
	n := len(line)
	i := 0
	for i < n {
		// 1. Prefix currency symbols: $, €, £, ¥, ₹
		sym_len := 0
		if line[i] == '$' {
			sym_len = 1
		} else if i + 3 <= n && line[i] == 0xE2 && line[i + 1] == 0x82 && line[i + 2] == 0xAC { // €
			sym_len = 3
		} else if i + 2 <= n && line[i] == 0xC2 && (line[i + 1] == 0xA3 || line[i + 1] == 0xA5) { // £ or ¥
			sym_len = 2
		} else if i + 3 <= n && line[i] == 0xE2 && line[i + 1] == 0x82 && line[i + 2] == 0xB9 { // ₹
			sym_len = 3
		}
		if sym_len > 0 {
			j := i + sym_len
			for j < n && line[j] == ' ' do j += 1
			if end, nok := c_scan_number_with_mag(line, j); nok {
				append(&out, strings.clone(strings.trim_space(line[i:end]), allocator))
				i = end
				continue
			}
		}

		// 2. Prefix 3-letter currency code: "USD 1,250.00", "SAR 4.8M"
		if i + 4 <= n && c_is_alpha(line[i]) && (i == 0 || !c_is_alpha(line[i - 1])) {
			k := i
			for k < n && c_is_alpha(line[k]) do k += 1
			if k - i == 3 && c_is_currency_code(line[i:k]) && k < n && line[k] == ' ' {
				j := k
				for j < n && line[j] == ' ' do j += 1
				if end, nok := c_scan_number_with_mag(line, j); nok {
					append(&out, strings.clone(strings.trim_space(line[i:end]), allocator))
					i = end
					continue
				}
			}
		}

		// 3. Number followed by suffix currency code or symbol: "4.8M SAR", "1,250.00 USD", "420 €"
		if c_is_digit(line[i]) && (i == 0 || !c_is_alnum(line[i - 1])) {
			if end, nok := c_scan_number_with_mag(line, i); nok {
				j := end
				for j < n && line[j] == ' ' do j += 1
				if j < n && c_is_alpha(line[j]) {
					k := j
					for k < n && c_is_alpha(line[k]) do k += 1
					if k - j == 3 && c_is_currency_code(line[j:k]) {
						append(&out, strings.clone(strings.trim_space(line[i:k]), allocator))
						i = k
						continue
					}
				} else if j + 3 <= n && line[j] == 0xE2 && line[j + 1] == 0x82 && line[j + 2] == 0xAC {
					append(&out, strings.clone(strings.trim_space(line[i:j + 3]), allocator))
					i = j + 3
					continue
				} else if j < n && line[j] == '$' {
					append(&out, strings.clone(strings.trim_space(line[i:j + 1]), allocator))
					i = j + 1
					continue
				}
			}
		}

		i += 1
	}
	return out
}

@(private = "file")
c_normalize_kv_key :: proc(raw: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(raw)
	sb := strings.builder_make(0, len(s), allocator)
	prev_us := true
	for bi := 0; bi < len(s); bi += 1 {
		b := s[bi]
		if b >= 'A' && b <= 'Z' {
			strings.write_byte(&sb, b + ('a' - 'A'))
			prev_us = false
		} else if (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') {
			strings.write_byte(&sb, b)
			prev_us = false
		} else if !prev_us && strings.builder_len(sb) > 0 {
			strings.write_byte(&sb, '_')
			prev_us = true
		}
	}
	res := strings.trim_right(strings.to_string(sb), "_")
	if len(res) != strings.builder_len(sb) {
		out := strings.clone(res, allocator)
		strings.builder_destroy(&sb)
		return out
	}
	return res
}

@(private = "file")
c_extract_invoice_kv :: proc(text: string, allocator := context.temp_allocator) -> (res: Continuity_Extract_Result, ok: bool) {
	lines := strings.split_lines(text, context.temp_allocator)
	seen_amt := make(map[string]bool, 8, context.temp_allocator)
	amounts := make([dynamic]string, 0, 8, allocator)
	kv := make(Pipe_Row, 8, allocator)

	kv_set :: proc(kv: ^Pipe_Row, raw_k, raw_v: string, allocator: mem.Allocator) {
		k := c_normalize_kv_key(raw_k, context.temp_allocator)
		v := strings.trim_space(raw_v)
		if len(k) == 0 || len(k) > 40 || len(v) == 0 do return
		if _, exists := kv^[k]; !exists {
			kv^[strings.clone(k, allocator)] = strings.clone(v, allocator)
		}
	}

	for line, li in lines {
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 do continue
		if strings.has_prefix(trimmed, "[") && strings.contains(trimmed, "]") && li == 0 do continue

		line_amts := c_extract_currency_in_line(trimmed, context.temp_allocator)
		for a in line_amts {
			if !seen_amt[a] {
				seen_amt[a] = true
				append(&amounts, strings.clone(a, allocator))
			}
		}

		// Pattern A: "Invoice #INV-2026-042" or "Receipt #8841"
		if hash_idx := strings.index_byte(trimmed, '#'); hash_idx > 0 && hash_idx + 1 < len(trimmed) {
			prefix_l := strings.to_lower(strings.trim_space(trimmed[:hash_idx]), context.temp_allocator)
			if strings.contains(prefix_l, "invoice") || strings.contains(prefix_l, "receipt") || strings.contains(prefix_l, "order") {
				tok_end := hash_idx + 1
				for tok_end < len(trimmed) && (c_is_alnum(trimmed[tok_end]) || trimmed[tok_end] == '-' || trimmed[tok_end] == '_') {
					tok_end += 1
				}
				if tok_end > hash_idx + 1 {
					kv_set(&kv, "invoice_number", trimmed[hash_idx + 1:tok_end], allocator)
				}
			}
		}

		// Pattern B: "Key: Value" (skipping URLs like "https://..." and times like "13:34")
		if colon := strings.index_byte(trimmed, ':'); colon > 0 && colon + 1 < len(trimmed) {
			is_url_colon := colon + 2 < len(trimmed) && trimmed[colon + 1] == '/' && trimmed[colon + 2] == '/'
			is_time_colon := c_is_digit(trimmed[colon - 1]) && c_is_digit(trimmed[colon + 1])
			if !is_url_colon && !is_time_colon {
				lhs := strings.trim_space(trimmed[:colon])
				rhs := strings.trim_space(trimmed[colon + 1:])
				if len(lhs) > 0 && len(lhs) <= 36 && len(rhs) > 0 && !strings.contains(lhs, "|") {
					kv_set(&kv, lhs, rhs, allocator)
				}
			}
		} else if len(line_amts) == 1 {
			// Pattern C: "Total $1,250.00" or "Amount Due  €420" (label + amount on same line without colon)
			amt_pos := strings.index(trimmed, line_amts[0])
			if amt_pos > 0 {
				lhs := strings.trim_space(trimmed[:amt_pos])
				if len(lhs) > 0 && len(lhs) <= 32 {
					kv_set(&kv, lhs, line_amts[0], allocator)
				}
			} else if amt_pos == 0 && li > 0 {
				// Pattern D: label on previous line, currency amount on this line
				prev := strings.trim_space(lines[li - 1])
				if len(prev) > 0 && len(prev) <= 32 && !strings.contains(prev, ":") && len(c_extract_currency_in_line(prev, context.temp_allocator)) == 0 {
					kv_set(&kv, prev, line_amts[0], allocator)
				}
			}
		}
	}

	if len(amounts) == 0 && len(kv) == 0 {
		delete(amounts)
		delete(kv)
		return {}, false
	}

	// Pick best primary currency amount (prefer total / amount_due / grand_total / balance / amount).
	primary := ""
	PREFERRED_KEYS := [?]string{"total", "grand_total", "amount_due", "total_due", "balance_due", "amount", "subtotal", "valuation"}
	for pk in PREFERRED_KEYS {
		if v, exists := kv[pk]; exists && len(v) > 0 {
			primary = v
			break
		}
	}
	if len(primary) == 0 && len(amounts) > 0 {
		primary = amounts[0]
	}
	if len(primary) == 0 {
		for _, v in kv {
			primary = v
			break
		}
	}
	if len(primary) > 0 {
		if _, has_amt := kv["amount"]; !has_amt && len(amounts) > 0 {
			kv[strings.clone("amount", allocator)] = strings.clone(primary, allocator)
		}
	}

	matches := amounts[:]
	if len(matches) == 0 {
		m := make([dynamic]string, 0, len(kv), allocator)
		keys := make([dynamic]string, 0, len(kv), context.temp_allocator)
		for k in kv do append(&keys, k)
		slice.sort(keys[:])
		for k in keys {
			append(&m, fmt.aprintf("%s: %s", k, kv[k], allocator = allocator))
		}
		matches = m[:]
	}

	rows := make([]Pipe_Row, 1, allocator)
	rows[0] = pipe_row_clone(kv, allocator)

	return Continuity_Extract_Result{
		kind    = "invoice",
		primary = strings.clone(primary, allocator),
		matches = matches,
		kv      = kv,
		rows    = rows,
	}, true
}

// Builds structured Pipe_Rows from harvested / OCR lines, extracting `text` plus
// structured columns (`handle`, `email`, `url`, `amount`, and `col_N` when pipe/tab delimited).
continuity_extract_rows_from_lines :: proc(lines: []string, allocator := context.temp_allocator) -> (rows: []Pipe_Row, texts: []string) {
	seen := make(map[string]bool, len(lines), context.temp_allocator)
	out_rows := make([dynamic]Pipe_Row, 0, len(lines), allocator)
	out_texts := make([dynamic]string, 0, len(lines), allocator)

	for raw in lines {
		t := strings.trim_space(raw)
		if len(t) == 0 do continue
		// Skip snapshot header lines like `[mock:iphone] ...`
		if strings.has_prefix(t, "[") && strings.contains(t, "] ") {
			continue
		}
		low := strings.to_lower(t, context.temp_allocator)
		if seen[low] do continue
		seen[low] = true

		r := make(Pipe_Row, 6, allocator)
		r[strings.clone("text", allocator)] = strings.clone(t, allocator)

		// Extract pipe-delimited or tab-delimited cells if present
		delim := ""
		if strings.contains(t, "\t") {
			delim = "\t"
		} else if strings.contains(t, " | ") {
			delim = " | "
		}
		if len(delim) > 0 {
			parts := strings.split(t, delim, context.temp_allocator)
			col_i := 1
			for p in parts {
				pt := strings.trim_space(p)
				if len(pt) == 0 do continue
				ck := fmt.aprintf("col_%d", col_i, allocator = allocator)
				r[ck] = strings.clone(pt, allocator)
				col_i += 1
			}
		}

		// Auto-enrich common lead/creator/invoice fields when present in the row
		if eres, eok := c_extract_email(t, context.temp_allocator); eok {
			r[strings.clone("email", allocator)] = strings.clone(eres.primary, allocator)
		}
		if ures, uok := c_extract_url(t, context.temp_allocator); uok {
			if strings.has_prefix(ures.primary, "@") {
				r[strings.clone("handle", allocator)] = strings.clone(ures.primary, allocator)
			} else {
				r[strings.clone("url", allocator)] = strings.clone(ures.primary, allocator)
				for m in ures.matches {
					if strings.has_prefix(m, "@") {
						r[strings.clone("handle", allocator)] = strings.clone(m, allocator)
						break
					}
				}
			}
		}
		if amts := c_extract_currency_in_line(t, context.temp_allocator); len(amts) > 0 {
			r[strings.clone("amount", allocator)] = strings.clone(amts[0], allocator)
		}

		append(&out_rows, r)
		append(&out_texts, strings.clone(t, allocator))
	}
	return out_rows[:], out_texts[:]
}

continuity_extract :: proc(
	kind_raw: string,
	text: string,
	allocator := context.temp_allocator,
) -> (res: Continuity_Extract_Result, ok: bool) {
	k := continuity_parse_extract_kind(kind_raw)
	switch k {
	case .Otp:
		return c_extract_otp(text, allocator)
	case .Url:
		return c_extract_url(text, allocator)
	case .Email:
		return c_extract_email(text, allocator)
	case .Phone_Number:
		return c_extract_phone_number(text, allocator)
	case .Invoice:
		return c_extract_invoice_kv(text, allocator)
	case .Rows:
		raw_lines := strings.split_lines(text, context.temp_allocator)
		rows, texts := continuity_extract_rows_from_lines(raw_lines, allocator)
		if len(rows) == 0 do return {}, false
		return Continuity_Extract_Result{
			kind    = "rows",
			primary = strings.clone(texts[0], allocator),
			matches = texts,
			rows    = rows,
		}, true
	case .Auto, .Text:
		trimmed := strings.trim_space(text)
		if len(trimmed) == 0 do return {}, false
		m := make([]string, 1, allocator)
		m[0] = strings.clone(trimmed, allocator)
		return Continuity_Extract_Result{
			kind    = "text",
			primary = strings.clone(trimmed, allocator),
			matches = m,
		}, true
	}
	return {}, false
}

// Extracts structured values directly from a Ui_Snapshot, filtering window chrome
// and iPhone status bar noise before running the native extractor.
continuity_extract_from_snapshot :: proc(
	kind_raw: string,
	snap: ^Ui_Snapshot,
	allocator := context.temp_allocator,
) -> (res: Continuity_Extract_Result, ok: bool) {
	if snap == nil || len(snap.nodes) == 0 do return {}, false
	k := continuity_parse_extract_kind(kind_raw)
	is_mirror := snap.kind == .Iphone_Mirror || surface_id_prefix(snap.surface_id) == "mirror"

	if k == .Rows {
		lines := mirror_harvest_extract_rows(snap.nodes, is_mirror, context.temp_allocator)
		rows, texts := continuity_extract_rows_from_lines(lines, allocator)
		if len(rows) == 0 do return {}, false
		return Continuity_Extract_Result{
			kind    = "rows",
			primary = strings.clone(texts[0], allocator),
			matches = texts,
			rows    = rows,
		}, true
	}

	sb := strings.builder_make(0, 512, context.temp_allocator)
	for n in snap.nodes {
		if .Window_Chrome in n.flags do continue
		lbl := strings.trim_space(n.label)
		val := strings.trim_space(n.value)
		if is_mirror && n.bounds.y < 0.06 && len(lbl) <= 10 && len(val) == 0 {
			continue
		}
		if len(lbl) > 0 && len(val) > 0 && lbl != val {
			fmt.sbprintf(&sb, "%s: %s\n", lbl, val)
		} else if len(lbl) > 0 {
			strings.write_string(&sb, lbl)
			strings.write_byte(&sb, '\n')
		} else if len(val) > 0 {
			strings.write_string(&sb, val)
			strings.write_byte(&sb, '\n')
		}
	}
	return continuity_extract(kind_raw, strings.to_string(sb), allocator)
}

// ── 3. Zero-Token Bulk Row Formatting (TSV / CSV / Markdown / JSON / Lines) ─

@(private = "file")
continuity_ordered_columns :: proc(rows: []Pipe_Row, explicit_cols: []string, allocator := context.temp_allocator) -> []string {
	if len(explicit_cols) > 0 {
		out := make([]string, len(explicit_cols), allocator)
		for c, i in explicit_cols do out[i] = strings.clone(c, allocator)
		return out
	}
	seen := make(map[string]bool, 16, context.temp_allocator)
	for r in rows {
		for k in r do seen[k] = true
	}
	out := make([dynamic]string, 0, len(seen), allocator)
	PREFERRED := [?]string{"handle", "name", "email", "url", "phone_number", "invoice_number", "vendor", "amount", "total", "text"}
	for p in PREFERRED {
		if seen[p] {
			append(&out, strings.clone(p, allocator))
			delete_key(&seen, p)
		}
	}
	rest := make([dynamic]string, 0, len(seen), context.temp_allocator)
	for k in seen do append(&rest, k)
	slice.sort(rest[:])
	for k in rest do append(&out, strings.clone(k, allocator))
	return out[:]
}

@(private = "file")
c_sanitize_cell :: proc(s: string, escape_pipe := false, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(0, len(s), allocator)
	for bi := 0; bi < len(s); bi += 1 {
		b := s[bi]
		switch b {
		case '\t', '\r', '\n':
			strings.write_byte(&sb, ' ')
		case '|':
			if escape_pipe {
				strings.write_string(&sb, `\|`)
			} else {
				strings.write_byte(&sb, '|')
			}
		case:
			strings.write_byte(&sb, b)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
c_write_csv_cell :: proc(sb: ^strings.Builder, s: string) {
	needs_quote := false
	for bi := 0; bi < len(s); bi += 1 {
		b := s[bi]
		if b == ',' || b == '"' || b == '\n' || b == '\r' {
			needs_quote = true
			break
		}
	}
	if !needs_quote {
		strings.write_string(sb, s)
		return
	}
	strings.write_byte(sb, '"')
	for bi := 0; bi < len(s); bi += 1 {
		if s[bi] == '"' {
			strings.write_string(sb, `""`)
		} else {
			strings.write_byte(sb, s[bi])
		}
	}
	strings.write_byte(sb, '"')
}

continuity_format_rows :: proc(
	rows: []Pipe_Row,
	format_raw: string,
	explicit_cols: []string = nil,
	allocator := context.temp_allocator,
) -> string {
	if len(rows) == 0 do return strings.clone("", allocator)
	fmt_k := continuity_parse_format(format_raw)
	cols := continuity_ordered_columns(rows, explicit_cols, context.temp_allocator)
	sb := strings.builder_make(0, len(rows) * 64, allocator)

	switch fmt_k {
	case .Tsv:
		for c, ci in cols {
			if ci > 0 do strings.write_byte(&sb, '\t')
			strings.write_string(&sb, c_sanitize_cell(c, false, context.temp_allocator))
		}
		for r in rows {
			strings.write_byte(&sb, '\n')
			for c, ci in cols {
				if ci > 0 do strings.write_byte(&sb, '\t')
				strings.write_string(&sb, c_sanitize_cell(r[c] or_else "", false, context.temp_allocator))
			}
		}

	case .Csv:
		for c, ci in cols {
			if ci > 0 do strings.write_byte(&sb, ',')
			c_write_csv_cell(&sb, c)
		}
		for r in rows {
			strings.write_byte(&sb, '\n')
			for c, ci in cols {
				if ci > 0 do strings.write_byte(&sb, ',')
				c_write_csv_cell(&sb, r[c] or_else "")
			}
		}

	case .Markdown:
		strings.write_string(&sb, "| ")
		for c, ci in cols {
			if ci > 0 do strings.write_string(&sb, " | ")
			strings.write_string(&sb, c_sanitize_cell(c, true, context.temp_allocator))
		}
		strings.write_string(&sb, " |\n| ")
		for _, ci in cols {
			if ci > 0 do strings.write_string(&sb, " | ")
			strings.write_string(&sb, "---")
		}
		strings.write_string(&sb, " |")
		for r in rows {
			strings.write_string(&sb, "\n| ")
			for c, ci in cols {
				if ci > 0 do strings.write_string(&sb, " | ")
				strings.write_string(&sb, c_sanitize_cell(r[c] or_else "", true, context.temp_allocator))
			}
			strings.write_string(&sb, " |")
		}

	case .Json:
		strings.write_byte(&sb, '[')
		for r, ri in rows {
			if ri > 0 do strings.write_byte(&sb, ',')
			strings.write_byte(&sb, '{')
			w := 0
			for c in cols {
				v, has := r[c]
				if !has do continue
				if w > 0 do strings.write_byte(&sb, ',')
				write_json_string(&sb, c)
				strings.write_byte(&sb, ':')
				write_json_string(&sb, v)
				w += 1
			}
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, ']')

	case .Auto, .Raw, .Lines:
		for r, ri in rows {
			if ri > 0 do strings.write_byte(&sb, '\n')
			if txt, has_t := r["text"]; has_t && len(txt) > 0 {
				strings.write_string(&sb, txt)
			} else {
				for c, ci in cols {
					if ci > 0 do strings.write_string(&sb, " | ")
					strings.write_string(&sb, r[c] or_else "")
				}
			}
		}
	}
	return strings.to_string(sb)
}

// ── 4. 1-Call `"op": "handoff"` / `"op": "continuity"` Executor ──────────────

// Parses destination spatial anchors (`to_below`, `to_same_row_as`, `to_right_of`, etc.,
// falling back to bare spatial fields when `to_*` is not set).
continuity_parse_to_spatial :: proc(obj: json.Object, allocator := context.temp_allocator) -> Spatial_Anchor {
	return Spatial_Anchor{
		same_row_as = strings.clone(strings.trim_space(jstr(obj, "to_same_row_as", jstr(obj, "to_same_row", jstr(obj, "same_row_as")))), allocator),
		right_of    = strings.clone(strings.trim_space(jstr(obj, "to_right_of", jstr(obj, "right_of"))), allocator),
		left_of     = strings.clone(strings.trim_space(jstr(obj, "to_left_of", jstr(obj, "left_of"))), allocator),
		below       = strings.clone(strings.trim_space(jstr(obj, "to_below", jstr(obj, "below"))), allocator),
		above       = strings.clone(strings.trim_space(jstr(obj, "to_above", jstr(obj, "above"))), allocator),
		inside      = strings.clone(strings.trim_space(jstr(obj, "to_inside", jstr(obj, "inside"))), allocator),
		near        = strings.clone(strings.trim_space(jstr(obj, "to_near", jstr(obj, "near"))), allocator),
		near_radius = max(f32(0), jf32(obj, "near_radius", 0)),
		icon        = strings.clone(strings.trim_space(jstr(obj, "to_icon", jstr(obj, "icon"))), allocator),
	}
}

@(private = "file")
continuity_pick_default_fill_ref :: proc(snap: ^Ui_Snapshot) -> u16 {
	if snap == nil do return 0
	// 1. Focused editable control / text field / cell
	for n in snap.nodes {
		if .Focused in n.flags && (.Editable in n.flags || n.role == .Text_Field || n.role == .Cell || n.role == .Table) {
			return n.ref
		}
	}
	// 2. First Text_Field
	for n in snap.nodes {
		if n.role == .Text_Field {
			return n.ref
		}
	}
	// 3. First Editable node
	for n in snap.nodes {
		if .Editable in n.flags {
			return n.ref
		}
	}
	// 4. First Cell or Table
	for n in snap.nodes {
		if n.role == .Cell || n.role == .Table {
			return n.ref
		}
	}
	return 0
}

@(private = "file")
continuity_deliver_to_surface :: proc(
	ctx: ^Mcp_Context,
	aobj: json.Object,
	to_sid: string,
	agent: string,
	payload: string,
	is_bulk: bool,
) -> (ok: bool, err: string) {
	to_ref, to_sref := jref_key(aobj, "to_ref")
	if to_ref == 0 && len(to_sref) == 0 && len(jstr(aobj, "from_ref")) == 0 {
		to_ref, to_sref = jref(aobj)
	}
	to_role := strings.trim_space(jstr(aobj, "to_role", jstr(aobj, "role")))
	to_name := strings.trim_space(jstr(aobj, "to_name", jstr(aobj, "name")))
	to_nth := max(0, jint(aobj, "to_nth", jint(aobj, "nth", 0)))
	to_spatial := continuity_parse_to_spatial(aobj, context.temp_allocator)
	submit := jbool(aobj, "submit", false)
	paste := jbool(aobj, "paste", false)
	fill_mode := parse_fill_mode(jstr(aobj, "mode"), false)
	open_url := jbool(aobj, "open_url", jbool(aobj, "navigate", false))

	has_explicit_target := to_ref > 0 || len(to_sref) > 0 || len(to_role) > 0 || len(to_name) > 0 || spatial_anchor_active(to_spatial)

	// Browser extension surface
	if ext_is_surface(to_sid) {
		step := make(json.Object, 12, context.temp_allocator)
		if open_url {
			step["op"] = json.String("goto")
			step["url"] = json.String(payload)
		} else {
			step["op"] = json.String("fill")
			step["text"] = json.String(payload)
			if submit do step["submit"] = json.Boolean(true)
			if len(to_sref) > 0 do step["ref"] = json.String(to_sref)
			else if to_ref > 0 do step["ref"] = json.Integer(to_ref)
			if len(to_role) > 0 do step["role"] = json.String(to_role)
			if len(to_name) > 0 do step["name"] = json.String(to_name)
			if to_nth > 0 do step["nth"] = json.Integer(to_nth)
			if len(to_spatial.same_row_as) > 0 do step["same_row_as"] = json.String(to_spatial.same_row_as)
			if len(to_spatial.right_of) > 0 do step["right_of"] = json.String(to_spatial.right_of)
			if len(to_spatial.left_of) > 0 do step["left_of"] = json.String(to_spatial.left_of)
			if len(to_spatial.below) > 0 do step["below"] = json.String(to_spatial.below)
			if len(to_spatial.above) > 0 do step["above"] = json.String(to_spatial.above)
			if len(to_spatial.inside) > 0 do step["inside"] = json.String(to_spatial.inside)
			if len(to_spatial.near) > 0 do step["near"] = json.String(to_spatial.near)
		}
		arr := make([dynamic]json.Value, 0, 1, context.temp_allocator)
		append(&arr, step)
		raw, merr := json.marshal(arr, allocator = context.temp_allocator)
		if merr != nil do return false, "could not marshal handoff browser action"
		_, eerr := ext_act(to_sid, string(raw), "", 0, context.temp_allocator)
		if len(eerr) > 0 do return false, eerr
		return true, ""
	}

	// Headless browser tab
	if surface_id_prefix(to_sid) == "tab" {
		sess, lerr := session_acquire(ctx.sm, to_sid, agent)
		if len(lerr) > 0 do return false, lerr
		act: Action
		if open_url {
			act = Act_Goto{url = payload}
		} else {
			act = Act_Fill{
				ref     = to_ref,
				sref    = to_sref,
				text    = payload,
				submit  = submit,
				paste   = paste,
				mode    = fill_mode,
				role    = to_role,
				name    = to_name,
				spatial = to_spatial,
				nth     = to_nth,
			}
		}
		one := [1]Action{act}
		_, aerr := ab_act(to_sid, one[:], "", 0, context.temp_allocator, ctx.sm, sess)
		if len(aerr) > 0 do return false, aerr
		return true, ""
	}

	// Desktop / Mirror / Simulator / Mock surface
	if _, oerr := registry_observe(ctx.reg, ctx.sm, to_sid, agent, .Tree, MAX_NODES, context.temp_allocator); len(oerr) > 0 {
		return false, oerr
	}

	if open_url {
		one := [1]Action{Act_Goto{url = payload}}
		rep := session_act_batch(ctx.reg, ctx.sm, to_sid, agent, one[:], false, context.temp_allocator, skip_final_observe = true)
		if len(rep.error_msg) > 0 do return false, rep.error_msg
		return true, ""
	}

	if !has_explicit_target {
		if sess := session_find_by_surface(ctx.sm, to_sid); sess != nil {
			to_ref = continuity_pick_default_fill_ref(session_curr_snapshot(sess))
		}
		if to_ref == 0 && is_bulk {
			// Real spreadsheet/document window without AXTextField: paste directly into the background window.
			paste = true
		}
	}

	one := [1]Action{Act_Fill{
		ref     = to_ref,
		sref    = to_sref,
		text    = payload,
		submit  = submit,
		paste   = paste,
		mode    = fill_mode,
		role    = to_role,
		name    = to_name,
		spatial = to_spatial,
		nth     = to_nth,
	}}
	rep := session_act_batch(ctx.reg, ctx.sm, to_sid, agent, one[:], false, context.temp_allocator, skip_final_observe = true)
	if len(rep.error_msg) > 0 do return false, rep.error_msg
	return true, ""
}

// Executes a single-call cross-device handoff (`{"op":"handoff", ...}` or `{"op":"continuity", ...}`).
continuity_exec_handoff :: proc(
	ctx: ^Mcp_Context,
	aobj: json.Object,
	cur_surface: string,
	agent: string,
	allocator := context.temp_allocator,
) -> (outcome: Continuity_Handoff_Outcome, err_msg: string) {
	if ctx == nil || ctx.reg == nil || ctx.sm == nil {
		return {}, strings.clone("continuity requires an initialized CUA context", allocator)
	}

	raw_from := strings.trim_space(jstr(aobj, "from_surface", jstr(aobj, "from")))
	from_pipe := strings.trim_space(jstr(aobj, "from_pipe"))
	raw_to := strings.trim_space(jstr(aobj, "to_surface", jstr(aobj, "to")))
	into_pipe := strings.trim_space(jstr(aobj, "into", jstr(aobj, "into_pipe")))
	dedupe_by := strings.trim_space(jstr(aobj, "dedupe_by"))
	merge_key := strings.trim_space(jstr(aobj, "merge_key"))
	key_value := jstr(aobj, "key_value")
	as_key := strings.trim_space(jstr(aobj, "as"))
	extract_raw := strings.trim_space(jstr(aobj, "extract"))
	format_raw := strings.trim_space(jstr(aobj, "format"))
	tpl := jstr(aobj, "template")
	field_sel := strings.trim_space(jstr(aobj, "field"))
	harvest_pages := jint(aobj, "harvest_pages", jint(aobj, "max_pages", 0))
	direction := jstr(aobj, "direction", "down")
	stop_text := jstr(aobj, "stop_text")

	if len(raw_from) == 0 && len(from_pipe) == 0 {
		raw_from = cur_surface
	}
	if len(raw_from) == 0 && len(from_pipe) == 0 {
		return {}, strings.clone("handoff requires from_surface or from_pipe", allocator)
	}

	is_bulk := false
	ext_kind_used := extract_raw
	ext_res: Continuity_Extract_Result
	pipe_rows: []Pipe_Row
	from_sid := ""

	// ── Step A: Read / Extract from source (`from_pipe` OR `from_surface`) ───
	if len(from_pipe) > 0 {
		is_bulk = true
		ext_kind_used = "pipe"
		qrows, _, qerr := pipe_query(
			from_pipe,
			jstr(aobj, "filter_field"),
			jstr(aobj, "filter_contains"),
			jstr(aobj, "filter_not_contains"),
			jstr(aobj, "sort_by"),
			jbool(aobj, "desc", false),
			max(0, jint(aobj, "offset", 0)),
			max(0, jint(aobj, "limit", 0)),
			context.temp_allocator,
		)
		if len(qerr) > 0 {
			return {}, strings.clone(qerr, allocator)
		}
		// Optional `pipe_map` transform before delivery
		if mv, has_m := aobj["pipe_map"]; has_m {
			if mo, ok_m := mv.(json.Object); ok_m && len(qrows) > 0 {
				fmap := make(map[string]string, len(mo), context.temp_allocator)
				for k, v in mo {
					if s, ok_s := v.(json.String); ok_s do fmap[k] = s
				}
				if len(fmap) > 0 {
					mapped := make([]Pipe_Row, len(qrows), context.temp_allocator)
					for r, ri in qrows do mapped[ri] = pipe_transform_map(r, fmap, context.temp_allocator)
					qrows = mapped
				}
			}
		}
		pipe_rows = qrows
		from_sid = from_pipe
	} else {
		rsid, rok, rerr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_from, context.temp_allocator)
		if !rok {
			return {}, strings.clone(rerr, allocator)
		}
		from_sid = rsid

		if harvest_pages > 0 {
			is_bulk = true
			if len(ext_kind_used) == 0 do ext_kind_used = "rows"

			harvested_lines: []string
			if ext_is_surface(from_sid) || surface_id_prefix(from_sid) == "tab" {
				obs_args := make(json.Object, 4, context.temp_allocator)
				obs_args["surface"] = json.String(from_sid)
				obs_args["mode"] = json.String("snapshot")
				obs_args["max_chars"] = json.Integer(16000)
				otxt, oerr := mcp_dispatch_tool(ctx, "cua_observe", obs_args, context.temp_allocator)
				if oerr do return {}, strings.clone(otxt, allocator)
				harvested_lines = strings.split_lines(otxt, context.temp_allocator)
			} else {
				one := [1]Action{Act_Harvest_List{
					max_pages = harvest_pages,
					direction = direction,
					stop_text = stop_text,
				}}
				rep := session_act_batch(ctx.reg, ctx.sm, from_sid, agent, one[:], false, context.temp_allocator, skip_final_observe = true)
				if len(rep.error_msg) > 0 {
					return {}, strings.clone(rep.error_msg, allocator)
				}
				harvested_lines = rep.harvested
			}

			rows, texts := continuity_extract_rows_from_lines(harvested_lines, context.temp_allocator)
			pipe_rows = rows
			ext_res = Continuity_Extract_Result{
				kind    = "rows",
				primary = len(texts) > 0 ? texts[0] : "",
				matches = texts,
				rows    = rows,
			}
		} else {
			eff_extract := len(ext_kind_used) > 0 ? ext_kind_used : "text"
			ext_kind_used = continuity_extract_kind_str(continuity_parse_extract_kind(eff_extract))
			is_bulk = (continuity_parse_extract_kind(eff_extract) == .Rows)

			from_ref := strings.trim_space(jstr(aobj, "from_ref"))
			from_find := strings.trim_space(jstr(aobj, "from_find"))

			eok := false
			if ext_is_surface(from_sid) || surface_id_prefix(from_sid) == "tab" || len(from_ref) > 0 {
				obs_args := make(json.Object, 6, context.temp_allocator)
				obs_args["surface"] = json.String(from_sid)
				obs_args["agent_id"] = json.String(agent)
				if len(from_ref) > 0 do obs_args["ref"] = json.String(from_ref)
				if len(from_find) > 0 do obs_args["find"] = json.String(from_find)
				obs_args["mode"] = json.String("snapshot")
				obs_args["max_chars"] = json.Integer(16000)
				otxt, oerr := mcp_dispatch_tool(ctx, "cua_observe", obs_args, context.temp_allocator)
				if oerr do return {}, strings.clone(otxt, allocator)
				ext_res, eok = continuity_extract(eff_extract, otxt, context.temp_allocator)
			} else {
				_, oerr := registry_observe(ctx.reg, ctx.sm, from_sid, agent, .Tree, MAX_NODES, context.temp_allocator, from_find, false)
				if len(oerr) > 0 do return {}, strings.clone(oerr, allocator)
				sess := session_find_by_surface(ctx.sm, from_sid)
				snap := session_curr_snapshot(sess)
				ext_res, eok = continuity_extract_from_snapshot(eff_extract, snap, context.temp_allocator)
			}

			if !eok {
				return {}, fmt.aprintf("handoff extract %q found no match on %s", ext_kind_used, from_sid, allocator = allocator)
			}
			pipe_rows = ext_res.rows
		}
	}

	// ── Step B: Optional `@pipe:<name>` write (zero LLM token ingestion) ─────
	pipe_sum := ""
	if len(into_pipe) > 0 {
		rows_to_write := pipe_rows
		if len(rows_to_write) == 0 && (len(ext_res.primary) > 0 || len(ext_res.kv) > 0) {
			r := make(Pipe_Row, len(ext_res.kv) + 4, context.temp_allocator)
			for k, v in ext_res.kv do r[k] = v
			col := len(as_key) > 0 ? as_key : (len(ext_res.kind) > 0 ? ext_res.kind : "value")
			if len(ext_res.primary) > 0 do r[col] = ext_res.primary
			if len(from_sid) > 0 do r["source_surface"] = from_sid
			if len(merge_key) > 0 && len(key_value) > 0 do r[merge_key] = key_value
			single := make([]Pipe_Row, 1, context.temp_allocator)
			single[0] = r
			rows_to_write = single
		}
		perr := ""
		if len(merge_key) > 0 {
			_, _, _, perr = pipe_upsert_batch(into_pipe, rows_to_write, merge_key)
		} else {
			_, _, perr = pipe_append(into_pipe, rows_to_write, dedupe_by)
		}
		if len(perr) > 0 {
			return {}, fmt.aprintf("handoff pipe write failed: %s", perr, allocator = allocator)
		}
		pipe_sum, _ = pipe_summary(into_pipe, 3, context.temp_allocator)
	}

	// ── Step C: Format payload for destination surface ───────────────────────
	deliver_payload := ""
	if len(format_raw) > 0 {
		rows_for_fmt := pipe_rows
		if len(rows_for_fmt) == 0 && (len(ext_res.kv) > 0 || len(ext_res.primary) > 0) {
			r := make(Pipe_Row, len(ext_res.kv) + 2, context.temp_allocator)
			for k, v in ext_res.kv do r[k] = v
			if len(r) == 0 do r["value"] = ext_res.primary
			single := make([]Pipe_Row, 1, context.temp_allocator)
			single[0] = r
			rows_for_fmt = single
		}
		deliver_payload = continuity_format_rows(rows_for_fmt, format_raw, nil, context.temp_allocator)
	} else if len(tpl) > 0 {
		if len(pipe_rows) > 0 {
			tb := strings.builder_make(0, len(pipe_rows) * 32, context.temp_allocator)
			for r, ri in pipe_rows {
				if ri > 0 do strings.write_byte(&tb, '\n')
				strings.write_string(&tb, pipe_format_template(tpl, r, context.temp_allocator))
			}
			deliver_payload = strings.to_string(tb)
		} else {
			deliver_payload = pipe_format_template(tpl, ext_res.kv, context.temp_allocator)
		}
	} else if len(field_sel) > 0 {
		if len(pipe_rows) > 0 {
			fb := strings.builder_make(0, len(pipe_rows) * 24, context.temp_allocator)
			for r, ri in pipe_rows {
				if ri > 0 do strings.write_byte(&fb, '\n')
				strings.write_string(&fb, r[field_sel] or_else "")
			}
			deliver_payload = strings.to_string(fb)
		} else {
			deliver_payload = ext_res.kv[field_sel] or_else ext_res.primary
		}
	} else if is_bulk {
		deliver_payload = continuity_format_rows(pipe_rows, "lines", nil, context.temp_allocator)
	} else {
		deliver_payload = ext_res.primary
	}

	// ── Step D: Deliver to destination surface (when `to_surface` is set) ────
	to_sid := ""
	delivered := false
	if len(raw_to) > 0 {
		tsid, tok, terr := continuity_resolve_surface(ctx.reg, ctx.sm, raw_to, context.temp_allocator)
		if !tok {
			return {}, strings.clone(terr, allocator)
		}
		to_sid = tsid
		if ctx != nil && ctx.reg != nil {
			if to_info, ok_ti := registry_resolve_surface(ctx.reg, ctx.sm, to_sid, context.temp_allocator); ok_ti {
				if blocked, breason := self_guard_check_surface(to_info, allocator); blocked {
					return {}, breason
				}
			}
		}
		if len(deliver_payload) == 0 {
			return {}, fmt.aprintf("handoff produced empty payload for %s", to_sid, allocator = allocator)
		}
		dok, derr := continuity_deliver_to_surface(ctx, aobj, to_sid, agent, deliver_payload, is_bulk)
		if !dok {
			return {}, strings.clone(derr, allocator)
		}
		delivered = true
	}

	// ── Step E: Build compact zero-token receipt JSON ────────────────────────
	sb := strings.builder_make(0, 256, allocator)
	strings.write_string(&sb, `{"from_surface":`)
	write_json_string(&sb, from_sid)
	if len(to_sid) > 0 {
		strings.write_string(&sb, `,"to_surface":`)
		write_json_string(&sb, to_sid)
	}
	if len(ext_kind_used) > 0 {
		strings.write_string(&sb, `,"extract":`)
		write_json_string(&sb, ext_kind_used)
	}
	if len(format_raw) > 0 {
		strings.write_string(&sb, `,"format":`)
		write_json_string(&sb, continuity_format_str(continuity_parse_format(format_raw)))
	}
	if !is_bulk && len(ext_res.primary) > 0 {
		preview := len(ext_res.primary) > 120 ? fmt.tprintf("%s...", ext_res.primary[:120]) : ext_res.primary
		strings.write_string(&sb, `,"extracted":`)
		write_json_string(&sb, preview)
	}
	if len(ext_res.kv) > 0 && continuity_parse_extract_kind(ext_kind_used) == .Invoice {
		strings.write_string(&sb, `,"kv":{`)
		keys := make([dynamic]string, 0, len(ext_res.kv), context.temp_allocator)
		for k in ext_res.kv do append(&keys, k)
		slice.sort(keys[:])
		for k, ki in keys {
			if ki > 0 do strings.write_byte(&sb, ',')
			write_json_string(&sb, k)
			strings.write_byte(&sb, ':')
			write_json_string(&sb, ext_res.kv[k])
		}
		strings.write_byte(&sb, '}')
	}
	if is_bulk {
		fmt.sbprintf(&sb, `,"rows":%d`, len(pipe_rows))
	}
	fmt.sbprintf(&sb, `,"bytes":%d,"delivered":%s`, len(deliver_payload), delivered ? "true" : "false")
	if len(pipe_sum) > 0 {
		strings.write_string(&sb, `,"pipe":`)
		strings.write_string(&sb, pipe_sum)
	}
	strings.write_byte(&sb, '}')

	outcome = Continuity_Handoff_Outcome{
		receipt_json    = strings.to_string(sb),
		resolved_from   = strings.clone(from_sid, allocator),
		resolved_to     = strings.clone(to_sid, allocator),
		extracted_value = !is_bulk ? strings.clone(ext_res.primary, allocator) : "",
		pipe_summary    = len(pipe_sum) > 0 ? strings.clone(pipe_sum, allocator) : "",
		delivered       = delivered,
		row_count       = len(pipe_rows),
	}
	return outcome, ""
}
