package diri

// Automatic & per-host account credential syncing for remote hosts.
//
// When a session or chat turn launches on an SSH host, Diri resolves which local account applies
// to (host, provider):
//   - Default ("Same as this Mac"): follows this Mac's active account (or the CLI's default login
//     when no extra accounts are configured), so signing in once locally makes remote hosts work
//     without logging in again.
//   - Pinned account: uses the specific account assigned to that host in Settings › Hosts.
//   - Host's own login (HOST_ACCOUNT_OWN): sends nothing; the host uses whatever is logged in there.
//
// Credentials travel ONLY inside `rproto.Msg.Sync_Auth` frames over the authenticated SSH link,
// are written owner-only (0600, no symlinks) by `diri-odin-host serve`, are never logged or placed
// in argv, and are zeroed in memory after queueing.

import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import rp "../rproto"

// Tests: disable reading the real macOS Keychain (always defaults off under ODIN_TEST).
g_remote_auth_keychain_override: proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool)

Remote_Auth_Mode :: enum u8 {
	None,     // no local credential available (fail soft: let host try its own)
	Host_Own, // explicitly assigned to use the host's own login
	Synced,   // local credential resolved and ready to send
}

Remote_Auth_Payload :: struct {
	mode:     Remote_Auth_Mode,
	provider: Agent_Provider,
	slot:     string, // safe valid_slot identifier
	data:     []u8,   // credential JSON bytes (temp allocator)
	env_kv:   string, // optional extra Spawn env ("DIRI_CLAUDE_AUTH_SLOT=<slot>")
}

// Extracts `{"<key>":<exact json value>}` verbatim from a JSON object, preserving exact integer
// formatting (e.g. millisecond timestamps) and dropping unrelated sibling keys (like mcpOAuth).
remote_auth_extract_json_member :: proc(raw: []u8, key: string, allocator := context.temp_allocator) -> ([]u8, bool) {
	if len(raw) == 0 || len(key) == 0 do return nil, false
	// First verify it is valid JSON and the key exists as an object.
	val, err := json.parse(raw, allocator = context.temp_allocator)
	if err != .None do return nil, false
	root, is_o := val.(json.Object)
	if !is_o do return nil, false
	mv, has := root[key]
	if !has do return nil, false
	if _, is_mo := mv.(json.Object); !is_mo do return nil, false

	// Scan top-level object members to slice the exact bytes of the value.
	i := 0
	n := len(raw)
	skip_ws :: proc(b: []u8, p: ^int) {
		for p^ < len(b) {
			switch b[p^] {
			case ' ', '\t', '\r', '\n': p^ += 1
			case: return
			}
		}
	}
	skip_str :: proc(b: []u8, p: ^int) -> (start, end: int, ok: bool) {
		if p^ >= len(b) || b[p^] != '"' do return 0, 0, false
		p^ += 1
		start = p^
		for p^ < len(b) {
			c := b[p^]
			if c == '\\' {
				p^ += 2
				continue
			}
			if c == '"' {
				end = p^
				p^ += 1
				return start, end, true
			}
			p^ += 1
		}
		return 0, 0, false
	}
	skip_val :: proc(b: []u8, p: ^int) -> (start, end: int, ok: bool) {
		skip_ws(b, p)
		if p^ >= len(b) do return 0, 0, false
		start = p^
		switch b[p^] {
		case '"':
			_, _, sok := skip_str(b, p)
			return start, p^, sok
		case '{', '[':
			depth := 0
			for p^ < len(b) {
				c := b[p^]
				if c == '"' {
					if _, _, sok := skip_str(b, p); !sok do return 0, 0, false
					continue
				}
				if c == '{' || c == '[' do depth += 1
				else if c == '}' || c == ']' {
					depth -= 1
					p^ += 1
					if depth == 0 do return start, p^, true
					continue
				}
				p^ += 1
			}
			return 0, 0, false
		case:
			for p^ < len(b) {
				switch b[p^] {
				case ',', '}', ']', ' ', '\t', '\r', '\n':
					return start, p^, p^ > start
				}
				p^ += 1
			}
			return start, p^, p^ > start
		}
	}

	skip_ws(raw, &i)
	if i >= n || raw[i] != '{' do return nil, false
	i += 1
	for i < n {
		skip_ws(raw, &i)
		if i < n && raw[i] == '}' do break
		ks, ke, kok := skip_str(raw, &i)
		if !kok do return nil, false
		skip_ws(raw, &i)
		if i >= n || raw[i] != ':' do return nil, false
		i += 1
		vs, ve, vok := skip_val(raw, &i)
		if !vok do return nil, false
		if string(raw[ks:ke]) == key {
			sb := strings.builder_make(0, ve - vs + len(key) + 6, allocator)
			strings.write_string(&sb, `{"`)
			strings.write_string(&sb, key)
			strings.write_string(&sb, `":`)
			strings.write_bytes(&sb, raw[vs:ve])
			strings.write_byte(&sb, '}')
			return sb.buf[:], true
		}
		skip_ws(raw, &i)
		if i < n && raw[i] == ',' do i += 1
	}
	return nil, false
}

