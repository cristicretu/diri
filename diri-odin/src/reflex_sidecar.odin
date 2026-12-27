package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// OPTIONAL REFLEX SIDECAR INTEGRATION SEAM (`diri-reflex`)
//
// Clean OS-process IPC boundary between Apache-2.0 Diri and the optional signed
// proprietary `diri-reflex` macOS sidecar binary:
// - Discovers `~/.diri-odin/bin/diri-reflex` (or `DIRI_REFLEX_BIN` override).
// - Downloads official releases via SHA-256 verification + strict Apple
//   Developer ID signature check (Team ID `A56RVNJ69X`, Hardened Runtime) +
//   nonce staging + atomic rename, matching `computer_use.odin`.
// - Downloads optional W8A16 INT8 model packs into `~/.diri-odin/models/ane-grounder`
//   with SHA-256 verification and atomic staging.
// - Speaks standard newline-delimited JSON-RPC 2.0 over `~/.diri-odin/reflex.sock`.
// - Falls back gracefully when `diri-reflex` is not installed or on non-macOS hosts.
// ═════════════════════════════════════════════════════════════════════════════

REFLEX_BINARY_NAME         :: "diri-reflex"
REFLEX_TESTED_VERSION      :: "0.5.0"
REFLEX_TEAM_ID             :: CUA_DRIVER_TEAM_ID // "A56RVNJ69X"
REFLEX_SOCKET_NAME         :: "reflex.sock"
REFLEX_MODEL_REL_DIR       :: "models/ane-grounder"
REFLEX_DOWNLOAD_TIMEOUT_S  :: "300"
REFLEX_IDLE_UNLOAD_S       :: "300"

// Pinned GitHub Releases ($0 forever) URLs & SHA-256 checksums for the Developer ID signed
// macOS Apple Silicon binary and W8A16 INT8 (vision + text) model pack.
// Overridable via `DIRI_REFLEX_*` env vars for staging/local verification.
REFLEX_ARCHIVE_URL         :: "https://github.com/cristicretu/diri-reflex-releases/releases/download/v0.5.0/diri-reflex-0.5.0-darwin-arm64.tar.gz"
REFLEX_ARCHIVE_SHA256      :: "fb2a6ad576a62737e579ea35cbce7680243993f40fefcd9ca33d967fe1cc40b7"
REFLEX_ARCHIVE_BYTES       :: i64(278_100)
REFLEX_MODEL_URL           :: "https://github.com/cristicretu/diri-reflex-releases/releases/download/v0.5.0/diri-reflex-models-w8a16-v0.5.0.tar.gz"
REFLEX_MODEL_SHA256        :: "77233b3ea1419e277411371478a853815109a9a79a5583ec1eff5ac8995d6184"
REFLEX_MODEL_BYTES         :: i64(265_271_414)

@(private = "file")
g_reflex_live_pct: i32 = 0

reflex_sidecar_live_progress_pct :: proc() -> int {
	return int(sync.atomic_load(&g_reflex_live_pct))
}

@(private = "file")
reflex_set_live_pct :: proc(pct: int, on_tick: proc() = nil) {
	clamped := i32(clamp(pct, 0, 100))
	prev := sync.atomic_exchange(&g_reflex_live_pct, clamped)
	if clamped != prev && on_tick != nil {
		on_tick()
	}
}

Reflex_Sidecar_Status :: enum {
	Not_Installed,
	Unsupported,
	Downloading,
	Ready,
	Error,
}

Reflex_Download_Config :: struct {
	url:                string,
	sha256:             string,
	expected_team_id:   string, // Defaults to REFLEX_TEAM_ID unless skip_codesign is true
	expected_version:   string, // Minimum accepted version (default: REFLEX_TESTED_VERSION)
	install_dir:        string, // Target bin dir (default: ~/.diri-odin/bin)
	skip_codesign:      bool,
	skip_version_check: bool,
}

Reflex_Model_Download_Config :: struct {
	url:         string,
	sha256:      string,
	models_dir:  string, // Target dir (default: ~/.diri-odin/models/ane-grounder)
}

Reflex_Sidecar_State :: struct {
	status:            Reflex_Sidecar_Status,
	binary_path_buf:   [512]u8,
	binary_path_len:   int,
	version_buf:       [64]u8,
	version_len:       int,
	model_installed:   bool,
	outdated:          bool,
	download_progress: f32,
	error_buf:         [256]u8,
	error_len:         int,
	install_in_flight: bool,
}

@(private = "file")
reflex_copy_buf :: proc(dst: []u8, src: string) -> int {
	n := min(len(src), len(dst))
	if n > 0 do copy(dst[:n], src[:n])
	return n
}

@(private = "file")
reflex_set_error :: proc(s: ^Reflex_Sidecar_State, msg: string) {
	if s == nil do return
	s.error_len = reflex_copy_buf(s.error_buf[:], msg)
	s.status = .Error
	s.install_in_flight = false
	s.download_progress = 0
}

reflex_sidecar_binary_path :: proc(s: ^Reflex_Sidecar_State) -> string {
	if s == nil || s.binary_path_len <= 0 do return ""
	return string(s.binary_path_buf[:s.binary_path_len])
}

