package diri

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:testing"

// ═════════════════════════════════════════════════════════════════════════════
// MACOS SPARKLE 2 + APPCAST V2 AUTO-UPDATER (Pure Odin Core)
//
// - SemVer + Sparkle build-number comparison (`semver_compare`,
//   `appcast_version_compare`) supporting major.minor.patch, prerelease tags,
//   and monotonic build numbers (`sparkle:version`).
// - Zero-allocation Sparkle 2 RSS Appcast XML parser (`appcast_parse_latest`)
//   extracting both child-element (`<sparkle:shortVersionString>`) and
//   enclosure-attribute (`sparkle:shortVersionString="..."`) metadata while
//   skipping nested `<sparkle:deltas>` enclosures.
// - Fixed-buffer `Updater_State` machine (`Idle`, `Checking`, `Up_To_Date`,
//   `Update_Available`, `Error`, `Sparkle_Native`) so raw dev binaries get a
//   real Appcast status check without `Sparkle.framework`, and release
//   `Diri.app` bundles seamlessly delegate to native `SPUStandardUpdaterController`.
// ═════════════════════════════════════════════════════════════════════════════

// Odin's own feed (releases tagged odin-v*), never Diri 1.0's. Same value as build.sh's SUFeedURL.
DEFAULT_APPCAST_URL :: "" when UPDATE_NOTE_DEV else "https://github.com/cristicretu/diri/releases/download/odin-latest/odin-appcast.xml"
DEFAULT_APP_VERSION :: "2.0.0"
DEFAULT_APP_BUILD   :: "200"

Updater_Status :: enum {
	Idle,
	Checking,
	Up_To_Date,
	Update_Available,
	Error,
	Sparkle_Native,
}

Semver :: struct {
	major:          i64,
	minor:          i64,
	patch:          i64,
	build:          i64,
	has_build:      bool,
	prerelease_buf: [64]u8,
	prerelease_len: int,
	valid:          bool,
}

Appcast_Release :: struct {
	short_version_buf:      [64]u8,
	short_version_len:      int,
	version_buf:            [64]u8,
	version_len:            int,
	enclosure_url_buf:      [512]u8,
	enclosure_url_len:      int,
	ed_signature_buf:       [160]u8,
	ed_signature_len:       int,
	length:                 i64,
	min_system_version_buf: [32]u8,
	min_system_version_len: int,
	release_notes_url_buf:  [512]u8,
	release_notes_url_len:  int,
	description_buf:        [1024]u8,
	description_len:        int,
	title_buf:              [160]u8,
	title_len:              int,
	pub_date_buf:           [64]u8,
	pub_date_len:           int,
	valid:                  bool,
}

Updater_State :: struct {
	status:              Updater_Status,
	sparkle_available:   bool,
	current_version_buf: [64]u8,
	current_version_len: int,
	current_build_buf:   [64]u8,
	current_build_len:   int,
	feed_url_buf:        [512]u8,
	feed_url_len:        int,
	latest:              Appcast_Release,
	has_latest:          bool,
	error_buf:           [256]u8,
	error_len:           int,
	last_check_unix:     i64,
	check_in_flight:     bool,
	display_label_buf:   [64]u8, // "dev 1a2b3c4" for non-release builds; empty for releases
	display_label_len:   int,
}

// ── Fixed-Buffer Helpers ─────────────────────────────────────────────────────

@(private = "file")
copy_str_into :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	if n > 0 do copy(dst[:n], src[:n])
	return n
}

appcast_short_version :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.short_version_len <= 0 do return ""
	return string(r.short_version_buf[:r.short_version_len])
}

appcast_version :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.version_len <= 0 do return ""
	return string(r.version_buf[:r.version_len])
}

appcast_enclosure_url :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.enclosure_url_len <= 0 do return ""
	return string(r.enclosure_url_buf[:r.enclosure_url_len])
}

appcast_ed_signature :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.ed_signature_len <= 0 do return ""
	return string(r.ed_signature_buf[:r.ed_signature_len])
}

appcast_min_system_version :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.min_system_version_len <= 0 do return ""
	return string(r.min_system_version_buf[:r.min_system_version_len])
}

appcast_release_notes_url :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.release_notes_url_len <= 0 do return ""
	return string(r.release_notes_url_buf[:r.release_notes_url_len])
}

appcast_description :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.description_len <= 0 do return ""
	return string(r.description_buf[:r.description_len])
}

appcast_title :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.title_len <= 0 do return ""
	return string(r.title_buf[:r.title_len])
}

appcast_pub_date :: proc(r: ^Appcast_Release) -> string {
	if r == nil || r.pub_date_len <= 0 do return ""
	return string(r.pub_date_buf[:r.pub_date_len])
}

updater_current_version :: proc(u: ^Updater_State) -> string {
	if u == nil || u.current_version_len <= 0 do return DEFAULT_APP_VERSION
	return string(u.current_version_buf[:u.current_version_len])
}

