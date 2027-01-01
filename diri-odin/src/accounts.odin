package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// ── Accounts: several logins per agent, switched for every session ──────────
// Same model as Diri 1.0 (diri/ACCOUNTS.md, PR #394): one shared conversation home per agent
// (~/.claude, ~/.codex), so a switch moves no history and every session keeps its conversation id.
// - Claude Code: each extra account owns a private credential store directory, passed to the CLI
//   as CLAUDE_SECURESTORAGE_CONFIG_DIR (Claude names its Keychain item after that path). The
//   default login needs no store. No token is ever copied.
// - Codex: each account keeps its auth.json in a private slot; the active one is swapped into
//   ~/.codex/auth.json (Codex reads it once per launch). Switching away first saves the live file
//   back to its own slot when it still belongs to that account (Codex refreshes tokens in place).
// Odin starts a fresh CLI process per chat turn, so switching the active account moves every open
// session on its next turn; paused sessions of that agent continue at once.
//
// The daemon owns the catalog (accounts.json beside state.json, 0600) and the slots
// (logins/<agent>/<id>, 0700). Credentials are never read into responses, logs or argv. Tests set
// `Accounts_Store.home` to a scratch HOME.

Account :: struct {
	id:            string,
	provider:      Agent_Provider,
	name:          string, // the login's email when known
	builtin:       bool,   // Claude: the login Claude uses with no store of its own
	limited_until: i64,    // unix; the account hit a limit that resets then
	ident:         string, // whose login it is, as the agent names it (not secret); stays in the daemon
	twin:          string, // the account before this one that is the same login, signed in to twice (space_accounts.odin)
	has_login:     bool,
	store:         string, // a login store this account reads in place (Diri 1.0's slot); "" = its own slot
	diri1_id:      string, // the Diri 1.0 profile it came from (diri1_accounts.odin)
	named:         bool,   // the name was chosen (in 1.0): sign-ins never rename it to the email
}

HOST_ACCOUNT_OWN :: "host"

Host_Account_Assign :: struct {
	host:     string,
	provider: Agent_Provider,
	account:  string, // account id, or HOST_ACCOUNT_OWN = use the host's own login
}

Accounts_Store :: struct {
	dir:          string, // where accounts.json and logins/ live
	accounts:     [dynamic]Account,
	active:       [Agent_Provider]string,
	host_assigns: [dynamic]Host_Account_Assign,
	space_assigns: [dynamic]Space_Account, // space_accounts.odin
	rotate:       bool,
	loaded:       bool,
	next_seq:     int,
	home:         string, // tests: a scratch HOME ("" = $HOME)
	diri1_done:   [dynamic]string, // Diri 1.0 profiles already brought over (never again, even if removed)
}

g_accounts: Accounts_Store
accounts_home :: proc(s: ^Accounts_Store) -> string {
	if len(s.home) > 0 do return s.home
	when ODIN_TEST {
		return fmt.tprintf("%s/fake-home", diri_data_dir(context.temp_allocator)) // never the person's own
	}
	return os.get_env("HOME", context.temp_allocator)
}

accounts_find :: proc(s: ^Accounts_Store, id: string) -> ^Account {
	if len(id) == 0 do return nil
	for &a in s.accounts do if a.id == id do return &a
	return nil
}

accounts_count :: proc(s: ^Accounts_Store, p: Agent_Provider) -> int {
	n := 0
	for &a in s.accounts do if a.provider == p do n += 1
	return n
}

accounts_slot_dir :: proc(s: ^Accounts_Store, a: ^Account, allocator := context.temp_allocator) -> string {
	if len(a.store) > 0 do return strings.clone(a.store, allocator) // read in place, never written
	return accounts_own_slot_dir(s, a, allocator)
}

// Where Odin itself writes this account's login.
accounts_own_slot_dir :: proc(s: ^Accounts_Store, a: ^Account, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/logins/%s/%s", s.dir, provider_name(a.provider), a.id, allocator = allocator)
}

acc_mkdirs :: proc(path: string) {
	// Every level we create is owner-only.
	parts := strings.split(path, "/", context.temp_allocator)
	cur := ""
	for p, i in parts {
		if i == 0 && len(p) == 0 do continue
		cur = i == 0 ? p : fmt.tprintf("%s/%s", cur, p) // "C:" on Windows, "" before a leading slash
		if !os.exists(cur) do diri_posix_mkdir_0700(strings.clone_to_cstring(cur, context.temp_allocator))
	}
}

@(private = "file")
acc_read_regular :: proc(path: string, max_bytes := 1 << 20) -> ([]u8, bool) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil do return nil, false
	if fi.type != .Regular || fi.size > i64(max_bytes) do return nil, false // no symlinks, nothing odd
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return nil, false
	return data, true
}

@(private = "file")
acc_write_private :: proc(path: string, data: []u8) -> bool {
	if fi, err := os.lstat(path, context.temp_allocator); err == nil && fi.type == .Symlink do return false
	return diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(data), i32(len(data))) == 0
}

// ── Identity (no secrets leave these procs) ──────────────────────────────────