reflex_sidecar_version :: proc(s: ^Reflex_Sidecar_State) -> string {
	if s == nil || s.version_len <= 0 do return ""
	return string(s.version_buf[:s.version_len])
}

reflex_sidecar_error :: proc(s: ^Reflex_Sidecar_State) -> string {
	if s == nil || s.error_len <= 0 do return ""
	return string(s.error_buf[:s.error_len])
}

reflex_default_socket_path :: proc(allocator := context.allocator) -> string {
	base := diri_data_dir(context.temp_allocator)
	if len(base) == 0 do return ""
	return fmt.aprintf("%s/%s", base, REFLEX_SOCKET_NAME, allocator = allocator)
}

reflex_default_model_dir :: proc(allocator := context.allocator) -> string {
	base := diri_data_dir(context.temp_allocator)
	if len(base) == 0 do return ""
	return fmt.aprintf("%s/%s", base, REFLEX_MODEL_REL_DIR, allocator = allocator)
}

reflex_sidecar_supported :: proc() -> bool {
	return ODIN_OS == .Darwin && ODIN_ARCH == .arm64
}

reflex_sidecar_init :: proc(s: ^Reflex_Sidecar_State) {
	if s == nil do return
	s^ = Reflex_Sidecar_State{}
	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
		s.status = .Not_Installed
	} else {
		s.status = .Unsupported
	}
}

@(private = "file")
reflex_is_exec_file :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	st, err := os.stat(path, context.temp_allocator)
	if err != nil || st.type != .Regular do return false
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		mode := transmute(u32)st.mode
		return (mode & 0o111) != 0
	} else {
		return true
	}
}

// Discovers the optional `diri-reflex` binary without spawning subprocesses.
// Returns `("", false)` gracefully when not installed or unsupported.
reflex_sidecar_discover_binary :: proc(install_dir := "", allocator := context.temp_allocator) -> (string, bool) {
	if len(install_dir) > 0 {
		base := strings.trim_right(install_dir, "/")
		cand := fmt.tprintf("%s/%s", base, REFLEX_BINARY_NAME)
		if reflex_is_exec_file(cand) {
			return strings.clone(cand, allocator), true
		}
		return "", false
	}

	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return "", false
	} else {
		if env_bin := os.get_env("DIRI_REFLEX_BIN", context.temp_allocator); len(env_bin) > 0 {
			if reflex_is_exec_file(env_bin) {
				return strings.clone(env_bin, allocator), true
			}
		}

		bin_dir := computer_use_default_bin_dir(context.temp_allocator)
		if len(bin_dir) > 0 {
			cand := fmt.tprintf("%s/%s", bin_dir, REFLEX_BINARY_NAME)
			if reflex_is_exec_file(cand) {
				return strings.clone(cand, allocator), true
			}
		}

		exe_buf: [4096]u8
		if n := diri_exe_path(raw_data(exe_buf[:]), i32(len(exe_buf))); n > 0 {
			exe := string(exe_buf[:n])
			if slash := strings.last_index_byte(exe, '/'); slash > 0 {
				exe_dir := exe[:slash]
				bundled := [2]string{
					fmt.tprintf("%s/cua/%s", exe_dir, REFLEX_BINARY_NAME),
					fmt.tprintf("%s/../Resources/cua/%s", exe_dir, REFLEX_BINARY_NAME),
				}
				for cand in bundled {
					if reflex_is_exec_file(cand) {
						return strings.clone(cand, allocator), true
					}
				}
			}
		}
		return "", false
	}
}

reflex_models_present :: proc(model_dir := "") -> bool {
	dir := strings.trim_right(model_dir, "/")
	if len(dir) == 0 {
		dir = reflex_default_model_dir(context.temp_allocator)
	}
	if len(dir) == 0 do return false

	vocab := fmt.tprintf("%s/vocab.tsv", dir)
	if !os.exists(vocab) do return false

	vis_int8 := fmt.tprintf("%s/diri_ane_vision_int8.mlmodelc", dir)
	vis_fp16 := fmt.tprintf("%s/diri_ane_vision.mlmodelc", dir)
	txt_int8 := fmt.tprintf("%s/diri_ane_text_int8.mlmodelc", dir)
	txt_fp16 := fmt.tprintf("%s/diri_ane_text.mlmodelc", dir)
	has_vis := os.is_dir(vis_int8) || os.is_dir(vis_fp16)
	has_txt := os.is_dir(txt_int8) || os.is_dir(txt_fp16)
	return has_vis && has_txt
}

// Fast UI-thread-safe local refresh (zero subprocess forks).
reflex_sidecar_refresh_local :: proc(s: ^Reflex_Sidecar_State, install_dir := "", model_dir := "") {
	if s == nil || s.install_in_flight do return
	s.model_installed = reflex_models_present(model_dir)
	bin, ok := reflex_sidecar_discover_binary(install_dir, context.temp_allocator)
	if ok {
		s.binary_path_len = reflex_copy_buf(s.binary_path_buf[:], bin)
		if s.status == .Not_Installed || s.status == .Unsupported {
			s.status = .Ready
		}
	} else {
		s.binary_path_len = 0
		s.version_len = 0
		s.outdated = false
		if s.status != .Error {
			when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
				s.status = .Not_Installed
			} else {
				s.status = .Unsupported
			}
		}
	}
}

