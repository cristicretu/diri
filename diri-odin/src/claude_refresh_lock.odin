package diri

// Cross-process Claude OAuth refresh-token lock and non-blocking daemon launch gate.
//
// When several Claude Code processes start at once for the same account while the OAuth access
// token is near expiry (or missing/expired), each process tries to spend the single-use refresh
// token concurrently and invalidates the user's login. This module serializes the startup/refresh
// window per effective Claude config dir:
//
//   1. Keyed by effective Claude config dir (CLAUDE_SECURESTORAGE_CONFIG_DIR > CLAUDE_CONFIG_DIR >
//      ~/.claude), so distinct multi-account profiles in `accounts.odin` never block each other.
//   2. Inspects OAuth `expiresAt` (macOS Keychain -> <config_dir>/.credentials.json, zeroing all
//      raw buffers immediately and never logging tokens or payloads). Fresh tokens take zero locks.
//   3. Cross-process lock file under `~/.diri-odin/locks/` (`0700` dir, `0600` file, `O_CLOEXEC`/
//      `O_NOFOLLOW` + `flock` on POSIX, private DACL + `LockFileEx` on Windows). OS releases the
//      lock automatically on exit or crash.
//   4. Interoperates with Claude Code's / Zeron's external `.oauth_refresh.lock` and legacy
//      `<realpath(config_dir)>.lock` (20 s live window): waits while an external refresh is in
//      flight and defers tearing down a Claude child mid-refresh.
//   5. Never blocks `daemon_run`: contended daemon launches queue in `Daemon.refresh_gate` (FIFO
//      per account) and start on the event loop once the holder refreshes/progresses or times out.

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

CLAUDE_REFRESH_MARGIN_MS     :: i64(5 * 60 * 1000) // 5 min proactive refresh buffer
CLAUDE_REFRESH_EXT_LIVE_SECS :: i64(20)            // Claude Code / Zeron external lock live window
CLAUDE_REFRESH_HOLD_MAX_MS   :: i64(15_000)        // max time one launcher holds the startup lock
CLAUDE_REFRESH_WAIT_MAX_MS   :: i64(20_000)        // bounded wait timeout before failing open
CLAUDE_REFRESH_SETTLE_MAX_MS :: i64(20_000)        // bounded wait before killing a child mid-refresh
CLAUDE_REFRESH_POLL_MS       :: i64(50)            // poll cadence for blocking background workers
CLAUDE_REFRESH_CACHE_TTL_MS  :: i64(15_000)        // metadata cache TTL when token is Fresh
CLAUDE_REFRESH_MAX_CRED_BYTES :: i64(512 * 1024)

// Non-OAuth environment variables: when any is set non-empty, Claude Code does not refresh a local
// OAuth login token.
CLAUDE_NON_OAUTH_ENVS := [?]string{
	"ANTHROPIC_API_KEY",
	"ANTHROPIC_AUTH_TOKEN",
	"CLAUDE_CODE_OAUTH_TOKEN",
	"CLAUDE_CODE_USE_BEDROCK",
	"CLAUDE_CODE_USE_VERTEX",
	"CLAUDE_CODE_USE_FOUNDRY",
}

Claude_Token_State :: enum u8 {
	Not_Applicable, // API key / Bedrock / Vertex / Foundry / explicit OAuth token env var
	Fresh,          // expiresAt known and beyond CLAUDE_REFRESH_MARGIN_MS
	Near_Expiry,    // expiresAt known and within margin (or already expired)
	Missing,        // credentials missing, unreadable, or missing valid expiresAt
}

Claude_Lock_Try :: enum u8 {
	Acquired,
	Busy,
	Unavailable,
}

// Held cross-process lock. Zero value is inactive (`active == false`), so zero-initialized job
// structs never close fd 0.
Claude_Refresh_Lock :: struct {
	active:      bool,
	fd:          i32,
	account_key: string,
	config_dir:  string,
	is_default:  bool,
	acquired_ms: i64,
	saw_ext:     bool,
}

Claude_Pending_Kind :: enum u8 {
	Turn,
	Title,
	Bg_Compact,
	Side_Ask,
	Suggest,
}

Claude_Pending_Launch :: struct {
	kind:                  Claude_Pending_Kind,
	account_key:           string,
	config_dir:            string,
	is_default:            bool,
	enqueued_ms:           i64,
	thread_id:             string,
	argv:                  [dynamic]string,
	cwd:                   string,
	stdin_prompt:          bool,
	require_cwd:           bool,
	// Turn fields
	msg_idx:               int,
	model_id:              string,
	extra_key:             string,
	acct:                  string,
	started_at:            i64,
	turn_key:              string,
	launch_spec:           Model_Spec,
	effective_prompt:      string,
	attachments:           [dynamic]string,
	auto_compact:          i64,
	// Title fields
	title_fallback_prompt: string,
	// Bg_Compact fields
	bg_cut:                Bg_Compact_Cut,
	bg_pre_tokens:         i64,
	bg_msg_count:          int,
	// Side_Ask fields
	side_id:               string,
	// Suggest fields
	suggest_msg_idx:       int,
	suggest_prompt:        string,
}

Claude_Deferred_Kill :: struct {
	pid:        i32,
	config_dir: string,
	since_ms:   i64,
}

Claude_Refresh_Gate :: struct {
	pending:        [dynamic]Claude_Pending_Launch,
	deferred_kills: [dynamic]Claude_Deferred_Kill,
	// Optional overrides for hermetic tests (0 / "" = production defaults).
	hold_max_ms:    i64,
	wait_max_ms:    i64,
	settle_max_ms:  i64,
	locks_dir:      string,
}

// Tests: isolate home, locks dir, and Keychain lookups (never touches real user state under ODIN_TEST).
@(thread_local)
g_claude_refresh_home: string
@(thread_local)
g_claude_refresh_locks_dir: string
@(thread_local)
g_claude_refresh_keychain_override: proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool)

// ── Metadata cache (stores ONLY expiry timestamps, NEVER credentials/tokens) ─

@(private = "file")
Claude_Token_Meta :: struct {
	account_key:   string,
	has_expiry:    bool,
	expires_at_ms: i64,
	checked_ms:    i64,
	cred_mtime_ns: i64,
}

@(private = "file")
g_claude_token_cache_mu: sync.Mutex
@(private = "file")
g_claude_token_cache: [dynamic]Claude_Token_Meta

claude_refresh_cache_clear :: proc() {
	sync.mutex_lock(&g_claude_token_cache_mu)
	defer sync.mutex_unlock(&g_claude_token_cache_mu)
	a := runtime.heap_allocator()
	for &m in g_claude_token_cache do delete(m.account_key, a)
	delete(g_claude_token_cache)
	g_claude_token_cache = nil
}

claude_refresh_cache_invalidate :: proc(account_key: string) {
	if len(account_key) == 0 do return
	sync.mutex_lock(&g_claude_token_cache_mu)
	defer sync.mutex_unlock(&g_claude_token_cache_mu)
	a := runtime.heap_allocator()
	for &m, i in g_claude_token_cache {
		if m.account_key == account_key {
			delete(m.account_key, a)
			ordered_remove(&g_claude_token_cache, i)
			return
		}
	}
}

