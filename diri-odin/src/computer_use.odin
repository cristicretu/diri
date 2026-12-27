package diri

import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI COMPUTER USE MANAGER (Universal MCP + Signed Cua Driver Auto-Installer)
//
// Matches Diri 1.0's exact pinned Cua Driver release & security verification
// (`diri/crates/diri-engine/src/computer/setup.rs`):
// - Downloads Diri's universal macOS `cua-driver` archive from GitHub Releases
//   (or configurable release URL), verifies SHA-256 via `core:crypto/hash`,
//   extracts `cua-driver` into a private nonce staging directory, verifies the
//   pinned Developer ID team signature (`codesign --verify --strict`), verifies
//   version >= tested minimum, sets mode `0700`, and atomically renames into
//   `~/.diri-odin/bin/cua-driver`.
// - Never overwrites an existing working binary on failure and cleans up only
//   its own nonce staging directory.
// - Generates universal MCP configuration for ALL agents (`claude`, `codex`,
//   `agy`, `pi`, `opencode`) so every agent automatically gains Diri Computer
//   Use tools when enabled.
// ═════════════════════════════════════════════════════════════════════════════

CUA_DRIVER_TESTED_VERSION :: "0.53.1"
CUA_DRIVER_ARCHIVE_URL    :: "https://github.com/cristicretu/cua/releases/download/cua-driver-rs-v0.53.1-diri/cua-driver-rs-0.53.1-diri-darwin-universal-binary.tar.gz"
CUA_DRIVER_ARCHIVE_SHA256 :: "5a249452d80cb6e5c7310eaac92298c11620a19abef8f5fb034602bbb7ec1eff"
CUA_DRIVER_TEAM_ID        :: "A56RVNJ69X"
CUA_DRIVER_BINARY_NAME    :: "cua-driver"
CUA_NATIVE_BINARY_NAME    :: "diri-cua.exe" when ODIN_OS == .Windows else "diri-cua"
CUA_NATIVE_TESTED_VERSION :: "0.1.0"
CUA_MCP_SERVER_NAME       :: "diri-computer-use"
CUA_HOST_BUNDLE_ID        :: "com.dirijor.diri"
CUA_DOWNLOAD_TIMEOUT_SECS :: "300"

Computer_Use_Status :: enum {
	Not_Installed,
	Downloading,
	Ready,
	Error,
}

Permission_Grant :: enum {
	Unknown,
	Granted,
	Denied,
}

Computer_Use_Agent :: enum {
	Claude,
	Codex,
	Agy,
	Pi,
	OpenCode,
}

Computer_Use_Download_Config :: struct {
	url:                string,
	sha256:             string,
	expected_team_id:   string, // Empty or skip_codesign=true skips codesign check (for tests)
	expected_version:   string, // Minimum accepted version (default: CUA_DRIVER_TESTED_VERSION)
	install_dir:        string, // Target bin dir (default: ~/.diri-odin/bin)
	skip_codesign:      bool,
	skip_version_check: bool,
}

Computer_Use_State :: struct {
	enabled:            bool,
	status:             Computer_Use_Status,
	binary_path_buf:    [512]u8,
	binary_path_len:    int,
	version_buf:        [64]u8,
	version_len:        int,
	tested_version_buf: [64]u8,
	tested_version_len: int,
	outdated:           bool,
	accessibility:      Permission_Grant,
	screen_recording:   Permission_Grant,
	tool_count:         int,
	download_progress:  f32, // 0.0 .. 1.0
	error_buf:          [256]u8,
	error_len:          int,
	log_buf:            [4096]u8,
	log_len:            int,
	install_in_flight:  bool,
}

// ── Fixed-Buffer Helpers ─────────────────────────────────────────────────────

@(private = "file")
cua_copy_into :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	if n > 0 do copy(dst[:n], src[:n])
	return n
}

@(private = "file")
cua_append_log :: proc(s: ^Computer_Use_State, line: string) {
	if s == nil || len(line) == 0 do return
	avail := len(s.log_buf) - s.log_len
	if avail <= 0 do return
	n := min(len(line), avail)
	copy(s.log_buf[s.log_len:s.log_len + n], line[:n])
	s.log_len += n
}

@(private = "file")
cua_set_error :: proc(s: ^Computer_Use_State, msg: string) {
	if s == nil do return
	s.error_len = cua_copy_into(s.error_buf[:], msg)
	s.status = .Error
	s.install_in_flight = false
	s.download_progress = 0
}

computer_use_binary_path :: proc(s: ^Computer_Use_State) -> string {
	if s == nil || s.binary_path_len <= 0 do return ""
	return string(s.binary_path_buf[:s.binary_path_len])
}

computer_use_version :: proc(s: ^Computer_Use_State) -> string {
	if s == nil || s.version_len <= 0 do return ""
	return string(s.version_buf[:s.version_len])
}

computer_use_tested_version :: proc(s: ^Computer_Use_State) -> string {
	if s == nil || s.tested_version_len <= 0 do return CUA_DRIVER_TESTED_VERSION
	return string(s.tested_version_buf[:s.tested_version_len])
}

computer_use_error :: proc(s: ^Computer_Use_State) -> string {
	if s == nil || s.error_len <= 0 do return ""
	return string(s.error_buf[:s.error_len])
}

computer_use_log :: proc(s: ^Computer_Use_State) -> string {
	if s == nil || s.log_len <= 0 do return ""
	return string(s.log_buf[:s.log_len])
}

computer_use_default_download_config :: proc() -> Computer_Use_Download_Config {
	return Computer_Use_Download_Config{
		url              = CUA_DRIVER_ARCHIVE_URL,
		sha256           = CUA_DRIVER_ARCHIVE_SHA256,
		expected_team_id = CUA_DRIVER_TEAM_ID,
		expected_version = CUA_DRIVER_TESTED_VERSION,
	}
}

computer_use_default_bin_dir :: proc(allocator := context.allocator) -> string {
	base := diri_data_dir(context.temp_allocator)
	if len(base) == 0 do return ""
	return fmt.aprintf("%s/bin", base, allocator = allocator)
}

computer_use_init :: proc(s: ^Computer_Use_State, enabled := false) {
	if s == nil do return
	s^ = Computer_Use_State{}
	s.enabled = enabled
	s.status = .Not_Installed
	s.tested_version_len = cua_copy_into(s.tested_version_buf[:], CUA_DRIVER_TESTED_VERSION)
}

// ── Binary Discovery & Version / Grant Parsers ───────────────────────────────

@(private = "file")
cua_is_executable_file :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	st, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	if st.type != .Regular do return false
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		mode := transmute(u32)st.mode
		return (mode & 0o111) != 0
	} else {
		return true
	}
}

