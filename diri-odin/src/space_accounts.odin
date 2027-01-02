package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"

// ── A login per space ────────────────────────────────────────────────────────
// A space (spaces.odin) can name the account its chats use, one for each agent, so work and personal chats
// run side by side on their own logins. Where it names none, that agent's chats use the account in use for
// everything, as without spaces.
//
// When that account reaches its limit the space's chats wait for the reset, or go on with another account of
// the same agent the person chose for it ("backup"), or any other with room (BACKUP_ANY). That lasts until the reset: every turn asks again which
// account to use, so the first one after it is back on the space's own. Nothing else moves, unlike
// "Switch accounts when one runs out" (accounts.odin), which switches every chat and stays there.
// `backup_until` > 0 is a backup for this one limit, from "Switch to …" under a paused chat or the account
// badge. What the space did before is kept in `lasting`: it goes for when that one runs out as well, and is
// all there is again after the reset.
//
// How a process gets a login of its own is the agent's row in LOGIN_RULES (login_home.odin).
//
// accounts.json: "space_accounts":{"07d2e41b":{"claude":{"use":"claude-4","backup":"claude-3"},"codex":{…}}}
// The daemon owns it. Which space a project is in it reads from spaces.json, which the app writes.

Space_Account :: struct {
	space:        string, // its id in spaces.json
	provider:     Agent_Provider,
	use:          string, // account ids
	backup:       string, // "" = wait for the reset, BACKUP_ANY
	backup_until: i64,    // > 0: the backup is for the limit that ends then
	lasting:      string, // and this is the space's own, as `backup` is otherwise
}

BACKUP_ANY :: "*" // whichever of the agent's others has room

// Which account a chat's next turn uses.
Account_Use :: struct {
	use:   ^Account, // nil = the agent's own login, no accounts set up
	own:   ^Account, // the one it would use with no limit; the same as `use` unless borrowing
	until: i64,      // borrowing: when `own` is back
	set:   bool,     // the space names an account
}

// ── The same login twice ─────────────────────────────────────────────────────
// Signing in again to an account that is there already gives two entries for one plan: they run out
// together, so neither is a way out for the other, and a list to choose from has it once.

accounts_same_login :: proc(a, b: ^Account) -> bool {
	if a == nil || b == nil || a.provider != b.provider do return false
	if a.id == b.id || acc_same_ident(a, b) do return true
	return (len(a.twin) > 0 ? a.twin : a.id) == (len(b.twin) > 0 ? b.twin : b.id) // the app isn't told `ident`
}

// A Codex account's ident is its workspace, which colleagues share: there the address tells them apart.
@(private = "file")
acc_same_ident :: proc(a, b: ^Account) -> bool {
	return len(a.ident) > 0 && a.ident == b.ident && (a.provider != .Codex || a.name == b.name)
}

accounts_mark_twins :: proc(s: ^Accounts_Store) {
	for &a, i in s.accounts {
		twin := ""
		if a.has_login do for &b in s.accounts[:i] {
			if b.provider != a.provider || !b.has_login || !acc_same_ident(&a, &b) do continue
			twin = b.id
			break
		}
		if twin != a.twin do replace_str(&a.twin, twin)
	}
}

// What an account is called where there is little room, told apart from the agent's others: a name the
// person chose as it is, else the company of its address ("northwind", "gmail"), else what stands
// before the @ when two share the company, else the whole address.
account_short_name :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	short := spa_short(s, a)
	if short == a.name do return short
	for &b in s.accounts do if b.provider == a.provider && !accounts_same_login(a, &b) && strings.equal_fold(spa_short(s, &b), short) do return a.name
	return short
}

@(private = "file")
spa_short :: proc(s: ^Accounts_Store, a: ^Account) -> string {
	company := spa_company(a)
	if len(company) == 0 do return a.name
	for &b in s.accounts do if b.provider == a.provider && !accounts_same_login(a, &b) && strings.equal_fold(spa_company(&b), company) do return a.name[:strings.last_index_byte(a.name, '@')]
	return company
}