@(private = "file")
claude_refresh_cache_get :: proc(account_key: string, now_ms, cred_mtime_ns: i64) -> (expires_at_ms: i64, has_expiry: bool, hit: bool) {
	sync.mutex_lock(&g_claude_token_cache_mu)
	defer sync.mutex_unlock(&g_claude_token_cache_mu)
	for &m in g_claude_token_cache {
		if m.account_key != account_key do continue
		if m.cred_mtime_ns != cred_mtime_ns do return 0, false, false
		if now_ms - m.checked_ms >= CLAUDE_REFRESH_CACHE_TTL_MS do return 0, false, false
		// Only serve cached Fresh entries well outside the refresh window.
		if m.has_expiry && m.expires_at_ms > now_ms + CLAUDE_REFRESH_MARGIN_MS + CLAUDE_REFRESH_CACHE_TTL_MS {
			return m.expires_at_ms, true, true
		}
		return 0, false, false
	}
	return 0, false, false
}

@(private = "file")
claude_refresh_cache_put :: proc(account_key: string, has_expiry: bool, expires_at_ms, now_ms, cred_mtime_ns: i64) {
	if len(account_key) == 0 do return
	sync.mutex_lock(&g_claude_token_cache_mu)
	defer sync.mutex_unlock(&g_claude_token_cache_mu)
	a := runtime.heap_allocator()
	if g_claude_token_cache.allocator.procedure == nil {
		g_claude_token_cache = make([dynamic]Claude_Token_Meta, 0, 8, a)
	}
	for &m in g_claude_token_cache {
		if m.account_key == account_key {
			m.has_expiry = has_expiry
			m.expires_at_ms = expires_at_ms
			m.checked_ms = now_ms
			m.cred_mtime_ns = cred_mtime_ns
			return
		}
	}
	if len(g_claude_token_cache) >= 32 {
		delete(g_claude_token_cache[0].account_key, a)
		ordered_remove(&g_claude_token_cache, 0)
	}
	append(&g_claude_token_cache, Claude_Token_Meta{
		account_key   = strings.clone(account_key, a),
		has_expiry    = has_expiry,
		expires_at_ms = expires_at_ms,
		checked_ms    = now_ms,
		cred_mtime_ns = cred_mtime_ns,
	})
}

// ── Effective config dir & account keying ───────────────────────────────────

@(private = "file")
claude_refresh_trim_dir :: proc(p: string, allocator := context.temp_allocator) -> string {
	s := strings.trim_space(p)
	for len(s) > 1 && (s[len(s) - 1] == '/' || s[len(s) - 1] == '\\') {
		s = s[:len(s) - 1]
	}
	return strings.clone(s, allocator)
}

@(private = "file")
claude_refresh_home :: proc(explicit_home := "") -> string {
	if len(explicit_home) > 0 do return claude_refresh_trim_dir(explicit_home)
	if len(g_claude_refresh_home) > 0 do return claude_refresh_trim_dir(g_claude_refresh_home)
	when ODIN_TEST {
		return claude_refresh_trim_dir(accounts_home(&g_accounts))
	}
	if h := os.get_env("HOME", context.temp_allocator); len(h) > 0 do return claude_refresh_trim_dir(h)
	when ODIN_OS == .Windows {
		if h := os.get_env("USERPROFILE", context.temp_allocator); len(h) > 0 do return claude_refresh_trim_dir(h)
	}
	return "."
}

@(private = "file")
claude_refresh_default_dir :: proc(home: string, allocator := context.temp_allocator) -> string {
	h := claude_refresh_trim_dir(home)
	return fmt.aprintf("%s/.claude", h, allocator = allocator)
}

// Follows Claude Code's exact precedence (matching Zeron's `refresh_lock::config_dir_with`):
//   1. CLAUDE_SECURESTORAGE_CONFIG_DIR: non-empty -> that dir; empty "" -> default ~/.claude.
//   2. CLAUDE_CONFIG_DIR: non-empty -> that dir.
//   3. Fallback: <home>/.claude.
claude_refresh_config_dir_with :: proc(
	secure_storage: Maybe(string),
	config_dir: Maybe(string),
	home := "",
	allocator := context.temp_allocator,
) -> (dir: string, is_default: bool) {
	def := claude_refresh_default_dir(claude_refresh_home(home), allocator)
	if ss, has_ss := secure_storage.?; has_ss {
		trimmed := claude_refresh_trim_dir(ss, allocator)
		if len(trimmed) > 0 do return trimmed, false
		return def, true
	}
	if cfg, has_cfg := config_dir.?; has_cfg {
		trimmed := claude_refresh_trim_dir(cfg, allocator)
		if len(trimmed) > 0 do return trimmed, trimmed == def
	}
	return def, true
}

@(private = "file")
claude_refresh_is_non_oauth_var :: proc(name: string) -> bool {
	for k in CLAUDE_NON_OAUTH_ENVS do if name == k do return true
	return false
}

// Extracts effective Claude config dir and non-OAuth override status from a spawned argv
// (leading `/usr/bin/env ... KEY=VAL`), `agent_defaults`, and process environment.
claude_refresh_config_dir_from_argv :: proc(
	argv: []cstring,
	home := "",
	allocator := context.temp_allocator,
) -> (dir: string, is_default: bool, non_oauth: bool) {
	ss: Maybe(string) = nil
	cfg: Maybe(string) = nil
	unset_ss, unset_cfg := false, false
	unset_non_oauth := false
	clear_env := false

	// 1. Inspect leading `/usr/bin/env` overrides in argv (highest precedence, last write wins).
	if len(argv) > 0 && argv[0] != nil && string(argv[0]) == "/usr/bin/env" {
		i := 1
		for i < len(argv) && argv[i] != nil {
			s := string(argv[i])
			if s == "-i" {
				clear_env = true
				ss = nil
				cfg = nil
				non_oauth = false
				i += 1
				continue
			}
			if s == "-u" && i + 1 < len(argv) && argv[i + 1] != nil {
				k := string(argv[i + 1])
				if k == "CLAUDE_SECURESTORAGE_CONFIG_DIR" { ss = nil; unset_ss = true }
				else if k == "CLAUDE_CONFIG_DIR" { cfg = nil; unset_cfg = true }
				else if claude_refresh_is_non_oauth_var(k) { unset_non_oauth = true }
				i += 2
				continue
			}
			if s == "--" do break
			eq := strings.index_byte(s, '=')
			if eq <= 0 do break
			k := s[:eq]
			v := s[eq + 1:]
			if k == "CLAUDE_SECURESTORAGE_CONFIG_DIR" {
				ss = v
				unset_ss = false
			} else if k == "CLAUDE_CONFIG_DIR" {
				cfg = v
				unset_cfg = false
			} else if claude_refresh_is_non_oauth_var(k) && len(strings.trim_space(v)) > 0 {
				non_oauth = true
			}
			i += 1
		}
	}

	// 2. Fallback to process environment (unless env -i cleared it).
	if !clear_env {
		if ss == nil && !unset_ss {
			if v, ok := os.lookup_env("CLAUDE_SECURESTORAGE_CONFIG_DIR", context.temp_allocator); ok {
				ss = v
			}
		}
		if cfg == nil && !unset_cfg {
			if v, ok := os.lookup_env("CLAUDE_CONFIG_DIR", context.temp_allocator); ok {
				cfg = v
			}
		}
		if !non_oauth && !unset_non_oauth {
			for k in CLAUDE_NON_OAUTH_ENVS {
				if v, ok := os.lookup_env(k, context.temp_allocator); ok && len(strings.trim_space(v)) > 0 {
					non_oauth = true
					break
				}
			}
		}
	}

	dir, is_default = claude_refresh_config_dir_with(ss, cfg, home, allocator)
	return dir, is_default, non_oauth
}