// Discovers the computer-use driver binary without spawning any subprocesses.
// Search order:
// 1. `DIRI_CUA_DRIVER` env override (unless `install_dir` is explicitly passed for isolated tests)
// 2. Bundled native Odin `diri-cua` (`<exe_dir>/cua/diri-cua`, `<exe_dir>/../Resources/cua/diri-cua`, `build/cua/diri-cua`, `~/.diri-odin/bin/diri-cua`)
// 3. Legacy `<install_dir>/cua-driver` (default `~/.diri-odin/bin/cua-driver`)
// 4. Diri 1.0 installs and standard macOS PATH locations
computer_use_is_native_binary :: proc(path: string) -> bool {
	when ODIN_OS == .Windows {
		low := strings.to_lower(path, context.temp_allocator)
		return strings.has_suffix(low, "/diri-cua.exe") || strings.has_suffix(low, "\\diri-cua.exe") || low == "diri-cua.exe"
	} else {
		return strings.has_suffix(path, "/diri-cua") || path == CUA_NATIVE_BINARY_NAME
	}
}

computer_use_discover_binary :: proc(install_dir := "", allocator := context.temp_allocator) -> (string, bool) {
	if len(install_dir) > 0 {
		base := strings.trim_right(install_dir, "/\\")
		native_cand := fmt.tprintf("%s/%s", base, CUA_NATIVE_BINARY_NAME)
		if cua_is_executable_file(native_cand) {
			return strings.clone(native_cand, allocator), true
		}
		cand := fmt.tprintf("%s/%s", base, CUA_DRIVER_BINARY_NAME)
		if cua_is_executable_file(cand) {
			return strings.clone(cand, allocator), true
		}
		return "", false
	}

	if env_bin := os.get_env("DIRI_CUA_DRIVER", context.temp_allocator); len(env_bin) > 0 {
		if cua_is_executable_file(env_bin) {
			return strings.clone(env_bin, allocator), true
		}
	}

	// Prefer Diri's bundled native Odin `diri-cua` engine (next to binary or in .app Resources)
	exe_buf: [4096]u8
	if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
		exe := string(exe_buf[:n])
		if slash := max(strings.last_index_byte(exe, '/'), strings.last_index_byte(exe, '\\')); slash > 0 {
			exe_dir := exe[:slash]
			bundled := [2]string{
				fmt.tprintf("%s/cua/%s", exe_dir, CUA_NATIVE_BINARY_NAME),
				fmt.tprintf("%s/../Resources/cua/%s", exe_dir, CUA_NATIVE_BINARY_NAME),
			}
			for cand in bundled {
				if cua_is_executable_file(cand) {
					return strings.clone(cand, allocator), true
				}
			}
		}
	}
	when ODIN_OS == .Windows {
		for rel in ([4]string{
			"build/windows/cua/" + CUA_NATIVE_BINARY_NAME,
			"diri-odin/build/windows/cua/" + CUA_NATIVE_BINARY_NAME,
			"build/cua/" + CUA_NATIVE_BINARY_NAME,
			"diri-odin/build/cua/" + CUA_NATIVE_BINARY_NAME,
		}) {
			if cua_is_executable_file(rel) {
				return strings.clone(rel, allocator), true
			}
		}
	} else {
		for rel in ([2]string{"build/cua/" + CUA_NATIVE_BINARY_NAME, "diri-odin/build/cua/" + CUA_NATIVE_BINARY_NAME}) {
			if cua_is_executable_file(rel) {
				return strings.clone(rel, allocator), true
			}
		}
	}

	home := os.get_env("HOME", context.temp_allocator)
	when ODIN_OS == .Windows {
		if len(home) == 0 do home = os.get_env("USERPROFILE", context.temp_allocator)
	}
	bin_dir := computer_use_default_bin_dir(context.temp_allocator)
	if len(bin_dir) > 0 {
		native_bin := fmt.tprintf("%s/%s", bin_dir, CUA_NATIVE_BINARY_NAME)
		if cua_is_executable_file(native_bin) {
			return strings.clone(native_bin, allocator), true
		}
		cand := fmt.tprintf("%s/%s", bin_dir, CUA_DRIVER_BINARY_NAME)
		if cua_is_executable_file(cand) {
			return strings.clone(cand, allocator), true
		}
	}

	if len(home) > 0 {
		when ODIN_OS == .Darwin {
			// Check Diri 1.0 App Support versioned driver dir (`~/Library/Application Support/Diri/computer/<ver>/cua-driver`)
			cua_root := fmt.tprintf("%s/Library/Application Support/Diri/computer", home)
			if entries, rerr := os.read_all_directory_by_path(cua_root, context.temp_allocator); rerr == nil {
				best_ver := ""
				best_path := ""
				for fi in entries {
					if fi.type != .Directory || len(fi.name) == 0 do continue
					if fi.name[0] < '0' || fi.name[0] > '9' do continue
					cand := fmt.tprintf("%s/%s/%s", cua_root, fi.name, CUA_DRIVER_BINARY_NAME)
					if !cua_is_executable_file(cand) do continue
					if len(best_ver) == 0 || computer_use_version_older_than(best_ver, fi.name) {
						best_ver = fi.name
						best_path = cand
					}
				}
				if len(best_path) > 0 {
					return strings.clone(best_path, allocator), true
				}
			}
		}

		home_candidates := [2]string{
			fmt.tprintf("%s/.dirijor/bin/%s", home, CUA_DRIVER_BINARY_NAME),
			fmt.tprintf("%s/.local/bin/%s", home, CUA_DRIVER_BINARY_NAME),
		}
		for cand in home_candidates {
			if cua_is_executable_file(cand) {
				return strings.clone(cand, allocator), true
			}
		}
	}

	when ODIN_OS == .Darwin {
		sys_candidates := [3]string{
			"/Applications/CuaDriver.app/Contents/MacOS/cua-driver",
			"/opt/homebrew/bin/cua-driver",
			"/usr/local/bin/cua-driver",
		}
		for cand in sys_candidates {
			if cua_is_executable_file(cand) {
				return strings.clone(cand, allocator), true
			}
		}
	} else when ODIN_OS == .Linux {
		if cua_is_executable_file("/usr/local/bin/cua-driver") {
			return strings.clone("/usr/local/bin/cua-driver", allocator), true
		}
	}

	if path_env := os.get_env("PATH", context.temp_allocator); len(path_env) > 0 {
		rem := path_env
		path_sep := ";" when ODIN_OS == .Windows else ":"
		for dir in strings.split_iterator(&rem, path_sep) {
			if len(dir) == 0 do continue
			cand := fmt.tprintf("%s/%s", strings.trim_right(dir, "/\\"), CUA_DRIVER_BINARY_NAME)
			if cua_is_executable_file(cand) {
				return strings.clone(cand, allocator), true
			}
		}
	}

	return "", false
}

// Fast UI-thread-safe status refresh (pure filesystem check, zero subprocess forks).
computer_use_refresh_local :: proc(s: ^Computer_Use_State, install_dir := "") {
	if s == nil || s.install_in_flight do return
	bin, ok := computer_use_discover_binary(install_dir, context.temp_allocator)
	if ok {
		s.binary_path_len = cua_copy_into(s.binary_path_buf[:], bin)
		if s.status == .Not_Installed {
			s.status = .Ready
		}
	} else {
		s.binary_path_len = 0
		s.version_len = 0
		s.outdated = false
		s.tool_count = 0
		if s.status != .Error {
			s.status = .Not_Installed
		}
	}
}