// Sets the label shown instead of "v<version>" (dev builds carry the release
// fallback version in Info.plist, which would otherwise read as a real release).
updater_set_display_label :: proc(u: ^Updater_State, label: string) {
	if u == nil do return
	u.display_label_len = copy_str_into(u.display_label_buf[:], strings.trim_space(label))
}

// "v2.1.0" for releases, the build label (e.g. "dev 1a2b3c4") otherwise.
updater_display_version :: proc(u: ^Updater_State, buf: []u8) -> string {
	if u != nil && u.display_label_len > 0 do return string(u.display_label_buf[:u.display_label_len])
	return fmt.bprintf(buf, "v%s", updater_current_version(u))
}

updater_current_build :: proc(u: ^Updater_State) -> string {
	if u == nil || u.current_build_len <= 0 do return DEFAULT_APP_BUILD
	return string(u.current_build_buf[:u.current_build_len])
}

updater_feed_url :: proc(u: ^Updater_State) -> string {
	if u == nil || u.feed_url_len <= 0 do return DEFAULT_APPCAST_URL
	return string(u.feed_url_buf[:u.feed_url_len])
}

updater_error :: proc(u: ^Updater_State) -> string {
	if u == nil || u.error_len <= 0 do return ""
	return string(u.error_buf[:u.error_len])
}

// ── SemVer & Build Number Comparison ─────────────────────────────────────────

@(private = "file")
parse_u64_segment :: proc(s: string) -> (val: i64, ok: bool) {
	if len(s) == 0 do return 0, false
	acc: i64 = 0
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b < '0' || b > '9' do return 0, false
		acc = acc * 10 + i64(b - '0')
	}
	return acc, true
}

semver_parse :: proc(raw: string) -> Semver {
	res: Semver
	s := strings.trim_space(raw)
	if len(s) == 0 do return res
	if s[0] == 'v' || s[0] == 'V' {
		s = s[1:]
	}
	if len(s) == 0 do return res

	// Split optional +build suffix (e.g. "2.0.1+205")
	build_str := ""
	if plus_idx := strings.index_byte(s, '+'); plus_idx >= 0 {
		build_str = strings.trim_space(s[plus_idx + 1:])
		s = s[:plus_idx]
	}

	// Split optional -prerelease suffix (e.g. "2.0.1-beta.2")
	if dash_idx := strings.index_byte(s, '-'); dash_idx >= 0 {
		pre := strings.trim_space(s[dash_idx + 1:])
		res.prerelease_len = copy_str_into(res.prerelease_buf[:], pre)
		s = s[:dash_idx]
	}

	if len(s) == 0 do return res

	// Parse up to 4 dot-separated numeric parts: major[.minor[.patch[.build]]]
	parts: [4]i64
	part_count := 0
	cur := s
	for part_count < 4 {
		dot := strings.index_byte(cur, '.')
		seg := cur if dot < 0 else cur[:dot]
		v, ok := parse_u64_segment(seg)
		if !ok do return Semver{}
		parts[part_count] = v
		part_count += 1
		if dot < 0 do break
		cur = cur[dot + 1:]
	}

	res.major = parts[0]
	if part_count >= 2 do res.minor = parts[1]
	if part_count >= 3 do res.patch = parts[2]
	if part_count >= 4 {
		res.build = parts[3]
		res.has_build = true
	}

	if len(build_str) > 0 {
		// Extract leading numeric run for build comparison (e.g. "205" or "205.abc")
		num_end := 0
		for num_end < len(build_str) && build_str[num_end] >= '0' && build_str[num_end] <= '9' {
			num_end += 1
		}
		if num_end > 0 {
			if bv, ok := parse_u64_segment(build_str[:num_end]); ok {
				res.build = bv
				res.has_build = true
			}
		}
	}

	res.valid = true
	return res
}

@(private = "file")
compare_prerelease :: proc(a, b: string) -> int {
	if a == b do return 0
	if len(a) == 0 do return 1  // release > prerelease
	if len(b) == 0 do return -1 // prerelease < release

	ca := a
	cb := b
	for {
		da := strings.index_byte(ca, '.')
		db := strings.index_byte(cb, '.')
		sa := ca if da < 0 else ca[:da]
		sb := cb if db < 0 else cb[:db]

		na, oa := parse_u64_segment(sa)
		nb, ob := parse_u64_segment(sb)
		if oa && ob {
			if na < nb do return -1
			if na > nb do return 1
		} else if oa != ob {
			// SemVer 2.0: numeric identifiers always have lower precedence than non-numeric
			return oa ? -1 : 1
		} else {
			if sa < sb do return -1
			if sa > sb do return 1
		}

		if da < 0 && db < 0 do return 0
		if da < 0 do return -1
		if db < 0 do return 1
		ca = ca[da + 1:]
		cb = cb[db + 1:]
	}
}