// Extracts effective Claude config dir and non-OAuth override status from a `KEY=VALUE` env slice
// (used by background-thread probes such as `model_refresh.odin` and `limits.odin`).
claude_refresh_config_dir_for_env :: proc(
	env: []string,
	home := "",
	allocator := context.temp_allocator,
) -> (dir: string, is_default: bool, non_oauth: bool) {
	ss: Maybe(string) = nil
	cfg: Maybe(string) = nil
	for kv in env {
		eq := strings.index_byte(kv, '=')
		if eq <= 0 do continue
		k := kv[:eq]
		v := kv[eq + 1:]
		if k == "CLAUDE_SECURESTORAGE_CONFIG_DIR" {
			ss = v
		} else if k == "CLAUDE_CONFIG_DIR" {
			cfg = v
		} else if claude_refresh_is_non_oauth_var(k) && len(strings.trim_space(v)) > 0 {
			non_oauth = true
		}
	}
	if ss == nil {
		if v, ok := os.lookup_env("CLAUDE_SECURESTORAGE_CONFIG_DIR", context.temp_allocator); ok do ss = v
	}
	if cfg == nil {
		if v, ok := os.lookup_env("CLAUDE_CONFIG_DIR", context.temp_allocator); ok do cfg = v
	}
	if !non_oauth {
		for k in CLAUDE_NON_OAUTH_ENVS {
			if v, ok := os.lookup_env(k, context.temp_allocator); ok && len(strings.trim_space(v)) > 0 {
				non_oauth = true
				break
			}
		}
	}
	dir, is_default = claude_refresh_config_dir_with(ss, cfg, home, allocator)
	return dir, is_default, non_oauth
}

// Resolves the effective Claude config dir directly for an account in `accounts.odin`.
claude_refresh_config_dir_for_account :: proc(
	s: ^Accounts_Store,
	acc: ^Account,
	allocator := context.temp_allocator,
) -> (dir: string, is_default: bool) {
	home := accounts_home(s)
	if acc != nil && acc.provider == .Claude && !acc.builtin {
		slot := accounts_slot_dir(s, acc, context.temp_allocator)
		return claude_refresh_config_dir_with(slot, nil, home, allocator)
	}
	cfg: Maybe(string) = nil
	if v, ok := os.lookup_env("CLAUDE_CONFIG_DIR", context.temp_allocator); ok && len(v) > 0 {
		cfg = v
	}
	return claude_refresh_config_dir_with(nil, cfg, home, allocator)
}

@(private = "file")
claude_refresh_canonical_dir :: proc(config_dir: string, allocator := context.temp_allocator) -> string {
	trimmed := claude_refresh_trim_dir(config_dir, context.temp_allocator)
	if len(trimmed) == 0 do return strings.clone("", allocator)
	real := wtc_realpath(trimmed)
	if len(real) > 0 do return claude_refresh_trim_dir(real, allocator)
	return strings.clone(trimmed, allocator)
}

// Stable per-account lock key (32 lowercase hex chars of SHA-256 over the canonical config dir).
claude_refresh_account_key :: proc(config_dir: string, allocator := context.temp_allocator) -> string {
	canon := claude_refresh_canonical_dir(config_dir, context.temp_allocator)
	d := hash.hash_bytes(.SHA256, transmute([]u8)canon, context.temp_allocator)
	return remote_hex(d[:16], allocator)
}

claude_refresh_locks_dir :: proc(override := "", allocator := context.temp_allocator) -> string {
	if len(override) > 0 do return claude_refresh_trim_dir(override, allocator)
	if len(g_claude_refresh_locks_dir) > 0 do return claude_refresh_trim_dir(g_claude_refresh_locks_dir, allocator)
	return fmt.aprintf("%s/locks", diri_ensure_data_dir(), allocator = allocator)
}

claude_refresh_lock_path :: proc(account_key: string, locks_dir_override := "", allocator := context.temp_allocator) -> string {
	dir := claude_refresh_locks_dir(locks_dir_override, context.temp_allocator)
	return fmt.aprintf("%s/claude-oauth-%s.lock", dir, account_key, allocator = allocator)
}

@(private = "file")
claude_refresh_mkdirs_0700 :: proc(path: string) {
	if len(path) == 0 do return
	parts := strings.split(path, "/", context.temp_allocator)
	cur := ""
	for p, i in parts {
		if i == 0 && len(p) == 0 do continue
		cur = i == 0 ? p : fmt.tprintf("%s/%s", cur, p)
		if !os.exists(cur) do _ = diri_posix_mkdir_0700(strings.clone_to_cstring(cur, context.temp_allocator))
	}
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(path, context.temp_allocator))
}

// ── External Claude Code / Zeron `.oauth_refresh.lock` interop ──────────────

// Returns Claude Code's current lock (`<config_dir>/.oauth_refresh.lock`) and legacy lock
// (`<realpath(config_dir)>.lock`), matching Zeron's `refresh_lock::lock_paths`.
claude_refresh_external_lock_paths :: proc(config_dir: string, allocator := context.temp_allocator) -> [2]string {
	base := claude_refresh_trim_dir(config_dir, context.temp_allocator)
	canon := claude_refresh_canonical_dir(base, context.temp_allocator)
	return {
		fmt.aprintf("%s/.oauth_refresh.lock", base, allocator = allocator),
		fmt.aprintf("%s.lock", canon, allocator = allocator),
	}
}

@(private = "file")
claude_refresh_lock_age_secs :: proc(path: string, now_unix: i64) -> (age: i64, exists: bool) {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil do return 0, false
	mtime := time.to_unix_seconds(fi.modification_time)
	diff := now_unix - mtime
	if diff < 0 do diff = 0
	return diff, true
}

// True when Claude Code (or Zeron) holds a live refresh lock on `config_dir` (mtime < 20 s).
// Stale locks older than CLAUDE_REFRESH_EXT_LIVE_SECS are ignored.
claude_refresh_in_flight :: proc(config_dir: string, now_unix: i64 = 0) -> bool {
	if len(config_dir) == 0 do return false
	now := now_unix > 0 ? now_unix : diri_now_unix()
	paths := claude_refresh_external_lock_paths(config_dir, context.temp_allocator)
	for p in paths {
		if age, ok := claude_refresh_lock_age_secs(p, now); ok && age < CLAUDE_REFRESH_EXT_LIVE_SECS {
			return true
		}
	}
	return false
}

// ── OAuth credential `expiresAt` inspection (zero secret retention) ─────────

// Parses ONLY `claudeAiOauth.expiresAt` (ms) from raw credential JSON. Never retains tokens.
claude_oauth_parse_expires_at :: proc(raw: []u8) -> (expires_at_ms: i64, ok: bool) {
	if len(raw) == 0 do return 0, false
	val, err := json.parse(raw, parse_integers = true, allocator = context.temp_allocator)
	if err != .None do return 0, false
	root, is_root := val.(json.Object)
	if !is_root do return 0, false
	ov, has_o := root["claudeAiOauth"]
	if !has_o do return 0, false
	oauth, is_o := ov.(json.Object)
	if !is_o do return 0, false
	ev, has_e := oauth["expiresAt"]
	if !has_e do return 0, false
	ms: i64 = 0
	#partial switch x in ev {
	case json.Integer: ms = i64(x)
	case json.Float:   ms = i64(x)
	case:              return 0, false
	}
	if ms <= 0 do return 0, false
	// Normalize Unix seconds (< 10 billion) to milliseconds defensively.
	if ms < 10_000_000_000 do ms *= 1000
	return ms, true
}

