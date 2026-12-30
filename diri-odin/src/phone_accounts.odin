package diri

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// The agents' accounts (accounts.odin) on the phone, and signing in from it ("accounts" in
// /api/health's features).
//
//   GET  /api/accounts                              what Settings › Accounts lists
//   POST /api/accounts/use     {"id"}
//   POST /api/accounts/remove  {"id"}
//   POST /api/accounts/rotate  {"on"}
//   POST /api/accounts/signin  {"agent","add"?}     another account, or the one in use again
//                              {"id"}               an account that isn't signed in
//                              "cols"               the terminal's width
//   POST /api/accounts/signin/run  {"session"}
//   POST /api/accounts/signin/end  {"session"}
//   POST /api/session/<id>/try-again                a turn that failed, sent again
//
// A sign-in is the agent's own, in a terminal, as on the Mac. The page it opens goes to the phone only
// while the phone shows that terminal (phone_login.odin), so `signin` starts a shell and answers with
// its row, and `run` types the login once the phone is there to take the page. The shell closes itself
// when the login worked. `end` reads the logins again and forgets an account nobody signed in to.
//
// Nothing here reads a credential: the phone gets names, never what a login file holds.

@(private = "file")
Phone_Signin :: struct {
	session: string, // heap, as the rest
	account: string, // "" = the agent's own login
	cmd:     string, // "" once typed
	prov:    Agent_Provider,
	added:   bool, // for this sign-in
}

@(private = "file")
g_signins: [dynamic]Phone_Signin // daemon loop only

PHONE_SIGNINS_MAX :: 16

@(private = "file")
PROVIDERS :: [4]Agent_Provider{.Claude, .Codex, .Gemini, .Grok}

@(private = "file")
signin_free :: proc(x: Phone_Signin) {
	delete(x.session)
	delete(x.account)
	delete(x.cmd)
}

phone_signins_reset :: proc() {
	for x in g_signins do signin_free(x)
	delete(g_signins)
	g_signins = nil
}

phone_accounts_route :: proc(r: ^Phone_Request, res: ^Phone_Response, s: []string) -> bool {
	if len(s) == 0 {
		if r.method != .Get && r.method != .Head do return false
		accounts_reply(res)
		return true
	}
	if r.method != .Post do return false
	path := strings.join(s, "/", context.temp_allocator)
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return true
	}
	switch path {
	case "use", "remove":
		q := Change{op = path, id = json_obj_str(o, "id", "")}
		change(res, &q)
	case "rotate":
		on, has := o["on"].(json.Boolean)
		if !has {
			phone_error(res, 400, "missing on")
			return true
		}
		q := Change{op = path, on = bool(on)}
		change(res, &q)
	case "signin":     signin(res, o)
	case "signin/run": signin_run(res, json_obj_str(o, "session", ""))
	case "signin/end": signin_end(res, json_obj_str(o, "session", ""))
	case: return false
	}
	return true
}

// ── The list ─────────────────────────────────────────────────────────────────

// As Settings › Accounts names them.
@(private = "file")
agent_name :: proc(p: Agent_Provider) -> string {
	#partial switch p {
	case .Claude: return atr(.EN, .Claude)
	case .Codex:  return atr(.EN, .Codex)
	case .Gemini: return atr(.EN, .Gemini)
	case .Grok:   return atr(.EN, .Grok)
	}
	return ""
}

@(private = "file")
agent_installed :: proc(p: Agent_Provider) -> bool {
	bin := ""
	#partial switch p {
	case .Claude: bin = "claude"
	case .Codex:  bin = "codex"
	case .Gemini: bin = "agy"
	case .Grok:   bin = "grok"
	case:         return false
	}
	return len(phone_find_bin(bin)) > 0
}