// Claude Code's macOS Keychain service name: "Claude Code-credentials" for the default login, or
// "Claude Code-credentials-<sha256(dir)[:8]>" for a CLAUDE_SECURESTORAGE_CONFIG_DIR slot.
remote_auth_claude_keychain_service :: proc(slot_dir: string, allocator := context.temp_allocator) -> string {
	if len(slot_dir) == 0 do return strings.clone("Claude Code-credentials", allocator)
	d := hash.hash_bytes(.SHA256, transmute([]u8)slot_dir, context.temp_allocator)
	hex := remote_hex(d[:4], context.temp_allocator)
	return strings.concatenate({"Claude Code-credentials-", hex}, allocator)
}

// What to ask the Keychain for that login, in order. It can hold several items of one name, each under a
// user's: Claude Code reads and writes $USER's, and a process without one leaves another beside it that
// may have no login in it. Asked by name alone, the Keychain gives whichever it finds first.
claude_keychain_asks :: proc(service, user: string, allocator := context.temp_allocator) -> [][]string {
	asks := make([dynamic][]string, 0, 2, allocator)
	if len(user) > 0 do append(&asks, slice.clone([]string{"/usr/bin/security", "find-generic-password", "-a", user, "-s", service, "-w"}, allocator))
	append(&asks, slice.clone([]string{"/usr/bin/security", "find-generic-password", "-s", service, "-w"}, allocator))
	return asks[:]
}

@(private = "file")
read_claude_keychain :: proc(service: string, allocator := context.temp_allocator) -> ([]u8, bool) {
	if g_remote_auth_keychain_override != nil {
		return g_remote_auth_keychain_override(service, allocator)
	}
	when ODIN_OS == .Darwin && !ODIN_TEST {
		for ask in claude_keychain_asks(service, os.get_env("USER", context.temp_allocator)) {
			st, stdout_b, _, perr := proc_exec(os.Process_Desc{command = ask}, allocator)
			if perr != nil || !st.exited || st.exit_code != 0 do continue
			trimmed := strings.trim_space(string(stdout_b))
			if len(trimmed) > 0 do return transmute([]u8)trimmed, true
		}
	}
	return nil, false
}

@(private = "file")
read_regular_small :: proc(path: string, max_bytes := rp.SYNC_AUTH_MAX_BYTES) -> ([]u8, bool) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size <= 0 || fi.size > i64(max_bytes) do return nil, false
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(data) == 0 do return nil, false
	return data, true
}

