package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Diri 1.0's "share diagnostics" choice, read before Odin counts or sends anything.
//
// 1.0 keeps it in <1.0 folder>/telemetry/config.json ({"upload":bool,"name":string|null},
// diri-telemetry/src/identity.rs) and sends nothing when that file is missing, unreadable or
// incomplete. The same rule holds here: where 1.0 was used, Odin shares only if 1.0 was sharing.
// It is read again at every launch and right before every send, until the switch in Odin's own
// Settings is used; from then on Odin's choice is the one that counts. Read-only.

Diri1_Share :: enum u8 {
	No_Diri1, // 1.0 was never used on this Mac: Odin's default applies
	Off,
	On,
}

// The 1.0 folder for this home, honouring DIRIJOR_APP_SUPPORT as 1.0 does. "" = none.
diri1_support_dir :: proc(home: string, env_dir := "") -> string {
	if len(env_dir) > 1 && env_dir[0] == '/' do return strings.clone(strings.trim_right(env_dir, "/"), context.temp_allocator)
	h := strings.trim_right(home, "/")
	if len(h) == 0 do return ""
	for c in ([2]string{"%s/Library/Application Support/Dirijor", "%s/.diri"}) {
		dir := fmt.tprintf(c, h)
		for f in ([4]string{"state.json", "prefs.json", "sessions", "telemetry"}) {
			if os.exists(fmt.tprintf("%s/%s", dir, f)) do return dir
		}
	}
	return ""
}

diri1_support_dir_default :: proc() -> string {
	return diri1_support_dir(os.get_env("HOME", context.temp_allocator), os.get_env("DIRIJOR_APP_SUPPORT", context.temp_allocator))
}

diri1_share_read :: proc(d1_dir: string) -> Diri1_Share {
	if len(d1_dir) == 0 || !os.exists(d1_dir) do return .No_Diri1
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/telemetry/config.json", d1_dir), context.temp_allocator)
	if err != nil || len(data) > 64 * 1024 do return .Off
	return diri1_share_parse(data)
}

// On only for a complete settings object that says so; anything else is off, as in 1.0.
diri1_share_parse :: proc(data: []u8) -> Diri1_Share {
	body := strings.trim_space(string(data))
	if !strings.has_prefix(body, "{") || !strings.has_suffix(body, "}") do return .Off
	if !diri1_json_one_object(body) || !json.is_valid(transmute([]u8)body, .JSON) do return .Off
	v, err := json.parse(transmute([]u8)body, .JSON, allocator = context.temp_allocator)
	if err != .None do return .Off
	o, ok := v.(json.Object)
	if !ok do return .Off
	if n, has := o["name"]; has {
		#partial switch _ in n {
		case json.Null, json.String:
		case: return .Off
		}
	}
	on, is_bool := o["upload"].(json.Boolean)
	return is_bool && bool(on) ? .On : .Off
}

// 1.0's explicit name (identity.rs): only the name explicitly set (or cleared as "") in its
// Settings. `name: null` or absent means unset (never falls back to OS login name).
// ok=false: the settings file is unreadable, so send no name.
diri1_name_read :: proc(d1_dir: string) -> (name: string, set: bool, ok: bool) {
	if len(d1_dir) == 0 do return "", false, true
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/telemetry/config.json", d1_dir), context.temp_allocator)
	if err != nil do return "", false, true
	return diri1_name_parse(data)
}

diri1_name_parse :: proc(data: []u8) -> (name: string, set: bool, ok: bool) {
	body := strings.trim_space(string(data))
	if len(body) > 64 * 1024 || !diri1_json_one_object(body) do return "", false, false
	v, err := json.parse(transmute([]u8)body, .JSON, allocator = context.temp_allocator)
	if err != .None do return "", false, false
	o, is_obj := v.(json.Object)
	if !is_obj do return "", false, false
	#partial switch n in o["name"] {
	case json.String: return string(n), true, true
	case nil, json.Null: return "", false, true
	}
	return "", false, false
}

// Sanitizes an opt-in telemetry name: bounded to 64 characters, control characters dropped,
// trimmed; "" for none.
analytics_sanitize_name :: proc(raw: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	n := 0
	for r in raw {
		if n == 64 do break
		if r < 0x20 || (r >= 0x7f && r < 0xa0) do continue
		strings.write_rune(&b, r)
		n += 1
	}
	return strings.trim_space(strings.to_string(b))
}