// "northwind" of mara@mail.northwind.co.uk. "" = a name the person chose, or no address.
@(private = "file")
spa_company :: proc(a: ^Account) -> string {
	at := strings.last_index_byte(a.name, '@')
	if a.named || at <= 0 || at + 1 >= len(a.name) || strings.index_byte(a.name, ' ') >= 0 do return ""
	d := a.name[at + 1:]
	end := strings.last_index_byte(d, '.')
	if end <= 0 do return d
	if i := strings.last_index_byte(d[:end], '.'); i > 0 && len(d) - end - 1 == 2 { // .co.uk, .com.au
		switch strings.to_lower(d[i + 1:end], context.temp_allocator) {
		case "co", "com", "org", "net", "edu", "gov", "ac", "ne", "or", "gob": end = i
		}
	}
	return d[strings.last_index_byte(d[:end], '.') + 1:end]
}

// The logins a list offers: signed in, each once.
accounts_choices :: proc(s: ^Accounts_Store, p: Agent_Provider) -> []^Account {
	out := make([dynamic]^Account, 0, len(s.accounts), context.temp_allocator)
	for &a in s.accounts do if a.provider == p && a.has_login && len(a.twin) == 0 do append(&out, &a)
	return out[:]
}

// The agents with a choice: two logins or more.
accounts_agents :: proc(s: ^Accounts_Store) -> []Agent_Provider {
	out := make([dynamic]Agent_Provider, 0, len(Agent_Provider), context.temp_allocator)
	for p in Agent_Provider do if login_has_accounts(p) && len(accounts_choices(s, p)) >= 2 do append(&out, p)
	return out[:]
}

space_account_find :: proc(s: ^Accounts_Store, p: Agent_Provider, space: string) -> ^Space_Account {
	if len(space) == 0 do return nil
	for &x in s.space_assigns do if x.provider == p && x.space == space do return &x
	return nil
}

@(private = "file")
spa_backup :: proc(s: ^Accounts_Store, x: ^Space_Account, now: i64) -> ^Account {
	if x.backup_until > 0 {
		b := now < x.backup_until ? accounts_find(s, x.backup) : nil
		if b != nil && b.has_login && (b.limited_until <= now || len(x.lasting) == 0) do return b
	}
	backup := space_account_lasting(x)
	if backup == BACKUP_ANY { // the next with room, else the one that is back first
		own, first := accounts_find(s, x.use), (^Account)(nil)
		n, start := len(s.accounts), 0
		for &a, i in s.accounts do if &a == own do start = i + 1
		for k in 0 ..< n {
			a := &s.accounts[(start + k) % n]
			if a.provider != x.provider || !a.has_login || accounts_same_login(a, own) do continue
			if a.limited_until <= now do return a
			if first == nil || a.limited_until < first.limited_until do first = a
		}
		return first
	}
	b := accounts_find(s, backup)
	return b != nil && b.has_login ? b : nil
}

// What the space does at every limit, whatever was chosen for this one. "" = it waits.
space_account_lasting :: proc(x: ^Space_Account) -> string {
	return x.backup_until > 0 ? x.lasting : x.backup
}

accounts_for_space :: proc(s: ^Accounts_Store, p: Agent_Provider, space: string, now: i64) -> (r: Account_Use) {
	x := space_account_find(s, p, space)
	if x != nil do r.own = accounts_find(s, x.use)
	if r.own == nil {
		r.own = accounts_find(s, s.active[p])
		r.use = r.own
		return
	}
	r.set, r.use = true, r.own
	if r.own.limited_until <= now do return
	if b := spa_backup(s, x, now); b != nil && b.limited_until <= now do r.use, r.until = b, r.own.limited_until
	return
}

// Another space's own account: never picked for a chat that isn't in that space without being asked.
// A space that is gone keeps nothing. Daemon only.
space_account_taken :: proc(s: ^Accounts_Store, id: string) -> bool {
	a := accounts_find(s, id)
	m := spa_map(s.dir)
	for &x in s.space_assigns {
		if !accounts_same_login(a, accounts_find(s, x.use)) do continue
		if len(m.path) == 0 do return true // not known which spaces there are
		for known in m.ids do if known == x.space do return true
	}
	return false
}

// With both out of room: when the first of them is back. 0 = there is no backup to wait for.
space_account_next_reset :: proc(s: ^Accounts_Store, p: Agent_Provider, space: string, now: i64) -> i64 {
	x := space_account_find(s, p, space)
	if x == nil do return 0
	own, b := accounts_find(s, x.use), spa_backup(s, x, now)
	if own == nil || b == nil || own.limited_until <= now || b.limited_until <= now do return 0
	return min(own.limited_until, b.limited_until)
}