@(private = "file")
reflex_hex_eq_ci :: proc(a, b: string) -> bool {
	if len(a) != len(b) || len(a) == 0 do return false
	for i := 0; i < len(a); i += 1 {
		ca, cb := a[i], b[i]
		if ca >= 'A' && ca <= 'Z' do ca += 32
		if cb >= 'A' && cb <= 'Z' do cb += 32
		if ca != cb do return false
	}
	return true
}

@(private = "file")
reflex_url_allowed :: proc(url: string) -> bool {
	if strings.has_prefix(url, "https://") do return true
	if strings.has_prefix(url, "file://") do return true
	if strings.has_prefix(url, "http://127.0.0.1") || strings.has_prefix(url, "http://localhost") {
		return true
	}
	return false
}

@(private = "file")
reflex_ensure_dir_0700 :: proc(dir: string) -> bool {
	if len(dir) == 0 do return false
	if err := os.make_directory_all(dir, os.perm_number(0o700)); err != nil && !os.is_dir(dir) {
		return false
	}
	_ = os.chmod(dir, os.perm_number(0o700))
	return os.is_dir(dir)
}

@(private = "file")
reflex_verify_codesign_strict :: proc(binary_path: string, expected_team_id: string) -> bool {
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
				command = {"/usr/bin/codesign", "-dv", "--verbose=4", binary_path},
			},
			context.temp_allocator,
		)
		if err2 != nil || !st2.exited || st2.exit_code != 0 {
			return false
		}

		team_ok := false
		runtime_ok := false
		rem := string(stderr2)
		for line in strings.split_lines_iterator(&rem) {
			t := strings.trim_space(line)
			if strings.has_prefix(t, "TeamIdentifier=") {
				team := strings.trim_space(t[len("TeamIdentifier="):])
				if team == expected_team_id do team_ok = true
			}
			if strings.contains(t, "flags=0x10000(runtime)") {
				runtime_ok = true
			}
		}
		return team_ok && runtime_ok
	}
}

reflex_models_int8_complete :: proc(model_dir := "") -> bool {
	dir := strings.trim_right(model_dir, "/")
	if len(dir) == 0 {
		dir = reflex_default_model_dir(context.temp_allocator)
	}
	if len(dir) == 0 do return false
	return os.exists(fmt.tprintf("%s/vocab.tsv", dir)) &&
		os.is_dir(fmt.tprintf("%s/diri_ane_vision_int8.mlmodelc", dir)) &&
		os.is_dir(fmt.tprintf("%s/diri_ane_text_int8.mlmodelc", dir))
}

// Background-safe version check: probes `diri-reflex --version` so Settings can
// show a 1-click Update button when a newer signed sidecar is pinned.
reflex_sidecar_probe_outdated :: proc(s: ^Reflex_Sidecar_State) {
	if s == nil do return
	bin := reflex_sidecar_binary_path(s)
	if len(bin) == 0 do return
	vst, vout, _, verr := proc_exec(os.Process_Desc{command = {bin, "--version"}}, context.temp_allocator)
	if verr != nil || !vst.exited || vst.exit_code != 0 do return
	ver, ok := computer_use_parse_version(string(vout))
	if !ok do return
	s.version_len = reflex_copy_buf(s.version_buf[:], ver)
	s.outdated = computer_use_version_older_than(ver, REFLEX_TESTED_VERSION)
}

@(private = "file")
Reflex_Dl_Watch :: struct {
	path:           string,
	expected_bytes: i64,
	pct_base:       int,
	pct_span:       int,
	done:           bool,
	on_tick:        proc(),
}

@(private = "file")
reflex_stage_download_file :: proc(
	url, dst_path: string,
	expected_bytes: i64 = 0,
	pct_base: int = 0,
	pct_span: int = 0,
	on_tick: proc() = nil,
) -> (ok: bool, err_msg: string) {
	if strings.has_prefix(url, "file://") {
		local_src := url[len("file://"):]
		raw, rerr := os.read_entire_file_from_path(local_src, context.temp_allocator)
		if rerr != nil do return false, "Couldn't read the local archive."
		if werr := os.write_entire_file(dst_path, raw); werr != nil do return false, "Couldn't stage the archive."
		if pct_span > 0 do reflex_set_live_pct(pct_base + pct_span, on_tick)
		return true, ""
	}

	watch: Reflex_Dl_Watch
	watcher: ^thread.Thread = nil
	if expected_bytes > 0 && pct_span > 0 {
		watch = Reflex_Dl_Watch{
			path           = dst_path,
			expected_bytes = expected_bytes,
			pct_base       = pct_base,
			pct_span       = pct_span,
			on_tick        = on_tick,
		}
		watcher = thread.create_and_start_with_poly_data(&watch, proc(w: ^Reflex_Dl_Watch) {
			defer free_all(context.temp_allocator)
			for !sync.atomic_load(&w.done) {
				if fi, serr := os.stat(w.path, context.temp_allocator); serr == nil && fi.size > 0 {
					frac := clamp(int((fi.size * i64(w.pct_span)) / w.expected_bytes), 0, w.pct_span)
					reflex_set_live_pct(w.pct_base + frac, w.on_tick)
				}
				free_all(context.temp_allocator)
				time.sleep(150 * time.Millisecond)
			}
		})
	}
	defer {
		if watcher != nil {
			sync.atomic_store(&watch.done, true)
			thread.join(watcher)
			thread.destroy(watcher)
		}
	}

	st, _, _, err := proc_exec(
		os.Process_Desc{
			command = {
				"/usr/bin/curl",
				"-fsSL",
				"--retry",
				"2",
				"--max-time",
				REFLEX_DOWNLOAD_TIMEOUT_S,
				"-o",
				dst_path,
				url,
			},
		},
		context.temp_allocator,
	)
	if err != nil || !st.exited || st.exit_code != 0 {
		return false, "Couldn't download. Check your connection and try again."
	}
	if pct_span > 0 do reflex_set_live_pct(pct_base + pct_span, on_tick)
	return true, ""
}