// Compares two version strings (`major.minor.patch`, optional `-prerelease`,
// optional `+build` or 4th numeric component, or standalone integer build).
// Returns -1 if a < b, 0 if a == b, 1 if a > b.
semver_compare :: proc(a, b: string) -> int {
	sa := semver_parse(a)
	sb := semver_parse(b)
	if !sa.valid && !sb.valid {
		ta := strings.trim_space(a)
		tb := strings.trim_space(b)
		if ta < tb do return -1
		if ta > tb do return 1
		return 0
	}
	if !sa.valid do return -1
	if !sb.valid do return 1

	if sa.major != sb.major do return sa.major < sb.major ? -1 : 1
	if sa.minor != sb.minor do return sa.minor < sb.minor ? -1 : 1
	if sa.patch != sb.patch do return sa.patch < sb.patch ? -1 : 1

	pre_a := string(sa.prerelease_buf[:sa.prerelease_len])
	pre_b := string(sb.prerelease_buf[:sb.prerelease_len])
	if pc := compare_prerelease(pre_a, pre_b); pc != 0 {
		return pc
	}

	if sa.has_build || sb.has_build {
		if sa.build != sb.build do return sa.build < sb.build ? -1 : 1
	}
	return 0
}

// Compares a candidate release (short version + Sparkle build number) against
// the current build. Returns >0 if candidate is newer, 0 if equal, <0 if older.
appcast_version_compare :: proc(cur_short, cur_build, cand_short, cand_build: string) -> int {
	if len(strings.trim_space(cand_short)) > 0 && len(strings.trim_space(cur_short)) > 0 {
		cmp := semver_compare(cand_short, cur_short)
		if cmp != 0 do return cmp
	}
	if len(strings.trim_space(cand_build)) > 0 && len(strings.trim_space(cur_build)) > 0 {
		return semver_compare(cand_build, cur_build)
	}
	// Fallback when one side only supplied a single version field
	a := cand_short if len(strings.trim_space(cand_short)) > 0 else cand_build
	b := cur_short if len(strings.trim_space(cur_short)) > 0 else cur_build
	return semver_compare(a, b)
}

// ── Sparkle 2 RSS Appcast XML Parser (Zero Allocations) ──────────────────────

appcast_is_allowed_url :: proc(url: string) -> bool {
	u := strings.trim_space(url)
	if strings.has_prefix(u, "https://") do return len(u) > len("https://")
	if strings.has_prefix(u, "http://127.0.0.1") || strings.has_prefix(u, "http://localhost") {
		return true
	}
	return false
}

@(private = "file")
unescape_xml_into :: proc(dst: []u8, raw: string) -> int {
	s := strings.trim_space(raw)
	if strings.has_prefix(s, "<![CDATA[") && strings.has_suffix(s, "]]>") {
		s = s[len("<![CDATA[") : len(s) - len("]]>")]
		s = strings.trim_space(s)
		return copy_str_into(dst, s)
	}

	out := 0
	i := 0
	for i < len(s) && out < len(dst) {
		if s[i] == '&' {
			rem := s[i:]
			if strings.has_prefix(rem, "&amp;") {
				dst[out] = '&'
				out += 1
				i += 5
				continue
			} else if strings.has_prefix(rem, "&lt;") {
				dst[out] = '<'
				out += 1
				i += 4
				continue
			} else if strings.has_prefix(rem, "&gt;") {
				dst[out] = '>'
				out += 1
				i += 4
				continue
			} else if strings.has_prefix(rem, "&quot;") {
				dst[out] = '"'
				out += 1
				i += 6
				continue
			} else if strings.has_prefix(rem, "&apos;") || strings.has_prefix(rem, "&#39;") {
				dst[out] = '\''
				out += 1
				i += 6 if strings.has_prefix(rem, "&apos;") else 5
				continue
			}
		}
		dst[out] = s[i]
		out += 1
		i += 1
	}
	return out
}

@(private = "file")
is_xml_ws :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

@(private = "file")
is_ident_char :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') ||
		(b >= '0' && b <= '9') || b == ':' || b == '_' || b == '-' || b == '.'
}