// What the button under a paused chat offers: the space's backup if it has one, else the next with room.
space_account_offer :: proc(s: ^Accounts_Store, p: Agent_Provider, space: string, now: i64) -> ^Account {
	r := accounts_for_space(s, p, space, now)
	if !r.set do return accounts_next_free(s, p, s.active[p], now)
	if b := spa_backup(s, space_account_find(s, p, space), now); b != nil && !acct_out(account_room(b, now)) do return b
	return accounts_next_free(s, p, r.own.id, now)
}

space_account_free :: proc(x: Space_Account) {
	delete(x.space)
	delete(x.use)
	delete(x.backup)
	delete(x.lasting)
}

// `use` "" = none of its own. With `backup_until` the space's own account is out until then, also when
// that was read from its usage before any chat ran into it.
accounts_space_set :: proc(s: ^Accounts_Store, space: string, p: Agent_Provider, use, backup: string, backup_until: i64 = 0) -> bool {
	if !login_has_accounts(p) || len(space) == 0 || len(space) > 64 do return false
	if len(use) > 0 {
		a := accounts_find(s, use)
		if a == nil || a.provider != p do return false
	}
	backup := backup
	if b := accounts_find(s, backup); backup != BACKUP_ANY && (b == nil || b.provider != p || accounts_same_login(b, accounts_find(s, use))) do backup = ""
	if own := accounts_find(s, use); len(backup) > 0 && backup_until > 0 {
		for &a in s.accounts do if accounts_same_login(own, &a) do a.limited_until = max(a.limited_until, backup_until)
	}
	for &x, i in s.space_assigns {
		if x.provider != p || x.space != space do continue
		if len(use) == 0 {
			space_account_free(x)
			ordered_remove(&s.space_assigns, i)
		} else {
			lasting := len(backup) > 0 && backup_until > 0 ? space_account_lasting(&x) : ""
			if accounts_same_login(accounts_find(s, lasting), accounts_find(s, use)) do lasting = ""
			if x.lasting != lasting do replace_str(&x.lasting, lasting)
			if x.use != use do replace_str(&x.use, use)
			if x.backup != backup do replace_str(&x.backup, backup)
			x.backup_until = len(backup) > 0 ? backup_until : 0
		}
		_ = accounts_save(s)
		return true
	}
	if len(use) == 0 do return true
	append(&s.space_assigns, Space_Account{
		space        = strings.clone(space),
		provider     = p,
		use          = strings.clone(use),
		backup       = strings.clone(backup),
		backup_until = len(backup) > 0 ? backup_until : 0,
	})
	_ = accounts_save(s)
	return true
}

// An account that was removed.
accounts_space_forget :: proc(s: ^Accounts_Store, id: string) {
	for i := len(s.space_assigns) - 1; i >= 0; i -= 1 {
		x := &s.space_assigns[i]
		if x.use == id {
			space_account_free(x^)
			ordered_remove(&s.space_assigns, i)
			continue
		}
		if x.lasting == id do replace_str(&x.lasting, "")
		if x.backup == id {
			replace_str(&x.backup, x.lasting)
			replace_str(&x.lasting, "")
			x.backup_until = 0
		}
	}
}

// ── accounts.json ────────────────────────────────────────────────────────────

space_accounts_write :: proc(sb: ^strings.Builder, s: ^Accounts_Store) {
	if len(s.space_assigns) == 0 do return
	strings.write_string(sb, `,"space_accounts":{`)
	wrote := 0
	for &first, i in s.space_assigns { // a space at a time, with all of its agents
		seen := false
		for &y in s.space_assigns[:i] do seen ||= y.space == first.space
		if seen do continue
		if wrote > 0 do strings.write_byte(sb, ',')
		wrote += 1
		json_write_str(sb, first.space)
		n := 0
		for &x in s.space_assigns[i:] {
			if x.space != first.space do continue
			fmt.sbprintf(sb, `%s"%s":{{"use":`, n == 0 ? ":{" : ",", provider_name(x.provider))
			n += 1
			json_write_str(sb, x.use)
			if len(x.backup) > 0 {
				strings.write_string(sb, `,"backup":`)
				json_write_str(sb, x.backup)
			}
			if x.backup_until > 0 do fmt.sbprintf(sb, `,"backup_until":%d`, x.backup_until)
			if len(x.lasting) > 0 {
				strings.write_string(sb, `,"lasting":`)
				json_write_str(sb, x.lasting)
			}
			strings.write_byte(sb, '}')
		}
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, '}')
}