// Resolves the optional telemetry name from explicit opt-in sources only:
// 1. DIRI_NAME in the environment (when non-empty after sanitization)
// 2. An explicit name in Diri 1.0's telemetry/config.json (empty string = explicitly cleared)
// Never falls back to the OS login username.
analytics_resolve_name :: proc(
	env_name, d1_name: string,
	d1_set, d1_ok: bool,
	allocator := context.temp_allocator,
) -> (
	name: string,
	cleared: bool,
) {
	if cleaned := analytics_sanitize_name(env_name, allocator); len(cleaned) > 0 {
		return cleaned, false
	}
	if !d1_ok || !d1_set do return "", false
	cleaned := analytics_sanitize_name(d1_name, allocator)
	return cleaned, len(cleaned) == 0
}

// 1.0's install id (<1.0 folder>/telemetry/install.json), so an install that moved to Odin keeps
// its row, Support ID and name in the Worker. "" when absent or not a lowercase UUID.
diri1_install_read :: proc(d1_dir: string) -> string {
	if len(d1_dir) == 0 do return ""
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/telemetry/install.json", d1_dir), context.temp_allocator)
	if err != nil || len(data) > 4096 do return ""
	return diri1_install_parse(data)
}

diri1_install_parse :: proc(data: []u8) -> string {
	v, err := json.parse(data, .JSON, allocator = context.temp_allocator)
	if err != .None do return ""
	o, is_obj := v.(json.Object)
	if !is_obj do return ""
	id, is_str := o["install_id"].(json.String)
	if !is_str || len(id) != 36 do return ""
	for c, i in transmute([]u8)string(id) {
		dash := i == 8 || i == 13 || i == 18 || i == 23
		if dash != (c == '-') do return ""
		if !dash && !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return ""
	}
	return string(id)
}

// One object and nothing after it (core:encoding/json stops at the first value's end).
diri1_json_one_object :: proc(body: string) -> bool {
	depth, in_str, esc := 0, false, false
	for i in 0 ..< len(body) {
		b := body[i]
		if in_str {
			if esc do esc = false
			else if b == '\\' do esc = true
			else if b == '"' do in_str = false
			continue
		}
		switch b {
		case '"': in_str = true
		case '{', '[': depth += 1
		case '}', ']':
			depth -= 1
			if depth == 0 do return i == len(body) - 1
		}
	}
	return false
}

// Applies 1.0's choice to Odin's store. Nothing once the switch in Odin was used, or without 1.0.
diri1_share_apply :: proc(s: ^Analytics_Store, d1: Diri1_Share) -> (changed: bool) {
	if s.share_chosen || d1 == .No_Diri1 || s.share == (d1 == .On) do return false
	analytics_set_share(s, d1 == .On)
	return true
}

@(test)
test_diri1_share_choice_is_kept :: proc(t: ^testing.T) {
	root := fmt.tprintf("%s/d1share-%d", os.get_env("TMPDIR", context.temp_allocator), now_unix_ms())
	dir := fmt.tprintf("%s/home/Library/Application Support/Dirijor", root)
	home := fmt.tprintf("%s/home", root)
	defer os.remove_all(root)
	testing.expect_value(t, diri1_share_read(diri1_support_dir(home)), Diri1_Share.No_Diri1)
	_ = os.make_directory_all(fmt.tprintf("%s/telemetry", dir))
	cfg := fmt.tprintf("%s/telemetry/config.json", dir)
	testing.expect_value(t, diri1_share_read(diri1_support_dir(home)), Diri1_Share.Off) // no settings file: off, as in 1.0
	for bad in ([?]string{"", "{", "{}", `{"name":"x"}`, `{"upload":"true"}`, `{"upload":1}`, `{"upload":true`, `{"upload":true} x`, `{"upload":true}}`, `{"upload":true,"name":3}`, `[true]`, `{"upload":false,"name":null}`}) {
		_ = os.write_entire_file(cfg, transmute([]u8)bad)
		testing.expectf(t, diri1_share_read(dir) == .Off, "%q must not share", bad)
	}
	_ = os.write_entire_file(cfg, transmute([]u8)string(`{"upload":true,"name":null}`))
	testing.expect_value(t, diri1_share_read(dir), Diri1_Share.On)
	testing.expect_value(t, diri1_share_read(diri1_support_dir("/nowhere", dir)), Diri1_Share.On) // DIRIJOR_APP_SUPPORT

	// Off in 1.0: nothing is counted and nothing is ever due, whatever Odin had stored.
	s: Analytics_Store
	copy(s.install[:], "0a40e747-fa0c-4e9a-b755-c195ab079cda")
	s.share = true
	analytics_note_session(&s, .Terminal, .Claude, 1_796_000_000_000)
	testing.expect(t, diri1_share_apply(&s, .Off))
	analytics_note_launch(&s, 1_796_000_000_000)
	analytics_note_session(&s, .Terminal, .Claude, 1_796_000_000_000)
	testing.expect(t, !analytics_has_content(&s) && !analytics_due(&s, 1_796_000_000_000 + 9 * 86_400_000, 0))
	// The choice made in Odin wins from then on, both ways, and survives a reload.
	analytics_set_share(&s, true)
	s.share_chosen = true
	testing.expect(t, !diri1_share_apply(&s, .Off) && s.share)
	r: Analytics_Store
	testing.expect(t, analytics_decode_store(transmute([]u8)analytics_encode_store(&s), &r) && r.share_chosen)
	// A store from before this: "off" was the switch in Odin, "on" was only the default.
	old_off := `{"v":1,"install":"0a40e747-fa0c-4e9a-b755-c195ab079cda","share":false}`
	old_on := `{"v":1,"install":"0a40e747-fa0c-4e9a-b755-c195ab079cda","share":true}`
	testing.expect(t, analytics_decode_store(transmute([]u8)old_off, &r) && r.share_chosen)
	testing.expect(t, !diri1_share_apply(&r, .On) && !r.share)
	testing.expect(t, analytics_decode_store(transmute([]u8)old_on, &r) && !r.share_chosen)
	testing.expect(t, diri1_share_apply(&r, .Off) && !r.share)
}