// Finds the inner text of `<tag ...>INNER</tag>` inside `xml_slice`, ignoring XML comments.
@(private = "file")
find_xml_element_body :: proc(xml_slice: string, tag_name: string) -> (body: string, ok: bool) {
	pos := 0
	n := len(xml_slice)
	for pos < n {
		rel := strings.index_byte(xml_slice[pos:], '<')
		if rel < 0 do break
		i := pos + rel
		// Skip XML comments
		if strings.has_prefix(xml_slice[i:], "<!--") {
			end_c := strings.index(xml_slice[i + 4:], "-->")
			if end_c < 0 do break
			pos = i + 4 + end_c + 3
			continue
		}
		// Skip CDATA
		if strings.has_prefix(xml_slice[i:], "<![CDATA[") {
			end_cd := strings.index(xml_slice[i + 9:], "]]>")
			if end_cd < 0 do break
			pos = i + 9 + end_cd + 3
			continue
		}

		name_start := i + 1
		if name_start + len(tag_name) <= n && xml_slice[name_start:name_start + len(tag_name)] == tag_name {
			after := name_start + len(tag_name)
			if after < n && (xml_slice[after] == '>' || is_xml_ws(xml_slice[after]) || xml_slice[after] == '/') {
				gt_rel := strings.index_byte(xml_slice[after:], '>')
				if gt_rel < 0 do break
				tag_end := after + gt_rel
				// Self-closing tag has empty body
				if tag_end > i && xml_slice[tag_end - 1] == '/' {
					return "", true
				}
				body_start := tag_end + 1
				// Locate matching `</tag_name>`
				close_pos := body_start
				for close_pos < n {
					c_rel := strings.index(xml_slice[close_pos:], "</")
					if c_rel < 0 do return "", false
					ci := close_pos + c_rel
					cn := ci + 2
					if cn + len(tag_name) <= n && xml_slice[cn:cn + len(tag_name)] == tag_name {
						ca := cn + len(tag_name)
						for ca < n && is_xml_ws(xml_slice[ca]) do ca += 1
						if ca < n && xml_slice[ca] == '>' {
							return xml_slice[body_start:ci], true
						}
					}
					close_pos = ci + 2
				}
				return "", false
			}
		}
		pos = i + 1
	}
	return "", false
}

// Extracts an attribute value from an XML tag's attribute slice (supports "..." and '...').
@(private = "file")
find_xml_attr :: proc(attrs: string, name: string) -> (val: string, ok: bool) {
	i := 0
	n := len(attrs)
	for i < n {
		for i < n && (is_xml_ws(attrs[i]) || attrs[i] == '/') {
			i += 1
		}
		if i >= n do break
		key_start := i
		for i < n && is_ident_char(attrs[i]) {
			i += 1
		}
		key := attrs[key_start:i]
		for i < n && is_xml_ws(attrs[i]) do i += 1
		if i >= n || attrs[i] != '=' {
			for i < n && !is_xml_ws(attrs[i]) do i += 1
			continue
		}
		i += 1 // skip '='
		for i < n && is_xml_ws(attrs[i]) do i += 1
		if i >= n do break

		quote := attrs[i]
		if quote == '"' || quote == '\'' {
			i += 1
			val_start := i
			for i < n && attrs[i] != quote {
				i += 1
			}
			v := attrs[val_start:i]
			if i < n do i += 1
			if key == name {
				return v, true
			}
		} else {
			val_start := i
			for i < n && !is_xml_ws(attrs[i]) && attrs[i] != '>' {
				i += 1
			}
			v := attrs[val_start:i]
			if key == name {
				return v, true
			}
		}
	}
	return "", false
}

// Finds the main `<enclosure ...>` attribute slice inside an `<item>`, skipping
// `<sparkle:deltas>...</sparkle:deltas>` and any delta enclosure carrying `sparkle:deltaFrom`.
@(private = "file")
find_main_enclosure_attrs :: proc(item_xml: string) -> (attrs: string, ok: bool) {
	pos := 0
	n := len(item_xml)
	in_deltas := false
	for pos < n {
		rel := strings.index_byte(item_xml[pos:], '<')
		if rel < 0 do break
		i := pos + rel
		if strings.has_prefix(item_xml[i:], "<!--") {
			end_c := strings.index(item_xml[i + 4:], "-->")
			if end_c < 0 do break
			pos = i + 4 + end_c + 3
			continue
		}
		if strings.has_prefix(item_xml[i:], "<![CDATA[") {
			end_cd := strings.index(item_xml[i + 9:], "]]>")
			if end_cd < 0 do break
			pos = i + 9 + end_cd + 3
			continue
		}
		if strings.has_prefix(item_xml[i:], "<sparkle:deltas") {
			after := i + len("<sparkle:deltas")
			if after < n && (item_xml[after] == '>' || is_xml_ws(item_xml[after])) {
				in_deltas = true
			}
			pos = after
			continue
		}
		if strings.has_prefix(item_xml[i:], "</sparkle:deltas") {
			in_deltas = false
			pos = i + len("</sparkle:deltas")
			continue
		}
		if !in_deltas && strings.has_prefix(item_xml[i:], "<enclosure") {
			after := i + len("<enclosure")
			if after < n && (is_xml_ws(item_xml[after]) || item_xml[after] == '/' || item_xml[after] == '>') {
				// Find closing '>' outside quotes
				j := after
				q: u8 = 0
				for j < n {
					c := item_xml[j]
					if q != 0 {
						if c == q do q = 0
					} else if c == '"' || c == '\'' {
						q = c
					} else if c == '>' {
						break
					}
					j += 1
				}
				if j >= n do break
				attr_slice := item_xml[after:j]
				if _, is_delta := find_xml_attr(attr_slice, "sparkle:deltaFrom"); !is_delta {
					return attr_slice, true
				}
				pos = j + 1
				continue
			}
		}
		pos = i + 1
	}
	return "", false
}