// Parses `cua-driver 0.53.1` or `v0.53.1-diri` -> `0.53.1` / `0.53.1-diri`.
computer_use_parse_version :: proc(stdout: string) -> (string, bool) {
	trimmed := strings.trim_space(stdout)
	if len(trimmed) == 0 do return "", false
	// First line only
	if nl := strings.index_byte(trimmed, '\n'); nl >= 0 {
		trimmed = strings.trim_space(trimmed[:nl])
	}
	// Format is usually `cua-driver 0.53.1`; also accept bare `0.53.1` or `v0.53.1`
	tok := trimmed
	if sp := strings.index_byte(trimmed, ' '); sp >= 0 {
		rest := strings.trim_space(trimmed[sp + 1:])
		if sp2 := strings.index_byte(rest, ' '); sp2 >= 0 {
			tok = rest[:sp2]
		} else {
			tok = rest
		}
	}
	if len(tok) > 0 && (tok[0] == 'v' || tok[0] == 'V') {
		tok = tok[1:]
	}
	if len(tok) == 0 || tok[0] < '0' || tok[0] > '9' {
		return "", false
	}
	return tok, true
}

// Dotted numeric comparison matching Diri 1.0's `older_than` (prerelease suffixes ignored).
computer_use_version_older_than :: proc(version, minimum: string) -> bool {
	parse_parts :: proc(text: string) -> ([4]u64, int) {
		out: [4]u64
		count := 0
		i := 0
		for i < len(text) && count < len(out) {
			if text[i] == '-' || text[i] == '+' do break
			start := i
			for i < len(text) && text[i] >= '0' && text[i] <= '9' {
				i += 1
			}
			if i == start do break
			val, ok := strconv.parse_u64(text[start:i])
			if !ok do break
			out[count] = val
			count += 1
			if i < len(text) && text[i] == '.' {
				i += 1
			} else {
				break
			}
		}
		return out, count
	}

	a, na := parse_parts(version)
	b, nb := parse_parts(minimum)
	limit := max(na, nb)
	for i in 0 ..< limit {
		va := i < na ? a[i] : 0
		vb := i < nb ? b[i] : 0
		if va != vb do return va < vb
	}
	return false
}

// Parses `cua-driver call check_permissions {}` JSON stdout.
// Supports both top-level `{"accessibility":true,"screen_recording":false}`
// and MCP-wrapped `{"structuredContent":{"accessibility":true,"screen_recording":true}}`.
computer_use_parse_grants_json :: proc(raw_json: string) -> (accessibility: Permission_Grant, screen_recording: Permission_Grant, ok: bool) {
	trimmed := strings.trim_space(raw_json)
	if len(trimmed) == 0 do return .Unknown, .Unknown, false

	val, err := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
	if err != nil do return .Unknown, .Unknown, false
	defer json.destroy_value(val, context.temp_allocator)

	root, is_obj := val.(json.Object)
	if !is_obj do return .Unknown, .Unknown, false

	target := root
	if sc, has_sc := root["structuredContent"]; has_sc {
		if sc_obj, ok_sc := sc.(json.Object); ok_sc {
			target = sc_obj
		}
	}

	ax_val, has_ax := target["accessibility"]
	sr_val, has_sr := target["screen_recording"]
	if !has_ax || !has_sr do return .Unknown, .Unknown, false

	ax_b, ax_ok := ax_val.(json.Boolean)
	sr_b, sr_ok := sr_val.(json.Boolean)
	if !ax_ok || !sr_ok do return .Unknown, .Unknown, false

	return (ax_b ? .Granted : .Denied), (sr_b ? .Granted : .Denied), true
}

// Counts tools reported by `cua-driver list-tools` (matches Diri v2 `probe_cua_driver`).
computer_use_parse_tool_count :: proc(stdout: string) -> int {
	count := 0
	rem := stdout
	for line in strings.split_lines_iterator(&rem) {
		t := strings.trim_space(line)
		if len(t) == 0 do continue
		if strings.has_prefix(t, "Cua Driver") || strings.has_prefix(t, "Diri CUA") do continue
		if strings.index_byte(t, ':') >= 0 {
			count += 1
		}
	}
	return count
}

// ── SHA-256 Verification (Pure Odin `core:crypto/hash`) ──────────────────────

@(private = "file")
cua_digest_to_hex :: proc(digest: []u8, out_hex: ^[64]u8) -> string {
	hex := "0123456789abcdef"
	n := min(len(digest), 32)
	for i in 0 ..< n {
		b := digest[i]
		out_hex[i * 2] = hex[(b >> 4) & 0xF]
		out_hex[i * 2 + 1] = hex[b & 0xF]
	}
	return string(out_hex[:n * 2])
}

computer_use_sha256_bytes :: proc(data: []u8, out_hex: ^[64]u8) -> string {
	digest: [32]u8
	_ = hash.hash_bytes_to_buffer(.SHA256, data, digest[:])
	return cua_digest_to_hex(digest[:], out_hex)
}

computer_use_sha256_file :: proc(path: string, out_hex: ^[64]u8) -> (string, bool) {
	digest, err := hash.hash_file_by_name(.SHA256, path, false, context.temp_allocator)
	if err != nil || len(digest) != 32 {
		return "", false
	}
	return cua_digest_to_hex(digest, out_hex), true
}

@(private = "file")
cua_hex_equals_ci :: proc(a, b: string) -> bool {
	if len(a) != len(b) || len(a) == 0 do return false
	for i := 0; i < len(a); i += 1 {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' do ca += 32
		if cb >= 'A' && cb <= 'Z' do cb += 32
		if ca != cb do return false
	}
	return true
}

@(private = "file")
cua_url_is_allowed :: proc(url: string) -> bool {
	if strings.has_prefix(url, "https://") do return true
	if strings.has_prefix(url, "file://") do return true
	if strings.has_prefix(url, "http://127.0.0.1") || strings.has_prefix(url, "http://localhost") {
		return true
	}
	return false
}

@(private = "file")
cua_ensure_private_dir :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if err := os.make_directory_all(dir, os.perm_number(0o700)); err != nil && !os.is_dir(dir) {
		return false
	}
	_ = os.chmod(dir, os.perm_number(0o700))
	return os.is_dir(dir)
}