// Verified download + SHA-256 + strict Developer ID Hardened Runtime codesign check +
// atomic install into `~/.diri-odin/bin/diri-reflex`.
reflex_sidecar_download_blocking :: proc(
	s: ^Reflex_Sidecar_State,
	cfg: Reflex_Download_Config,
) -> bool {
	if s == nil do return false

	effective := cfg
	if len(effective.expected_version) == 0 do effective.expected_version = REFLEX_TESTED_VERSION
	if !effective.skip_codesign && len(effective.expected_team_id) == 0 {
		effective.expected_team_id = REFLEX_TEAM_ID
	}

	install_dir := strings.trim_right(effective.install_dir, "/")
	if len(install_dir) == 0 {
		install_dir = computer_use_default_bin_dir(context.temp_allocator)
	}
	if len(install_dir) == 0 {
		reflex_set_error(s, "Couldn't resolve the install folder.")
		return false
	}
	if !reflex_url_allowed(effective.url) {
		reflex_set_error(s, "Invalid download address.")
		return false
	}
	if len(effective.sha256) != 64 {
		reflex_set_error(s, "Missing download checksum.")
		return false
	}

	s.status = .Downloading
	s.install_in_flight = true
	s.error_len = 0
	s.download_progress = 0.05

	if !reflex_ensure_dir_0700(install_dir) {
		reflex_set_error(s, "Couldn't create the install folder.")
		return false
	}

	pid := os.get_pid()
	nonce := u64(time.to_unix_nanoseconds(time.now()))
	staging_dir := fmt.tprintf("%s/.reflex-download-%d-%x", install_dir, pid, nonce)
	if !reflex_ensure_dir_0700(staging_dir) {
		reflex_set_error(s, "Couldn't create a temporary staging folder.")
		return false
	}
	defer _ = os.remove_all(staging_dir)

	archive_path := fmt.tprintf("%s/reflex.tar.gz", staging_dir)
	s.download_progress = 0.15
	if dl_ok, dl_err := reflex_stage_download_file(effective.url, archive_path); !dl_ok {
		reflex_set_error(s, dl_err)
		return false
	}

	// Verify SHA-256 before extracting anything.
	s.download_progress = 0.55
	hex_buf: [64]u8
	digest_hex, hash_ok := computer_use_sha256_file(archive_path, &hex_buf)
	if !hash_ok || !reflex_hex_eq_ci(digest_hex, effective.sha256) {
		reflex_set_error(s, "The download didn't match the expected checksum, so Diri didn't use it.")
		return false
	}

	// Extract only the expected `diri-reflex` binary.
	s.download_progress = 0.72
	tar_st, _, _, tar_err := proc_exec(
		os.Process_Desc{
			command = {"/usr/bin/tar", "-xzf", archive_path, "-C", staging_dir, REFLEX_BINARY_NAME},
		},
		context.temp_allocator,
	)
	staged_bin := fmt.tprintf("%s/%s", staging_dir, REFLEX_BINARY_NAME)
	if tar_err != nil || !tar_st.exited || tar_st.exit_code != 0 {
		reflex_set_error(s, "Couldn't unpack the downloaded archive.")
		return false
	}

	// Reject symlinks or non-regular files.
	lst, lerr := os.lstat(staged_bin, context.temp_allocator)
	if lerr != nil || lst.type != .Regular {
		reflex_set_error(s, "The downloaded archive didn't contain a valid binary.")
		return false
	}

	// Verify Developer ID signature + Hardened Runtime on macOS.
	s.download_progress = 0.82
	if !effective.skip_codesign && len(effective.expected_team_id) > 0 {
		if !reflex_verify_codesign_strict(staged_bin, effective.expected_team_id) {
			reflex_set_error(s, "The download isn't signed by Diri's release key, so Diri didn't use it.")
			return false
		}
	}

	if cerr := os.chmod(staged_bin, os.perm_number(0o700)); cerr != nil {
		reflex_set_error(s, "Couldn't set permissions on the downloaded binary.")
		return false
	}

	// Verify version >= minimum.
	s.download_progress = 0.90
	detected_ver := effective.expected_version
	if !effective.skip_version_check {
		vst, vout, _, verr := proc_exec(
			os.Process_Desc{command = {staged_bin, "--version"}},
			context.temp_allocator,
		)
		if verr != nil || !vst.exited || vst.exit_code != 0 {
			reflex_set_error(s, "The downloaded helper doesn't run on this Mac.")
			return false
		}
		parsed_ver, pok := computer_use_parse_version(string(vout))
		if !pok || computer_use_version_older_than(parsed_ver, effective.expected_version) {
			reflex_set_error(s, "The downloaded helper version is too old.")
			return false
		}
		detected_ver = parsed_ver
	}

	// Atomic rename into `<install_dir>/diri-reflex`.
	final_bin := fmt.tprintf("%s/%s", install_dir, REFLEX_BINARY_NAME)
	if rerr := os.rename(staged_bin, final_bin); rerr != nil {
		reflex_set_error(s, "Couldn't finish installing the helper.")
		return false
	}

	s.binary_path_len = reflex_copy_buf(s.binary_path_buf[:], final_bin)
	s.version_len = reflex_copy_buf(s.version_buf[:], detected_ver)
	s.outdated = computer_use_version_older_than(detected_ver, REFLEX_TESTED_VERSION)
	s.download_progress = 1.0
	s.install_in_flight = false
	s.error_len = 0
	s.status = .Ready
	return true
}