@(private = "file")
parse_appcast_item :: proc(item_xml: string) -> (rel: Appcast_Release, ok: bool) {
	enc_attrs, has_enc := find_main_enclosure_attrs(item_xml)
	if !has_enc do return rel, false

	// Enclosure attributes
	if url_raw, uok := find_xml_attr(enc_attrs, "url"); uok {
		rel.enclosure_url_len = unescape_xml_into(rel.enclosure_url_buf[:], url_raw)
	}
	if !appcast_is_allowed_url(appcast_enclosure_url(&rel)) {
		return Appcast_Release{}, false
	}

	if sig_raw, sok := find_xml_attr(enc_attrs, "sparkle:edSignature"); sok {
		rel.ed_signature_len = unescape_xml_into(rel.ed_signature_buf[:], sig_raw)
	}
	if len_raw, lok := find_xml_attr(enc_attrs, "length"); lok {
		if parsed, pok := strconv.parse_i64_of_base(strings.trim_space(len_raw), 10); pok && parsed >= 0 {
			rel.length = parsed
		}
	}

	// Version fields: Sparkle 2 child elements take precedence; fall back to enclosure attributes
	if v_body, vok := find_xml_element_body(item_xml, "sparkle:version"); vok {
		rel.version_len = unescape_xml_into(rel.version_buf[:], v_body)
	} else if v_attr, vaok := find_xml_attr(enc_attrs, "sparkle:version"); vaok {
		rel.version_len = unescape_xml_into(rel.version_buf[:], v_attr)
	}

	if sv_body, svok := find_xml_element_body(item_xml, "sparkle:shortVersionString"); svok {
		rel.short_version_len = unescape_xml_into(rel.short_version_buf[:], sv_body)
	} else if sv_attr, svaok := find_xml_attr(enc_attrs, "sparkle:shortVersionString"); svaok {
		rel.short_version_len = unescape_xml_into(rel.short_version_buf[:], sv_attr)
	}

	if rel.short_version_len == 0 && rel.version_len == 0 {
		return Appcast_Release{}, false
	}
	if rel.short_version_len == 0 {
		rel.short_version_len = copy_str_into(rel.short_version_buf[:], appcast_version(&rel))
	}

	if min_os, mok := find_xml_element_body(item_xml, "sparkle:minimumSystemVersion"); mok {
		rel.min_system_version_len = unescape_xml_into(rel.min_system_version_buf[:], min_os)
	}
	if notes_url, nok := find_xml_element_body(item_xml, "sparkle:releaseNotesLink"); nok {
		rel.release_notes_url_len = unescape_xml_into(rel.release_notes_url_buf[:], notes_url)
	}
	if desc, dok := find_xml_element_body(item_xml, "description"); dok {
		rel.description_len = unescape_xml_into(rel.description_buf[:], desc)
	}
	if title, tok := find_xml_element_body(item_xml, "title"); tok {
		rel.title_len = unescape_xml_into(rel.title_buf[:], title)
	}
	if pub, pok := find_xml_element_body(item_xml, "pubDate"); pok {
		rel.pub_date_len = unescape_xml_into(rel.pub_date_buf[:], pub)
	}

	rel.valid = true
	return rel, true
}

// Parses a Sparkle 2 RSS Appcast XML document and returns the newest valid `<item>`.
appcast_parse_latest :: proc(xml: string) -> (best: Appcast_Release, ok: bool) {
	if len(xml) == 0 do return best, false

	pos := 0
	n := len(xml)
	found := false

	for pos < n {
		rel := strings.index_byte(xml[pos:], '<')
		if rel < 0 do break
		i := pos + rel
		if strings.has_prefix(xml[i:], "<!--") {
			end_c := strings.index(xml[i + 4:], "-->")
			if end_c < 0 do break
			pos = i + 4 + end_c + 3
			continue
		}
		if strings.has_prefix(xml[i:], "<item") {
			after := i + len("<item")
			if after < n && (xml[after] == '>' || is_xml_ws(xml[after])) {
				gt := strings.index_byte(xml[after:], '>')
				if gt < 0 do break
				item_body_start := after + gt + 1
				close_rel := strings.index(xml[item_body_start:], "</item>")
				if close_rel < 0 do break
				item_body_end := item_body_start + close_rel
				item_slice := xml[item_body_start:item_body_end]

				if cand, cok := parse_appcast_item(item_slice); cok {
					if !found {
						best = cand
						found = true
					} else if appcast_version_compare(
						appcast_short_version(&best),
						appcast_version(&best),
						appcast_short_version(&cand),
						appcast_version(&cand),
					) > 0 {
						best = cand
					}
				}
				pos = item_body_end + len("</item>")
				continue
			}
		}
		pos = i + 1
	}

	return best, found
}