space_accounts_parse :: proc(s: ^Accounts_Store, root: json.Object) {
	spaces, _ := root["space_accounts"].(json.Object)
	for space, v in spaces do for p in Agent_Provider {
		of, _ := v.(json.Object)
		o, ok := of[provider_name(p)].(json.Object)
		use := json_obj_str(o, "use", "")
		if !ok || !login_has_accounts(p) || len(space) == 0 || len(use) == 0 do continue
		append(&s.space_assigns, Space_Account{
			space        = strings.clone(space),
			provider     = p,
			use          = strings.clone(use),
			backup       = strings.clone(json_obj_str(o, "backup", "")),
			backup_until = json_obj_i64(o, "backup_until", 0),
			lasting      = strings.clone(json_obj_str(o, "lasting", "")),
		})
	}
}

// ── Daemon: which space a chat is in ─────────────────────────────────────────

@(private = "file")
Space_Map :: struct {
	path:  string,
	mtime: i64,
	size:  i64,
	of:    map[string]string, // project folder -> space id; all owned
	first: string, // the space with every project that is in no other
	ids:   [dynamic]string,
}

@(private = "file", thread_local)
g_space_map: Space_Map // only the daemon's loop asks; tests run side by side

space_map_reset :: proc() {
	context.allocator = runtime.heap_allocator()
	m := &g_space_map
	for k, v in m.of {
		delete(k)
		delete(v)
	}
	delete(m.of)
	for id in m.ids do delete(id)
	delete(m.ids)
	delete(m.path)
	delete(m.first)
	m^ = {}
}

// Reads spaces.json again only when it changed.
@(private = "file")
spa_map :: proc(dir: string) -> ^Space_Map {
	m := &g_space_map
	path := fmt.tprintf("%s/spaces.json", dir)
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular || fi.size > 1 << 20 {
		space_map_reset()
		return m
	}
	mtime := fi.modification_time._nsec
	if m.path == path && m.mtime == mtime && m.size == fi.size do return m
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return m
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != nil do return m
	context.allocator = runtime.heap_allocator()
	space_map_reset()
	m.path, m.mtime, m.size = strings.clone(path), mtime, fi.size
	root, _ := v.(json.Object)
	list, _ := root["spaces"].(json.Array)
	if len(list) < 2 do return m // one is none
	for item in list {
		o, _ := item.(json.Object)
		id := json_obj_str(o, "id", "")
		if len(id) == 0 do continue
		if len(m.first) == 0 do m.first = strings.clone(id)
		append(&m.ids, strings.clone(id))
		projects, _ := o["projects"].(json.Array)
		for p in projects {
			key, is := p.(json.String)
			if is && len(key) > 0 && key not_in m.of do m.of[strings.clone(key)] = strings.clone(id)
		}
	}
	return m
}

// The id of the space project `key` is in ("" = a chat without one), "" with no spaces.
space_id_of_project :: proc(dir, key: string) -> string {
	m := spa_map(dir)
	return strings.clone(m.of[key] or_else m.first, context.temp_allocator) // the next look may read the file again
}

space_id_of_group :: proc(s: ^Accounts_Store, d: ^Daemon, group_idx: int) -> string {
	key := ""
	if group_idx >= 0 && group_idx < len(d.state.groups) {
		g := &d.state.groups[group_idx]
		key = len(g.path) > 0 ? g.path : g.name
	}
	return space_id_of_project(s.dir, key)
}

// A helper is where the chat that started it is, as in the sidebar.
@(private = "file")
spa_root_group :: proc(st: ^Store_State, th: ^Store_Thread) -> int {
	root := th
	for _ in 0 ..< 8 {
		if len(root.parent_id) == 0 do break
		p := store_find_thread(st, root.parent_id)
		if p < 0 || &st.threads[p] == root do break
		root = &st.threads[p]
	}
	return root.group_idx
}

// Removing the last assignment still needs the project's space to resume just its chats.
daemon_thread_space :: proc(d: ^Daemon, th: ^Store_Thread, even_if_unassigned := false) -> string {
	if th == nil || (!even_if_unassigned && len(g_accounts.space_assigns) == 0) do return ""
	return space_id_of_group(&g_accounts, d, spa_root_group(&d.state, th))
}