@(private = "file")
cua_verify_codesign :: proc(binary_path: string, expected_team_id: string) -> bool {
	when ODIN_OS != .Darwin {
		return true
	} else {
		if len(expected_team_id) == 0 do return true
		st1, _, _, err1 := proc_exec(
			os.Process_Desc{
				command = {"/usr/bin/codesign", "--verify", "--strict", binary_path},
			},
			context.temp_allocator,
		)
		if err1 != nil || !st1.exited || st1.exit_code != 0 {
			return false
		}

		st2, _, stderr2, err2 := proc_exec(
			os.Process_Desc{
				command = {"/usr/bin/codesign", "-dv", "--verbose=2", binary_path},
			},
			context.temp_allocator,
		)
		if err2 != nil || !st2.exited || st2.exit_code != 0 {
			return false
		}

		rem := string(stderr2)
		for line in strings.split_lines_iterator(&rem) {
			t := strings.trim_space(line)
			if strings.has_prefix(t, "TeamIdentifier=") {
				team := strings.trim_space(t[len("TeamIdentifier="):])
				return team == expected_team_id
			}
		}
		return false
	}
}

// ── Background-Safe Probe & Download / Atomic Install ────────────────────────

// Probes installed `cua-driver` version, tool count, and macOS Accessibility /
// Screen Recording permission grants. Safe to call on a GCD background thread.
computer_use_probe_blocking :: proc(s: ^Computer_Use_State, install_dir := "") -> bool {
	if s == nil do return false
	computer_use_refresh_local(s, install_dir)
	bin := computer_use_binary_path(s)
	if len(bin) == 0 do return false

	env_vars := [3]string{
		"CUA_DRIVER_EMBEDDED=1",
		"CUA_DRIVER_RS_TELEMETRY_ENABLED=0",
		fmt.tprintf("CUA_DRIVER_HOST_BUNDLE_ID=%s", CUA_HOST_BUNDLE_ID),
	}

	// 1. Version check
	is_native := computer_use_is_native_binary(bin)
	if st, stdout, _, err := proc_exec(
		os.Process_Desc{
			command = {bin, "--version"},
			env     = env_vars[:],
		},
		context.temp_allocator,
	); err == nil && st.exited && st.exit_code == 0 {
		if ver, vok := computer_use_parse_version(string(stdout)); vok {
			s.version_len = cua_copy_into(s.version_buf[:], ver)
			min_ver := is_native ? CUA_NATIVE_TESTED_VERSION : computer_use_tested_version(s)
			s.outdated = computer_use_version_older_than(ver, min_ver)
		}
	}

	// 2. Tool count (`list-tools`)
	if st, stdout, _, err := proc_exec(
		os.Process_Desc{
			command = {bin, "list-tools"},
			env     = env_vars[:],
		},
		context.temp_allocator,
	); err == nil && st.exited && st.exit_code == 0 {
		s.tool_count = computer_use_parse_tool_count(string(stdout))
	}

	// 3. Permission grants (`call check_permissions {}`)
	if st, stdout, _, err := proc_exec(
		os.Process_Desc{
			command = {bin, "call", "check_permissions", "{}"},
			env     = env_vars[:],
		},
		context.temp_allocator,
	); err == nil && st.exited && st.exit_code == 0 {
		if ax, sr, gok := computer_use_parse_grants_json(string(stdout)); gok {
			s.accessibility = ax
			s.screen_recording = sr
		}
	}

	s.status = .Ready
	s.error_len = 0
	return true
}