@(private = "file")
acc_b64url :: proc(s: string) -> []u8 {
	out := make([dynamic]u8, 0, len(s) * 3 / 4 + 3, context.temp_allocator)
	acc: u32 = 0
	bits: u32 = 0
	for c in transmute([]u8)s {
		v: u32
		switch c {
		case 'A' ..= 'Z': v = u32(c - 'A')
		case 'a' ..= 'z': v = u32(c - 'a') + 26
		case '0' ..= '9': v = u32(c - '0') + 52
		case '-', '+':    v = 62
		case '_', '/':    v = 63
		case:             continue
		}
		acc = acc << 6 | v
		bits += 6
		if bits >= 8 {
			bits -= 8
			append(&out, u8(acc >> bits))
		}
	}
	return out[:]
}

// Codex auth.json: the account id and the email its ID token names.
accounts_codex_identity :: proc(data: []u8) -> (account_id, email: string) {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, ok := val.(json.Object)
	if !ok do return
	tv, has := root["tokens"]
	if !has do return
	tok, is_t := tv.(json.Object)
	if !is_t do return
	account_id = json_obj_str(tok, "account_id", "")
	idt := json_obj_str(tok, "id_token", "")
	parts := strings.split(idt, ".", context.temp_allocator)
	if len(parts) >= 2 {
		pv, perr := json.parse(acc_b64url(parts[1]), allocator = context.temp_allocator)
		if perr == .None {
			if po, is_o := pv.(json.Object); is_o do email = json_obj_str(po, "email", "")
		}
	}
	return
}

// Claude's account record (`oauthAccount.emailAddress`) in a .claude.json.
accounts_claude_email :: proc(path: string) -> (email: string, signed_in: bool) {
	email, _, signed_in = accounts_claude_identity(path)
	return
}

// `ident`: the person and the organization, since one email can have a plan in each.
accounts_claude_identity :: proc(path: string) -> (email, ident: string, signed_in: bool) {
	data, ok := acc_read_regular(path, 8 << 20)
	if !ok do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, is_o := val.(json.Object)
	if !is_o do return
	ov, has := root["oauthAccount"]
	if !has do return
	oo, is_oo := ov.(json.Object)
	if !is_oo do return
	if who := json_obj_str(oo, "accountUuid", ""); len(who) > 0 do ident = fmt.tprintf("%s/%s", who, json_obj_str(oo, "organizationUuid", ""))
	return json_obj_str(oo, "emailAddress", ""), ident, true
}

// Gemini (agy) antigravity-oauth-token: the email its ID token names (not secret).
accounts_gemini_email :: proc(data: []u8) -> string {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return ""
	root, ok := val.(json.Object)
	if !ok do return ""
	return json_obj_str(root, "id_token_email", "")
}

// agy's login file under `home`. Some agy installs save it as `antigravity-oauth-token-unified`,
// others as `antigravity-oauth-token`, and each reads only its own. The one that exists, the
// newer when both do; with neither, the older name, which every agy before 1.6 reads.
gemini_token_path :: proc(home: string) -> string {
	unified := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token-unified", home)
	legacy := fmt.tprintf("%s/.gemini/antigravity-cli/antigravity-oauth-token", home)
	fu, eu := os.stat(unified, context.temp_allocator)
	fl, el := os.stat(legacy, context.temp_allocator)
	if eu != nil do return legacy
	if el != nil do return unified
	return time.diff(fl.modification_time, fu.modification_time) >= 0 ? unified : legacy
}

// Reads a Gemini account slot's token file, promoting one written by `env HOME=<slot> agy login`.
accounts_gemini_slot_token :: proc(s: ^Accounts_Store, a: ^Account) -> ([]u8, bool) {
	dir := accounts_slot_dir(s, a)
	direct := fmt.tprintf("%s/antigravity-oauth-token", dir)
	if data, ok := acc_read_regular(direct); ok do return data, true
	if data, ok := acc_read_regular(gemini_token_path(dir)); ok {
		own := accounts_own_slot_dir(s, a)
		acc_mkdirs(own)
		_ = acc_write_private(fmt.tprintf("%s/antigravity-oauth-token", own), data)
		return data, true
	}
	return nil, false
}

// Grok Build auth.json (~/.grok/auth.json or ~/.cursor/sdk/auth.json):
// extracts stable account identity and email without ever exposing secrets.
accounts_grok_identity :: proc(data: []u8) -> (ident, email: string) {
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	root, ok := val.(json.Object)
	if !ok do return
	// Cursor SDK auth.json shape: {"apiKey": "...", "email": "..."}
	if len(json_obj_str(root, "apiKey", "")) > 0 {
		email = json_obj_str(root, "email", "")
		ident = len(email) > 0 ? email : "cursor-sdk"
		return
	}
	// Grok CLI auth.json shape: {"https://auth.x.ai::client": {"key":"...", "email":"...", "user_id":"..."}}
	best_xai := false
	for map_k, entry_v in root {
		eo, is_eo := entry_v.(json.Object)
		if !is_eo || len(json_obj_str(eo, "key", "")) == 0 do continue
		issuer := json_obj_str(eo, "oidc_issuer", map_k)
		is_xai := strings.has_prefix(issuer, "https://auth.x.ai")
		uid := json_obj_str(eo, "user_id", json_obj_str(eo, "principal_id", ""))
		em := json_obj_str(eo, "email", "")
		if len(em) == 0 || len(uid) == 0 {
			for tok_k in ([2]string{"id_token", "key"}) {
				jwt := json_obj_str(eo, tok_k, "")
				parts := strings.split(jwt, ".", context.temp_allocator)
				if len(parts) < 2 do continue
				pv, perr := json.parse(acc_b64url(parts[1]), allocator = context.temp_allocator)
				if perr != .None do continue
				if po, is_o := pv.(json.Object); is_o {
					if len(em) == 0 do em = json_obj_str(po, "email", "")
					if len(uid) == 0 do uid = json_obj_str(po, "sub", "")
				}
			}
		}
		id_cand := len(uid) > 0 ? uid : (len(em) > 0 ? em : map_k)
		if len(ident) == 0 || (is_xai && !best_xai) {
			ident = id_cand
			email = em
			best_xai = is_xai
		}
	}
	return
}