@(private = "file")
resolve_claude_creds :: proc(s: ^Accounts_Store, acc: ^Account, home: string) -> (slot: string, data: []u8, ok: bool) {
	slot = "default"
	slot_dir := ""
	if acc != nil {
		if rp.valid_slot(acc.id) do slot = acc.id
		if !acc.builtin do slot_dir = accounts_slot_dir(s, acc)
	}
	// 1. macOS Keychain first (where Claude stores fresh OAuth tokens on macOS).
	svc := remote_auth_claude_keychain_service(slot_dir)
	if raw, kok := read_claude_keychain(svc); kok {
		if oauth, ook := remote_auth_extract_json_member(raw, "claudeAiOauth"); ook {
			mem.zero_slice(raw)
			return slot, oauth, true
		}
		mem.zero_slice(raw)
	}
	// 2. Fallback to .credentials.json on disk (Linux/Windows, or macOS file store).
	cred_path := len(slot_dir) > 0 ? fmt.tprintf("%s/.credentials.json", slot_dir) : fmt.tprintf("%s/.claude/.credentials.json", home)
	if raw, fok := read_regular_small(cred_path); fok {
		if oauth, ook := remote_auth_extract_json_member(raw, "claudeAiOauth"); ook {
			mem.zero_slice(raw)
			return slot, oauth, true
		}
		mem.zero_slice(raw)
	}
	return "", nil, false
}

@(private = "file")
resolve_codex_creds :: proc(s: ^Accounts_Store, acc: ^Account, home: string) -> (slot: string, data: []u8, ok: bool) {
	slot = "default"
	live := fmt.tprintf("%s/.codex/auth.json", home)
	if acc == nil {
		d, lok := read_regular_small(live)
		return slot, d, lok
	}
	if rp.valid_slot(acc.id) do slot = acc.id
	// Prefer the live file when this account is currently active (Codex refreshes tokens in place).
	if login_live_holds(s, acc) {
		if d, lok := read_regular_small(live); lok do return slot, d, true
	}
	d, sok := read_regular_small(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, acc)))
	return slot, d, sok
}

@(private = "file")
resolve_gemini_creds :: proc(s: ^Accounts_Store, acc: ^Account, home: string) -> (slot: string, data: []u8, ok: bool) {
	slot = "default"
	live := gemini_token_path(home)
	if acc == nil {
		d, lok := read_regular_small(live)
		return slot, d, lok
	}
	if rp.valid_slot(acc.id) do slot = acc.id
	// Prefer the live file when this account is currently active (agy refreshes tokens in place).
	if login_live_holds(s, acc) {
		if d, lok := read_regular_small(live); lok do return slot, d, true
	}
	d, _, sok := login_slot_read(s, acc)
	return slot, d, sok
}

@(private = "file")
resolve_grok_creds :: proc(s: ^Accounts_Store, acc: ^Account, home: string) -> (slot: string, data: []u8, ok: bool) {
	slot = "default"
	live := fmt.tprintf("%s/.grok/auth.json", home)
	if acc == nil {
		d, lok := read_regular_small(live)
		return slot, d, lok
	}
	if rp.valid_slot(acc.id) do slot = acc.id
	if login_live_holds(s, acc) {
		if d, lok := read_regular_small(live); lok do return slot, d, true
	}
	d, sok := read_regular_small(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, acc)))
	return slot, d, sok
}

// Resolves which local credential (if any) should be provisioned on `host` for `p`.
remote_auth_resolve :: proc(s: ^Accounts_Store, host: string, p: Agent_Provider, space := "") -> Remote_Auth_Payload {
	if p == .Acp || len(host) == 0 do return Remote_Auth_Payload{mode = .None, provider = p}
	assigned := s != nil ? accounts_host_get(s, host, p) : ""
	if assigned == HOST_ACCOUNT_OWN {
		return Remote_Auth_Payload{mode = .Host_Own, provider = p}
	}
	acc: ^Account
	if s != nil {
		if len(assigned) > 0 {
			acc = accounts_find(s, assigned)
		} else {
			acc = accounts_for_space(s, p, space, diri_now_unix()).use
		}
	}
	home := s != nil ? accounts_home(s) : os.get_env("HOME", context.temp_allocator)
	if len(home) == 0 do return Remote_Auth_Payload{mode = .None, provider = p}

	slot: string
	data: []u8
	ok: bool
	#partial switch p {
	case .Claude: slot, data, ok = resolve_claude_creds(s, acc, home)
	case .Codex:  slot, data, ok = resolve_codex_creds(s, acc, home)
	case .Gemini: slot, data, ok = resolve_gemini_creds(s, acc, home)
	case .Grok:   slot, data, ok = resolve_grok_creds(s, acc, home)
	}
	if !ok || len(data) == 0 || len(data) > rp.SYNC_AUTH_MAX_BYTES {
		return Remote_Auth_Payload{mode = .None, provider = p}
	}
	env_kv := p == .Claude ? fmt.tprintf("DIRI_CLAUDE_AUTH_SLOT=%s", slot) : ""
	return Remote_Auth_Payload{
		mode     = .Synced,
		provider = p,
		slot     = slot,
		data     = data,
		env_kv   = env_kv,
	}
}