@(private = "file")
claude_refresh_read_keychain :: proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool) {
	if g_claude_refresh_keychain_override != nil {
		return g_claude_refresh_keychain_override(service, allocator)
	}
	when ODIN_OS == .Darwin && !ODIN_TEST {
		out, code, ok := run_capture_timed(
			{"/usr/bin/security", "find-generic-password", "-s", service, "-w"},
			"",
			"",
			nil,
			1500 * time.Millisecond,
		)
		if !ok || code != 0 || len(out) == 0 {
			if len(out) > 0 do mem.zero_slice(transmute([]u8)out)
			return nil, false
		}
		trimmed := strings.trim_space(out)
		if len(trimmed) == 0 {
			mem.zero_slice(transmute([]u8)out)
			return nil, false
		}
		buf := make([]u8, len(trimmed), allocator)
		copy(buf, trimmed)
		mem.zero_slice(transmute([]u8)out)
		return buf, true
	}
	return nil, false
}

@(private = "file")
claude_refresh_cred_file_path :: proc(config_dir: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/.credentials.json", claude_refresh_trim_dir(config_dir), allocator = allocator)
}

@(private = "file")
claude_refresh_cred_file_mtime :: proc(config_dir: string) -> i64 {
	fi, err := os.lstat(claude_refresh_cred_file_path(config_dir), context.temp_allocator)
	if err != nil || fi.type != .Regular do return 0
	return time.to_unix_nanoseconds(fi.modification_time)
}

@(private = "file")
claude_refresh_read_cred_file :: proc(config_dir: string) -> ([]u8, bool) {
	path := claude_refresh_cred_file_path(config_dir)
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size <= 0 || fi.size > CLAUDE_REFRESH_MAX_CRED_BYTES {
		return nil, false
	}
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 do return nil, false
	return data, true
}

// Reads `claudeAiOauth.expiresAt` from macOS Keychain (first) or `<config_dir>/.credentials.json`.
// Every credential buffer is zeroed before returning; no secret ever escapes this proc.
claude_oauth_read_expires_at :: proc(config_dir: string, is_default: bool) -> (expires_at_ms: i64, ok: bool) {
	// 1. macOS Keychain (or test override).
	slot_dir := is_default ? "" : claude_refresh_trim_dir(config_dir)
	svc := remote_auth_claude_keychain_service(slot_dir)
	if raw, kok := claude_refresh_read_keychain(svc); kok {
		defer mem.zero_slice(raw)
		if ms, pok := claude_oauth_parse_expires_at(raw); pok {
			return ms, true
		}
	}
	// 2. On-disk credentials file (Linux, Windows, and macOS file fallback).
	if raw, fok := claude_refresh_read_cred_file(config_dir); fok {
		defer mem.zero_slice(raw)
		if ms, pok := claude_oauth_parse_expires_at(raw); pok {
			return ms, true
		}
	}
	return 0, false
}

@(private = "file")
claude_refresh_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// Classifies the OAuth access token state for `config_dir` at `now_ms`.
claude_oauth_token_state :: proc(
	config_dir: string,
	is_default: bool,
	non_oauth: bool,
	now_ms: i64 = 0,
	bypass_cache := false,
	margin_ms := CLAUDE_REFRESH_MARGIN_MS,
) -> (state: Claude_Token_State, expires_at_ms: i64) {
	if non_oauth do return .Not_Applicable, 0
	now := now_ms > 0 ? now_ms : claude_refresh_now_ms()
	key := claude_refresh_account_key(config_dir)
	mtime := claude_refresh_cred_file_mtime(config_dir)

	if !bypass_cache {
		if cached_exp, has_exp, hit := claude_refresh_cache_get(key, now, mtime); hit && has_exp {
			if cached_exp > now + margin_ms do return .Fresh, cached_exp
		}
	}

	exp, ok := claude_oauth_read_expires_at(config_dir, is_default)
	claude_refresh_cache_put(key, ok, exp, now, mtime)
	if !ok do return .Missing, 0
	if exp <= now + margin_ms do return .Near_Expiry, exp
	return .Fresh, exp
}

// True when concurrent Claude launches for `config_dir` must serialize behind the per-account lock.
claude_refresh_needs_lock :: proc(
	config_dir: string,
	is_default: bool,
	non_oauth: bool,
	now_ms: i64 = 0,
	bypass_cache := false,
	margin_ms := CLAUDE_REFRESH_MARGIN_MS,
) -> bool {
	if non_oauth do return false
	if claude_refresh_in_flight(config_dir, now_ms > 0 ? now_ms / 1000 : 0) do return true
	state, _ := claude_oauth_token_state(config_dir, is_default, non_oauth, now_ms, bypass_cache, margin_ms)
	return state == .Near_Expiry || state == .Missing
}

// ── Cross-process lock acquire / release ────────────────────────────────────

// Non-blocking acquire of the per-account lock file (`~/.diri-odin/locks/claude-oauth-<key>.lock`).
claude_refresh_lock_try :: proc(
	config_dir: string,
	is_default: bool,
	locks_dir_override := "",
) -> (lock: Claude_Refresh_Lock, outcome: Claude_Lock_Try) {
	if claude_refresh_in_flight(config_dir) {
		return {}, .Busy
	}
	dir := claude_refresh_locks_dir(locks_dir_override)
	claude_refresh_mkdirs_0700(dir)
	key := claude_refresh_account_key(config_dir)
	path := claude_refresh_lock_path(key, locks_dir_override)
	fd := diri_lock_file_try(strings.clone_to_cstring(path, context.temp_allocator))
	if fd >= 0 {
		return Claude_Refresh_Lock{
			active      = true,
			fd          = fd,
			account_key = strings.clone(key),
			config_dir  = strings.clone(config_dir),
			is_default  = is_default,
			acquired_ms = diri_awake_ms(),
		}, .Acquired
	}
	if fd == -1 do return {}, .Busy
	return {}, .Unavailable
}

// Releases the cross-process lock and frees its owned metadata. Safe on zero-value/inactive locks.
claude_refresh_lock_release :: proc(lock: ^Claude_Refresh_Lock) {
	if lock == nil do return
	if lock.active {
		if lock.fd >= 0 do diri_lock_file_release(lock.fd)
		claude_refresh_cache_invalidate(lock.account_key)
	}
	delete(lock.account_key)
	delete(lock.config_dir)
	lock^ = {}
}

// Called when a lock-holding Claude process emits API-level progress (or prewarm/title output).
// Releases immediately once Claude's own `.oauth_refresh.lock` is not live.
claude_refresh_lock_on_progress :: proc(lock: ^Claude_Refresh_Lock) {
	if lock == nil || !lock.active do return
	if claude_refresh_in_flight(lock.config_dir) {
		lock.saw_ext = true
		return
	}
	claude_refresh_lock_release(lock)
}

// Bounded blocking acquire for background worker threads (`model_refresh.odin`, `limits.odin`) —
// NEVER call this on the daemon event loop or UI thread.
claude_refresh_lock_acquire_blocking :: proc(
	config_dir: string,
	is_default: bool,
	non_oauth: bool,
	timeout_ms := CLAUDE_REFRESH_WAIT_MAX_MS,
	locks_dir_override := "",
) -> (lock: Claude_Refresh_Lock, acquired: bool) {
	if non_oauth do return {}, false
	start := diri_awake_ms()
	for {
		if !claude_refresh_needs_lock(config_dir, is_default, non_oauth, bypass_cache = true) {
			return {}, false
		}
		l, outcome := claude_refresh_lock_try(config_dir, is_default, locks_dir_override)
		switch outcome {
		case .Acquired:    return l, true
		case .Unavailable: return {}, false
		case .Busy:
		}
		if diri_awake_ms() - start >= timeout_ms {
			return {}, false
		}
		diri_sleep_ms(i32(CLAUDE_REFRESH_POLL_MS))
	}
}

