package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// Diri 1.0's Claude Code and Codex accounts, brought into Odin's catalog (accounts.odin) by the
// daemon, once per 1.0 profile: an account removed in Odin is never brought back. Read-only on
// the 1.0 side, and no secret is read for it, copied or logged.
//
// 1.0 keeps `accounts.json` (version 1, {"profiles":[{id,label,agent,host?,configHome,isDefault,
// loginStore?}]}) in its state folder, and each login in a store of its own:
//   Claude  `loginStore` (…/claude-logins/<id>): Claude Code names its Keychain item after that
//           path (CLAUDE_SECURESTORAGE_CONFIG_DIR). Odin's account keeps the same path as its
//           `store` and launches with it, so Claude finds the very same item. Nothing is copied.
//           1.0 keeps the login's account record (not a secret) in <store>/oauth-account.json.
//           A profile with its own config home (no loginStore) is the same thing keyed by that
//           home; one whose home is ~/.claude is Claude's own default login.
//   Codex   …/codex-logins/<id>/auth.json, else <configHome>/auth.json for a separate home.
//           Odin's account reads that file in place as its `store`; "Use" installs it as
//           ~/.codex/auth.json, which is what 1.0 does too. Tokens Codex refreshes later are saved
//           into Odin's own slot, never back into 1.0's folder.
// A profile whose login can't be found (a Codex profile on ~/.codex that never got a slot)
// comes over with no login: Settings › Accounts offers "Sign in again". Profiles on SSH hosts
// stay behind: Odin's accounts are this Mac's.

D1_ACCOUNTS_MAX_BYTES :: 512 * 1024

// 1.0's state folder, if it has an account catalog.
diri1_accounts_dir :: proc(home: string) -> string {
	if e := os.get_env("DIRIJOR_APP_SUPPORT", context.temp_allocator); len(e) > 1 && e[0] == '/' && d1a_regular(fmt.tprintf("%s/accounts.json", strings.trim_right(e, "/"))) do return fmt.tprintf("%s", strings.trim_right(e, "/"))
	h := strings.trim_right(home, "/")
	for c in ([2]string{"%s/Library/Application Support/Dirijor", "%s/.diri"}) {
		dir := fmt.tprintf(c, h)
		if d1a_regular(fmt.tprintf("%s/accounts.json", dir)) do return dir
	}
	return ""
}

@(private = "file")
d1a_regular :: proc(path: string) -> bool {
	fi, err := os.lstat(path, context.temp_allocator)
	return err == nil && fi.type == .Regular
}

@(private = "file")
d1a_safe_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 64 do return false
	for b in transmute([]u8)id {
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_') do return false
	}
	return true
}

@(private = "file")
d1a_expand :: proc(p, home: string) -> string {
	q := strings.trim_space(p)
	if strings.has_prefix(q, "~/") do q = fmt.tprintf("%s/%s", strings.trim_right(home, "/"), q[2:])
	if len(q) == 0 || q[0] != '/' || strings.contains(q, "/../") || strings.has_suffix(q, "/..") do return ""
	return strings.trim_right(q, "/")
}

// The account a 1.0 Claude store holds: the record 1.0 keeps beside it (`oauthAccount` as Claude
// wrote it). Display only.
diri1_claude_store_identity :: proc(store: string) -> (email: string, signed_in: bool) {
	path := fmt.tprintf("%s/oauth-account.json", store)
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 64 * 1024 do return
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != nil do return
	o, ok := v.(json.Object)
	if !ok do return
	return json_obj_str(o, "emailAddress", ""), true
}

accounts_import_diri1_home :: proc(s: ^Accounts_Store, home: string) -> int {
	dir := diri1_accounts_dir(home)
	if len(dir) == 0 do return 0
	return accounts_import_diri1(s, dir, home)
}

@(private = "file")
d1a_done :: proc(s: ^Accounts_Store, id: string) -> bool {
	for d in s.diri1_done do if d == id do return true
	return false
}