// Re-reads which accounts have a login and whose it is. Cheap: a few small files.
accounts_refresh :: proc(s: ^Accounts_Store) -> (changed: bool) {
	home := accounts_home(s)
	for &a in s.accounts {
		email := ""
		has := false
		#partial switch a.provider { // ACP agents have no Diri-managed accounts
		case .Claude:
			ident := ""
			if a.builtin {
				email, ident, has = accounts_claude_identity(fmt.tprintf("%s/.claude.json", home))
			} else {
				email, ident, has = accounts_claude_identity(fmt.tprintf("%s/.claude.json", accounts_slot_dir(s, &a)))
				if !has && len(a.store) > 0 do email, has = diri1_claude_store_identity(a.store) // diri1_accounts.odin
			}
			if ident != a.ident {
				replace_str(&a.ident, ident)
				changed = true
			}
		case .Codex:
			if data, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, &a))); ok {
				id, em := accounts_codex_identity(data)
				has = true
				email = em
				if len(id) > 0 && id != a.ident {
					delete(a.ident)
					a.ident = strings.clone(id)
					changed = true
				}
			}
		case .Gemini:
			if data, ok := accounts_gemini_slot_token(s, &a); ok {
				em := accounts_gemini_email(data)
				has = true
				email = em
				if len(em) > 0 && em != a.ident {
					delete(a.ident)
					a.ident = strings.clone(em)
					changed = true
				}
			}
		case .Grok:
			if data, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, &a))); ok {
				id, em := accounts_grok_identity(data)
				if len(id) > 0 || len(em) > 0 {
					has = true
					email = em
					if len(id) > 0 && id != a.ident {
						delete(a.ident)
						a.ident = strings.clone(id)
						changed = true
					}
				}
			}
		}
		if has != a.has_login {a.has_login = has; changed = true}
		if len(email) > 0 && email != a.name && !a.named {
			delete(a.name)
			a.name = strings.clone(email)
			changed = true
		}
	}
	accounts_mark_twins(s)
	return
}

// ── Persistence ──────────────────────────────────────────────────────────────

accounts_write_json :: proc(sb: ^strings.Builder, s: ^Accounts_Store, for_clients: bool) {
	fmt.sbprintf(sb, "{{\"version\":1,\"rotate\":%v,\"active\":{{", s.rotate)
	first := true
	for p in Agent_Provider {
		if len(s.active[p]) == 0 do continue
		if !first do strings.write_byte(sb, ',')
		first = false
		json_write_str(sb, provider_name(p))
		strings.write_byte(sb, ':')
		json_write_str(sb, s.active[p])
	}
	fmt.sbprintf(sb, "}},\"seq\":%d,\"accounts\":[", s.next_seq)
	for &a, i in s.accounts {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"id\":")
		json_write_str(sb, a.id)
		strings.write_string(sb, ",\"agent\":")
		json_write_str(sb, provider_name(a.provider))
		strings.write_string(sb, ",\"name\":")
		json_write_str(sb, a.name)
		if a.builtin do strings.write_string(sb, ",\"builtin\":true")
		if a.limited_until > 0 do fmt.sbprintf(sb, ",\"limited_until\":%d", a.limited_until)
		if a.has_login do strings.write_string(sb, ",\"has_login\":true")
		if !for_clients && len(a.ident) > 0 {
			strings.write_string(sb, ",\"ident\":")
			json_write_str(sb, a.ident)
		}
		if !for_clients && len(a.store) > 0 {
			strings.write_string(sb, ",\"store\":")
			json_write_str(sb, a.store)
		}
		if len(a.diri1_id) > 0 {
			strings.write_string(sb, ",\"diri1\":")
			json_write_str(sb, a.diri1_id)
		}
		if len(a.twin) > 0 {
			strings.write_string(sb, ",\"twin\":")
			json_write_str(sb, a.twin)
		}
		if a.named do strings.write_string(sb, ",\"named\":true")
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
	if len(s.host_assigns) > 0 {
		// Group by host into {"host": {"claude": "id", ...}}.
		seen := make([dynamic]string, 0, len(s.host_assigns), context.temp_allocator)
		for &ha in s.host_assigns {
			dup := false
			for sh in seen do if sh == ha.host { dup = true; break }
			if !dup do append(&seen, ha.host)
		}
		strings.write_string(sb, ",\"host_accounts\":{")
		for h, hi in seen {
			if hi > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, h)
			strings.write_string(sb, ":{")
			pf := true
			for &ha in s.host_assigns {
				if ha.host != h || len(ha.account) == 0 do continue
				if !pf do strings.write_byte(sb, ',')
				pf = false
				json_write_str(sb, provider_name(ha.provider))
				strings.write_byte(sb, ':')
				json_write_str(sb, ha.account)
			}
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, '}')
	}
	space_accounts_write(sb, s)
	if !for_clients && len(s.diri1_done) > 0 {
		strings.write_string(sb, ",\"diri1_done\":[")
		for d, i in s.diri1_done {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, d)
		}
		strings.write_byte(sb, ']')
	}
	strings.write_byte(sb, '}')
}