// Queues a Sync_Auth frame on `cn` before a Spawn if the resolved credentials changed since the
// last sync on this connection, and appends any needed Spawn env override (Claude slot).
remote_auth_prepare_conn :: proc(cn: ^Remote_Conn, s: ^Accounts_Store, host: string, p: Agent_Provider, env: ^[dynamic]string, space := "") {
	if cn == nil || p == .Acp || len(host) == 0 do return
	res := remote_auth_resolve(s, host, p, space)
	if res.mode != .Synced do return
	defer mem.zero_slice(res.data)
	if len(res.env_kv) > 0 && env != nil {
		append(env, res.env_kv)
	}
	// Deduplicate identical payloads while the connection stays up.
	hctx: hash.Context
	hash.init(&hctx, .SHA256)
	hash.update(&hctx, transmute([]u8)provider_name(p))
	hash.update(&hctx, []u8{0})
	hash.update(&hctx, transmute([]u8)res.slot)
	hash.update(&hctx, []u8{0})
	hash.update(&hctx, res.data)
	digest: [32]u8
	hash.final(&hctx, digest[:])

	sync.mutex_lock(&cn.mu)
	already := cn.auth_synced[p] && cn.auth_sha[p] == digest
	if !already {
		cn.auth_synced[p] = true
		cn.auth_sha[p] = digest
	}
	sync.mutex_unlock(&cn.mu)
	if already do return

	frame := make([dynamic]u8)
	rp.write_sync_auth(&frame, rp.Sync_Auth_Req{
		req      = 0,
		provider = provider_name(p),
		slot     = res.slot,
		data     = res.data,
	})
	remote_conn_push(cn, Remote_Cmd{kind = .Sync_Auth, frame = frame[:]})
}

remote_auth_provider_for_tui :: proc(k: Tui_Agent_Kind) -> (Agent_Provider, bool) {
	#partial switch k {
	case .Claude: return .Claude, true
	case .Codex:  return .Codex, true
	case .Gemini, .Antigravity: return .Gemini, true // the token is Antigravity's
	case .Grok, .Cursor: return .Grok, true
	}
	return .Claude, false
}

// App-side entry point (remote terminals): loads accounts.json from disk when the app process
// does not hold the daemon's live store, so Diri 1.0 `store` paths are resolved accurately too.
remote_auth_prepare_tui :: proc(cn: ^Remote_Conn, host: string, k: Tui_Agent_Kind, env: ^[dynamic]string) {
	p, ok := remote_auth_provider_for_tui(k)
	if !ok do return
	if g_accounts.loaded {
		remote_auth_prepare_conn(cn, &g_accounts, host, p, env)
		return
	}
	if g_remote.no_persist do return
	tmp: Accounts_Store
	accounts_load(&tmp, diri_data_dir(context.temp_allocator))
	defer accounts_clear(&tmp)
	defer delete(tmp.dir)
	defer delete(tmp.accounts)
	defer delete(tmp.host_assigns)
	defer delete(tmp.diri1_done)
	remote_auth_prepare_conn(cn, &tmp, host, p, env)
}