// Spaces that are gone take their account with them.
@(private = "file")
spa_prune :: proc(s: ^Accounts_Store) {
	m := spa_map(s.dir)
	if len(m.ids) == 0 do return // no spaces, or a file that couldn't be read: keep what there is
	for i := len(s.space_assigns) - 1; i >= 0; i -= 1 {
		known := false
		for id in m.ids do known ||= id == s.space_assigns[i].space
		if known do continue
		space_account_free(s.space_assigns[i])
		ordered_remove(&s.space_assigns, i)
	}
}

// {"op":"accounts_space_set","space","agent","use","backup"?,"backup_until"?}
accounts_space_handle_op :: proc(d: ^Daemon, obj: json.Object) {
	s := &g_accounts
	p, ok := acc_provider_from(json_obj_str(obj, "agent", ""))
	space := json_obj_str(obj, "space", "")
	if !ok || !accounts_space_set(s, space, p, json_obj_str(obj, "use", ""), json_obj_str(obj, "backup", ""), json_obj_i64(obj, "backup_until", 0)) do return
	spa_prune(s)
	if d.prewarm.active && d.prewarm.provider == p do prewarm_clear(d)
	limit_daemon_resume_space(d, p, space)
	accounts_daemon_broadcast(d)
	daemon_state_soon(d) // which chats' processes still take a message
}

// The step that says so, in the reply the limit cut off. In English, as all the daemon's are.
account_switch_label :: proc(from, to: string, until, now: i64) -> string {
	head := len(from) > 0 ? fmt.tprintf("Usage limit on %s", from) : "Usage limit"
	if until <= now do return fmt.tprintf("%s · continuing on %s", head, to)
	buf := make([]u8, 32, context.temp_allocator)
	return fmt.tprintf("%s · continuing on %s until %s", head, to, limit_format_time(buf, until, now))
}

// What the cut-off reply's own line says once it has finished and its steps are folded away:
// "Usage limit after 1m 14s, continued on gmail". "" = it was not cut off so.
account_switch_head :: proc(m: ^Store_Message, loc: Locale) -> string {
	if m.from_user || len(m.steps) == 0 do return ""
	last := m.steps[len(m.steps) - 1]
	if !strings.has_prefix(last, "Usage limit") do return ""
	mark :: " · continuing on "
	at := strings.index(last, mark)
	if at < 0 do return ""
	to := last[at + len(mark):]
	if i := strings.last_index(to, " until "); i > 0 do to = to[:i]
	s := &g_accounts_view.store
	for &a in s.accounts do if a.name == to { to = account_short_name(s, &a); break }
	if m.worked_secs <= 0 do return fmt.tprintf(tp_say(loc, "Usage limit, continued on %s", "Límite de uso, continuó con %s", "达到用量上限，已改用 %s 继续", "使用量の上限に達し、%s で続行", "사용량 한도 도달, %s(으)로 계속함"), to)
	after := tp_dur(m.worked_secs)
	return fmt.tprintf(tp_say(loc, "Usage limit after %s, continued on %s", "Límite de uso tras %s, continuó con %s", "%s 后达到用量上限，已改用 %s 继续", "%s 後に使用量の上限に達し、%s で続行", "%s 후 사용량 한도 도달, %s(으)로 계속함"), after, to)
}

// ── App ──────────────────────────────────────────────────────────────────────

Chat_Account :: struct {
	use:            ^Account, // what the next message uses; nil = no accounts set up
	own:            ^Account, // the same unless borrowing
	borrowed_until: i64,      // 0 = not borrowing
	space:          int,      // the space that names `own`; -1 = it is the one in use for everything
	host:           bool,     // the SSH host decides: `use` is the account chosen for it, nil = its own login
}

space_id_str :: proc(k: int) -> string {
	return string(g_spaces.list[k].id[:])
}

space_account_view :: proc(p: Agent_Provider, k: int) -> (c: Chat_Account) {
	on := spaces_on() && k >= 0 && k < g_spaces.n
	r := accounts_for_space(&g_accounts_view.store, p, on ? space_id_str(k) : "", diri_now_unix())
	return {use = r.use, own = r.own, borrowed_until = r.until, space = r.set ? k : -1}
}

// For a new chat in project `group_idx` (-1 = in none), on `host` ("" = this computer).
chat_account_view :: proc(p: Agent_Provider, group_idx: int, host := "") -> Chat_Account {
	return spa_view_on(p, spaces_of_group(group_idx), host)
}