// ── Updater State Machine ────────────────────────────────────────────────────

updater_init :: proc(
	u: ^Updater_State,
	current_version: string = DEFAULT_APP_VERSION,
	current_build: string = DEFAULT_APP_BUILD,
	feed_url: string = DEFAULT_APPCAST_URL,
	sparkle_available: bool = false,
) {
	if u == nil do return
	u^ = Updater_State{}
	u.sparkle_available = sparkle_available
	u.current_version_len = copy_str_into(u.current_version_buf[:], len(current_version) > 0 ? current_version : DEFAULT_APP_VERSION)
	u.current_build_len = copy_str_into(u.current_build_buf[:], len(current_build) > 0 ? current_build : DEFAULT_APP_BUILD)
	u.feed_url_len = copy_str_into(u.feed_url_buf[:], len(feed_url) > 0 ? feed_url : DEFAULT_APPCAST_URL)
	u.status = .Sparkle_Native if sparkle_available else .Idle
}

updater_begin_check :: proc(u: ^Updater_State) {
	if u == nil do return
	u.error_len = 0
	if u.sparkle_available {
		u.status = .Sparkle_Native
		return
	}
	u.status = .Checking
	u.check_in_flight = true
}

updater_set_error :: proc(u: ^Updater_State, msg: string, now_unix: i64 = 0) {
	if u == nil do return
	u.check_in_flight = false
	u.last_check_unix = now_unix
	u.error_len = copy_str_into(u.error_buf[:], msg)
	u.status = .Error
}

updater_apply_appcast_xml :: proc(u: ^Updater_State, xml: string, now_unix: i64 = 0) -> Updater_Status {
	if u == nil do return .Error
	u.check_in_flight = false
	u.last_check_unix = now_unix
	u.error_len = 0

	rel, ok := appcast_parse_latest(xml)
	if !ok {
		u.error_len = copy_str_into(u.error_buf[:], "Invalid or empty appcast feed")
		u.status = .Error
		return u.status
	}

	u.latest = rel
	u.has_latest = true

	cmp := appcast_version_compare(
		updater_current_version(u),
		updater_current_build(u),
		appcast_short_version(&rel),
		appcast_version(&rel),
	)
	if cmp > 0 {
		u.status = .Update_Available
	} else {
		u.status = .Up_To_Date
	}
	return u.status
}

updater_status_text :: proc(u: ^Updater_State, buf: []u8) -> string {
	if u == nil do return ""
	switch u.status {
	case .Idle:
		vb: [80]u8
		return fmt.bprintf(buf, "%s", updater_display_version(u, vb[:]))
	case .Checking:
		return fmt.bprintf(buf, "Checking for updates…")
	case .Up_To_Date:
		vb: [80]u8
		return fmt.bprintf(buf, "Up to date (%s)", updater_display_version(u, vb[:]))
	case .Update_Available:
		return fmt.bprintf(buf, "v%s available", appcast_short_version(&u.latest))
	case .Error:
		err := updater_error(u)
		if len(err) > 0 do return fmt.bprintf(buf, "Check failed: %s", err)
		return fmt.bprintf(buf, "Update check failed")
	case .Sparkle_Native:
		vb: [80]u8
		return fmt.bprintf(buf, "%s · Automatic updates on", updater_display_version(u, vb[:]))
	}
	return ""
}