// Bounded wait for an external `.oauth_refresh.lock` to clear before killing a Claude probe child
// on a background thread (matching Zeron's `refresh_lock::settle`).
claude_refresh_settle_blocking :: proc(config_dir: string, max_ms := CLAUDE_REFRESH_SETTLE_MAX_MS) -> bool {
	if len(config_dir) == 0 do return true
	start := diri_awake_ms()
	for claude_refresh_in_flight(config_dir) {
		if diri_awake_ms() - start >= max_ms do return false
		diri_sleep_ms(i32(CLAUDE_REFRESH_POLL_MS))
	}
	return true
}

// ── Non-blocking Daemon Event Loop Gate ─────────────────────────────────────

@(private = "file")
claude_refresh_gate_enabled :: proc(d: ^Daemon) -> bool {
	if d == nil do return false
	when ODIN_TEST {
		// Under `odin test`, unrelated parallel tests spawn fake stub binaries without setting up
		// per-test lock dirs or pumping `claude_refresh_gate_tick`. Only engage the daemon gate
		// when a test isolates its locks dir or when running without fake binary overrides.
		if len(d.refresh_gate.locks_dir) > 0 || len(g_claude_refresh_locks_dir) > 0 do return true
		if len(g_ask_agent_bin_override[.Claude]) > 0 || len(g_bg_compact_test_bin) > 0 || len(g_suggest_test_bin) > 0 {
			return false
		}
	}
	return true
}

@(private = "file")
claude_refresh_gate_hold_max :: proc(d: ^Daemon) -> i64 {
	return d.refresh_gate.hold_max_ms > 0 ? d.refresh_gate.hold_max_ms : CLAUDE_REFRESH_HOLD_MAX_MS
}

@(private = "file")
claude_refresh_gate_wait_max :: proc(d: ^Daemon) -> i64 {
	return d.refresh_gate.wait_max_ms > 0 ? d.refresh_gate.wait_max_ms : CLAUDE_REFRESH_WAIT_MAX_MS
}

@(private = "file")
claude_refresh_gate_settle_max :: proc(d: ^Daemon) -> i64 {
	return d.refresh_gate.settle_max_ms > 0 ? d.refresh_gate.settle_max_ms : CLAUDE_REFRESH_SETTLE_MAX_MS
}

// True when this daemon currently holds an active refresh lock for `account_key`.
@(private = "file")
claude_refresh_gate_account_holder_busy :: proc(d: ^Daemon, account_key: string) -> bool {
	for &j in d.jobs do if j.refresh_lock.active && j.refresh_lock.account_key == account_key do return true
	if d.prewarm.refresh_lock.active && d.prewarm.refresh_lock.account_key == account_key do return true
	for &tj in d.title_jobs do if tj.refresh_lock.active && tj.refresh_lock.account_key == account_key do return true
	for &bc in d.bg_compacts do if bc.refresh_lock.active && bc.refresh_lock.account_key == account_key do return true
	for &sa in d.side_asks do if sa.refresh_lock.active && sa.refresh_lock.account_key == account_key do return true
	for &sg in d.suggest_jobs do if sg.refresh_lock.active && sg.refresh_lock.account_key == account_key do return true
	return false
}

// True when this daemon currently holds a refresh lock or has queued launches for `account_key`.
@(private = "file")
claude_refresh_gate_account_busy :: proc(d: ^Daemon, account_key: string) -> bool {
	for &p in d.refresh_gate.pending do if p.account_key == account_key do return true
	return claude_refresh_gate_account_holder_busy(d, account_key)
}

// True when any refresh lock is held, any launch is gated, or any deferred kill is waiting.
claude_refresh_gate_active :: proc(d: ^Daemon) -> bool {
	if d == nil do return false
	if len(d.refresh_gate.pending) > 0 || len(d.refresh_gate.deferred_kills) > 0 do return true
	if d.prewarm.refresh_lock.active do return true
	for &j in d.jobs do if j.refresh_lock.active do return true
	for &tj in d.title_jobs do if tj.refresh_lock.active do return true
	for &bc in d.bg_compacts do if bc.refresh_lock.active do return true
	for &sa in d.side_asks do if sa.refresh_lock.active do return true
	for &sg in d.suggest_jobs do if sg.refresh_lock.active do return true
	return false
}

// Checks whether a Claude launch for `argv` may spawn immediately or must queue in `d.refresh_gate`.
// Never blocks.
claude_refresh_gate_try_start :: proc(
	d: ^Daemon,
	argv: []cstring,
) -> (lock: Claude_Refresh_Lock, config_dir: string, is_default: bool, account_key: string, wait: bool) {
	if !claude_refresh_gate_enabled(d) do return {}, "", false, "", false
	non_oauth: bool
	config_dir, is_default, non_oauth = claude_refresh_config_dir_from_argv(argv)
	if !claude_refresh_needs_lock(config_dir, is_default, non_oauth) {
		return {}, config_dir, is_default, "", false
	}
	account_key = claude_refresh_account_key(config_dir)
	if claude_refresh_gate_account_busy(d, account_key) {
		return {}, config_dir, is_default, account_key, true
	}
	l, outcome := claude_refresh_lock_try(config_dir, is_default, d.refresh_gate.locks_dir)
	switch outcome {
	case .Acquired:    return l, config_dir, is_default, account_key, false
	case .Unavailable: return {}, config_dir, is_default, account_key, false
	case .Busy:        return {}, config_dir, is_default, account_key, true
	}
	return {}, config_dir, is_default, account_key, false
}

// Defers killing a Claude child while its config dir has a live `.oauth_refresh.lock` so we never
// interrupt a token save mid-write (matching Zeron's `retire` / `settle`).
claude_refresh_defer_kill :: proc(d: ^Daemon, pid: i32, config_dir: string) -> bool {
	if d == nil || pid <= 0 || len(config_dir) == 0 do return false
	if !claude_refresh_in_flight(config_dir) do return false
	append(&d.refresh_gate.deferred_kills, Claude_Deferred_Kill{
		pid        = pid,
		config_dir = strings.clone(config_dir),
		since_ms   = diri_awake_ms(),
	})
	return true
}

@(private = "file")
claude_pending_clone_argv :: proc(argv: []cstring) -> [dynamic]string {
	out := make([dynamic]string, 0, len(argv))
	for a in argv {
		if a == nil do break
		append(&out, strings.clone(string(a)))
	}
	return out
}

@(private = "file")
claude_pending_cargv :: proc(argv: []string, allocator := context.temp_allocator) -> [dynamic]cstring {
	out := make([dynamic]cstring, 0, len(argv) + 1, allocator)
	for a in argv do append(&out, strings.clone_to_cstring(a, allocator))
	append(&out, nil)
	return out
}

@(private = "file")
claude_pending_destroy :: proc(p: ^Claude_Pending_Launch) {
	delete(p.account_key)
	delete(p.config_dir)
	delete(p.thread_id)
	for a in p.argv do delete(a)
	delete(p.argv)
	delete(p.cwd)
	delete(p.model_id)
	delete(p.extra_key)
	delete(p.acct)
	delete(p.turn_key)
	delete(p.effective_prompt)
	for att in p.attachments do delete(att)
	delete(p.attachments)
	delete(p.title_fallback_prompt)
	delete(p.bg_cut.source_sid)
	delete(p.bg_cut.last_msg_jid)
	delete(p.bg_cut.model_id)
	delete(p.bg_cut.transcript_path)
	delete(p.bg_cut.cut_uuid)
	delete(p.side_id)
	delete(p.suggest_prompt)
	p^ = {}
}