// Blocking download + SHA-256 verification + optional codesign verification +
// atomic install into `~/.diri-odin/bin/cua-driver`.
// Suitable for GCD background dispatch (`diri_os_dispatch_async_bg`).
computer_use_download_blocking :: proc(
	s: ^Computer_Use_State,
	cfg: Computer_Use_Download_Config = {},
) -> bool {
	if s == nil do return false

	// The release archive is a macOS binary; refuse downloads on other platforms
	// (tests may still exercise the verification pipeline with a local file:// fixture).
	when ODIN_OS != .Darwin {
		when ODIN_TEST {
			if !strings.has_prefix(cfg.url, "file://") {
				cua_set_error(s, "Computer use isn't available to download on this platform.")
				return false
			}
		} else {
			cua_set_error(s, "Computer use isn't available to download on this platform.")
			return false
		}
	}

	effective := cfg
	if len(effective.url) == 0 do effective.url = CUA_DRIVER_ARCHIVE_URL
	if len(effective.sha256) == 0 do effective.sha256 = CUA_DRIVER_ARCHIVE_SHA256
	if len(effective.expected_version) == 0 do effective.expected_version = CUA_DRIVER_TESTED_VERSION
	if !effective.skip_codesign && len(effective.expected_team_id) == 0 {
		effective.expected_team_id = CUA_DRIVER_TEAM_ID
	}

	install_dir := strings.trim_right(effective.install_dir, "/")
	if len(install_dir) == 0 {
		install_dir = computer_use_default_bin_dir(context.temp_allocator)
	}
	if len(install_dir) == 0 {
		cua_set_error(s, "Could not resolve ~/.diri-odin/bin directory.")
		return false
	}

	if !cua_url_is_allowed(effective.url) {
		cua_set_error(s, "Disallowed Cua driver download URL scheme.")
		return false
	}
	if len(effective.sha256) != 64 {
		cua_set_error(s, "Invalid expected SHA-256 checksum configuration.")
		return false
	}

	s.status = .Downloading
	s.install_in_flight = true
	s.error_len = 0
	s.log_len = 0
	s.download_progress = 0.05

	if !cua_ensure_private_dir(install_dir) {
		cua_set_error(s, "Could not create ~/.diri-odin/bin directory (0700).")
		return false
	}

	// Nonce staging directory: isolated per invocation; cleaned up unconditionally on exit.
	pid := os.get_pid()
	nonce := u64(time.to_unix_nanoseconds(time.now()))
	staging_dir := fmt.tprintf("%s/.cua-download-%d-%x", install_dir, pid, nonce)
	if !cua_ensure_private_dir(staging_dir) {
		cua_set_error(s, "Could not create staging directory for download.")
		return false
	}
	defer {
		_ = os.remove_all(staging_dir)
	}

	archive_path := fmt.tprintf("%s/driver.tar.gz", staging_dir)
	cua_append_log(s, fmt.tprintf("==> downloading %s\n", effective.url))
	s.download_progress = 0.15

	// 1. Download archive (direct file copy for `file://`, direct-exec `/usr/bin/curl` for HTTPS)
	if strings.has_prefix(effective.url, "file://") {
		local_src := effective.url[len("file://"):]
		raw, rerr := os.read_entire_file_from_path(local_src, context.temp_allocator)
		if rerr != nil {
			cua_set_error(s, "Could not read local Cua driver archive.")
			return false
		}
		if werr := os.write_entire_file(archive_path, raw); werr != nil {
			cua_set_error(s, "Could not stage local Cua driver archive.")
			return false
		}
	} else {
		st, _, stderr_bytes, err := proc_exec(
			os.Process_Desc{
				command = {
					"/usr/bin/curl",
					"-fsSL",
					"--retry",
					"2",
					"--max-time",
					CUA_DOWNLOAD_TIMEOUT_SECS,
					"-o",
					archive_path,
					effective.url,
				},
			},
			context.temp_allocator,
		)
		if len(stderr_bytes) > 0 {
			cua_append_log(s, string(stderr_bytes))
		}
		if err != nil || !st.exited || st.exit_code != 0 {
			cua_set_error(s, "Couldn't download. Check your connection and try again.")
			return false
		}
	}

	// 2. Verify SHA-256 before extracting anything!
	s.download_progress = 0.55
	hex_buf: [64]u8
	digest_hex, hash_ok := computer_use_sha256_file(archive_path, &hex_buf)
	if !hash_ok {
		cua_set_error(s, "Could not compute SHA-256 of downloaded driver archive.")
		return false
	}
	cua_append_log(s, fmt.tprintf("==> sha256 %s\n", digest_hex))
	if !cua_hex_equals_ci(digest_hex, effective.sha256) {
		cua_set_error(s, "The download didn't match the expected SHA-256 checksum, so Diri didn't use it.")
		return false
	}

	// 3. Extract `cua-driver` via direct-exec `tar`
	s.download_progress = 0.72
	tar_bin := "/usr/bin/tar" when ODIN_OS == .Darwin else "tar"
	tar_st, _, tar_stderr, tar_err := proc_exec(
		os.Process_Desc{
			command = {tar_bin, "-xzf", archive_path, "-C", staging_dir, CUA_DRIVER_BINARY_NAME},
		},
		context.temp_allocator,
	)
	if len(tar_stderr) > 0 {
		cua_append_log(s, string(tar_stderr))
	}
	staged_bin := fmt.tprintf("%s/%s", staging_dir, CUA_DRIVER_BINARY_NAME)
	if tar_err != nil || !tar_st.exited || tar_st.exit_code != 0 {
		cua_set_error(s, "Could not extract cua-driver from the downloaded archive.")
		return false
	}

	// Reject symlinks or non-regular files extracted from archive
	lst, lerr := os.lstat(staged_bin, context.temp_allocator)
	if lerr != nil || lst.type != .Regular {
		cua_set_error(s, "The downloaded archive did not contain a valid cua-driver binary.")
		return false
	}

	// 4. Verify Developer ID code signature on macOS
	s.download_progress = 0.82
	if !effective.skip_codesign && len(effective.expected_team_id) > 0 {
		if !cua_verify_codesign(staged_bin, effective.expected_team_id) {
			cua_set_error(s, "The downloaded driver isn't signed by Diri's release key, so Diri didn't use it.")
			return false
		}
		cua_append_log(s, fmt.tprintf("==> signed by %s\n", effective.expected_team_id))
	}

	// 5. Enforce owner-only executable permissions (0700)
	if cerr := os.chmod(staged_bin, os.perm_number(0o700)); cerr != nil {
		cua_set_error(s, "Could not set executable permissions (0700) on cua-driver.")
		return false
	}

	// 6. Verify binary executes and meets minimum version
	s.download_progress = 0.90
	detected_ver := effective.expected_version
	if !effective.skip_version_check {
		vst, vout, _, verr := proc_exec(
			os.Process_Desc{
				command = {staged_bin, "--version"},
			},
			context.temp_allocator,
		)
		if verr != nil || !vst.exited || vst.exit_code != 0 {
			cua_set_error(s, "The downloaded driver doesn't run on this " + MACHINE_EN + ".")
			return false
		}
		parsed_ver, pok := computer_use_parse_version(string(vout))
		if !pok {
			cua_set_error(s, "Could not parse downloaded cua-driver version.")
			return false
		}
		if computer_use_version_older_than(parsed_ver, effective.expected_version) {
			cua_set_error(s, fmt.tprintf("This version (%s) is too old. Diri needs %s or newer.", parsed_ver, effective.expected_version))
			return false
		}
		detected_ver = parsed_ver
		cua_append_log(s, fmt.tprintf("==> cua-driver %s\n", parsed_ver))
	}

	// 7. Atomic rename into `<install_dir>/cua-driver`
	final_bin := fmt.tprintf("%s/%s", install_dir, CUA_DRIVER_BINARY_NAME)
	if rerr := os.rename(staged_bin, final_bin); rerr != nil {
		cua_set_error(s, "Could not atomically install cua-driver into ~/.diri-odin/bin.")
		return false
	}

	s.binary_path_len = cua_copy_into(s.binary_path_buf[:], final_bin)
	s.version_len = cua_copy_into(s.version_buf[:], detected_ver)
	s.outdated = computer_use_version_older_than(detected_ver, computer_use_tested_version(s))
	s.download_progress = 1.0
	s.install_in_flight = false
	s.error_len = 0
	s.status = .Ready
	cua_append_log(s, fmt.tprintf("==> installed %s\n", final_bin))
	return true
}

// ── Universal MCP Config Generator (ALL Agents: Claude/Codex/Agy/Pi/OpenCode) ─

computer_use_agent_from_name :: proc(name: string) -> (Computer_Use_Agent, bool) {
	switch strings.to_lower(strings.trim_space(name), context.temp_allocator) {
	case "claude", "claude-code", "claude_code":
		return .Claude, true
	case "codex":
		return .Codex, true
	case "agy", "antigravity", "gemini":
		return .Agy, true
	case "pi":
		return .Pi, true
	case "opencode", "open-code", "open_code":
		return .OpenCode, true
	}
	return .Claude, false
}

@(private = "file")
cua_write_json_escaped :: proc(sb: ^strings.Builder, s: string) {
	strings.write_byte(sb, '"')
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		switch b {
		case '"':  strings.write_string(sb, `\"`)
		case '\\': strings.write_string(sb, `\\`)
		case '\n': strings.write_string(sb, `\n`)
		case '\r': strings.write_string(sb, `\r`)
		case '\t': strings.write_string(sb, `\t`)
		case:
			if b < 0x20 {
				fmt.sbprintf(sb, "\\u%04x", b)
			} else {
				strings.write_byte(sb, b)
			}
		}
	}
	strings.write_byte(sb, '"')
}