// Verified download + SHA-256 + atomic staging for the compact W8A16 INT8 model bundle.
reflex_model_download_blocking :: proc(
	s: ^Reflex_Sidecar_State,
	cfg: Reflex_Model_Download_Config,
	on_tick: proc() = nil,
) -> bool {
	if s == nil do return false
	if !reflex_url_allowed(cfg.url) || len(cfg.sha256) != 64 {
		reflex_set_error(s, "Invalid model download configuration.")
		return false
	}
	target_dir := strings.trim_right(cfg.models_dir, "/")
	if len(target_dir) == 0 {
		target_dir = reflex_default_model_dir(context.temp_allocator)
	}
	if len(target_dir) == 0 {
		reflex_set_error(s, "Couldn't resolve the model folder.")
		return false
	}
	slash := strings.last_index_byte(target_dir, '/')
	if slash <= 0 do return false
	parent_dir := target_dir[:slash]
	if !reflex_ensure_dir_0700(parent_dir) {
		reflex_set_error(s, "Couldn't create the model parent folder.")
		return false
	}

	pid := os.get_pid()
	nonce := u64(time.to_unix_nanoseconds(time.now()))
	staging_dir := fmt.tprintf("%s/.reflex-models-%d-%x", parent_dir, pid, nonce)
	unpack_dir := fmt.tprintf("%s/unpack", staging_dir)
	if !reflex_ensure_dir_0700(unpack_dir) {
		reflex_set_error(s, "Couldn't create a staging folder.")
		return false
	}
	defer _ = os.remove_all(staging_dir)

	archive_path := fmt.tprintf("%s/models.tar.gz", staging_dir)
	if dl_ok, dl_err := reflex_stage_download_file(cfg.url, archive_path, REFLEX_MODEL_BYTES, 12, 76, on_tick); !dl_ok {
		reflex_set_error(s, dl_err)
		return false
	}
	reflex_set_live_pct(90, on_tick)

	hex_buf: [64]u8
	digest_hex, hash_ok := computer_use_sha256_file(archive_path, &hex_buf)
	if !hash_ok || !reflex_hex_eq_ci(digest_hex, cfg.sha256) {
		reflex_set_error(s, "The model download didn't match the expected checksum.")
		return false
	}

	tar_st, _, _, tar_err := proc_exec(
		os.Process_Desc{
			command = {"/usr/bin/tar", "-xzf", archive_path, "-C", unpack_dir},
		},
		context.temp_allocator,
	)
	if tar_err != nil || !tar_st.exited || tar_st.exit_code != 0 {
		reflex_set_error(s, "Couldn't unpack the model bundle.")
		return false
	}

	if !reflex_models_present(unpack_dir) {
		reflex_set_error(s, "The model bundle is incomplete.")
		return false
	}

	// Swap atomically: move old dir aside if present, move new dir in, remove backup.
	backup_dir := fmt.tprintf("%s/.reflex-models-old-%d-%x", parent_dir, pid, nonce)
	had_old := os.exists(target_dir)
	if had_old {
		if os.rename(target_dir, backup_dir) != nil {
			reflex_set_error(s, "Couldn't replace the existing model folder.")
			return false
		}
	}
	if os.rename(unpack_dir, target_dir) != nil {
		if had_old do _ = os.rename(backup_dir, target_dir)
		reflex_set_error(s, "Couldn't install the model folder.")
		return false
	}
	if had_old do _ = os.remove_all(backup_dir)

	s.model_installed = true
	return true
}

@(private = "file")
reflex_env_or :: proc(key, fallback: string) -> string {
	if v := strings.trim_space(os.get_env(key, context.temp_allocator)); len(v) > 0 {
		return v
	}
	return fallback
}