// For a chat there is, whichever one is open. nil = none of its own: the open space's.
chat_account_of :: proc(app: ^App_State, p: Agent_Provider, th: ^Store_Thread) -> Chat_Account {
	return spa_view_on(p, th != nil ? chat_space(app, th) : g_spaces.cur, th != nil ? th.host : "")
}

// A host set to an account, or to its own login, goes before the space (remote_auth_resolve).
@(private = "file")
spa_view_on :: proc(p: Agent_Provider, k: int, host: string) -> Chat_Account {
	if len(host) > 0 {
		st := &g_accounts_view.store
		if id := accounts_host_get(st, host, p); len(id) > 0 {
			a := id == HOST_ACCOUNT_OWN ? nil : accounts_find(st, id)
			return {use = a, own = a, space = -1, host = true}
		}
	}
	return space_account_view(p, k)
}

// How much an account has left, from its last reading. `known` false = nothing read, or what was read
// has reset since: not the same as 0 left.
Account_Room :: struct {
	known:     bool,
	left_pct:  f64, // 0..100, of the window with the least left
	resets_at: i64, // that window's; 0 = not said
	read_at:   i64,
}

acct_out :: proc(r: Account_Room) -> bool {return r.known && r.left_pct < 0.5}

account_room :: proc(a: ^Account, now: i64) -> (r: Account_Room) {
	if a == nil do return
	pl := limits_of(a.provider, a.id)
	if pl != nil {
		r.read_at = pl.checked_at
		for &w in pl.windows[:pl.count] {
			if !limit_window_live(&w, now) || strings.has_prefix(limit_window_key(&w), "seven_day_") do continue // one model's own
			left := w.limited ? 0 : clamp(100 - w.used_pct, 0, 100)
			if r.known && (left > r.left_pct || left == r.left_pct && w.resets_at <= r.resets_at) do continue // both out: the later one
			r.known, r.left_pct, r.resets_at = true, left, w.resets_at
		}
	}
	if a.limited_until > now && (!r.known || r.left_pct > 0 || r.resets_at < a.limited_until) do r.known, r.left_pct, r.resets_at = true, 0, a.limited_until
	return
}

// The space an open chat is in; -1 = no chat.
chat_space :: proc(app: ^App_State, th: ^Store_Thread) -> int {
	return th != nil ? spaces_of_group(spa_root_group(&app.client.state, th)) : -1
}

// `use` "" = none of its own, `backup` "" = wait for the reset.
accounts_client_space_set :: proc(c: ^Daemon_Client, space_id: string, p: Agent_Provider, use, backup: string, backup_until: i64 = 0) {
	_ = accounts_space_set(&g_accounts_view.store, space_id, p, use, backup, backup_until) // shown at once; the daemon's echo confirms
	g_accounts_view.version += 1
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"accounts_space_set","space":`)
	json_write_str(&sb, space_id)
	fmt.sbprintf(&sb, `,"agent":"%s","use":`, provider_name(p))
	json_write_str(&sb, use)
	strings.write_string(&sb, `,"backup":`)
	json_write_str(&sb, backup)
	if backup_until > 0 do fmt.sbprintf(&sb, `,"backup_until":%d`, backup_until)
	strings.write_byte(&sb, '}')
	_ = daemon_client_write_line(c, strings.to_string(sb))
}

// The one colour an account has wherever it shows: that of the first space that names it, else a plain grey.
account_color :: proc(a: ^Account, th: ^Theme) -> [4]f32 {
	st := &g_accounts_view.store
	if a != nil && spaces_on() do for k in 0 ..< g_spaces.n {
		x := space_account_find(st, a.provider, space_id_str(k))
		if x != nil && g_spaces.list[k].color > 0 && accounts_same_login(accounts_find(st, x.use), a) do return project_style_color(u8(g_spaces.list[k].color), th)
	}
	return th.text_secondary
}

// "Anara, Acme": the spaces that name this account.
spaces_of_account :: proc(s: ^Accounts_Store, id: string) -> string {
	if !spaces_on() do return ""
	a := accounts_find(s, id)
	if a == nil do return ""
	names := make([dynamic]string, 0, SPACES_MAX, context.temp_allocator)
	for k in 0 ..< g_spaces.n do if x := space_account_find(s, a.provider, space_id_str(k)); x != nil && x.use == id do append(&names, spaces_name(k))
	return strings.join(names[:], ", ", context.temp_allocator)
}