// Generates the standalone JSON MCP server entry object for `diri-computer-use`
// (`cua-driver mcp` over stdio with Diri's embedded/no-telemetry environment).
computer_use_mcp_entry_json :: proc(
	binary_path: string,
	allocator := context.allocator,
	tint := "", // agent cursor colour, cua_tint_for_agent ("" = cursor's neutral colour)
) -> (string, bool) {
	trimmed := strings.trim_space(binary_path)
	if len(trimmed) == 0 do return "", false

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"type":"stdio","command":`)
	cua_write_json_escaped(&sb, trimmed)
	strings.write_string(&sb, `,"args":["mcp"],"env":{"CUA_DRIVER_EMBEDDED":"1","CUA_DRIVER_RS_TELEMETRY_ENABLED":"0","CUA_DRIVER_HOST_BUNDLE_ID":`)
	cua_write_json_escaped(&sb, CUA_HOST_BUNDLE_ID)
	if len(tint) > 0 {
		strings.write_string(&sb, `,"` + CUA_TINT_ENV + `":`)
		cua_write_json_escaped(&sb, tint)
	}
	strings.write_string(&sb, `}}`)
	return strings.to_string(sb), true
}

// Generates a complete agent-specific MCP configuration JSON document so ALL
// agents (`claude`, `codex`, `agy`, `pi`, `opencode`) receive Diri Computer Use
// tools automatically when enabled.
// Optionally includes Diri's loopback HTTP MCP Hub (`diri`) when `hub_url` is set.
computer_use_mcp_config_json :: proc(
	binary_path: string,
	agent: Computer_Use_Agent,
	hub_url := "",
	bearer_token := "",
	allocator := context.allocator,
) -> (string, bool) {
	trimmed := strings.trim_space(binary_path)
	if len(trimmed) == 0 do return "", false

	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	switch agent {
	case .OpenCode:
		// OpenCode `opencode.json` schema: {"mcp": {"diri-computer-use": {"type":"local","command":[bin,"mcp"],"enabled":true,"environment":{...}}}}
		strings.write_string(&sb, `{"mcp":{`)
		if len(hub_url) > 0 {
			strings.write_string(&sb, `"diri":{"type":"remote","url":`)
			cua_write_json_escaped(&sb, hub_url)
			if len(bearer_token) > 0 {
				strings.write_string(&sb, `,"headers":{"Authorization":`)
				cua_write_json_escaped(&sb, fmt.tprintf("Bearer %s", bearer_token))
				strings.write_byte(&sb, '}')
			}
			strings.write_string(&sb, `,"enabled":true},`)
		}
		strings.write_byte(&sb, '"')
		strings.write_string(&sb, CUA_MCP_SERVER_NAME)
		strings.write_string(&sb, `":{"type":"local","command":[`)
		cua_write_json_escaped(&sb, trimmed)
		strings.write_string(&sb, `,"mcp"],"enabled":true,"environment":{"CUA_DRIVER_EMBEDDED":"1","CUA_DRIVER_RS_TELEMETRY_ENABLED":"0","CUA_DRIVER_HOST_BUNDLE_ID":`)
		cua_write_json_escaped(&sb, CUA_HOST_BUNDLE_ID)
		strings.write_string(&sb, `}}`)
		strings.write_string(&sb, `}}`)

	case .Claude, .Codex, .Agy, .Pi:
		// Standard `mcpServers` schema used by Claude (`--mcp-config`), Codex, Antigravity (`agy`), and Pi.
		entry, ok := computer_use_mcp_entry_json(trimmed, context.temp_allocator, cua_tint_for_agent(agent))
		if !ok {
			strings.builder_destroy(&sb)
			return "", false
		}
		strings.write_string(&sb, `{"mcpServers":{`)
		if len(hub_url) > 0 {
			strings.write_string(&sb, `"diri":{"type":"http","url":`)
			cua_write_json_escaped(&sb, hub_url)
			if len(bearer_token) > 0 {
				strings.write_string(&sb, `,"headers":{"Authorization":`)
				cua_write_json_escaped(&sb, fmt.tprintf("Bearer %s", bearer_token))
				strings.write_byte(&sb, '}')
			}
			strings.write_string(&sb, `},`)
		}
		strings.write_byte(&sb, '"')
		strings.write_string(&sb, CUA_MCP_SERVER_NAME)
		strings.write_string(&sb, `":`)
		strings.write_string(&sb, entry)
		strings.write_string(&sb, `}}`)
	}

	return strings.to_string(sb), true
}

// Builds Codex CLI `-c` inline TOML override arguments so Codex gets
// `diri-computer-use` without modifying `~/.codex/config.toml`.
computer_use_codex_cli_flags :: proc(
	binary_path: string,
	allocator := context.allocator,
	session_id := "",
	sock_path := "",
	title := "",
	agent_name := "Codex",
	fast_worker := false,
) -> ([dynamic]string, bool) {
	trimmed := strings.trim_space(binary_path)
	if len(trimmed) == 0 do return nil, false

	cmd_sb: strings.Builder
	strings.builder_init(&cmd_sb, context.temp_allocator)
	strings.write_string(&cmd_sb, `mcp_servers.diri_computer_use.command=`)
	cua_write_json_escaped(&cmd_sb, trimmed)

	env_sb: strings.Builder
	strings.builder_init(&env_sb, context.temp_allocator)
	strings.write_string(&env_sb, `mcp_servers.diri_computer_use.env={CUA_DRIVER_EMBEDDED="1",CUA_DRIVER_RS_TELEMETRY_ENABLED="0",CUA_DRIVER_HOST_BUNDLE_ID=`)
	cua_write_json_escaped(&env_sb, CUA_HOST_BUNDLE_ID)
	label := strings.trim_space(title)
	if len(label) > 40 do label = fmt.tprintf("%s…", label[:39])
	extra_env := [5][2]string{
		{"DIRI_SESSION_ID", session_id},
		{"DIRI_SOCKET", sock_path},
		{"DIRI_CUA_LABEL", label},
		{"DIRI_CUA_AGENT", agent_name},
		{"DIRI_CUA_FAST_WORKER", fast_worker ? "1" : ""},
	}
	for kv in extra_env {
		if len(kv[1]) == 0 do continue
		strings.write_byte(&env_sb, ',')
		strings.write_string(&env_sb, kv[0])
		strings.write_byte(&env_sb, '=')
		cua_write_json_escaped(&env_sb, kv[1])
	}
	strings.write_byte(&env_sb, '}')

	out := make([dynamic]string, 0, 6, allocator)
	append(&out, strings.clone("-c", allocator))
	append(&out, strings.clone(strings.to_string(cmd_sb), allocator))
	append(&out, strings.clone("-c", allocator))
	append(&out, strings.clone(`mcp_servers.diri_computer_use.args=["mcp"]`, allocator))
	append(&out, strings.clone("-c", allocator))
	append(&out, strings.clone(strings.to_string(env_sb), allocator))
	return out, true
}

computer_use_status_text :: proc(s: ^Computer_Use_State, buf: []u8) -> string {
	if s == nil do return ""
	switch s.status {
	case .Not_Installed:
		return fmt.bprintf(buf, "Lets agents use apps on this " + MACHINE_EN)
	case .Downloading:
		pct := int(s.download_progress * 100.0 + 0.5)
		if pct < 0 do pct = 0
		if pct > 100 do pct = 100
		return fmt.bprintf(buf, "Installing… %d%%", pct)
	case .Ready:
		when ODIN_OS == .Darwin {
			if s.accessibility == .Denied || s.screen_recording == .Denied {
				return fmt.bprintf(buf, "Needs Accessibility and Screen Recording access")
			}
		}
		return fmt.bprintf(buf, "Agents can use apps on this " + MACHINE_EN)
	case .Error:
		err := computer_use_error(s)
		if len(err) > 0 do return fmt.bprintf(buf, "%s", err)
		return fmt.bprintf(buf, "Couldn't install")
	}
	return ""
}

// ═════════════════════════════════════════════════════════════════════════════
// UNIT TESTS (Verified with Odin tracking allocator -> zero memory leaks!)
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_computer_use_version_and_grants_parsing :: proc(t: ^testing.T) {
	v1, ok1 := computer_use_parse_version("cua-driver 0.53.1\n")
	testing.expect(t, ok1, "must parse standard cua-driver --version")
	testing.expect_value(t, v1, "0.53.1")

	v2, ok2 := computer_use_parse_version("v0.54.0-diri")
	testing.expect(t, ok2, "must parse v-prefixed version")
	testing.expect_value(t, v2, "0.54.0-diri")

	_, ok_bad := computer_use_parse_version("error: failed")
	testing.expect(t, !ok_bad, "must reject non-numeric version")

	testing.expect(t, computer_use_version_older_than("0.38.4", "0.53.1"))
	testing.expect(t, !computer_use_version_older_than("0.53.1", "0.53.1"))
	testing.expect(t, !computer_use_version_older_than("0.54.0", "0.53.1"))
	testing.expect(t, computer_use_version_older_than("0.9.9", "0.10.0"))

	ax1, sr1, gok1 := computer_use_parse_grants_json(`{"accessibility":true,"screen_recording":false}`)
	testing.expect(t, gok1, "must parse top-level grants JSON")
	testing.expect_value(t, ax1, Permission_Grant.Granted)
	testing.expect_value(t, sr1, Permission_Grant.Denied)

	ax2, sr2, gok2 := computer_use_parse_grants_json(`{"structuredContent":{"accessibility":true,"screen_recording":true}}`)
	testing.expect(t, gok2, "must parse MCP structuredContent grants JSON")
	testing.expect_value(t, ax2, Permission_Grant.Granted)
	testing.expect_value(t, sr2, Permission_Grant.Granted)

	_, _, gok_bad := computer_use_parse_grants_json(`{"not":"grants"}`)
	testing.expect(t, !gok_bad, "invalid grants JSON must fail")

	tools_out := "Cua Driver 0.53.1\n  click: Click an element\n  screenshot: Capture window\n  type: Type text\n"
	testing.expect_value(t, computer_use_parse_tool_count(tools_out), 3)
}

@(test)
test_computer_use_mcp_config_all_agents :: proc(t: ^testing.T) {
	bin_path := `/Users/test user/.diri-odin/bin/cua-driver`

	entry, eok := computer_use_mcp_entry_json(bin_path)
	defer delete(entry)
	testing.expect(t, eok, "entry JSON must build")

	parsed_entry, perr := json.parse(transmute([]u8)entry)
	testing.expect(t, perr == nil, "entry JSON must be valid JSON")
	defer json.destroy_value(parsed_entry)
	entry_obj := parsed_entry.(json.Object)
	testing.expect_value(t, entry_obj["type"].(json.String), "stdio")
	testing.expect_value(t, entry_obj["command"].(json.String), bin_path)

	// Verify all 5 agents produce valid JSON containing the escaped cua-driver path
	agents := [5]Computer_Use_Agent{.Claude, .Codex, .Agy, .Pi, .OpenCode}
	for ag in agents {
		cfg_json, cok := computer_use_mcp_config_json(bin_path, ag, "http://127.0.0.1:4321/mcp", "tok_abc")
		testing.expect(t, cok, "agent MCP config must build")
		parsed, err := json.parse(transmute([]u8)cfg_json)
		testing.expect(t, err == nil, "agent MCP config must parse as valid JSON")
		root := parsed.(json.Object)
		if ag == .OpenCode {
			mcp := root["mcp"].(json.Object)
			cua := mcp[CUA_MCP_SERVER_NAME].(json.Object)
			testing.expect_value(t, cua["type"].(json.String), "local")
			cmd_arr := cua["command"].(json.Array)
			testing.expect_value(t, cmd_arr[0].(json.String), bin_path)
			testing.expect_value(t, cmd_arr[1].(json.String), "mcp")
		} else {
			servers := root["mcpServers"].(json.Object)
			cua := servers[CUA_MCP_SERVER_NAME].(json.Object)
			testing.expect_value(t, cua["command"].(json.String), bin_path)
			diri_hub := servers["diri"].(json.Object)
			testing.expect_value(t, diri_hub["url"].(json.String), "http://127.0.0.1:4321/mcp")
		}
		json.destroy_value(parsed)
		delete(cfg_json)
	}

	// Verify Codex inline `-c` flags (including per-session lane env wiring)
	flags, fok := computer_use_codex_cli_flags(bin_path, session_id = "thr_42", sock_path = "/tmp/diri.sock", title = "Check PR", agent_name = "Codex")
	testing.expect(t, fok, "codex CLI flags must build")
	defer {
		for f in flags do delete(f)
		delete(flags)
	}
	testing.expect_value(t, len(flags), 6)
	testing.expect_value(t, flags[0], "-c")
	testing.expect(t, strings.contains(flags[1], bin_path), "codex flag must contain binary path")
	joined_flags := strings.join(flags[:], " ", context.temp_allocator)
	testing.expect(t, strings.contains(joined_flags, "DIRI_SESSION_ID=\"thr_42\""), joined_flags)
	testing.expect(t, strings.contains(joined_flags, "DIRI_SOCKET=\"/tmp/diri.sock\""), joined_flags)
	testing.expect(t, strings.contains(joined_flags, "DIRI_CUA_LABEL=\"Check PR\""), joined_flags)
	testing.expect(t, strings.contains(joined_flags, "DIRI_CUA_AGENT=\"Codex\""), joined_flags)

	// Agent string lookup
	a1, aok1 := computer_use_agent_from_name("OpenCode")
	testing.expect(t, aok1 && a1 == .OpenCode)
	a2, aok2 := computer_use_agent_from_name("agy")
	testing.expect(t, aok2 && a2 == .Agy)
	_, aok_bad := computer_use_agent_from_name("unknown-agent")
	testing.expect(t, !aok_bad)
}

@(test)
test_computer_use_atomic_download_and_sha256_verification :: proc(t: ^testing.T) {
	// Test pure SHA-256 vector: sha256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
	hex_buf: [64]u8
	testing.expect_value(
		t,
		computer_use_sha256_bytes(transmute([]u8)string("abc"), &hex_buf),
		"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
	)

	// Build a real deterministic .tar.gz fixture containing a fake executable `cua-driver`
	root := fmt.tprintf("/tmp/diri-cua-test-%d-%x", os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
	defer {
		_ = os.remove_all(root)
	}
	src_dir := fmt.tprintf("%s/src", root)
	bin_dir := fmt.tprintf("%s/bin", root)
	_ = os.make_directory_all(src_dir, os.perm_number(0o700))

	fake_bin := fmt.tprintf("%s/cua-driver", src_dir)
	script := "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"cua-driver 0.53.1\"; exit 0; fi\nif [ \"$1\" = \"list-tools\" ]; then printf \"click: Click\\nscreenshot: Snap\\n\"; exit 0; fi\nif [ \"$1\" = \"call\" ]; then echo '{\"accessibility\":true,\"screen_recording\":false}'; exit 0; fi\nexit 0\n"
	werr := os.write_entire_file(fake_bin, transmute([]u8)script)
	testing.expect(t, werr == nil, "write fake cua-driver")
	_ = os.chmod(fake_bin, os.perm_number(0o700))

	archive := fmt.tprintf("%s/cua-driver.tar.gz", root)
	tar_bin := "/usr/bin/tar" when ODIN_OS == .Darwin else "tar"
	tst, _, _, terr := proc_exec(
		os.Process_Desc{
			command = {tar_bin, "-czf", archive, "-C", src_dir, "cua-driver"},
		},
		context.temp_allocator,
	)
	testing.expect(t, terr == nil && tst.exited && tst.exit_code == 0, "create fixture tar.gz")

	archive_sha_buf: [64]u8
	archive_sha, sha_ok := computer_use_sha256_file(archive, &archive_sha_buf)
	testing.expect(t, sha_ok, "compute fixture archive sha256")

	state: Computer_Use_State
	computer_use_init(&state, true)
	testing.expect_value(t, state.status, Computer_Use_Status.Not_Installed)

	// 1. Corrupt SHA-256 must fail closed and install nothing!
	bad_cfg := Computer_Use_Download_Config{
		url              = fmt.tprintf("file://%s", archive),
		sha256           = "0000000000000000000000000000000000000000000000000000000000000000",
		expected_version = "0.53.1",
		install_dir      = bin_dir,
		skip_codesign    = true,
	}
	ok_bad := computer_use_download_blocking(&state, bad_cfg)
	testing.expect(t, !ok_bad, "mismatched SHA-256 must fail closed")
	testing.expect_value(t, state.status, Computer_Use_Status.Error)
	testing.expect(t, !os.exists(fmt.tprintf("%s/cua-driver", bin_dir)), "failed install must not leave binary")

	// 2. Valid SHA-256 atomically installs into bin_dir/cua-driver with mode 0700!
	good_cfg := Computer_Use_Download_Config{
		url              = fmt.tprintf("file://%s", archive),
		sha256           = archive_sha,
		expected_version = "0.53.1",
		install_dir      = bin_dir,
		skip_codesign    = true,
	}
	ok_good := computer_use_download_blocking(&state, good_cfg)
	testing.expect(t, ok_good, "valid archive install must succeed")
	testing.expect_value(t, state.status, Computer_Use_Status.Ready)
	testing.expect_value(t, computer_use_version(&state), "0.53.1")
	testing.expect(t, !state.outdated, "0.53.1 must not be marked outdated")

	installed_bin := fmt.tprintf("%s/cua-driver", bin_dir)
	testing.expect_value(t, computer_use_binary_path(&state), installed_bin)
	testing.expect(t, os.exists(installed_bin), "installed binary must exist")

	// Verify staging directory was cleaned up (only cua-driver remains in bin_dir)
	entries, derr := os.read_all_directory_by_path(bin_dir, context.temp_allocator)
	testing.expect(t, derr == nil && len(entries) == 1, "nonce staging dir must be removed after atomic rename")

	// 3. Probe installed fake driver -> reads version, tool count, and permission grants
	probed := computer_use_probe_blocking(&state, bin_dir)
	testing.expect(t, probed, "probe must succeed")
	testing.expect_value(t, state.tool_count, 2)
	testing.expect_value(t, state.accessibility, Permission_Grant.Granted)
	testing.expect_value(t, state.screen_recording, Permission_Grant.Denied)

	sbuf: [128]u8
	when ODIN_OS == .Darwin {
		testing.expect_value(t, computer_use_status_text(&state, sbuf[:]), "Needs Accessibility and Screen Recording access")
	} else {
		testing.expect_value(t, computer_use_status_text(&state, sbuf[:]), "Agents can use apps on this computer")
	}
}

@(test)
test_computer_use_download_refused_on_non_macos :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin {
		defer free_all(context.temp_allocator)
		bin_dir := fmt.tprintf("%s/diri-cua-nodl-%d", TEST_TMP, os.get_pid())
		defer _ = os.remove_all(bin_dir)

		state: Computer_Use_State
		computer_use_init(&state, true)
		cfg := computer_use_default_download_config()
		cfg.install_dir = bin_dir

		testing.expect(t, !computer_use_download_blocking(&state, cfg), "default macOS archive download must be refused on non-macOS")
		testing.expect_value(t, state.status, Computer_Use_Status.Error)
		testing.expect(t, !os.exists(bin_dir), "refused download must not create install dir")

		state2: Computer_Use_State
		computer_use_init(&state2, true)
		testing.expect(t, !computer_use_download_blocking(&state2, Computer_Use_Download_Config{install_dir = bin_dir}), "empty config download must be refused on non-macOS")
		testing.expect_value(t, state2.status, Computer_Use_Status.Error)

		app := new(App_State)
		defer free(app)
		app.computer_use.status = .Not_Installed
		testing.expect_value(t, settings_cua_action(app), "")
		app.computer_use.status = .Error
		testing.expect_value(t, settings_cua_action(app), "")
	}
}

@(test)
test_computer_use_native_diri_cua_discovery_and_probe :: proc(t: ^testing.T) {
	// Verify native `diri-cua` binary in an install_dir takes precedence and probes cleanly
	root := fmt.tprintf("/tmp/diri-native-cua-test-%d-%x", os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
	defer _ = os.remove_all(root)
	_ = os.make_directory_all(root, os.perm_number(0o700))

	native_bin := fmt.tprintf("%s/diri-cua", root)
	script := "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"diri-cua 0.1.0\"; exit 0; fi\nif [ \"$1\" = \"list-tools\" ]; then printf \"Diri CUA 0.1.0\\n  cua_list_surfaces: List\\n  cua_observe: Observe\\n  cua_act: Act\\n  cua_run_task: Run\\n  cua_lease: Lease\\n  check_permissions: Perms\\n\"; exit 0; fi\nif [ \"$1\" = \"call\" ]; then echo '{\"accessibility\":true,\"screen_recording\":true,\"rss_mb\":2.6}'; exit 0; fi\nexit 0\n"
	testing.expect(t, os.write_entire_file(native_bin, transmute([]u8)script) == nil)
	_ = os.chmod(native_bin, os.perm_number(0o700))

	found_path, ok := computer_use_discover_binary(root)
	testing.expect(t, ok && computer_use_is_native_binary(found_path), "native diri-cua must be discovered first")
	testing.expect_value(t, found_path, native_bin)

	state: Computer_Use_State
	computer_use_init(&state, true)
	testing.expect(t, computer_use_probe_blocking(&state, root), "native diri-cua probe must succeed")
	testing.expect_value(t, state.status, Computer_Use_Status.Ready)
	testing.expect_value(t, computer_use_version(&state), "0.1.0")
	testing.expect(t, !state.outdated, "native diri-cua 0.1.0 must not be flagged outdated")
	testing.expect_value(t, state.tool_count, 6)
	testing.expect_value(t, state.accessibility, Permission_Grant.Granted)
	testing.expect_value(t, state.screen_recording, Permission_Grant.Granted)
}