claude_refresh_gate_destroy :: proc(d: ^Daemon) {
	if d == nil do return
	for &p in d.refresh_gate.pending do claude_pending_destroy(&p)
	delete(d.refresh_gate.pending)
	d.refresh_gate.pending = nil
	for &dk in d.refresh_gate.deferred_kills {
		if dk.pid > 0 {
			diri_proc_kill_group(dk.pid)
			ec: i32 = 0
			if diri_proc_wait_nonblock(dk.pid, &ec) == 0 do append(&d.reap_pids, dk.pid)
		}
		delete(dk.config_dir)
	}
	delete(d.refresh_gate.deferred_kills)
	d.refresh_gate.deferred_kills = nil
}

// ── Pending launch enqueue helpers ──────────────────────────────────────────

claude_refresh_gate_enqueue_turn :: proc(
	d: ^Daemon,
	account_key, config_dir: string,
	is_default: bool,
	thread_id: string,
	msg_idx: int,
	launch_spec: Model_Spec,
	extra_key, acct, turn_key, effective_prompt, cwd: string,
	attachments: []string,
	auto_compact, started_at: i64,
	stdin_prompt: bool,
	argv: []cstring,
	require_cwd := false,
) {
	atts := make([dynamic]string, 0, len(attachments))
	for att in attachments do append(&atts, strings.clone(att))
	append(&d.refresh_gate.pending, Claude_Pending_Launch{
		kind             = .Turn,
		account_key      = strings.clone(account_key),
		config_dir       = strings.clone(config_dir),
		is_default       = is_default,
		enqueued_ms      = diri_awake_ms(),
		thread_id        = strings.clone(thread_id),
		argv             = claude_pending_clone_argv(argv),
		cwd              = strings.clone(cwd),
		stdin_prompt     = stdin_prompt,
		require_cwd      = require_cwd,
		msg_idx          = msg_idx,
		model_id         = strings.clone(launch_spec.id),
		extra_key        = strings.clone(extra_key),
		acct             = strings.clone(acct),
		started_at       = started_at,
		turn_key         = strings.clone(turn_key),
		launch_spec      = launch_spec,
		effective_prompt = strings.clone(effective_prompt),
		attachments      = atts,
		auto_compact     = auto_compact,
	})
}

claude_refresh_gate_enqueue_title :: proc(
	d: ^Daemon,
	account_key, config_dir: string,
	is_default: bool,
	thread_id, title_prompt, cwd: string,
	argv: []cstring,
) {
	// Replace any older pending title for the same thread.
	#reverse for &p, i in d.refresh_gate.pending {
		if p.kind == .Title && p.thread_id == thread_id {
			claude_pending_destroy(&p)
			ordered_remove(&d.refresh_gate.pending, i)
		}
	}
	append(&d.refresh_gate.pending, Claude_Pending_Launch{
		kind                  = .Title,
		account_key           = strings.clone(account_key),
		config_dir            = strings.clone(config_dir),
		is_default            = is_default,
		enqueued_ms           = diri_awake_ms(),
		thread_id             = strings.clone(thread_id),
		argv                  = claude_pending_clone_argv(argv),
		cwd                   = strings.clone(cwd),
		title_fallback_prompt = strings.clone(title_prompt),
	})
}

claude_refresh_gate_enqueue_bg_compact :: proc(
	d: ^Daemon,
	account_key, config_dir: string,
	is_default: bool,
	thread_id: string,
	cut: Bg_Compact_Cut,
	cwd: string,
	pre_tokens: i64,
	msg_count: int,
	argv: []cstring,
) {
	claude_refresh_gate_cancel_pending_bg_compact(d, thread_id)
	append(&d.refresh_gate.pending, Claude_Pending_Launch{
		kind          = .Bg_Compact,
		account_key   = strings.clone(account_key),
		config_dir    = strings.clone(config_dir),
		is_default    = is_default,
		enqueued_ms   = diri_awake_ms(),
		thread_id     = strings.clone(thread_id),
		argv          = claude_pending_clone_argv(argv),
		cwd           = strings.clone(cwd),
		bg_cut        = Bg_Compact_Cut{
			source_sid        = strings.clone(cut.source_sid),
			msg_count         = cut.msg_count,
			last_msg_jid      = strings.clone(cut.last_msg_jid),
			model_id          = strings.clone(cut.model_id),
			transcript_path   = strings.clone(cut.transcript_path),
			transcript_size   = cut.transcript_size,
			transcript_sha256 = cut.transcript_sha256,
			cut_uuid          = strings.clone(cut.cut_uuid),
		},
		bg_pre_tokens = pre_tokens,
		bg_msg_count  = msg_count,
	})
}

claude_refresh_gate_enqueue_side_ask :: proc(
	d: ^Daemon,
	account_key, config_dir: string,
	is_default: bool,
	thread_id, side_id, cwd: string,
	argv: []cstring,
) {
	append(&d.refresh_gate.pending, Claude_Pending_Launch{
		kind        = .Side_Ask,
		account_key = strings.clone(account_key),
		config_dir  = strings.clone(config_dir),
		is_default  = is_default,
		enqueued_ms = diri_awake_ms(),
		thread_id   = strings.clone(thread_id),
		argv        = claude_pending_clone_argv(argv),
		cwd         = strings.clone(cwd),
		side_id     = strings.clone(side_id),
	})
}

claude_refresh_gate_enqueue_suggest :: proc(
	d: ^Daemon,
	account_key, config_dir: string,
	is_default: bool,
	thread_id: string,
	msg_idx: int,
	prompt, cwd: string,
	argv: []cstring,
) {
	claude_refresh_gate_cancel_pending_suggest(d, thread_id)
	append(&d.refresh_gate.pending, Claude_Pending_Launch{
		kind            = .Suggest,
		account_key     = strings.clone(account_key),
		config_dir      = strings.clone(config_dir),
		is_default      = is_default,
		enqueued_ms     = diri_awake_ms(),
		thread_id       = strings.clone(thread_id),
		argv            = claude_pending_clone_argv(argv),
		cwd             = strings.clone(cwd),
		suggest_msg_idx = msg_idx,
		suggest_prompt  = strings.clone(prompt),
	})
}

// ── Pending launch queries & cancellation ───────────────────────────────────

claude_refresh_gate_has_pending_turn :: proc(d: ^Daemon, thread_id: string) -> bool {
	if d == nil || len(thread_id) == 0 do return false
	for &p in d.refresh_gate.pending do if p.kind == .Turn && p.thread_id == thread_id do return true
	return false
}

claude_refresh_gate_pending_bg_compact_count :: proc(d: ^Daemon) -> int {
	if d == nil do return 0
	n := 0
	for &p in d.refresh_gate.pending do if p.kind == .Bg_Compact do n += 1
	return n
}

claude_refresh_gate_has_pending_bg_compact :: proc(d: ^Daemon, thread_id: string) -> bool {
	if d == nil || len(thread_id) == 0 do return false
	for &p in d.refresh_gate.pending do if p.kind == .Bg_Compact && p.thread_id == thread_id do return true
	return false
}