@(test)
test_diri1_identity_carries_over :: proc(t: ^testing.T) {
	name, set, ok := diri1_name_parse(transmute([]u8)string(`{"upload":true,"name":"alex"}`))
	testing.expect(t, ok && set && name == "alex")
	name, set, ok = diri1_name_parse(transmute([]u8)string(`{"upload":true,"name":null}`))
	testing.expect(t, ok && !set)
	name, set, ok = diri1_name_parse(transmute([]u8)string(`{"upload":true}`))
	testing.expect(t, ok && !set)
	_, _, ok = diri1_name_parse(transmute([]u8)string(`{"upload":true,"name":3}`))
	testing.expect(t, !ok)
	_, _, ok = diri1_name_parse(transmute([]u8)string(`{`))
	testing.expect(t, !ok)
	// Never set: omitted (never falls back to OS login name). Cleared in 1.0: cleared=true.
	// Explicit opt-in via DIRI_NAME or Diri 1.0 Settings: sanitized and bounded.
	n, cleared := analytics_resolve_name("", "", false, true)
	testing.expect(t, n == "" && !cleared)
	n, cleared = analytics_resolve_name("", "", true, true)
	testing.expect(t, n == "" && cleared)
	n, cleared = analytics_resolve_name("", "  ", true, true)
	testing.expect(t, n == "" && cleared)
	n, cleared = analytics_resolve_name("", "  a\nb\x1b ", true, true)
	testing.expect(t, n == "ab" && !cleared)
	n, cleared = analytics_resolve_name("", "alex", true, false)
	testing.expect(t, n == "" && !cleared)
	n, cleared = analytics_resolve_name("  cristian\n ", "", false, true)
	testing.expect(t, n == "cristian" && !cleared)
	n, cleared = analytics_resolve_name("cristian", "", true, true)
	testing.expect(t, n == "cristian" && !cleared)
	n, cleared = analytics_resolve_name("   ", "alex", true, true)
	testing.expect(t, n == "alex" && !cleared)
	testing.expect_value(t, len(analytics_sanitize_name(strings.repeat("é", 80, context.temp_allocator))), 128)

	testing.expect_value(t, diri1_install_parse(transmute([]u8)string(`{"install_id":"ca47b9a6-bb73-8ad3-a91f-0e516e151900","created_ms":1}`)), "ca47b9a6-bb73-8ad3-a91f-0e516e151900")
	for bad in ([?]string{`{}`, `{"install_id":"CA47B9A6-BB73-8AD3-A91F-0E516E151900"}`, `{"install_id":"ca47b9a6/bb73-8ad3-a91f-0e516e151900"}`, `{"install_id":"../../../../../../../../../../../../x"}`, `{"install_id":7}`, `[]`}) {
		testing.expectf(t, diri1_install_parse(transmute([]u8)bad) == "", "%q", bad)
	}
}