// Resolves default binary + W8A16 model download configuration (pinned R2 URLs or env overrides).
reflex_default_download_config :: proc() -> Reflex_Download_Config {
	return Reflex_Download_Config{
		url              = reflex_env_or("DIRI_REFLEX_ARCHIVE_URL", REFLEX_ARCHIVE_URL),
		sha256           = reflex_env_or("DIRI_REFLEX_ARCHIVE_SHA256", REFLEX_ARCHIVE_SHA256),
		expected_team_id = REFLEX_TEAM_ID,
		expected_version = REFLEX_TESTED_VERSION,
	}
}

reflex_default_model_download_config :: proc() -> Reflex_Model_Download_Config {
	return Reflex_Model_Download_Config{
		url    = reflex_env_or("DIRI_REFLEX_MODEL_URL", REFLEX_MODEL_URL),
		sha256 = reflex_env_or("DIRI_REFLEX_MODEL_SHA256", REFLEX_MODEL_SHA256),
	}
}

// Ensures the persistent warm `diri-reflex daemon` is listening on `~/.diri-odin/reflex.sock`.
// Instant no-op (`false`) on Windows, Linux, Intel Mac, or if `diri-reflex` isn't installed.
reflex_sidecar_ensure_daemon :: proc(socket_path := "", binary_path := "") -> bool {
	when !(ODIN_OS == .Darwin && ODIN_ARCH == .arm64) {
		return false
	} else {
		sock := socket_path
		if len(sock) == 0 {
			sock = reflex_default_socket_path(context.temp_allocator)
		}
		if len(sock) == 0 do return false

		// Fast path: already warm and responding (< 0.2 ms).
		if resp, ok := reflex_rpc_call("reflex.ping", "{}", sock, context.temp_allocator); ok && len(resp) > 0 {
			return true
		}

		bin := binary_path
		if len(bin) == 0 {
			found: bool
			bin, found = reflex_sidecar_discover_binary("", context.temp_allocator)
			if !found do return false
		}
		if !reflex_spawn_daemon_detached(bin, sock) {
			return false
		}

		// Wait up to 1.5s for the socket to start accepting connections.
		for _ in 0 ..< 30 {
			time.sleep(50 * time.Millisecond)
			if resp, ok := reflex_rpc_call("reflex.ping", "{}", sock, context.temp_allocator); ok && len(resp) > 0 {
				return true
			}
		}
		return false
	}
}

// Installs whichever pieces are missing or outdated (binary + W8A16 model pack) and starts the daemon.
reflex_sidecar_install_all_blocking :: proc(s: ^Reflex_Sidecar_State, on_tick: proc() = nil) -> bool {
	if s == nil do return false
	if !reflex_sidecar_supported() {
		s.status = .Unsupported
		return false
	}

	s.install_in_flight = true
	s.error_len = 0
	s.status = .Downloading
	s.download_progress = 0.05
	reflex_set_live_pct(3, on_tick)

	// 1. Install or upgrade signed `diri-reflex` binary if missing or older than REFLEX_TESTED_VERSION.
	bin, has_bin := reflex_sidecar_discover_binary("", context.temp_allocator)
	need_bin := !has_bin || s.outdated
	if need_bin {
		// Gracefully stop any running older daemon before swapping the binary in place.
		if sock := reflex_default_socket_path(context.temp_allocator); len(sock) > 0 && os.exists(sock) {
			_, _ = reflex_rpc_call("reflex.shutdown", "{}", sock, context.temp_allocator)
			time.sleep(150 * time.Millisecond)
		}
		bcfg := reflex_default_download_config()
		if len(bcfg.url) == 0 || len(bcfg.sha256) != 64 {
			reflex_set_error(s, "Reflex download isn't published yet.")
			return false
		}
		if !reflex_sidecar_download_blocking(s, bcfg) {
			return false
		}
		bin = reflex_sidecar_binary_path(s)
	} else {
		s.binary_path_len = reflex_copy_buf(s.binary_path_buf[:], bin)
	}
	reflex_set_live_pct(12, on_tick)

	// 2. Install or upgrade compact W8A16 INT8 (vision + text) model bundle if missing or upgrading.
	if !reflex_models_present() || (s.outdated && !reflex_models_int8_complete()) {
		s.status = .Downloading
		s.install_in_flight = true
		s.download_progress = 0.15
		mcfg := reflex_default_model_download_config()
		if len(mcfg.url) == 0 || len(mcfg.sha256) != 64 {
			reflex_set_error(s, "Model download isn't published yet.")
			return false
		}
		if !reflex_model_download_blocking(s, mcfg, on_tick) {
			return false
		}
	} else {
		s.model_installed = true
	}

	// 3. Bring up the idle-sleeping daemon (2 MB RSS until first visual call).
	s.download_progress = 0.95
	reflex_set_live_pct(96, on_tick)
	_ = reflex_sidecar_ensure_daemon("", bin)
	s.download_progress = 1.0
	reflex_set_live_pct(100, on_tick)
	s.outdated = false
	s.install_in_flight = false
	s.error_len = 0
	s.status = .Ready
	return true
}