@(private = "file")
accounts_reply :: proc(res: ^Phone_Response) {
	sb := strings.builder_make() // built on the daemon's thread
	defer strings.builder_destroy(&sb)
	installed: bit_set[Agent_Provider]
	for p in PROVIDERS do if agent_installed(p) do installed += {p}
	reached := phone_on_main(&sb, proc(d: ^Daemon, sb: ^strings.Builder) {
		phone_chat_line(d, `{"op":"accounts_refresh"}`)
		phone_accounts_json(sb, &g_accounts, diri_now_unix())
	})
	if !reached {
		phone_unavailable(res)
		return
	}
	strings.write_string(&sb, `,"agents":[`)
	n := 0
	for p in PROVIDERS {
		if n > 0 do strings.write_byte(&sb, ',')
		n += 1
		fmt.sbprintf(&sb, `{{"id":"%s","name":"%s","installed":%v}}`, provider_name(p), agent_name(p), p in installed)
	}
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

// `{"rotate":…,"accounts":[…]`, left open for the agents.
phone_accounts_json :: proc(sb: ^strings.Builder, s: ^Accounts_Store, now: i64) {
	fmt.sbprintf(sb, `{{"rotate":%v,"accounts":[`, s.rotate)
	n := 0
	for p in PROVIDERS do for &a in s.accounts {
		if a.provider != p do continue
		if n > 0 do strings.write_byte(sb, ',')
		n += 1
		strings.write_string(sb, `{"id":`)
		phone_json_str(sb, a.id)
		fmt.sbprintf(sb, `,"agent":"%s","name":`, provider_name(p))
		phone_json_str(sb, a.name)
		// The login an agent uses without one of ours can't be removed, as on the Mac.
		fmt.sbprintf(sb, `,"active":%v,"signedIn":%v,"removable":%v`, s.active[p] == a.id, a.has_login, !a.builtin)
		if a.limited_until > now do fmt.sbprintf(sb, `,"limitedUntil":%d`, a.limited_until * 1000)
		if hosts := accounts_hosts_for_account(s, a.id); len(hosts) > 0 {
			strings.write_string(sb, `,"hosts":[`)
			for h, i in hosts {
				if i > 0 do strings.write_byte(sb, ',')
				phone_json_str(sb, h)
			}
			strings.write_byte(sb, ']')
		}
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
Change :: struct {
	op, id: string,
	on:     bool,
	status: int, // out: 0 = done
	why:    string,
}

// What the same click on the Mac does: the app's own op, on the daemon's loop.
@(private = "file")
change :: proc(res: ^Phone_Response, q: ^Change) {
	if !phone_on_main(q, change_do) {
		phone_unavailable(res)
		return
	}
	if q.status != 0 do phone_error(res, q.status, q.why)
	else do accounts_reply(res)
}

@(private = "file")
change_do :: proc(d: ^Daemon, q: ^Change) {
	s := &g_accounts
	if q.op == "rotate" {
		phone_chat_line(d, fmt.tprintf(`{{"op":"accounts_rotate","on":%v}}`, q.on))
		return
	}
	a := accounts_find(s, q.id)
	if a == nil {
		q.status, q.why = 404, "That account isn't on your Mac any more."
		return
	}
	if q.op == "remove" && a.builtin {
		q.status, q.why = 409, "This is the agent's own login. It can't be removed here."
		return
	}
	p := a.provider // `a` doesn't outlive the op
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"op":"accounts_%s","id":`, q.op)
	phone_json_str(&sb, q.id)
	strings.write_byte(&sb, '}')
	phone_chat_line(d, strings.to_string(sb))
	if q.op == "use" && s.active[p] != q.id do q.status, q.why = 409, "That account isn't signed in."
}

// ── Signing in ───────────────────────────────────────────────────────────────

@(private = "file")
Begin :: struct {
	agent, id: string,
	add:       bool,
	// out
	x:         Phone_Signin,
	status:    int,
	why:       string,
}

@(private = "file")
signin :: proc(res: ^Phone_Response, o: json.Object) {
	q := Begin{agent = json_obj_str(o, "agent", ""), id = json_obj_str(o, "id", ""), add = json_obj_bool(o, "add", false)}
	if len(q.agent) > 0 {
		p, ok := acc_provider_from(q.agent)
		if !ok {
			phone_error(res, 400, "unknown agent")
			return
		}
		if !agent_installed(p) {
			phone_error(res, 409, fmt.tprintf("%s isn't installed on your Mac.", agent_name(p)))
			return
		}
	}
	if !phone_on_main(&q, signin_begin) {
		phone_unavailable(res)
		return
	}
	if q.status != 0 {
		phone_error(res, q.status, q.why)
		return
	}
	cols := clamp(int(json_obj_i64(o, "cols", 80)), 40, 120)
	id, err := phone_spawn_shell(strings.concatenate({"Sign in to ", agent_name(q.x.prov)}, context.temp_allocator), cols)
	q.x.session = id
	if len(err) > 0 {
		_ = phone_on_main(&q.x, proc(d: ^Daemon, x: ^Phone_Signin) {
			signin_settle(d, x^)
			signin_free(x^)
		})
		phone_error(res, 500, err)
		return
	}
	row := strings.clone(id, context.temp_allocator)
	_ = phone_on_main(&q.x, proc(d: ^Daemon, x: ^Phone_Signin) {
		if len(g_signins) >= PHONE_SIGNINS_MAX {
			signin_free(g_signins[0])
			ordered_remove(&g_signins, 0)
		}
		append(&g_signins, x^)
	})
	phone_spawned_row(res, row)
}

@(private = "file")
signin_begin :: proc(d: ^Daemon, q: ^Begin) {
	s := &g_accounts
	_ = accounts_refresh(s)
	x := &q.x
	a: ^Account
	if len(q.id) > 0 {
		a = accounts_find(s, q.id)
		if a == nil {
			q.status, q.why = 404, "That account isn't on your Mac any more."
			return
		}
		x.prov = a.provider
	} else {
		p, ok := acc_provider_from(q.agent)
		if !ok {
			q.status, q.why = 400, "name an agent or an account"
			return
		}
		x.prov = p
		if q.add {
			id, cmd, aok := accounts_add(s, p)
			if !aok {
				q.status, q.why = 500, "Your Mac couldn't add an account."
				return
			}
			x.account, x.cmd, x.added = strings.clone(id), strings.clone(phone_signin_line(cmd)), true
			accounts_daemon_broadcast(d)
			return
		}
		a = accounts_find(s, s.active[p])
	}
	if a != nil do x.account = strings.clone(a.id)
	x.cmd = strings.clone(phone_signin_line(phone_signin_cmd(s, x.prov, a)))
}

// The login for `a`. The one in use signs in where its agent reads it: Codex, Gemini and Grok Build
// from their own folder, Claude from the account's store (accounts_apply_argv). The rest sign in to a
// folder of their own. Unlike the Mac's "Sign in again" (accounts_signin_cmd) this leaves the store of
// an account from Diri 1.0 alone until the new login is there (signin_settle).
phone_signin_cmd :: proc(s: ^Accounts_Store, p: Agent_Provider, a: ^Account) -> string {
	if a == nil || a.builtin || (p != .Claude && s.active[p] == a.id) {
		#partial switch p {
		case .Claude: return "claude auth login"
		case .Codex:  return "codex login"
		case .Gemini: return "agy login"
		case .Grok:   return "grok login"
		}
		return ""
	}
	dir := accounts_own_slot_dir(s, a)
	acc_mkdirs(dir)
	return accounts_signin_text(p, dir)
}

// The login, then the end of its shell when it worked. When it didn't, what it said stays.
phone_signin_line :: proc(cmd: string, shell := SIGNIN_SHELL) -> string {
	if len(cmd) == 0 do return ""
	return strings.concatenate({cmd, shell == .PowerShell ? "; if ($LASTEXITCODE -eq 0) { exit }" : " && exit"}, context.temp_allocator)
}

@(private = "file")
Run :: struct {
	session: string,
	cmd:     string, // heap
	found:   bool,
}

@(private = "file")
signin_run :: proc(res: ^Phone_Response, session: string) {
	q := Run{session = session}
	reached := phone_on_main(&q, proc(_: ^Daemon, q: ^Run) {
		for &x in g_signins do if x.session == q.session {
			q.found = true
			q.cmd, x.cmd = x.cmd, "" // typed once, also when the phone asks again
		}
	})
	defer delete(q.cmd)
	switch {
	case !reached: phone_unavailable(res)
	case !q.found: phone_error(res, 409, "This sign-in is over. Start it again.")
	case len(q.cmd) == 0: phone_ok(res)
	case !phone_type_when_ready(session, q.cmd): phone_error(res, 409, "The terminal on your Mac didn't start.")
	case: phone_ok(res)
	}
}

@(private = "file")
signin_end :: proc(res: ^Phone_Response, session: string) {
	session := session
	reached := phone_on_main(&session, proc(d: ^Daemon, session: ^string) {
		for x, i in g_signins do if x.session == session^ {
			x := x
			ordered_remove(&g_signins, i)
			signin_settle(d, x)
			signin_free(x)
			return
		}
	})
	if !reached do phone_unavailable(res)
	else do accounts_reply(res)
}

// The sign-in is over, one way or the other.
@(private = "file")
signin_settle :: proc(d: ^Daemon, x: Phone_Signin) {
	s := &g_accounts
	phone_signin_settle(s, x.account, x.added)
	// It may have read the login from before.
	if d.prewarm.active && d.prewarm.provider == x.prov do prewarm_clear(d)
	accounts_daemon_broadcast(d) // also when nothing changed: the app asks the agents for their models again
}

phone_signin_settle :: proc(s: ^Accounts_Store, account: string, added: bool) {
	if a := accounts_find(s, account); a != nil && len(a.store) > 0 {
		was := a.store
		a.store = ""
		_ = accounts_refresh(s)
		if a.has_login do delete(was)
		else do a.store = was // it goes on with its Diri 1.0 login
	}
	_ = accounts_refresh(s)
	if a := accounts_find(s, account); a != nil && added && !a.has_login do _ = accounts_remove(s, account)
	_ = accounts_save(s)
}

// ── A chat that stopped because its agent is signed out ──────────────────────

// The agent to sign in to, when that is why the chat's last turn failed. On a host its CLI is there,
// not here (chat_error_card.odin).
phone_chat_signin :: proc(th: ^Store_Thread) -> (p: Agent_Provider, ok: bool) {
	if len(th.last_error) == 0 || len(th.host) > 0 || thread_working(th) do return
	mid := th.model_id
	if n := len(th.messages); n > 0 && !th.messages[n - 1].from_user && len(th.messages[n - 1].model_id) > 0 do mid = th.messages[n - 1].model_id
	p = model_spec_by_id(mid).provider
	return p, chat_error_setup(chat_error_clean(th.last_error), p) == .Sign_In
}

phone_write_signin :: proc(sb: ^strings.Builder, th: ^Store_Thread) {
	if p, ok := phone_chat_signin(th); ok do fmt.sbprintf(sb, `,"signIn":{{"agent":"%s","name":"%s"}}`, provider_name(p), model_provider_title(p))
}

@(private = "file")
Retry :: struct {
	id:          string,
	found, done: bool,
}

// The Mac's Retry under an error (chat_error_run).
phone_chat_retry :: proc(res: ^Phone_Response, id: string) {
	q := Retry{id = id}
	reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Retry) {
		ti := store_find_thread(&d.state, q.id)
		if ti < 0 || d.state.threads[ti].closed_bg do return
		q.found = true
		th := &d.state.threads[ti]
		if len(th.last_error) == 0 do return
		pi := chat_error_retry_index(th)
		if pi < 0 do return
		m := &th.messages[pi]
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, `{"op":"branch_thread","mode":"rewind","thread_id":`)
		phone_json_str(&sb, th.id)
		fmt.sbprintf(&sb, `,"keep":%d,"prompt":`, pi)
		phone_json_str(&sb, m.text)
		strings.write_string(&sb, `,"model_id":`)
		phone_json_str(&sb, th.model_id)
		strings.write_string(&sb, `,"attachments":[`)
		for a, i in m.attachments {
			if i > 0 do strings.write_byte(&sb, ',')
			phone_json_str(&sb, a)
		}
		strings.write_string(&sb, "]}")
		phone_chat_line(d, strings.to_string(sb))
		q.done = true
	})
	switch {
	case !reached: phone_unavailable(res)
	case !q.found: phone_error(res, 404, "no such session")
	case !q.done:  phone_error(res, 409, "There is nothing to try again.")
	case:          phone_ok(res)
	}
}