// Brings over every 1.0 profile not seen before. Returns how many accounts were added.
accounts_import_diri1 :: proc(s: ^Accounts_Store, d1_dir, home: string) -> int {
	path := fmt.tprintf("%s/accounts.json", d1_dir)
	fi, serr := os.lstat(path, context.temp_allocator)
	if serr != nil || fi.type != .Regular || fi.size > D1_ACCOUNTS_MAX_BYTES do return 0
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return 0
	v, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != nil do return 0
	root, ok := v.(json.Object)
	if !ok || json_obj_int(root, "version", 0) != 1 do return 0
	arr, aok := root["profiles"].(json.Array)
	if !aok do return 0

	h := strings.trim_right(home, "/")
	added := 0
	marked := 0
	had_claude := accounts_count(s, .Claude) > 0
	default_claude := "" // Odin id of 1.0's default Claude profile
	default_codex := ""
	for item in arr {
		o, is_o := item.(json.Object)
		if !is_o do continue
		pid := json_obj_str(o, "id", "")
		if !d1a_safe_id(pid) || d1a_done(s, pid) do continue
		if hv, has := o["host"]; has {
			if hs, is_s := hv.(json.String); is_s && len(strings.trim_space(string(hs))) > 0 do continue // an SSH host's
		}
		p: Agent_Provider
		switch json_obj_str(o, "agent", "") {
		case "claude-code": p = .Claude
		case "codex":       p = .Codex
		case:               continue
		}
		label := strings.trim_space(json_obj_str(o, "label", ""))
		if len(label) > 96 do label = label[:96]
		cfg := d1a_expand(json_obj_str(o, "configHome", ""), h)
		is_default := json_obj_bool(o, "isDefault", false)

		store := ""
		builtin := false
		#partial switch p {
		case .Claude:
			// Kept exactly as 1.0 wrote it: Claude hashes this string into its Keychain item name.
			ls := strings.trim_space(json_obj_str(o, "loginStore", ""))
			if len(ls) > 0 && ls[0] == '/' {
				store = ls
			} else if cfg == fmt.tprintf("%s/.claude", h) {
				builtin = true
			} else if len(cfg) > 0 {
				store = cfg
			}
		case .Codex:
			slot := fmt.tprintf("%s/codex-logins/%s", d1_dir, pid)
			if d1a_regular(fmt.tprintf("%s/auth.json", slot)) {
				store = slot
			} else if len(cfg) > 0 && cfg != fmt.tprintf("%s/.codex", h) && d1a_regular(fmt.tprintf("%s/auth.json", cfg)) {
				store = cfg
			}
		}

		append(&s.diri1_done, strings.clone(pid))
		marked += 1
		a: ^Account
		if builtin {
			for &b in s.accounts do if b.provider == .Claude && b.builtin do a = &b
			if a == nil {
				a = accounts_new_entry(s, .Claude, len(label) > 0 ? label : "Default login", true)
				a.named = len(label) > 0
				added += 1
			}
		} else {
			dup := false
			if len(store) > 0 {
				for &b in s.accounts do if b.provider == p && b.store == store do dup = true
			}
			if dup do continue
			name := label
			if len(name) == 0 do name = p == .Claude ? "Claude account" : "Codex account"
			a = accounts_new_entry(s, p, name)
			a.named = len(label) > 0
			a.store = strings.clone(store)
			added += 1
		}
		replace_str(&a.diri1_id, pid)
		if is_default {
			if p == .Claude && !builtin && len(store) > 0 do default_claude = a.id
			if p == .Codex do default_codex = a.id
		}
	}
	if marked == 0 do return 0

	// Claude's own login stays choosable beside the imported ones, as when adding one in Odin.
	if !had_claude && accounts_count(s, .Claude) > 0 {
		has_builtin := false
		for &b in s.accounts do if b.provider == .Claude && b.builtin do has_builtin = true
		if !has_builtin do _ = accounts_new_entry(s, .Claude, "Default login", true)
	}
	_ = accounts_refresh(s)

	// Which one is in use: Odin's own choice stands; otherwise 1.0's.
	if accounts_find(s, s.active[.Claude]) == nil {
		pick := default_claude
		if len(pick) == 0 {
			for &b in s.accounts do if b.provider == .Claude && b.builtin do pick = b.id
		}
		if len(pick) > 0 do replace_str(&s.active[.Claude], pick)
	}
	if accounts_find(s, s.active[.Codex]) == nil {
		// The login every Codex launch reads now; matched by account id, never by its tokens.
		pick := ""
		if live, lok := d1a_read_small(fmt.tprintf("%s/.codex/auth.json", h)); lok {
			live_id, _ := accounts_codex_identity(live)
			if len(live_id) > 0 {
				for &b in s.accounts do if b.provider == .Codex && b.ident == live_id do pick = b.id
			}
		}
		if len(pick) == 0 do pick = default_codex
		if len(pick) > 0 do replace_str(&s.active[.Codex], pick)
	}
	_ = accounts_save(s)
	return max(added, 1) // the catalog changed (at least the record of what came over)
}

@(private = "file")
d1a_read_small :: proc(path: string) -> ([]u8, bool) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 1 << 20 do return nil, false
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	return data, rerr == nil
}