// ── Clean OS-Process IPC Client (JSON-RPC 2.0 over Owner-Only Unix Socket) ───

// Builds a single newline-delimited JSON-RPC 2.0 request frame.
reflex_rpc_format_request :: proc(
	id: int,
	method: string,
	params_json := "{}",
	allocator := context.allocator,
) -> string {
	p := strings.trim_space(params_json)
	if len(p) == 0 do p = "{}"
	return fmt.aprintf(`{{"jsonrpc":"2.0","id":%d,"method":"%s","params":%s}}` + "\n", id, method, p, allocator = allocator)
}

// Sends one JSON-RPC 2.0 request to `~/.diri-odin/reflex.sock` and returns the
// raw response JSON line. Returns `("", false)` gracefully when unavailable.
reflex_rpc_call :: proc(
	method: string,
	params_json := "{}",
	socket_path := "",
	allocator := context.allocator,
) -> (string, bool) {
	path := socket_path
	if len(path) == 0 {
		path = reflex_default_socket_path(context.temp_allocator)
	}
	if len(path) == 0 do return "", false
	req := reflex_rpc_format_request(1, method, params_json, context.temp_allocator)
	return reflex_rpc_exchange_unix(path, req, allocator)
}

@(private = "file")
reflex_abort_rpc_worker :: proc(sock_path: string) {
	defer delete(sock_path)
	resp, _ := reflex_rpc_call("reflex.abort", `{"window_id":0}`, sock_path, context.temp_allocator)
	_ = resp
}

// Signals an immediate mid-flight steering/stop abort to both any running `diri-cua`
// batch (via atomic stamp file, checked in <1 µs between every step) and any live
// `diri-reflex` sidecar session (via non-blocking `reflex.abort`, <1 ms wakeup).
// Safe and zero-overhead on all platforms and when `diri-reflex` is not installed.
reflex_sidecar_abort_for_thread :: proc(thread_id := "") {
	base := diri_data_dir(context.temp_allocator)
	if len(base) == 0 do return

	stamp := fmt.tprintf("%d\n", time.to_unix_nanoseconds(time.now()))
	global_path := fmt.tprintf("%s/cua-abort", base)
	_ = os.write_entire_file(global_path, transmute([]u8)stamp)

	tid := strings.trim_space(thread_id)
	if len(tid) > 0 && !strings.contains_any(tid, "/\\..") {
		tpath := fmt.tprintf("%s/cua-abort-%s", base, tid)
		_ = os.write_entire_file(tpath, transmute([]u8)stamp)
	}

	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
		sock := fmt.tprintf("%s/%s", base, REFLEX_SOCKET_NAME)
		if os.exists(sock) {
			_ = thread.create_and_start_with_poly_data(strings.clone(sock), reflex_abort_rpc_worker, self_cleanup = true)
		}
	}
}

reflex_sidecar_status_text :: proc(s: ^Reflex_Sidecar_State, buf: []u8) -> string {
	if s == nil do return ""
	switch s.status {
	case .Not_Installed:
		return fmt.bprintf(buf, "Optional fast on-device targeting")
	case .Unsupported:
		return fmt.bprintf(buf, "Available on Apple Silicon Macs")
	case .Downloading:
		pct := int(s.download_progress * 100.0 + 0.5)
		if pct < 0 do pct = 0
		if pct > 100 do pct = 100
		return fmt.bprintf(buf, "Installing… %d%%", pct)
	case .Ready:
		if !s.model_installed {
			return fmt.bprintf(buf, "Helper installed; model not downloaded")
		}
		return fmt.bprintf(buf, "Ready")
	case .Error:
		err := reflex_sidecar_error(s)
		if len(err) > 0 do return fmt.bprintf(buf, "%s", err)
		return fmt.bprintf(buf, "Couldn't install")
	}
	return ""
}

// ═════════════════════════════════════════════════════════════════════════════
// UNIT TESTS (Isolated temp dirs, zero network, zero real $HOME touch)
// ═════════════════════════════════════════════════════════════════════════════