// ═════════════════════════════════════════════════════════════════════════════
// UNIT TESTS (Verified with Odin tracking allocator -> zero memory leaks!)
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_updater_semver_compare :: proc(t: ^testing.T) {
	// Standard major.minor.patch ordering
	testing.expect_value(t, semver_compare("2.0.0", "2.0.0"), 0)
	testing.expect_value(t, semver_compare("2.0.0", "2.0.1"), -1)
	testing.expect_value(t, semver_compare("2.1.0", "2.0.9"), 1)
	testing.expect_value(t, semver_compare("10.0.0", "2.9.9"), 1)
	testing.expect_value(t, semver_compare("0.6.0", "2.0.0"), -1)

	// Prefix + short forms
	testing.expect_value(t, semver_compare("v2.0.0", "2.0.0"), 0)
	testing.expect_value(t, semver_compare("V2.1", "2.1.0"), 0)
	testing.expect_value(t, semver_compare("2", "2.0.0"), 0)
	testing.expect_value(t, semver_compare("v2.0.2", "v2.0.10"), -1)

	// Build numbers (+build, 4th component, and raw integer build numbers)
	testing.expect_value(t, semver_compare("2.0.0+200", "2.0.0+201"), -1)
	testing.expect_value(t, semver_compare("2.0.0.10", "2.0.0.2"), 1)
	testing.expect_value(t, semver_compare("200", "205"), -1)
	testing.expect_value(t, semver_compare("205", "205"), 0)

	// Prerelease precedence
	testing.expect_value(t, semver_compare("2.0.0-beta.1", "2.0.0"), -1)
	testing.expect_value(t, semver_compare("2.0.0", "2.0.0-rc.1"), 1)
	testing.expect_value(t, semver_compare("2.0.0-beta.2", "2.0.0-beta.10"), -1)
	testing.expect_value(t, semver_compare("2.0.0-alpha", "2.0.0-beta"), -1)

	// Combined shortVersionString + Sparkle build number comparison
	testing.expect_value(t, appcast_version_compare("2.0.0", "200", "2.0.0", "201"), 1)
	testing.expect_value(t, appcast_version_compare("2.0.0", "200", "2.0.0", "200"), 0)
	testing.expect_value(t, appcast_version_compare("2.0.1", "201", "2.0.0", "205"), -1)
	testing.expect_value(t, appcast_version_compare("2.0.0", "200", "2.1.0", "210"), 1)
}

@(test)
test_updater_appcast_parse_sparkle2_elements :: proc(t: ^testing.T) {
	xml := `<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Diri Updates</title>
    <!-- Older release listed first to verify version selection -->
    <item>
      <title>Diri 2.0.0</title>
      <pubDate>Mon, 01 Dec 2026 12:00:00 +0000</pubDate>
      <sparkle:version>200</sparkle:version>
      <sparkle:shortVersionString>2.0.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/cristicretu/diri/releases/download/v2.0.0/Diri-2.0.0-arm64.zip"
                 sparkle:edSignature="OLD_SIG=="
                 length="4100000"
                 type="application/octet-stream"/>
    </item>
    <item>
      <title>Diri 2.1.0</title>
      <pubDate>Tue, 02 Dec 2026 18:00:00 +0000</pubDate>
      <sparkle:version>210</sparkle:version>
      <sparkle:shortVersionString>2.1.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>https://github.com/cristicretu/diri/releases/tag/v2.1.0</sparkle:releaseNotesLink>
      <description><![CDATA[Faster Metal rendering & Sparkle 2 auto-updates.]]></description>
      <sparkle:deltas>
        <enclosure url="https://github.com/cristicretu/diri/releases/download/v2.1.0/Diri210-200.delta"
                   sparkle:deltaFrom="200"
                   sparkle:edSignature="DELTA_SIG=="
                   length="120000"
                   type="application/octet-stream"/>
      </sparkle:deltas>
      <enclosure url="https://github.com/cristicretu/diri/releases/download/v2.1.0/Diri-2.1.0-arm64.zip"
                 sparkle:edSignature="dGVzdEVkU2lnbmF0dXJlMTIzNDU2Nzg5MA=="
                 length="4821904"
                 type="application/octet-stream"/>
    </item>
  </channel>
</rss>`

	rel, ok := appcast_parse_latest(xml)
	testing.expect(t, ok, "expected valid Sparkle 2 appcast")
	testing.expect_value(t, appcast_short_version(&rel), "2.1.0")
	testing.expect_value(t, appcast_version(&rel), "210")
	testing.expect_value(t, appcast_enclosure_url(&rel), "https://github.com/cristicretu/diri/releases/download/v2.1.0/Diri-2.1.0-arm64.zip")
	testing.expect_value(t, appcast_ed_signature(&rel), "dGVzdEVkU2lnbmF0dXJlMTIzNDU2Nzg5MA==")
	testing.expect_value(t, rel.length, i64(4821904))
	testing.expect_value(t, appcast_min_system_version(&rel), "13.0")
	testing.expect_value(t, appcast_release_notes_url(&rel), "https://github.com/cristicretu/diri/releases/tag/v2.1.0")
	testing.expect_value(t, appcast_description(&rel), "Faster Metal rendering & Sparkle 2 auto-updates.")
	testing.expect_value(t, appcast_title(&rel), "Diri 2.1.0")
}