accounts_clear :: proc(s: ^Accounts_Store) {
	for &a in s.accounts {
		delete(a.id); delete(a.name); delete(a.ident); delete(a.store); delete(a.diri1_id); delete(a.twin)
	}
	clear(&s.accounts)
	for d in s.diri1_done do delete(d)
	clear(&s.diri1_done)
	for &ha in s.host_assigns {
		delete(ha.host)
		delete(ha.account)
	}
	clear(&s.host_assigns)
	for x in s.space_assigns do space_account_free(x)
	clear(&s.space_assigns)
	for p in Agent_Provider {
		delete(s.active[p])
		s.active[p] = ""
	}
}

accounts_parse_obj :: proc(s: ^Accounts_Store, root: json.Object) {
	accounts_clear(s)
	s.rotate = json_obj_bool(root, "rotate", false)
	s.next_seq = json_obj_int(root, "seq", 0)
	if av, ok := root["active"]; ok {
		if ao, is_o := av.(json.Object); is_o {
			for p in Agent_Provider do s.active[p] = strings.clone(json_obj_str(ao, provider_name(p), ""))
		}
	}
	if lv, ok := root["accounts"]; ok {
		if arr, is_a := lv.(json.Array); is_a {
			for item in arr {
				o, is_o := item.(json.Object)
				if !is_o do continue
				p, pok := acc_provider_from(json_obj_str(o, "agent", ""))
				id := json_obj_str(o, "id", "")
				if !pok || len(id) == 0 do continue
				append(&s.accounts, Account{
					id            = strings.clone(id),
					provider      = p,
					name          = strings.clone(json_obj_str(o, "name", "")),
					builtin       = json_obj_bool(o, "builtin", false),
					limited_until = json_obj_i64(o, "limited_until", 0),
					ident         = strings.clone(json_obj_str(o, "ident", "")),
					has_login     = json_obj_bool(o, "has_login", false),
					store         = strings.clone(json_obj_str(o, "store", "")),
					diri1_id      = strings.clone(json_obj_str(o, "diri1", "")),
					named         = json_obj_bool(o, "named", false),
					twin          = strings.clone(json_obj_str(o, "twin", "")),
				})
			}
		}
	}
	if dv, ok := root["diri1_done"]; ok {
		if arr, is_a := dv.(json.Array); is_a {
			for item in arr do if str, is_s := item.(json.String); is_s do append(&s.diri1_done, strings.clone(string(str)))
		}
	}
	space_accounts_parse(s, root)
	if hv, ok := root["host_accounts"]; ok {
		if ho, is_o := hv.(json.Object); is_o {
			for hname, pmap in ho {
				if len(hname) == 0 || !remote_valid_target(hname) do continue
				po, is_po := pmap.(json.Object)
				if !is_po do continue
				for pname, aid_v in po {
					p, pok := acc_provider_from(pname)
					aid, is_s := aid_v.(json.String)
					if !pok || !is_s || len(aid) == 0 do continue
					append(&s.host_assigns, Host_Account_Assign{
						host     = strings.clone(hname),
						provider = p,
						account  = strings.clone(string(aid)),
					})
				}
			}
		}
	}
}

accounts_path :: proc(s: ^Accounts_Store) -> string {
	return fmt.tprintf("%s/accounts.json", s.dir)
}

accounts_load :: proc(s: ^Accounts_Store, dir: string) {
	delete(s.dir)
	s.dir = strings.clone(dir)
	s.loaded = true
	data, ok := acc_read_regular(accounts_path(s))
	if !ok do return
	val, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return
	if root, is_o := val.(json.Object); is_o do accounts_parse_obj(s, root)
}

accounts_save :: proc(s: ^Accounts_Store) -> bool {
	if len(s.dir) == 0 do return false
	acc_mkdirs(s.dir)
	sb := strings.builder_make(context.temp_allocator)
	accounts_write_json(&sb, s, false)
	return acc_write_private(accounts_path(s), sb.buf[:])
}

// ── Adding, switching, rotating ──────────────────────────────────────────────

@(private = "file")
acc_new :: proc(s: ^Accounts_Store, p: Agent_Provider, name: string, builtin := false) -> ^Account {
	s.next_seq += 1
	append(&s.accounts, Account{
		id       = builtin ? fmt.aprintf("%s-default", provider_name(p)) : fmt.aprintf("%s-%d", provider_name(p), s.next_seq),
		provider = p,
		name     = strings.clone(name),
		builtin  = builtin,
	})
	return &s.accounts[len(s.accounts) - 1]
}

accounts_new_entry :: proc(s: ^Accounts_Store, p: Agent_Provider, name: string, builtin := false) -> ^Account {
	return acc_new(s, p, name, builtin)
}

// The command a sign-in tab runs for `a`. The login lands in Odin's own slot, so an account that
// read Diri 1.0's store in place stops pointing there.
accounts_signin_cmd :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	replace_str(&a.store, "")
	dir := accounts_own_slot_dir(s, a)
	acc_mkdirs(dir)
	if a.provider == .Claude && a.builtin do return "claude auth login"
	return accounts_signin_text(a.provider, dir)
}

Signin_Shell :: enum {
	Posix,
	PowerShell, // 5.1 and 7: what shell_argv (paths.odin) starts on Windows
}

SIGNIN_SHELL :: Signin_Shell.PowerShell when ODIN_OS == .Windows else Signin_Shell.Posix