@(test)
test_reflex_sidecar_atomic_download_and_fallback :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/diri-reflex-test-%d-%x", os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
	defer _ = os.remove_all(root)
	src_dir := fmt.tprintf("%s/src", root)
	bin_dir := fmt.tprintf("%s/bin", root)
	_ = os.make_directory_all(src_dir, os.perm_number(0o700))

	// 1. Missing binary must fall back cleanly without errors.
	_, found_empty := reflex_sidecar_discover_binary(bin_dir)
	testing.expect(t, !found_empty, "empty bin_dir must report not installed")

	_, rpc_ok := reflex_rpc_call("reflex.ping", "{}", fmt.tprintf("%s/missing.sock", root))
	testing.expect(t, !rpc_ok, "missing socket must fall back cleanly")

	// 2. Build deterministic fixture archive containing fake `diri-reflex`.
	fake_bin := fmt.tprintf("%s/%s", src_dir, REFLEX_BINARY_NAME)
	script := fmt.tprintf("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo \"diri-reflex %s\"; exit 0; fi\nexit 0\n", REFLEX_TESTED_VERSION)
	testing.expect(t, os.write_entire_file(fake_bin, transmute([]u8)script) == nil)
	_ = os.chmod(fake_bin, os.perm_number(0o700))

	archive := fmt.tprintf("%s/diri-reflex.tar.gz", root)
	tst, _, _, terr := proc_exec(
		os.Process_Desc{command = {"/usr/bin/tar", "-czf", archive, "-C", src_dir, REFLEX_BINARY_NAME}},
		context.temp_allocator,
	)
	testing.expect(t, terr == nil && tst.exited && tst.exit_code == 0, "create reflex tar.gz fixture")

	sha_buf: [64]u8
	sha_hex, sha_ok := computer_use_sha256_file(archive, &sha_buf)
	testing.expect(t, sha_ok, "compute reflex archive sha256")

	st: Reflex_Sidecar_State
	reflex_sidecar_init(&st)

	// 3. Mismatched SHA-256 fails closed and leaves nothing behind.
	ok_bad := reflex_sidecar_download_blocking(&st, Reflex_Download_Config{
		url           = fmt.tprintf("file://%s", archive),
		sha256        = "0000000000000000000000000000000000000000000000000000000000000000",
		install_dir   = bin_dir,
		skip_codesign = true,
	})
	testing.expect(t, !ok_bad, "mismatched SHA-256 must fail closed")
	testing.expect_value(t, st.status, Reflex_Sidecar_Status.Error)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", bin_dir, REFLEX_BINARY_NAME)), "must not leave binary on checksum error")

	// 4. Valid SHA-256 installs atomically and cleans up nonce staging dir.
	ok_good := reflex_sidecar_download_blocking(&st, Reflex_Download_Config{
		url           = fmt.tprintf("file://%s", archive),
		sha256        = sha_hex,
		install_dir   = bin_dir,
		skip_codesign = true,
	})
	testing.expect(t, ok_good, "valid reflex archive must install")
	testing.expect_value(t, st.status, Reflex_Sidecar_Status.Ready)
	testing.expect_value(t, reflex_sidecar_version(&st), REFLEX_TESTED_VERSION)
	testing.expect(t, !st.outdated)

	entries, derr := os.read_all_directory_by_path(bin_dir, context.temp_allocator)
	testing.expect(t, derr == nil && len(entries) == 1, "staging dir must be removed after atomic rename")

	found_path, found_ok := reflex_sidecar_discover_binary(bin_dir)
	testing.expect(t, found_ok, "installed diri-reflex must be discovered")
	testing.expect_value(t, found_path, fmt.tprintf("%s/%s", bin_dir, REFLEX_BINARY_NAME))

	// 5. Verify JSON-RPC 2.0 request framing parses as valid JSON.
	frame := reflex_rpc_format_request(7, "reflex.status", `{"compute":"ane"}`)
	defer delete(frame)
	parsed, perr := json.parse(transmute([]u8)strings.trim_space(frame))
	testing.expect(t, perr == nil, "RPC frame must be valid JSON")
	defer json.destroy_value(parsed)
	obj := parsed.(json.Object)
	testing.expect_value(t, obj["jsonrpc"].(json.String), "2.0")
	testing.expect_value(t, obj["method"].(json.String), "reflex.status")
}

@(test)
test_reflex_model_bundle_download_and_sha256 :: proc(t: ^testing.T) {
	root := fmt.tprintf("/tmp/diri-reflex-model-test-%d-%x", os.get_pid(), u64(time.to_unix_nanoseconds(time.now())))
	defer _ = os.remove_all(root)
	pack_src := fmt.tprintf("%s/pack", root)
	models_dst := fmt.tprintf("%s/models/ane-grounder", root)
	_ = os.make_directory_all(fmt.tprintf("%s/diri_ane_vision_int8.mlmodelc", pack_src), os.perm_number(0o700))
	_ = os.make_directory_all(fmt.tprintf("%s/diri_ane_text_int8.mlmodelc", pack_src), os.perm_number(0o700))
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/vocab.tsv", pack_src), transmute([]u8)string("0\t<pad>\n")) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/NOTICE.md", pack_src), transmute([]u8)string("SigLIP Apache-2.0\n")) == nil)

	archive := fmt.tprintf("%s/models.tar.gz", root)
	tst, _, _, terr := proc_exec(
		os.Process_Desc{command = {"/usr/bin/tar", "-czf", archive, "-C", pack_src, "."}},
		context.temp_allocator,
	)
	testing.expect(t, terr == nil && tst.exited && tst.exit_code == 0, "create model tar.gz fixture")

	sha_buf: [64]u8
	sha_hex, sha_ok := computer_use_sha256_file(archive, &sha_buf)
	testing.expect(t, sha_ok)

	st: Reflex_Sidecar_State
	reflex_sidecar_init(&st)
	testing.expect(t, !reflex_models_present(models_dst))

	ok := reflex_model_download_blocking(&st, Reflex_Model_Download_Config{
		url        = fmt.tprintf("file://%s", archive),
		sha256     = sha_hex,
		models_dir = models_dst,
	})
	testing.expect(t, ok, "valid model bundle must install atomically")
	testing.expect(t, st.model_installed)
	testing.expect(t, reflex_models_present(models_dst))
}