@(test)
test_updater_appcast_parse_enclosure_attributes :: proc(t: ^testing.T) {
	xml := `<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <title>Diri 2.0.5</title>
      <description>Bugfixes &amp; &quot;polish&quot; &lt;3</description>
      <enclosure
        url='https://github.com/cristicretu/diri/releases/download/v2.0.5/Diri-2.0.5-arm64.zip?a=1&amp;b=2'
        sparkle:shortVersionString='2.0.5'
        sparkle:version='205'
        sparkle:edSignature='ATTR_SIG_ABC=='
        length='3999123'
        type='application/octet-stream' />
    </item>
  </channel>
</rss>`

	rel, ok := appcast_parse_latest(xml)
	testing.expect(t, ok, "expected enclosure-attribute appcast to parse")
	testing.expect_value(t, appcast_short_version(&rel), "2.0.5")
	testing.expect_value(t, appcast_version(&rel), "205")
	testing.expect_value(t, appcast_enclosure_url(&rel), "https://github.com/cristicretu/diri/releases/download/v2.0.5/Diri-2.0.5-arm64.zip?a=1&b=2")
	testing.expect_value(t, appcast_ed_signature(&rel), "ATTR_SIG_ABC==")
	testing.expect_value(t, rel.length, i64(3999123))
	testing.expect_value(t, appcast_description(&rel), `Bugfixes & "polish" <3`)
}

@(test)
test_updater_appcast_rejects_malformed_and_insecure :: proc(t: ^testing.T) {
	_, ok_empty := appcast_parse_latest("")
	testing.expect(t, !ok_empty, "empty feed must fail")

	_, ok_garbage := appcast_parse_latest("<rss><channel><item><title>No enclosure</title></item></channel></rss>")
	testing.expect(t, !ok_garbage, "missing enclosure must fail")

	insecure_xml := `<rss><channel><item>
		<sparkle:shortVersionString>9.9.9</sparkle:shortVersionString>
		<enclosure url="http://evil.example.com/Diri.zip" length="100"/>
	</item></channel></rss>`
	_, ok_insecure := appcast_parse_latest(insecure_xml)
	testing.expect(t, !ok_insecure, "non-HTTPS remote enclosure must be rejected")
}

@(test)
test_updater_state_machine :: proc(t: ^testing.T) {
	u: Updater_State
	status_buf: [128]u8

	// 1. Dev build (no Sparkle.framework bundled)
	updater_init(&u, "2.0.0", "200", DEFAULT_APPCAST_URL, false)
	testing.expect_value(t, u.status, Updater_Status.Idle)

	updater_begin_check(&u)
	testing.expect_value(t, u.status, Updater_Status.Checking)
	testing.expect(t, u.check_in_flight, "expected check_in_flight")

	newer_xml := `<rss><channel><item>
		<sparkle:shortVersionString>2.1.0</sparkle:shortVersionString>
		<sparkle:version>210</sparkle:version>
		<enclosure url="https://github.com/cristicretu/diri/releases/download/v2.1.0/Diri-2.1.0-arm64.zip" sparkle:edSignature="SIG==" length="1024"/>
	</item></channel></rss>`
	st := updater_apply_appcast_xml(&u, newer_xml, 1733160000)
	testing.expect_value(t, st, Updater_Status.Update_Available)
	testing.expect(t, !u.check_in_flight, "check_in_flight should clear")
	testing.expect_value(t, updater_status_text(&u, status_buf[:]), "v2.1.0 available")

	same_xml := `<rss><channel><item>
		<sparkle:shortVersionString>2.0.0</sparkle:shortVersionString>
		<sparkle:version>200</sparkle:version>
		<enclosure url="https://github.com/cristicretu/diri/releases/download/v2.0.0/Diri-2.0.0-arm64.zip" sparkle:edSignature="SIG==" length="1024"/>
	</item></channel></rss>`
	st2 := updater_apply_appcast_xml(&u, same_xml, 1733160100)
	testing.expect_value(t, st2, Updater_Status.Up_To_Date)
	testing.expect_value(t, updater_status_text(&u, status_buf[:]), "Up to date (v2.0.0)")

	updater_set_error(&u, "offline", 1733160200)
	testing.expect_value(t, u.status, Updater_Status.Error)
	testing.expect_value(t, updater_status_text(&u, status_buf[:]), "Check failed: offline")

	// 2. Release bundle with Sparkle.framework present
	updater_init(&u, "2.0.0", "200", DEFAULT_APPCAST_URL, true)
	testing.expect_value(t, u.status, Updater_Status.Sparkle_Native)
	updater_begin_check(&u)
	testing.expect_value(t, u.status, Updater_Status.Sparkle_Native)
}

@(test)
test_updater_dev_build_label :: proc(t: ^testing.T) {
	u: Updater_State
	updater_init(&u, "2.0.0", "200", DEFAULT_APPCAST_URL, false)
	buf: [96]u8
	testing.expect_value(t, updater_status_text(&u, buf[:]), "v2.0.0")
	updater_set_display_label(&u, "dev 1a2b3c4")
	testing.expect_value(t, updater_status_text(&u, buf[:]), "dev 1a2b3c4")
	u.status = .Up_To_Date
	testing.expect_value(t, updater_status_text(&u, buf[:]), "Up to date (dev 1a2b3c4)")
	// The label is display-only: update comparisons still use the bundle version.
	testing.expect_value(t, updater_current_version(&u), "2.0.0")
}