// The line typed into the sign-in tab's shell: the agent's own login, pointed at `dir`. PowerShell has
// no `env`, so there the variables are set around the login and put back, even after Ctrl+C.
accounts_signin_text :: proc(p: Agent_Provider, dir: string, shell := SIGNIN_SHELL) -> string {
	vars: [2]string
	login: string
	#partial switch p {
	case .Claude: vars, login = {"CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CONFIG_DIR"}, "claude auth login"
	case .Codex:  vars, login = {"CODEX_HOME", ""}, "codex login"
	case .Gemini: vars, login = {"HOME", shell == .PowerShell ? "USERPROFILE" : ""}, "agy login" // agy is a Go program: on Windows its home is USERPROFILE
	case .Grok:   vars, login = {"GROK_HOME", ""}, "grok login"
	case: return ""
	}
	if shell == .PowerShell {
		list := fmt.tprintf("$env:%s", vars[0])
		set := list
		if len(vars[1]) > 0 {
			list = fmt.tprintf("$env:%s, $env:%s", vars[0], vars[1])
			set = fmt.tprintf("$env:%s = $env:%s", vars[0], vars[1])
		}
		return strings.concatenate({"$was = ", list, "; try { ", set, " = ", shell_quoted(dir, shell), "; ", login, " } finally { ", list, " = $was }"}, context.temp_allocator)
	}
	q := shell_quoted(dir, shell) // ultrareview.odin
	if len(vars[1]) > 0 do return fmt.tprintf("env %s=%s %s=%s %s", vars[0], q, vars[1], q, login)
	return fmt.tprintf("env %s=%s %s", vars[0], q, login)
}

// A new account waiting for its sign-in. The first one also records the login in use now, so
// there are two to choose from. Returns the account and the command its sign-in tab runs.
accounts_add :: proc(s: ^Accounts_Store, p: Agent_Provider) -> (id: string, cmd: string, ok: bool) {
	if p == .Acp do return
	home := accounts_home(s)
	if accounts_count(s, p) == 0 {
		#partial switch p {
		case .Claude:
			cur := acc_new(s, .Claude, "Default login", true)
			replace_str(&s.active[.Claude], cur.id)
		case .Codex:
			// Keep the login Codex uses now in a slot of its own.
			if data, rok := acc_read_regular(fmt.tprintf("%s/.codex/auth.json", home)); rok {
				cur := acc_new(s, .Codex, "Codex account")
				dir := accounts_slot_dir(s, cur)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/auth.json", dir), data) {
					replace_str(&s.active[.Codex], cur.id)
				}
			}
		case .Gemini:
			// Keep the login agy uses now in a slot of its own.
			if data, rok := acc_read_regular(gemini_token_path(home)); rok {
				cur := acc_new(s, .Gemini, "Gemini account")
				dir := accounts_slot_dir(s, cur)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/antigravity-oauth-token", dir), data) {
					replace_str(&s.active[.Gemini], cur.id)
				}
			}
		case .Grok:
			// Keep the login Grok Build uses now in a slot of its own.
			if data, rok := acc_read_regular(fmt.tprintf("%s/.grok/auth.json", home)); rok {
				cur := acc_new(s, .Grok, "Grok Build account")
				dir := accounts_slot_dir(s, cur)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/auth.json", dir), data) {
					replace_str(&s.active[.Grok], cur.id)
				}
			}
		}
	}
	n := accounts_count(s, p) + 1
	label: string
	#partial switch p {
	case .Claude: label = fmt.tprintf("Claude account %d", n)
	case .Codex:  label = fmt.tprintf("Codex account %d", n)
	case .Gemini: label = fmt.tprintf("Gemini account %d", n)
	case .Grok:   label = fmt.tprintf("Grok Build account %d", n)
	}
	a := acc_new(s, p, label)
	dir := accounts_slot_dir(s, a)
	acc_mkdirs(dir)
	_ = accounts_refresh(s)
	_ = accounts_save(s)
	return a.id, accounts_signin_text(p, dir), true
}

acc_provider_from :: proc(s: string) -> (Agent_Provider, bool) {
	switch s {
	case "claude": return .Claude, true
	case "codex":  return .Codex, true
	case "gemini": return .Gemini, true
	case "grok":   return .Grok, true
	}
	return .Claude, false
}

replace_str :: proc(dst: ^string, v: string) {
	delete(dst^)
	dst^ = strings.clone(v)
}

accounts_remove :: proc(s: ^Accounts_Store, id: string) -> bool {
	for &a, i in s.accounts {
		if a.id != id do continue
		p := a.provider
		was_active := s.active[p] == id
		delete(a.id); delete(a.name); delete(a.ident); delete(a.store); delete(a.diri1_id); delete(a.twin)
		ordered_remove(&s.accounts, i)
		accounts_host_clear_account(s, id)
		accounts_space_forget(s, id)
		accounts_mark_twins(s)
		if was_active {
			replace_str(&s.active[p], "")
			for &b in s.accounts {
				if b.provider == p && b.has_login {
					_ = accounts_activate(s, &b)
					break
				}
			}
		}
		_ = accounts_save(s)
		return true
	}
	return false
}