claude_refresh_gate_cancel_pending_turn :: proc(d: ^Daemon, thread_id: string, mark_stopped := false, mark_steered := false) -> bool {
	if d == nil || len(thread_id) == 0 do return false
	removed := false
	msg_idx := -1
	#reverse for &p, i in d.refresh_gate.pending {
		if p.kind != .Turn || p.thread_id != thread_id do continue
		msg_idx = p.msg_idx
		claude_pending_destroy(&p)
		ordered_remove(&d.refresh_gate.pending, i)
		removed = true
	}
	if !removed do return false
	tidx := store_find_thread(&d.state, thread_id)
	if tidx >= 0 {
		th := &d.state.threads[tidx]
		if mark_stopped {
			th.running = false
			th.stopped = true
			if msg_idx >= 0 && msg_idx < len(th.messages) && len(strings.trim_space(th.messages[msg_idx].text)) == 0 {
				delete(th.messages[msg_idx].text)
				th.messages[msg_idx].text = strings.clone("(Stopped)")
			}
			daemon_save_soon(d)
			daemon_broadcast_done(d, th, msg_idx)
			daemon_state_soon(d)
		} else if mark_steered {
			if msg_idx >= 0 && msg_idx < len(th.messages) && len(strings.trim_space(th.messages[msg_idx].text)) == 0 {
				delete(th.messages[msg_idx].text)
				th.messages[msg_idx].text = strings.clone(STEERED_TEXT)
			}
		}
	}
	return true
}

claude_refresh_gate_cancel_pending_bg_compact :: proc(d: ^Daemon, thread_id := "") {
	if d == nil do return
	#reverse for &p, i in d.refresh_gate.pending {
		if p.kind != .Bg_Compact do continue
		if len(thread_id) > 0 && p.thread_id != thread_id do continue
		claude_pending_destroy(&p)
		ordered_remove(&d.refresh_gate.pending, i)
	}
}

claude_refresh_gate_cancel_pending_suggest :: proc(d: ^Daemon, thread_id := "") {
	if d == nil do return
	#reverse for &p, i in d.refresh_gate.pending {
		if p.kind != .Suggest do continue
		if len(thread_id) > 0 && p.thread_id != thread_id do continue
		claude_pending_destroy(&p)
		ordered_remove(&d.refresh_gate.pending, i)
	}
}

claude_refresh_gate_cancel_pending_side_ask :: proc(d: ^Daemon, ask_id := "") {
	if d == nil do return
	#reverse for &p, i in d.refresh_gate.pending {
		if p.kind != .Side_Ask do continue
		if len(ask_id) > 0 && p.side_id != ask_id do continue
		claude_pending_destroy(&p)
		ordered_remove(&d.refresh_gate.pending, i)
	}
}

// ── Active holder check + pending launch execution (daemon_run tick) ────────

@(private = "file")
claude_refresh_check_holder :: proc(lock: ^Claude_Refresh_Lock, now_ms, hold_max_ms: i64) {
	if lock == nil || !lock.active do return
	ext := claude_refresh_in_flight(lock.config_dir)
	if ext do lock.saw_ext = true
	elapsed := now_ms - lock.acquired_ms
	// Release as soon as:
	//   1. An external `.oauth_refresh.lock` that appeared has now cleared, OR
	//   2. No external refresh is in flight and credentials now report Fresh, OR
	//   3. The startup hold cap elapsed (with a 2x absolute cap if an external lock sticks).
	if lock.saw_ext && !ext {
		claude_refresh_lock_release(lock)
		return
	}
	if !ext {
		state, _ := claude_oauth_token_state(lock.config_dir, lock.is_default, false, bypass_cache = true)
		if state == .Fresh || elapsed >= hold_max_ms {
			claude_refresh_lock_release(lock)
			return
		}
	} else if elapsed >= hold_max_ms * 2 {
		claude_refresh_lock_release(lock)
	}
}

@(private = "file")
claude_refresh_spawn_pending :: proc(d: ^Daemon, p: ^Claude_Pending_Launch, lock: ^Claude_Refresh_Lock) {
	cargv := claude_pending_cargv(p.argv[:])
	ccwd := len(p.cwd) > 0 ? strings.clone_to_cstring(p.cwd, context.temp_allocator) : cstring("")

	switch p.kind {
	case .Turn:
		tidx := store_find_thread(&d.state, p.thread_id)
		if tidx < 0 {
			claude_refresh_lock_release(lock)
			return
		}
		th := &d.state.threads[tidx]
		pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
		spawn_rc := daemon_spawn_turn_child(raw_data(cargv), ccwd, &pid, p.stdin_prompt ? &in_fd : nil, &out_fd, &err_fd, p.require_cwd)
		if spawn_rc != 0 {
			claude_refresh_lock_release(lock)
			th.running = false
			th.last_error = strings.clone(len(p.cwd) > 0 && !os.exists(p.cwd) ? fmt.tprintf("This session's folder no longer exists: %s", p.cwd) : fmt.tprintf("Failed to launch %s CLI", p.launch_spec.label))
			_ = group_settle_child_turn(&d.state, th.id, "", 0, th.last_error)
			th = &d.state.threads[store_find_thread(&d.state, th.id)]
			if len(th.parent_id) > 0 do group_relay_check(&d.state, th.parent_id)
			daemon_save_state(d)
			daemon_broadcast_done(d, th, p.msg_idx)
			daemon_broadcast_state(d)
			return
		}
		append(&d.jobs, Daemon_Job{
			thread_id    = strings.clone(th.id),
			msg_idx      = p.msg_idx,
			provider     = p.launch_spec.provider,
			model_id     = strings.clone(p.model_id),
			extra_args   = strings.clone(p.extra_key),
			pid          = pid,
			stdout_fd    = out_fd,
			stderr_fd    = err_fd,
			started_at   = p.started_at,
			stdin_fd     = in_fd,
			refresh_lock = lock^,
		})
		lock^ = {} // ownership transferred to Daemon_Job
		job := &d.jobs[len(d.jobs) - 1]
		live_begin(job, p.turn_key, p.launch_spec)
		job.live.auto_compact = p.auto_compact
		limit_job_set_account(&job.limit, p.acct, p.launch_spec.provider)
		cua_turn_begin(job, p.launch_spec.effort)
		turn_resume_on_start(d, th, p.msg_idx, p.launch_spec, p.cwd, p.started_at)
		if p.stdin_prompt {
			_ = ask_job_send_prompt(job, p.effective_prompt, p.turn_key, p.attachments[:], p.cwd)
			_ = live_claude_ask_commands(job)
		}

	case .Title:
		pid, out_fd, err_fd: i32 = -1, -1, -1
		if diri_proc_spawn_argv(raw_data(cargv), ccwd, &pid, &out_fd, &err_fd) != 0 {
			claude_refresh_lock_release(lock)
			// Fallback to Antigravity CLI print mode if `claude` failed.
			if len(p.title_fallback_prompt) > 0 {
				argv2 := make([dynamic]cstring, 0, 6, context.temp_allocator)
				append(&argv2, cstring("agy"), cstring("-p"), strings.clone_to_cstring(p.title_fallback_prompt, context.temp_allocator), nil)
				_ = cli_resolve_local_argv(&argv2, "agy", context.temp_allocator)
				if diri_proc_spawn_argv(raw_data(argv2[:]), "", &pid, &out_fd, &err_fd) != 0 do return
			} else {
				return
			}
		}
		append(&d.title_jobs, Daemon_Title_Job{
			thread_id    = strings.clone(p.thread_id),
			pid          = pid,
			stdout_fd    = out_fd,
			stderr_fd    = err_fd,
			refresh_lock = lock^,
		})
		lock^ = {}

	case .Bg_Compact:
		tidx := store_find_thread(&d.state, p.thread_id)
		if tidx < 0 {
			claude_refresh_lock_release(lock)
			return
		}
		th := &d.state.threads[tidx]
		if th.running || th.background || th.archived || len(th.queued) > 0 || th.claude_sid != p.bg_cut.source_sid || len(th.messages) != p.bg_msg_count {
			claude_refresh_lock_release(lock)
			return
		}
		pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
		if diri_proc_spawn_argv_stdin(raw_data(cargv), ccwd, &pid, &in_fd, &out_fd, &err_fd) != 0 {
			claude_refresh_lock_release(lock)
			bg_compact_attempt_record(d, p.thread_id, p.bg_cut.source_sid, p.bg_msg_count)
			return
		}
		if !daemon_job_send_line(in_fd, ask_claude_user_message("/compact")) {
			claude_refresh_lock_release(lock)
			daemon_job_drop_stdin(in_fd)
			if out_fd >= 0 do diri_fd_close(out_fd)
			if err_fd >= 0 do diri_fd_close(err_fd)
			diri_proc_kill_group(pid)
			ec: i32 = 0
			if diri_proc_wait_nonblock(pid, &ec) == 0 do append(&d.reap_pids, pid)
			bg_compact_attempt_record(d, p.thread_id, p.bg_cut.source_sid, p.bg_msg_count)
			return
		}
		append(&d.bg_compacts, Bg_Compact_Job{
			thread_id    = strings.clone(p.thread_id),
			status       = .Running,
			cut          = Bg_Compact_Cut{
				source_sid        = strings.clone(p.bg_cut.source_sid),
				msg_count         = p.bg_cut.msg_count,
				last_msg_jid      = strings.clone(p.bg_cut.last_msg_jid),
				model_id          = strings.clone(p.bg_cut.model_id),
				transcript_path   = strings.clone(p.bg_cut.transcript_path),
				transcript_size   = p.bg_cut.transcript_size,
				transcript_sha256 = p.bg_cut.transcript_sha256,
				cut_uuid          = strings.clone(p.bg_cut.cut_uuid),
			},
			cwd          = strings.clone(p.cwd),
			pid          = pid,
			stdin_fd     = in_fd,
			stdout_fd    = out_fd,
			stderr_fd    = err_fd,
			started_ms   = live_now_ms(),
			pre_tokens   = p.bg_pre_tokens,
			refresh_lock = lock^,
		})
		lock^ = {}

	case .Side_Ask:
		idx := -1
		for &sa, i in d.side_asks do if sa.id == p.side_id { idx = i; break }
		if idx < 0 {
			claude_refresh_lock_release(lock)
			return
		}
		a := &d.side_asks[idx]
		a.gated = false
		if diri_proc_spawn_argv_stdin(raw_data(cargv), ccwd, &a.pid, &a.stdin_fd, &a.stdout_fd, &a.stderr_fd) != 0 {
			claude_refresh_lock_release(lock)
			a.pid, a.stdin_fd, a.stdout_fd, a.stderr_fd = -1, -1, -1, -1
			side_finish_by_id(d, p.side_id, "", side_failed(.Claude))
			return
		}
		if !daemon_job_send_line(a.stdin_fd, a.request) {
			claude_refresh_lock_release(lock)
			side_finish_by_id(d, p.side_id, "", side_failed(.Claude))
			return
		}
		a.refresh_lock = lock^
		lock^ = {}

	case .Suggest:
		tidx := store_find_thread(&d.state, p.thread_id)
		if tidx < 0 || d.state.threads[tidx].running {
			claude_refresh_lock_release(lock)
			return
		}
		pid, in_fd, out_fd, err_fd: i32 = -1, -1, -1, -1
		if diri_proc_spawn_argv_stdin(raw_data(cargv), ccwd, &pid, &in_fd, &out_fd, &err_fd) != 0 {
			claude_refresh_lock_release(lock)
			return
		}
		_ = daemon_job_send_line(in_fd, p.suggest_prompt)
		daemon_job_close_stdin(in_fd)
		append(&d.suggest_jobs, Suggest_Job{
			thread_id    = strings.clone(p.thread_id),
			msg_idx      = p.suggest_msg_idx,
			pid          = pid,
			stdout_fd    = out_fd,
			stderr_fd    = err_fd,
			since_ms     = live_now_ms(),
			refresh_lock = lock^,
		})
		lock^ = {}
	}
}