// Makes `to` the login every next turn of its agent uses.
accounts_activate :: proc(s: ^Accounts_Store, to: ^Account) -> bool {
	if to == nil || !to.has_login do return false
	p := to.provider
	if p == .Codex {
		home := accounts_home(s)
		live := fmt.tprintf("%s/.codex/auth.json", home)
		cur_data, have_cur := acc_read_regular(live)
		if from := accounts_find(s, s.active[.Codex]); from != nil && from.id != to.id && have_cur {
			// Keep tokens Codex refreshed while it was in use, if the file is still that account's.
			id, _ := accounts_codex_identity(cur_data)
			if len(from.ident) == 0 || id == from.ident {
				// Into Odin's own slot: a store read in place (Diri 1.0's) is never written. From here
				// on the account uses its own slot, which holds the newer tokens.
				dir := accounts_own_slot_dir(s, from)
				acc_mkdirs(dir)
				if acc_write_private(fmt.tprintf("%s/auth.json", dir), cur_data) do replace_str(&from.store, "")
			}
		}
		src, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, to)))
		if !ok do return false
		acc_mkdirs(fmt.tprintf("%s/.codex", home))
		if have_cur {
			bdir := fmt.tprintf("%s/logins/codex", s.dir)
			acc_mkdirs(bdir)
			_ = acc_write_private(fmt.tprintf("%s/previous-auth.json", bdir), cur_data)
		}
		if !acc_write_private(live, src) do return false
	} else if p == .Grok {
		home := accounts_home(s)
		live := fmt.tprintf("%s/.grok/auth.json", home)
		cur_data, have_cur := acc_read_regular(live)
		if from := accounts_find(s, s.active[.Grok]); from != nil && from.id != to.id && have_cur {
			id, _ := accounts_grok_identity(cur_data)
			if len(from.ident) == 0 || id == from.ident {
				dir := accounts_own_slot_dir(s, from)
				acc_mkdirs(dir)
				_ = acc_write_private(fmt.tprintf("%s/auth.json", dir), cur_data)
			}
		}
		src, ok := acc_read_regular(fmt.tprintf("%s/auth.json", accounts_slot_dir(s, to)))
		if !ok do return false
		acc_mkdirs(fmt.tprintf("%s/.grok", home))
		if have_cur {
			bdir := fmt.tprintf("%s/logins/grok", s.dir)
			acc_mkdirs(bdir)
			_ = acc_write_private(fmt.tprintf("%s/previous-auth.json", bdir), cur_data)
		}
		if !acc_write_private(live, src) do return false
	} else if p == .Gemini {
		home := accounts_home(s)
		live := gemini_token_path(home)
		cur_data, have_cur := acc_read_regular(live)
		if from := accounts_find(s, s.active[.Gemini]); from != nil && from.id != to.id && have_cur {
			em := accounts_gemini_email(cur_data)
			if len(from.ident) == 0 || em == from.ident {
				dir := accounts_own_slot_dir(s, from)
				acc_mkdirs(dir)
				_ = acc_write_private(fmt.tprintf("%s/antigravity-oauth-token", dir), cur_data)
			}
		}
		src, ok := accounts_gemini_slot_token(s, to)
		if !ok do return false
		acc_mkdirs(fmt.tprintf("%s/.gemini/antigravity-cli", home))
		if have_cur {
			bdir := fmt.tprintf("%s/logins/gemini", s.dir)
			acc_mkdirs(bdir)
			_ = acc_write_private(fmt.tprintf("%s/previous-token", bdir), cur_data)
		}
		if !acc_write_private(live, src) do return false
	}
	replace_str(&s.active[p], to.id)
	_ = accounts_save(s)
	return true
}

// ── Per-host account assignments ─────────────────────────────────────────────

// Assigned account for (host, p): "" = follow this Mac, HOST_ACCOUNT_OWN = host's own login, else account id.
accounts_host_get :: proc(s: ^Accounts_Store, host: string, p: Agent_Provider) -> string {
	for &ha in s.host_assigns {
		if ha.host == host && ha.provider == p do return ha.account
	}
	return ""
}

accounts_host_set :: proc(s: ^Accounts_Store, host: string, p: Agent_Provider, id: string) -> bool {
	if len(host) == 0 || !remote_valid_target(host) || p == .Acp do return false
	if len(id) > 0 && id != HOST_ACCOUNT_OWN {
		a := accounts_find(s, id)
		if a == nil || a.provider != p do return false
	}
	for &ha, i in s.host_assigns {
		if ha.host == host && ha.provider == p {
			if len(id) == 0 {
				delete(ha.host)
				delete(ha.account)
				ordered_remove(&s.host_assigns, i)
			} else {
				replace_str(&ha.account, id)
			}
			_ = accounts_save(s)
			return true
		}
	}
	if len(id) == 0 do return true
	append(&s.host_assigns, Host_Account_Assign{
		host     = strings.clone(host),
		provider = p,
		account  = strings.clone(id),
	})
	_ = accounts_save(s)
	return true
}

accounts_host_clear_account :: proc(s: ^Accounts_Store, id: string) {
	i := 0
	for i < len(s.host_assigns) {
		if s.host_assigns[i].account == id {
			delete(s.host_assigns[i].host)
			delete(s.host_assigns[i].account)
			ordered_remove(&s.host_assigns, i)
			continue
		}
		i += 1
	}
}

// Hosts explicitly assigned to `id` (temp allocator).
accounts_hosts_for_account :: proc(s: ^Accounts_Store, id: string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	for &ha in s.host_assigns {
		if ha.account != id do continue
		dup := false
		for h in out do if h == ha.host { dup = true; break }
		if !dup do append(&out, ha.host)
	}
	return out[:]
}