// Non-blocking tick called from `daemon_run`:
//   1. Releases any active refresh lock whose refresh window has completed.
//   2. Starts queued pending launches (FIFO per account; distinct accounts run in parallel).
//   3. Finishes deferred kills once their external `.oauth_refresh.lock` clears or settles.
claude_refresh_gate_tick :: proc(d: ^Daemon) {
	if !claude_refresh_gate_active(d) do return
	now_ms := diri_awake_ms()
	hold_max := claude_refresh_gate_hold_max(d)
	wait_max := claude_refresh_gate_wait_max(d)
	settle_max := claude_refresh_gate_settle_max(d)

	// 1. Check active lock holders.
	for &j in d.jobs do claude_refresh_check_holder(&j.refresh_lock, now_ms, hold_max)
	claude_refresh_check_holder(&d.prewarm.refresh_lock, now_ms, hold_max)
	for &tj in d.title_jobs do claude_refresh_check_holder(&tj.refresh_lock, now_ms, hold_max)
	for &bc in d.bg_compacts do claude_refresh_check_holder(&bc.refresh_lock, now_ms, hold_max)
	for &sa in d.side_asks do claude_refresh_check_holder(&sa.refresh_lock, now_ms, hold_max)
	for &sg in d.suggest_jobs do claude_refresh_check_holder(&sg.refresh_lock, now_ms, hold_max)

	// 2. Drain pending launches (FIFO per account key; other accounts never wait on a busy key).
	if len(d.refresh_gate.pending) > 0 {
		blocked := make([dynamic]string, 0, 4, context.temp_allocator)
		is_blocked :: proc(list: []string, key: string) -> bool {
			for k in list do if k == key do return true
			return false
		}
		pi := 0
		for pi < len(d.refresh_gate.pending) {
			p := &d.refresh_gate.pending[pi]
			if is_blocked(blocked[:], p.account_key) {
				pi += 1
				continue
			}
			needs := claude_refresh_needs_lock(p.config_dir, p.is_default, false)
			timed_out := now_ms - p.enqueued_ms >= wait_max
			lock: Claude_Refresh_Lock
			go := false
			if !needs || timed_out {
				go = true
			} else if claude_refresh_gate_account_holder_busy(d, p.account_key) {
				append(&blocked, strings.clone(p.account_key, context.temp_allocator))
			} else {
				l, outcome := claude_refresh_lock_try(p.config_dir, p.is_default, d.refresh_gate.locks_dir)
				switch outcome {
				case .Acquired:
					lock = l
					go = true
				case .Unavailable:
					go = true
				case .Busy:
					append(&blocked, strings.clone(p.account_key, context.temp_allocator))
				}
			}
			if !go {
				pi += 1
				continue
			}
			// Pop before spawning so spawn side-effects cannot invalidate pointer `p`.
			item := d.refresh_gate.pending[pi]
			ordered_remove(&d.refresh_gate.pending, pi)
			claude_refresh_spawn_pending(d, &item, &lock)
			claude_refresh_lock_release(&lock) // no-op if ownership transferred
			claude_pending_destroy(&item)
		}
	}

	// 3. Complete deferred kills once external refresh settles or times out.
	di := 0
	for di < len(d.refresh_gate.deferred_kills) {
		dk := &d.refresh_gate.deferred_kills[di]
		if !claude_refresh_in_flight(dk.config_dir) || now_ms - dk.since_ms >= settle_max {
			if dk.pid > 0 {
				diri_proc_kill_group(dk.pid)
				ec: i32 = 0
				if diri_proc_wait_nonblock(dk.pid, &ec) == 0 do append(&d.reap_pids, dk.pid)
			}
			delete(dk.config_dir)
			ordered_remove(&d.refresh_gate.deferred_kills, di)
		} else {
			di += 1
		}
	}
}