// The next account of `p` after `after` (in list order, wrapping) that has a login and no limit.
// `unasked`: nobody pressed a button for it, so a space's own account stays that space's.
accounts_next_free :: proc(s: ^Accounts_Store, p: Agent_Provider, after: string, now: i64, unasked := false) -> ^Account {
	n := len(s.accounts)
	start := 0
	for &a, i in s.accounts do if a.id == after do start = i + 1
	for k in 0 ..< n {
		a := &s.accounts[(start + k) % n]
		if a.provider != p || a.id == after || !a.has_login do continue
		if a.limited_until > now || (unasked && space_account_taken(s, a.id)) do continue
		return a
	}
	return nil
}

// Diri opened from a terminal inside a Diri chat gets that chat's login in its environment, and every
// chat meant for the Mac's own login would run on it. One the person set to a folder of their own stays.
accounts_drop_inherited_login :: proc() {
	key :: "CLAUDE_SECURESTORAGE_CONFIG_DIR"
	if accounts_login_is_ours(os.get_env(key, context.temp_allocator)) do _ = os.unset_env(key)
}

// Odin's own folders, and Diri 1.0's (diri1_accounts.odin).
accounts_login_is_ours :: proc(path: string) -> bool {
	p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return strings.contains(p, "/logins/claude/") || strings.contains(p, "/claude-logins/")
}

// Which account a new turn of `p` uses; for Claude, points the CLI at that account's store.
// `space` is the chat's (daemon_thread_space), "" = in none.
// Returns the account id ("" = the agent's own login, no accounts set up).
accounts_apply_argv :: proc(s: ^Accounts_Store, p: Agent_Provider, argv: ^[dynamic]cstring, space: string) -> string {
	a := accounts_for_space(s, p, space, diri_now_unix()).use
	if a == nil do return ""
	if p == .Claude && !a.builtin {
		env := fmt.tprintf("CLAUDE_SECURESTORAGE_CONFIG_DIR=%s", accounts_slot_dir(s, a))
		inject_at(argv, 0, cstring("/usr/bin/env"), strings.clone_to_cstring(env, context.temp_allocator))
	}
	return a.id
}

// A turn on `account` hit its limit (reset 0 = unknown). Records it, and with rotation on picks the
// account the session continues on. In a space with an account of its own that is the space's backup,
// and nothing else moves. Returns that account's name.
accounts_on_limit :: proc(s: ^Accounts_Store, p: Agent_Provider, account: string, reset, now: i64, space := "") -> (name: string, ok: bool) {
	if !s.loaded || p == .Acp || len(account) == 0 do return
	a := accounts_find(s, account)
	if a == nil do return
	a.limited_until = reset > now ? reset : now + LIMIT_UNKNOWN_RETRY
	for &b in s.accounts do if accounts_same_login(a, &b) do b.limited_until = a.limited_until // one plan, out for both
	defer _ = accounts_save(s)
	if r := accounts_for_space(s, p, space, now); r.set {
		if r.use.id == account || !r.use.has_login || r.use.limited_until > now do return
		return r.use.name, true
	}
	if !s.rotate do return
	// Another session already moved this agent to a free account: follow it.
	if cur := accounts_find(s, s.active[p]); cur != nil && cur.id != account && cur.has_login && cur.limited_until <= now {
		return cur.name, true
	}
	next := accounts_next_free(s, p, account, now, unasked = true)
	if next == nil || !accounts_activate(s, next) do return
	return next.name, true
}

// ── Daemon wiring ────────────────────────────────────────────────────────────

accounts_daemon_boot :: proc(d: ^Daemon) {
	dir := d.state_path
	if i := strings.last_index_byte(dir, '/'); i > 0 do dir = dir[:i]
	accounts_load(&g_accounts, dir)
	if accounts_refresh(&g_accounts) do _ = accounts_save(&g_accounts)
}

accounts_build_event :: proc(s: ^Accounts_Store) -> string {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"ev\":\"accounts\",\"accounts\":")
	accounts_write_json(&sb, s, true)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

accounts_daemon_broadcast :: proc(d: ^Daemon) {
	daemon_broadcast_line(d, accounts_build_event(&g_accounts))
}

accounts_daemon_on_limit :: proc(d: ^Daemon, p: Agent_Provider, account: string, reset, now: i64, space: string) -> (string, bool) {
	name, ok := accounts_on_limit(&g_accounts, p, account, reset, now, space)
	if ok && d.prewarm.active && d.prewarm.provider == p do prewarm_clear(d)
	if len(account) > 0 do accounts_daemon_broadcast(d)
	return name, ok
}

// Client ops. True when `op` was an accounts op.
accounts_daemon_handle_op :: proc(d: ^Daemon, client_fd: i32, op: string, obj: json.Object) -> bool {
	s := &g_accounts
	switch op {
	case "accounts_get":
		_ = accounts_refresh(s)
		daemon_send_line(client_fd, accounts_build_event(s))
		return true
	case "accounts_refresh":
		if accounts_refresh(s) {
			if d.prewarm.active do prewarm_clear(d)
			_ = accounts_save(s)
			accounts_daemon_broadcast(d)
		}
		return true
	case "accounts_rotate":
		s.rotate = json_obj_bool(obj, "on", false)
		_ = accounts_save(s)
		accounts_daemon_broadcast(d)
		return true
	case "accounts_use":
		_ = accounts_refresh(s)
		if a := accounts_find(s, json_obj_str(obj, "id", "")); a != nil && accounts_activate(s, a) {
			if d.prewarm.active && d.prewarm.provider == a.provider do prewarm_clear(d)
			if a.limited_until <= diri_now_unix() do limit_daemon_resume_provider(d, a.provider)
		}
		accounts_daemon_broadcast(d)
		return true
	case "accounts_add":
		p, ok := acc_provider_from(json_obj_str(obj, "agent", ""))
		if !ok do return true
		if _, cmd, aok := accounts_add(s, p); aok {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, "{\"ev\":\"account_signin\",\"cmd\":")
			json_write_str(&sb, cmd)
			strings.write_byte(&sb, '}')
			daemon_send_line(client_fd, strings.to_string(sb))
		}
		accounts_daemon_broadcast(d)
		return true
	case "accounts_signin": // sign in again to an account that has no login
		_ = accounts_refresh(s)
		if a := accounts_find(s, json_obj_str(obj, "id", "")); a != nil && !a.has_login {
			if cmd := accounts_signin_cmd(s, a); len(cmd) > 0 {
				_ = accounts_save(s)
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, "{\"ev\":\"account_signin\",\"cmd\":")
				json_write_str(&sb, cmd)
				strings.write_byte(&sb, '}')
				daemon_send_line(client_fd, strings.to_string(sb))
			}
		}
		accounts_daemon_broadcast(d)
		return true
	case "accounts_import_diri1": // diri1_accounts.odin: once per Diri 1.0 profile
		if accounts_import_diri1_home(s, accounts_home(s)) > 0 {
			if d.prewarm.active do prewarm_clear(d)
			accounts_daemon_broadcast(d)
		}
		return true
	case "accounts_remove":
		if accounts_remove(s, json_obj_str(obj, "id", "")) {
			if d.prewarm.active do prewarm_clear(d)
		}
		accounts_daemon_broadcast(d)
		return true
	case "accounts_space_set":
		accounts_space_handle_op(d, obj)
		return true
	case "accounts_host_set":
		host := strings.trim_space(json_obj_str(obj, "host", ""))
		p, pok := acc_provider_from(json_obj_str(obj, "agent", ""))
		id := strings.trim_space(json_obj_str(obj, "id", ""))
		if pok && accounts_host_set(s, host, p, id) {
			accounts_daemon_broadcast(d)
		}
		return true
	}
	return false
}

// ── App side: the daemon's catalog, as last sent ─────────────────────────────

Accounts_View :: struct {
	store:          Accounts_Store,
	version:        u64,
	pending_signin: string, // a sign-in command to open in a terminal tab
}

g_accounts_view: Accounts_View

accounts_client_apply :: proc(obj: json.Object) -> bool {
	switch json_obj_str(obj, "ev", "") {
	case "accounts":
		if av, ok := obj["accounts"]; ok {
			if ao, is_o := av.(json.Object); is_o {
				accounts_parse_obj(&g_accounts_view.store, ao)
				g_accounts_view.version += 1
				models_account_changed() // model_refresh.odin
				return true
			}
		}
	case "account_signin":
		replace_str(&g_accounts_view.pending_signin, json_obj_str(obj, "cmd", ""))
		return true
	}
	return false
}

accounts_view_active :: proc(p: Agent_Provider) -> string {
	return g_accounts_view.store.active[p]
}

// The account a paused session of `p` in space `k` could switch to now, if any.
accounts_view_next_free :: proc(p: Agent_Provider, k: int) -> ^Account {
	s := &g_accounts_view.store
	if accounts_count(s, p) < 2 do return nil
	return space_account_offer(s, p, spaces_on() ? space_id_str(k) : "", diri_now_unix())
}

@(private = "file")
acc_send :: proc(c: ^Daemon_Client, line: string) {
	_ = daemon_client_write_line(c, line)
}

accounts_client_use :: proc(c: ^Daemon_Client, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_use\",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}

accounts_client_add :: proc(c: ^Daemon_Client, p: Agent_Provider) {
	acc_send(c, fmt.tprintf("{{\"op\":\"accounts_add\",\"agent\":\"%s\"}}", provider_name(p)))
}

accounts_client_remove :: proc(c: ^Daemon_Client, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_remove\",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}

accounts_client_signin :: proc(c: ^Daemon_Client, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_signin\",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}

accounts_client_import_diri1 :: proc(c: ^Daemon_Client) {
	acc_send(c, "{\"op\":\"accounts_import_diri1\"}")
}

accounts_client_rotate :: proc(c: ^Daemon_Client, on: bool) {
	acc_send(c, fmt.tprintf("{{\"op\":\"accounts_rotate\",\"on\":%v}}", on))
}

accounts_client_refresh :: proc(c: ^Daemon_Client) {
	acc_send(c, "{\"op\":\"accounts_refresh\"}")
}

accounts_client_get :: proc(c: ^Daemon_Client) {
	acc_send(c, "{\"op\":\"accounts_get\"}")
}

accounts_client_host_set :: proc(c: ^Daemon_Client, host: string, p: Agent_Provider, id: string) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, "{\"op\":\"accounts_host_set\",\"host\":")
	json_write_str(&sb, host)
	strings.write_string(&sb, ",\"agent\":")
	json_write_str(&sb, provider_name(p))
	strings.write_string(&sb, ",\"id\":")
	json_write_str(&sb, id)
	strings.write_byte(&sb, '}')
	acc_send(c, strings.to_string(sb))
}
