package diri

// Agents managing the shared MCP servers through Diri's own MCP tools (diri_mcp_*), so "connect
// to Slack" works from any chat or terminal agent.
//
// - Listing is read-only and answers at once.
// - Anything that changes the list (add, rename, turn on or off, remove) is asked of the person in
//   Diri's window first: one Allow / Deny dialog naming the exact change, with the full command
//   for a local server, since that runs code. No window: the tool says so and nothing changes.
// - Sign-in opens the provider's page in the browser through the app; the person finishes it
//   there. The tool can wait for it.
// - No tool ever returns a token, a header value or an environment value.
//
// Wire:
//   MCP process -> daemon  {"op":"mcpx_tool","action":"add"|"update"|"remove"|"sign_in","session":…}
//   daemon -> MCP process  {"ev":"mcpx_result","error":bool,"text":…} (for a change: after the answer)
//   daemon -> app          {"ev":"mcpx_ask","asks":[{id,kind,name,to,target,local,from}]}
//   app -> daemon          {"op":"mcpx_answer","id":…,"allow":bool}
// The MCP process keeps its connection open while it waits; when it goes away (the agent gave up)
// the question goes away too.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:time"

MCPX_ASKS_MAX    :: 8
MCPX_ASK_WAIT_MS :: 5 * 60 * 1000 // how long a tool waits for the person
MCPX_ASK_ARM_MS  :: 400           // clicks this soon after the dialog appears are ignored

// ── Daemon side ──────────────────────────────────────────────────────────────

Mcpx_Send_Gate :: struct {
	mu:        sync.Mutex,
	refs:      int,
	done:      sync.Sema,
	resolved:  bool,
	allowed:   bool,
	reason:    string, // heap
	session:   string, // heap
	recipient: string, // heap
	action:    string, // "message" | "file" | "reaction"
	preview:   string, // heap
}

mcpx_send_gate_release :: proc(g: ^Mcpx_Send_Gate) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g.mu)
	g.refs -= 1
	dead := g.refs <= 0
	sync.mutex_unlock(&g.mu)
	if dead {
		delete(g.reason)
		delete(g.session)
		delete(g.recipient)
		delete(g.action)
		delete(g.preview)
		free(g)
	}
}

mcpx_send_gate_finish :: proc(g: ^Mcpx_Send_Gate, allowed: bool, reason := "") {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&g.mu)
	if !g.resolved {
		g.resolved = true
		g.allowed = allowed
		if len(reason) > 0 do replace_str(&g.reason, reason)
		sync.sema_post(&g.done)
	}
	sync.mutex_unlock(&g.mu)
}

Mcpx_Ask :: struct {
	id:       string,
	fd:       i32,    // the asking MCP process
	kind:     string, // add | remove | rename | turn_on | turn_off | whatsapp_send | imessage_send | telegram_send | obsidian_write
	name:     string,
	to:       string, // rename: the new name; *_send: message | file | reaction; obsidian_write: create | overwrite | append | patch | delete | delete_permanent
	target:   string, // the URL, the full command line, or the write/send preview
	local:    bool,   // target is a command
	from:     string, // the asking session's title
	session:  string, // the asking session's id (the app names its agent, and a notification opens it)
	op_line:  string, // the mcpx_* op that runs on Allow
	auth:     Mcpx_Auth,
	gate:     ^Mcpx_Send_Gate,      // whatsapp_send / imessage_send: blocked MCP gateway call waiting on this answer
	tg_gate:  ^Tg_Send_Gate,        // telegram_send: blocked MCP gateway call waiting on this answer
	obs_gate: ^Obsidian_Write_Gate, // obsidian_write: blocked MCP gateway call waiting on this answer
}

g_mcpx_asks: [dynamic]Mcpx_Ask // daemon thread only
g_mcpx_ask_seq: int
g_mcpx_ask_test_app: bool // tests: act as if the app were connected

@(private = "file")
ask_destroy :: proc(a: ^Mcpx_Ask) {
	h := runtime.heap_allocator() // made in mcpx_tool_op, whose allocator is the heap's
	delete(a.id, h); delete(a.kind, h); delete(a.name, h); delete(a.to, h); delete(a.target, h); delete(a.from, h); delete(a.session, h); delete(a.op_line, h)
	if a.gate != nil {
		mcpx_send_gate_finish(a.gate, false, "Cancelled.")
		mcpx_send_gate_release(a.gate)
		a.gate = nil
	}
	if a.tg_gate != nil {
		tg_gate_finish(a.tg_gate, false, "Cancelled.")
		tg_gate_release(a.tg_gate)
		a.tg_gate = nil
	}
	if a.obs_gate != nil {
		obs_gate_finish(a.obs_gate, false, "Cancelled.")
		obs_gate_release(a.obs_gate)
		a.obs_gate = nil
	}
}

// Queues a Telegram send confirmation dialog for a blocked MCP gateway call.
mcpx_ask_queue_telegram_send :: proc(d: ^Daemon, g: ^Tg_Send_Gate) {
	context.allocator = runtime.heap_allocator()
	if !app_connected(d) {
		tg_gate_finish(g, false, "Diri's window isn't open, so nobody can approve sending on Telegram.")
		tg_gate_release(g)
		return
	}
	if len(g_mcpx_asks) >= MCPX_ASKS_MAX {
		tg_gate_finish(g, false, "Too many prompts are waiting in Diri. Try again after they are answered.")
		tg_gate_release(g)
		return
	}
	g_mcpx_ask_seq += 1
	a := Mcpx_Ask{
		id      = fmt.aprintf("ask-%d-%d", diri_now_unix(), g_mcpx_ask_seq),
		fd      = -1,
		kind    = strings.clone("telegram_send"),
		name    = strings.clone(g.recipient),
		to      = strings.clone(g.action),
		target  = strings.clone(g.preview),
		from    = strings.clone(session_title(d, g.session)),
		session = strings.clone(g.session),
		tg_gate = g,
	}
	append(&g_mcpx_asks, a)
	broadcast_asks(d)
}

// Queues an Obsidian write/delete confirmation dialog for a blocked MCP gateway call.
mcpx_ask_queue_obsidian_write :: proc(d: ^Daemon, g: ^Obsidian_Write_Gate) {
	context.allocator = runtime.heap_allocator()
	if !app_connected(d) {
		obs_gate_finish(g, false, "Diri's window isn't open, so nobody can approve modifying Obsidian notes.")
		obs_gate_release(g)
		return
	}
	if len(g_mcpx_asks) >= MCPX_ASKS_MAX {
		obs_gate_finish(g, false, "Too many prompts are waiting in Diri. Try again after they are answered.")
		obs_gate_release(g)
		return
	}
	g_mcpx_ask_seq += 1
	display_name := len(g.vault_name) > 0 ? fmt.aprintf("%s — %s", g.vault_name, g.path) : strings.clone(g.path)
	a := Mcpx_Ask{
		id       = fmt.aprintf("ask-%d-%d", diri_now_unix(), g_mcpx_ask_seq),
		fd       = -1,
		kind     = strings.clone("obsidian_write"),
		name     = display_name,
		to       = strings.clone(g.action),
		target   = strings.clone(g.preview),
		from     = strings.clone(session_title(d, g.session)),
		session  = strings.clone(g.session),
		obs_gate = g,
	}
	append(&g_mcpx_asks, a)
	broadcast_asks(d)
}

// Queues a native send confirmation dialog (WhatsApp or iMessage) for a blocked MCP gateway call.
mcpx_ask_queue_send :: proc(d: ^Daemon, kind: string, g: ^Mcpx_Send_Gate) {
	context.allocator = runtime.heap_allocator()
	if !app_connected(d) {
		msg := kind == "imessage_send" ? "Diri's window isn't open, so nobody can approve sending on iMessage." : "Diri's window isn't open, so nobody can approve sending on WhatsApp."
		mcpx_send_gate_finish(g, false, msg)
		mcpx_send_gate_release(g)
		return
	}
	if len(g_mcpx_asks) >= MCPX_ASKS_MAX {
		mcpx_send_gate_finish(g, false, "Too many prompts are waiting in Diri. Try again after they are answered.")
		mcpx_send_gate_release(g)
		return
	}
	g_mcpx_ask_seq += 1
	a := Mcpx_Ask{
		id      = fmt.aprintf("ask-%d-%d", diri_now_unix(), g_mcpx_ask_seq),
		fd      = -1,
		kind    = strings.clone(kind),
		name    = strings.clone(g.recipient),
		to      = strings.clone(g.action),
		target  = strings.clone(g.preview),
		from    = strings.clone(session_title(d, g.session)),
		session = strings.clone(g.session),
		gate    = g,
	}
	append(&g_mcpx_asks, a)
	broadcast_asks(d)
}

@(private = "file")
app_connected :: proc(d: ^Daemon) -> bool {
	if g_mcpx_ask_test_app do return true
	for c in d.clients do if c.is_app && !c.out_dead do return true
	return false
}

mcpx_client_is_app :: proc(d: ^Daemon, fd: i32) -> bool {
	if fd < 0 do return true // in-process (tests)
	for c in d.clients do if c.fd == fd do return c.is_app
	return false
}

@(private = "file")
result_line :: proc(text: string, is_error: bool) -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"ev":"mcpx_result","error":%v,"text":`, is_error)
	json_write_str(&sb, text)
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

@(private = "file")
reply :: proc(fd: i32, text: string, is_error := false) {
	_ = daemon_send_line(fd, result_line(text, is_error))
}

// The command line as the person should read it: arguments with spaces or quotes are quoted.
mcpx_command_line :: proc(command: string, args: []string, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, command)
	for a in args {
		strings.write_byte(&sb, ' ')
		if len(a) == 0 || strings.contains_any(a, " \t\"'\\$`") {
			strings.write_byte(&sb, '"')
			for ch in a {
				if ch == '"' || ch == '\\' || ch == '$' || ch == '`' do strings.write_byte(&sb, '\\')
				strings.write_rune(&sb, ch)
			}
			strings.write_byte(&sb, '"')
		} else {
			strings.write_string(&sb, a)
		}
	}
	return strings.to_string(sb)
}

// A server by its slug, id or name (any case).
@(private = "file")
resolve :: proc(c: ^Mcpx_Config, key: string) -> ^Mcpx_Server {
	k := strings.trim_space(key)
	if len(k) == 0 do return nil
	if s := mcpx_find_slug(c, k); s != nil do return s
	if s := mcpx_find(c, k); s != nil do return s
	for &s in c.servers do if strings.equal_fold(s.name, k) do return &s
	return nil
}

@(private = "file")
session_title :: proc(d: ^Daemon, sid: string) -> string {
	if i := store_find_thread(&d.state, sid); i >= 0 {
		if t := strings.trim_space(d.state.threads[i].title); len(t) > 0 do return t
	}
	return ""
}

@(private = "file")
live_note :: proc(compact: bool) -> string {
	if compact do return "Running agents can use it now through find_tools and call_tool."
	return "You can use it now, and so can other running agents: diri_mcp_tools finds its tools and diri_mcp_call runs them. No restart needed."
}

@(private = "file")
broadcast_asks :: proc(d: ^Daemon) {
	daemon_broadcast_line(d, mcpx_asks_event())
}

mcpx_asks_event :: proc(allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"ev":"mcpx_ask","asks":[`)
	for a, i in g_mcpx_asks {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"id":`)
		json_write_str(&sb, a.id)
		strings.write_string(&sb, `,"kind":`)
		json_write_str(&sb, a.kind)
		strings.write_string(&sb, `,"name":`)
		json_write_str(&sb, a.name)
		strings.write_string(&sb, `,"to":`)
		json_write_str(&sb, a.to)
		strings.write_string(&sb, `,"target":`)
		json_write_str(&sb, a.target)
		fmt.sbprintf(&sb, `,"local":%v,"from":`, a.local)
		json_write_str(&sb, a.from)
		strings.write_string(&sb, `,"session":`)
		json_write_str(&sb, a.session)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}")
	return strings.to_string(sb)
}

// A newly connected app learns what is waiting.
mcpx_asks_send :: proc(fd: i32) {
	if len(g_mcpx_asks) > 0 do _ = daemon_send_line(fd, mcpx_asks_event())
}

// {"op":"mcpx_tool"} from Diri's MCP process.
mcpx_tool_op :: proc(d: ^Daemon, fd: i32, obj: json.Object) {
	context.allocator = runtime.heap_allocator() // g_mcpx is shared with other threads
	s := &g_mcpx
	if !s.loaded do mcpx_boot(diri_data_dir(context.temp_allocator))
	action := json_obj_str(obj, "action")
	no_window := "Diri's window isn't open, so nobody can approve this. Ask the person to open Diri, or to make the change in Settings > MCP servers."

	a := Mcpx_Ask{fd = fd}
	sb := strings.builder_make(context.temp_allocator)
	sync.mutex_lock(&s.mu)
	switch action {
	case "add":
		preset_key := strings.to_lower(strings.trim_space(json_obj_str(obj, "preset")), context.temp_allocator)
		name := strings.trim_space(json_obj_str(obj, "name"))
		url := strings.trim_space(json_obj_str(obj, "url"))
		command := strings.trim_space(json_obj_str(obj, "command"))
		args := make([dynamic]string, 0, 8, context.temp_allocator)
		if arr, ok := obj["args"].(json.Array); ok {
			for v in arr do if str, is := v.(json.String); is do append(&args, string(str))
		} else if len(command) > 0 && strings.contains_any(command, " \t") {
			parts := strings.fields(command, context.temp_allocator)
			command = parts[0]
			for p in parts[1:] do append(&args, p)
		}
		auth := Mcpx_Auth.None
		if len(preset_key) > 0 {
			p, has := mcpx_preset(preset_key)
			if !has {
				sync.mutex_unlock(&s.mu)
				keys := make([dynamic]string, 0, len(MCPX_PRESETS), context.temp_allocator)
				for q in MCPX_PRESETS do append(&keys, q.key)
				reply(fd, fmt.tprintf("No preset named %s. Presets: %s. For anything else pass url or command.", preset_key, strings.join(keys[:], ", ", context.temp_allocator)), true)
				return
			}
			if len(name) == 0 do name = p.name
			url = p.url
			command = ""
			auth = p.auth
		} else if len(url) > 0 {
			if !strings.has_prefix(url, "https://") && !strings.has_prefix(url, "http://") {
				sync.mutex_unlock(&s.mu)
				reply(fd, "url must start with https:// (or http://).", true)
				return
			}
			if len(name) == 0 do name = url_host(url)
			if p, has := mcpx_preset_by_url(url); has {
				auth = p.auth
			} else {
				auth = .OAuth // asks for sign-in only if the server responds 401
			}
		} else if len(command) > 0 {
			if len(name) == 0 {
				base := command[strings.last_index_byte(command, '/') + 1:]
				name = len(args) > 0 && (base == "npx" || base == "uvx" || base == "bunx") ? args[len(args) - 1] : base
			}
		} else {
			sync.mutex_unlock(&s.mu)
			reply(fd, "Pass a preset (slack, whatsapp, imessage, telegram, obsidian, linear, notion, github, sentry, vercel, posthog, peach), a url, or a command.", true)
			return
		}
		if len(s.cfg.servers) >= MCPX_SERVERS_MAX {
			sync.mutex_unlock(&s.mu)
			reply(fd, fmt.tprintf("Diri holds at most %d servers. Remove one first.", MCPX_SERVERS_MAX), true)
			return
		}
		strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"name":`)
		json_write_str(&sb, name)
		if len(preset_key) > 0 {
			strings.write_string(&sb, `,"preset":`)
			json_write_str(&sb, preset_key)
		}
		if len(url) > 0 {
			strings.write_string(&sb, `,"url":`)
			json_write_str(&sb, url)
			if len(preset_key) == 0 {
				fmt.sbprintf(&sb, `,"auth":"%s"`, mcpx_auth_name(auth))
			}
		} else if len(command) > 0 {
			strings.write_string(&sb, `,"command":`)
			json_write_str(&sb, command)
			strings.write_string(&sb, `,"args":[`)
			for x, i in args {
				if i > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, x)
			}
			strings.write_byte(&sb, ']')
		} else if len(args) > 0 {
			strings.write_string(&sb, `,"args":[`)
			for x, i in args {
				if i > 0 do strings.write_byte(&sb, ',')
				json_write_str(&sb, x)
			}
			strings.write_byte(&sb, ']')
		}
		strings.write_string(&sb, "}}")
		a.kind = "add"
		a.name = name
		a.local = len(url) == 0 && len(command) > 0
		if len(url) > 0 do a.target = url
		else if len(command) > 0 do a.target = mcpx_command_line(command, args[:])
		else if preset_key == WHATSAPP_PRESET_KEY || preset_key == TELEGRAM_PRESET_KEY do a.target = "Local companion device"
		else if preset_key == IMESSAGE_PRESET_KEY do a.target = "Messages on this Mac"
		else if preset_key == OBSIDIAN_PRESET_KEY {
			vp := obsidian_vault_path_from_args(args[:])
			a.target = len(vp) > 0 ? vp : "Local Obsidian vault"
		}
		a.auth = auth

	case "update", "remove", "sign_in":
		key := json_obj_str(obj, "server")
		srv := resolve(&s.cfg, key)
		if srv == nil {
			sync.mutex_unlock(&s.mu)
			reply(fd, fmt.tprintf("No server named %s. diri_mcp_servers_list shows them.", key), true)
			return
		}
		a.name = strings.clone(srv.name, context.temp_allocator)
		a.local = len(srv.url) == 0
		a.target = a.local ? mcpx_command_line(srv.command, srv.args[:]) : strings.clone(srv.url, context.temp_allocator)
		a.auth = srv.auth
		if action == "sign_in" {
			id := strings.clone(srv.id, context.temp_allocator)
			name := strings.clone(srv.name, context.temp_allocator)
			is_tg := telegram_is_preset_server(srv)
			auth, enabled, is_remote := srv.auth, srv.enabled, len(srv.url) > 0
			sync.mutex_unlock(&s.mu)
			up_st := Mcpx_Status.Idle
			if up := mcpx_up_find(id); up != nil do up_st, _, _ = mcpx_up_status(up)
			can_oauth := auth == .OAuth || (auth == .None && is_remote && up_st == .Sign_In)
			if !can_oauth && auth != .Qr {
				reply(fd, fmt.tprintf("%s doesn't sign in through a browser or QR code. Its key or environment is set in Settings > MCP servers.", name), true)
				return
			}
			if !enabled {
				reply(fd, fmt.tprintf("%s is off. Turn it on first.", name), true)
				return
			}
			if !app_connected(d) {
				reply(fd, "Diri's window isn't open, and sign-in happens from there. Ask the person to open Diri.", true)
				return
			}
			if auth == .Qr {
				if is_tg {
					if !telegram_has_credentials(id) {
						reply(fd, fmt.tprintf("%s needs a Telegram API ID and API hash first. Open Settings > MCP servers to enter them.", name))
						return
					}
					telegram_pair_begin_async(id)
					reply(fd, fmt.tprintf("Showing a Telegram QR code for %s in Settings > MCP servers. Ask the person to scan it in Telegram > Settings > Devices > Link Desktop Device.", name))
				} else {
					whatsapp_pair_begin_async(id)
					reply(fd, fmt.tprintf("Showing a WhatsApp QR code for %s in Settings > MCP servers. Ask the person to scan it in WhatsApp > Linked Devices.", name))
				}
				return
			}
			_ = mcpx_gateway_start()
			if auth == .None {
				sync.mutex_lock(&s.mu)
				if srv2 := mcpx_find(&s.cfg, id); srv2 != nil {
					srv2.auth = .OAuth
					_ = mcpx_config_save(s.dir, &s.cfg)
				}
				sync.mutex_unlock(&s.mu)
			}
			mcpx_oauth_begin_async(id)
			reply(fd, fmt.tprintf("Opening the sign-in page for %s in the browser. The person finishes it there; diri_mcp_servers_list shows it as connected once it's done.", name))
			return
		}
		if action == "remove" {
			a.kind = "remove"
			strings.write_string(&sb, `{"op":"mcpx_delete","id":`)
			json_write_str(&sb, srv.id)
			strings.write_byte(&sb, '}')
		} else {
			new_name := strings.trim_space(json_obj_str(obj, "name"))
			en, has_en := obj["enabled"].(json.Boolean)
			if (len(new_name) > 0) == has_en {
				sync.mutex_unlock(&s.mu)
				reply(fd, "rename needs name, the new name. Changes go one at a time.", true)
				return
			}
			if has_en && bool(en) == srv.enabled {
				sync.mutex_unlock(&s.mu)
				reply(fd, fmt.tprintf("%s is already %s.", srv.name, srv.enabled ? "on" : "off"))
				return
			}
			strings.write_string(&sb, `{"op":"mcpx_upsert","server":{"id":`)
			json_write_str(&sb, srv.id)
			if has_en {
				a.kind = en ? "turn_on" : "turn_off"
				fmt.sbprintf(&sb, `,"enabled":%v}}}}`, bool(en))
			} else {
				a.kind = "rename"
				a.to = strings.clone(new_name, context.temp_allocator)
				strings.write_string(&sb, `,"name":`)
				json_write_str(&sb, new_name)
				strings.write_string(&sb, "}}")
			}
		}

	case:
		sync.mutex_unlock(&s.mu)
		reply(fd, fmt.tprintf("Unknown action %s.", action), true)
		return
	}
	sync.mutex_unlock(&s.mu)

	if !app_connected(d) {
		reply(fd, no_window, true)
		return
	}
	if len(g_mcpx_asks) >= MCPX_ASKS_MAX {
		reply(fd, "Too many changes are waiting for an answer in Diri. Try again after the person answers them.", true)
		return
	}
	g_mcpx_ask_seq += 1
	a.id = fmt.aprintf("ask-%d-%d", diri_now_unix(), g_mcpx_ask_seq)
	a.kind = strings.clone(a.kind)
	a.name = strings.clone(a.name)
	a.to = strings.clone(a.to)
	a.target = strings.clone(a.target)
	a.from = strings.clone(session_title(d, json_obj_str(obj, "session")))
	a.session = strings.clone(json_obj_str(obj, "session"))
	a.op_line = strings.clone(strings.to_string(sb))
	append(&g_mcpx_asks, a)
	broadcast_asks(d)
}

// {"op":"mcpx_answer"} from the app: the person's choice.
mcpx_answer_op :: proc(d: ^Daemon, client_fd: i32, obj: json.Object) {
	context.allocator = runtime.heap_allocator()
	if !mcpx_client_is_app(d, client_fd) do return
	id := json_obj_str(obj, "id")
	idx := -1
	for a, i in g_mcpx_asks do if a.id == id do idx = i
	if idx < 0 do return
	a := g_mcpx_asks[idx]
	ordered_remove(&g_mcpx_asks, idx)
	defer ask_destroy(&a)
	broadcast_asks(d)
	if a.gate != nil {
		allow := json_obj_bool(obj, "allow")
		mcpx_send_gate_finish(a.gate, allow, allow ? "" : "Cancelled by the user.")
		return
	}
	if a.tg_gate != nil {
		allow := json_obj_bool(obj, "allow")
		tg_gate_finish(a.tg_gate, allow, allow ? "" : "Cancelled by the user.")
		return
	}
	if a.obs_gate != nil {
		allow := json_obj_bool(obj, "allow")
		obs_gate_finish(a.obs_gate, allow, allow ? "" : "Cancelled by the user.")
		return
	}
	if !json_obj_bool(obj, "allow") {
		reply(a.fd, fmt.tprintf("The person declined %s. Nothing changed.", ask_summary(&a)), true)
		return
	}
	s := &g_mcpx
	before := 0
	sync.mutex_lock(&s.mu)
	before = len(s.cfg.servers)
	sync.mutex_unlock(&s.mu)

	v, err := json.parse(transmute([]u8)a.op_line, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	if err != .None || !mcpx_daemon_handle_op(d, -1, json_obj_str(o, "op"), o) {
		reply(a.fd, "Diri couldn't make the change.", true)
		return
	}
	sync.mutex_lock(&s.mu)
	compact := s.cfg.compact
	switch a.kind {
	case "add":
		if len(s.cfg.servers) <= before {
			sync.mutex_unlock(&s.mu)
			reply(a.fd, "Diri couldn't add it.", true)
			return
		}
		n := &s.cfg.servers[len(s.cfg.servers) - 1]
		id := strings.clone(n.id, context.temp_allocator)
		is_tg := telegram_is_preset_server(n)
		text := fmt.tprintf("Added %s as %s. %s", n.name, n.slug, live_note(compact))
		sync.mutex_unlock(&s.mu)
		if a.auth == .OAuth && app_connected(d) {
			mcpx_oauth_begin_async(id)
			text = fmt.tprintf("%s The sign-in page is opening in the browser; the person finishes it there. diri_mcp_servers_list shows it as connected once it's done.", text)
		} else if a.auth == .Qr && app_connected(d) {
			if is_tg {
				if telegram_has_credentials(id) {
					telegram_pair_begin_async(id)
					text = fmt.tprintf("%s A QR code is ready in Settings > MCP servers; ask the person to scan it in Telegram > Settings > Devices > Link Desktop Device.", text)
				} else {
					text = fmt.tprintf("%s Enter the Telegram API ID and API hash in Settings > MCP servers to start QR pairing.", text)
				}
			} else {
				whatsapp_pair_begin_async(id)
				text = fmt.tprintf("%s A QR code is ready in Settings > MCP servers; ask the person to scan it in WhatsApp > Linked Devices.", text)
			}
		} else if a.auth == .Headers {
			text = fmt.tprintf("%s It needs a token, which the person adds in Settings > MCP servers.", text)
		}
		reply(a.fd, text)
		return
	case "rename":
		srv := resolve(&s.cfg, a.to)
		slug := srv != nil ? strings.clone(srv.slug, context.temp_allocator) : ""
		sync.mutex_unlock(&s.mu)
		reply(a.fd, fmt.tprintf("Renamed %s to %s; agents now see it as %s. Agents already running keep the old name until they restart.", a.name, a.to, slug))
		return
	}
	sync.mutex_unlock(&s.mu)
	switch a.kind {
	case "remove":   reply(a.fd, fmt.tprintf("Removed %s.", a.name))
	case "turn_on":  reply(a.fd, fmt.tprintf("Turned on %s. %s", a.name, live_note(compact)))
	case "turn_off": reply(a.fd, fmt.tprintf("Turned off %s.", a.name))
	}
}

@(private = "file")
ask_summary :: proc(a: ^Mcpx_Ask) -> string {
	switch a.kind {
	case "add":      return fmt.tprintf("adding %s (%s)", a.name, a.target)
	case "remove":   return fmt.tprintf("removing %s", a.name)
	case "rename":   return fmt.tprintf("renaming %s to %s", a.name, a.to)
	case "turn_on":  return fmt.tprintf("turning on %s", a.name)
	case "turn_off": return fmt.tprintf("turning off %s", a.name)
	}
	return "the change"
}

// The asking MCP process went away: its questions go too.
mcpx_ask_client_gone :: proc(d: ^Daemon, fd: i32) {
	context.allocator = runtime.heap_allocator()
	changed := false
	for i := len(g_mcpx_asks) - 1; i >= 0; i -= 1 do if g_mcpx_asks[i].fd == fd {
		ask_destroy(&g_mcpx_asks[i])
		ordered_remove(&g_mcpx_asks, i)
		changed = true
	}
	if changed do broadcast_asks(d)
}

// ── MCP process side (diri-odin --mcp) ───────────────────────────────────────

MCPX_TOOLS_JSON :: `{"name":"diri_mcp_servers_list","description":"Shared MCP servers and presets.","inputSchema":{"type":"object","properties":{}}},` +
	`{"name":"diri_mcp_server_add","description":"Add a shared MCP server (user approves in Diri). 2nd workspace: same preset, new name.","inputSchema":{"type":"object","properties":{"preset":{"type":"string","description":"e.g. slack"},"name":{"type":"string"},"url":{"type":"string"},"command":{"type":"string"},"args":{"type":"array","items":{"type":"string"}}}}},` +
	`{"name":"diri_mcp_server_change","description":"sign_in opens the browser; others need the user's OK in Diri.","inputSchema":{"type":"object","properties":{"server":{"type":"string"},"action":{"type":"string","enum":["sign_in","rename","on","off","remove"]},"name":{"type":"string"},"wait_s":{"type":"number","description":"sign_in: wait, max 300"}},"required":["server","action"]}},` +
	`{"name":"diri_mcp_tools","description":"Find tools of any connected MCP server, even one added after you started.","inputSchema":{"type":"object","properties":{"server":{"type":"string"},"query":{"type":"string"}}}},` +
	`{"name":"diri_mcp_call","description":"Run a tool diri_mcp_tools found.","inputSchema":{"type":"object","properties":{"server":{"type":"string"},"name":{"type":"string"},"arguments":{"type":"object"}},"required":["server","name"]}}`

mcpx_is_tool :: proc(name: string) -> bool {
	switch name {
	case "diri_mcp_servers_list", "diri_mcp_server_add", "diri_mcp_server_change":
		return true
	}
	return mcpx_is_late_tool(name)
}

// Tools that reach every server through the one connection an agent always has (mcpx_late.odin).
mcpx_is_late_tool :: proc(name: string) -> bool {
	switch name {
	case "diri_mcp_tools", "diri_mcp_call":
		return true
	}
	return false
}

// Tools that wait for the person or for another server: they run on their own thread (mcp_wait.odin).
mcpx_tool_waits :: proc(name: string) -> bool {
	return mcpx_is_tool(name) && name != "diri_mcp_servers_list"
}

// One op over a new daemon connection; the first line whose "ev" is `want`.
@(private = "file")
sock_call :: proc(srv: ^Mcp_Server, op_line, want: string, timeout_ms: int, allocator: mem.Allocator) -> (line: string, err: string) {
	fd := diri_uds_connect(strings.clone_to_cstring(srv.sock_path, context.temp_allocator))
	if fd < 0 do return "", "Diri isn't running."
	defer diri_fd_close(fd)
	_ = daemon_send_line(fd, GREET_QUIET_LINE) // daemon_greet.odin
	if !daemon_send_line(fd, op_line) do return "", "Couldn't reach Diri."
	rx: [dynamic]u8
	defer delete(rx)
	deadline := time.tick_now()
	for {
		if mcp_wait_cancelled(srv) do return "", "Cancelled."
		if time.duration_milliseconds(time.tick_since(deadline)) > f64(timeout_ms) {
			if timeout_ms >= MCPX_ASK_WAIT_MS do return "", "Nobody answered in Diri in time. Nothing changed."
			return "", "Diri didn't answer in time. Nothing changed."
		}
		got, ok := mcp_uds_read_line(fd, &rx, 500, context.temp_allocator)
		if !ok do continue
		if !strings.contains(got, want) do continue // state frames and the like
		v, perr := json.parse(transmute([]u8)got, allocator = context.temp_allocator)
		if perr != .None do continue
		if o, is := v.(json.Object); is && json_obj_str(o, "ev") == want do return strings.clone(got, allocator), ""
	}
}

// The list as an agent reads it, from an "mcpx" event. No secrets are in the event to begin with.
mcpx_tool_list_text :: proc(event: string, allocator: mem.Allocator) -> string {
	v, err := json.parse(transmute([]u8)event, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	sb := strings.builder_make(allocator)
	strings.write_string(&sb, `{"servers":[`)
	if err == .None {
		arr, _ := o["servers"].(json.Array)
		for x, i in arr {
			so, _ := x.(json.Object)
			if i > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, `{"name":`)
			json_write_str(&sb, json_obj_str(so, "name"))
			strings.write_string(&sb, `,"id":`)
			json_write_str(&sb, json_obj_str(so, "slug"))
			strings.write_string(&sb, `,"status":`)
			json_write_str(&sb, mcpx_tool_status(so))
			fmt.sbprintf(&sb, `,"tools":%d`, json_obj_int(so, "tools"))
			if u := json_obj_str(so, "url"); len(u) > 0 {
				strings.write_string(&sb, `,"url":`)
				json_write_str(&sb, u)
			}
			if c := json_obj_str(so, "command"); len(c) > 0 { // arguments left out: they may hold keys
				strings.write_string(&sb, `,"command":`)
				json_write_str(&sb, c)
			}
			strings.write_byte(&sb, '}')
		}
	}
	strings.write_string(&sb, `],"presets":[`)
	for p, i in MCPX_PRESETS {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, p.key)
	}
	fmt.sbprintf(&sb, `],"agents_see":"%s"}`, json_obj_bool(o, "compact") ? "find_tools and call_tool over every server" : "each server's own tools. For a server whose tools you don't have: diri_mcp_tools, then diri_mcp_call")
	return strings.to_string(sb)
}

mcpx_tool_status :: proc(so: json.Object) -> string {
	if !json_obj_bool(so, "enabled") do return "off"
	st := json_obj_str(so, "status")
	auth := json_obj_str(so, "auth")
	if st == "sign_in" || ((auth == "oauth" || auth == "qr") && !json_obj_bool(so, "signed_in")) do return "needs sign-in"
	switch st {
	case "ready":      return "connected"
	case "connecting": return "connecting"
	case "failed":
		if e := json_obj_str(so, "error"); len(e) > 0 do return fmt.tprintf("error: %s", e)
		return "error"
	}
	return "not connected yet (connects when first used)"
}

@(private = "file")
list_event :: proc(srv: ^Mcp_Server) -> (string, string) {
	return sock_call(srv, `{"op":"mcpx_get"}`, "mcpx", 5000, context.temp_allocator)
}

mcpx_tool_call :: proc(srv: ^Mcp_Server, tool: string, args: json.Object, allocator: mem.Allocator) -> (string, bool) {
	if tool == "diri_mcp_servers_list" {
		ev, err := list_event(srv)
		if len(err) > 0 do return strings.clone(err, allocator), true
		return mcpx_tool_list_text(ev, allocator), false
	}
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_tool","action":`)
	switch tool {
	case "diri_mcp_server_add":     strings.write_string(&sb, `"add"`)
	case "diri_mcp_server_change":
		switch json_obj_str(args, "action") {
		case "sign_in": strings.write_string(&sb, `"sign_in"`)
		case "remove": strings.write_string(&sb, `"remove"`)
		case "on":     strings.write_string(&sb, `"update","enabled":true`)
		case "off":    strings.write_string(&sb, `"update","enabled":false`)
		case "rename": strings.write_string(&sb, `"update"`)
		case:          return strings.clone("action is sign_in, rename, on, off or remove.", allocator), true
		}
	}
	strings.write_string(&sb, `,"session":`)
	json_write_str(&sb, srv.caller_session_id)
	for k in ([]string{"preset", "name", "url", "command", "server"}) {
		if k == "name" && tool == "diri_mcp_server_change" && json_obj_str(args, "action") != "rename" do continue
		if x, ok := args[k].(json.String); ok {
			fmt.sbprintf(&sb, `,"%s":`, k)
			json_write_str(&sb, string(x))
		}
	}
	if arr, ok := args["args"].(json.Array); ok {
		strings.write_string(&sb, `,"args":[`)
		n := 0
		for x in arr do if str, is := x.(json.String); is {
			if n > 0 do strings.write_byte(&sb, ',')
			json_write_str(&sb, string(str))
			n += 1
		}
		strings.write_byte(&sb, ']')
	}
	strings.write_byte(&sb, '}')
	line, err := sock_call(srv, strings.to_string(sb), "mcpx_result", MCPX_ASK_WAIT_MS, context.temp_allocator)
	if len(err) > 0 do return strings.clone(err, allocator), true
	v, _ := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
	o, _ := v.(json.Object)
	text := json_obj_str(o, "text")
	is_err := json_obj_bool(o, "error")
	wait_s := 0
	#partial switch n in args["wait_s"] {
	case json.Integer: wait_s = int(n)
	case json.Float:   wait_s = int(n)
	}
	if json_obj_str(args, "action") == "sign_in" && !is_err && wait_s > 0 {
		key := json_obj_str(args, "server")
		deadline := time.tick_now()
		for time.duration_seconds(time.tick_since(deadline)) < f64(min(wait_s, 300)) && !mcp_wait_cancelled(srv) {
			time.sleep(1500 * time.Millisecond)
			ev, lerr := list_event(srv)
			if len(lerr) > 0 do break
			if st, found := status_of(ev, key); found && st != "needs sign-in" {
				return fmt.aprintf("Signed in. %s is %s.", key, st, allocator = allocator), false
			}
		}
		return fmt.aprintf("%s Not signed in yet.", text, allocator = allocator), false
	}
	return strings.clone(text, allocator), is_err
}

@(private = "file")
status_of :: proc(event, key: string) -> (string, bool) {
	v, err := json.parse(transmute([]u8)event, allocator = context.temp_allocator)
	if err != .None do return "", false
	o, _ := v.(json.Object)
	arr, _ := o["servers"].(json.Array)
	for x in arr {
		so, _ := x.(json.Object)
		if json_obj_str(so, "slug") == key || json_obj_str(so, "id") == key || strings.equal_fold(json_obj_str(so, "name"), key) {
			return mcpx_tool_status(so), true
		}
	}
	return "", false
}

// ── App side: the Allow / Deny dialog ────────────────────────────────────────

Mcpx_Ask_Item :: struct {
	id, kind, name, to, target, from, session: string,
	local:                                     bool,
}

Mcpx_Ask_Ui :: struct {
	arena:     virtual.Arena,
	asks:      [dynamic]Mcpx_Ask_Item,
	shown:    Ask_Id, // the one on screen, and since when
	shown_at: time.Tick,
	allow_r:  Rect,
	deny_r:   Rect,
	answered: [8]Ask_Id, // answered here; hidden until the daemon's next list drops them
	notify:   Mcpx_Ask_Notify,
}

// Ids outlive the event they came in (its arena), so they are kept by value.
Ask_Id :: struct {
	b: [64]u8,
	n: int,
}

@(private = "file")
id_set :: proc(x: ^Ask_Id, s: string) {x.n = copy(x.b[:], s)}
@(private = "file")
id_is :: proc(x: ^Ask_Id, s: string) -> bool {return x.n > 0 && string(x.b[:x.n]) == s}

g_mcpx_ask: Mcpx_Ask_Ui

mcpx_ask_client_apply :: proc(obj: json.Object) {
	u := &g_mcpx_ask
	virtual.arena_free_all(&u.arena)
	a := virtual.arena_allocator(&u.arena)
	u.asks = make([dynamic]Mcpx_Ask_Item, 0, 4, a)
	arr, _ := obj["asks"].(json.Array)
	for v in arr {
		o, ok := v.(json.Object)
		if !ok do continue
		append(&u.asks, Mcpx_Ask_Item{
			id     = strings.clone(json_obj_str(o, "id"), a),
			kind   = strings.clone(json_obj_str(o, "kind"), a),
			name   = strings.clone(json_obj_str(o, "name"), a),
			to     = strings.clone(json_obj_str(o, "to"), a),
			target = strings.clone(json_obj_str(o, "target"), a),
			from   = strings.clone(json_obj_str(o, "from"), a),
			session = strings.clone(json_obj_str(o, "session"), a),
			local  = json_obj_bool(o, "local"),
		})
	}
}

// The question on screen; notes when a new one shows up.
@(private = "file")
current :: proc() -> ^Mcpx_Ask_Item {
	a := first()
	u := &g_mcpx_ask
	if a == nil {
		u.shown.n = 0
	} else if !id_is(&u.shown, a.id) {
		id_set(&u.shown, a.id)
		u.shown_at = time.tick_now()
	}
	return a
}

@(private = "file")
first :: proc() -> ^Mcpx_Ask_Item {
	u := &g_mcpx_ask
	outer: for &a in u.asks {
		for &x in u.answered do if id_is(&x, a.id) do continue outer
		return &a
	}
	return nil
}

mcpx_ask_open :: proc() -> bool {return current() != nil}

Mcpx_Ask_Str :: enum {
	Add, Remove, Rename, Turn_On, Turn_Off, Wa_Msg, Wa_File, Wa_React, Im_Msg, Im_File, Tg_Msg, Tg_File, Tg_React,
	Obs_Create, Obs_Overwrite, Obs_Append, Obs_Patch, Obs_Delete, Obs_Delete_Perm,
	Runs, From, From_Agent, Allow, Deny, Send, Write, Delete, Cancel,
}

MCPX_ASK_STRINGS := [Locale][Mcpx_Ask_Str]string{
	.EN = {
		.Add             = "Add the MCP server \"%s\"?",
		.Remove          = "Remove the MCP server \"%s\"?",
		.Rename          = "Rename \"%s\" to \"%s\"?",
		.Turn_On         = "Turn on \"%s\"?",
		.Turn_Off        = "Turn off \"%s\"?",
		.Wa_Msg          = "Send WhatsApp message to \"%s\"?",
		.Wa_File         = "Send WhatsApp file to \"%s\"?",
		.Wa_React        = "React on WhatsApp in \"%s\"?",
		.Im_Msg          = "Send iMessage to \"%s\"?",
		.Im_File         = "Send file via iMessage to \"%s\"?",
		.Tg_Msg          = "Send Telegram message to \"%s\"?",
		.Tg_File         = "Send Telegram file to \"%s\"?",
		.Tg_React        = "React on Telegram in \"%s\"?",
		.Obs_Create      = "Create Obsidian note \"%s\"?",
		.Obs_Overwrite   = "Overwrite Obsidian note \"%s\"?",
		.Obs_Append      = "Append to Obsidian note \"%s\"?",
		.Obs_Patch       = "Edit Obsidian note \"%s\"?",
		.Obs_Delete      = "Move Obsidian note \"%s\" to trash?",
		.Obs_Delete_Perm = "Permanently delete Obsidian note \"%s\"?",
		.Runs            = "Runs this command on this computer:",
		.From            = "Asked in \"%s\"",
		.From_Agent      = "Asked by an agent",
		.Allow           = "Allow",
		.Deny            = "Deny",
		.Send            = "Send",
		.Write           = "Write",
		.Delete          = "Delete",
		.Cancel          = "Cancel",
	},
	.ES = {
		.Add             = "¿Añadir el servidor MCP \"%s\"?",
		.Remove          = "¿Quitar el servidor MCP \"%s\"?",
		.Rename          = "¿Renombrar \"%s\" a \"%s\"?",
		.Turn_On         = "¿Activar \"%s\"?",
		.Turn_Off        = "¿Desactivar \"%s\"?",
		.Wa_Msg          = "¿Enviar mensaje de WhatsApp a \"%s\"?",
		.Wa_File         = "¿Enviar archivo por WhatsApp a \"%s\"?",
		.Wa_React        = "¿Reaccionar en WhatsApp en \"%s\"?",
		.Im_Msg          = "¿Enviar iMessage a \"%s\"?",
		.Im_File         = "¿Enviar archivo por iMessage a \"%s\"?",
		.Tg_Msg          = "¿Enviar mensaje de Telegram a \"%s\"?",
		.Tg_File         = "¿Enviar archivo por Telegram a \"%s\"?",
		.Tg_React        = "¿Reaccionar en Telegram en \"%s\"?",
		.Obs_Create      = "¿Crear la nota de Obsidian \"%s\"?",
		.Obs_Overwrite   = "¿Sobrescribir la nota de Obsidian \"%s\"?",
		.Obs_Append      = "¿Añadir a la nota de Obsidian \"%s\"?",
		.Obs_Patch       = "¿Editar la nota de Obsidian \"%s\"?",
		.Obs_Delete      = "¿Mover la nota de Obsidian \"%s\" a la papelera?",
		.Obs_Delete_Perm = "¿Eliminar permanentemente la nota de Obsidian \"%s\"?",
		.Runs            = "Ejecuta este comando en este equipo:",
		.From            = "Pedido en \"%s\"",
		.From_Agent      = "Lo pide un agente",
		.Allow           = "Permitir",
		.Deny            = "Denegar",
		.Send            = "Enviar",
		.Write           = "Escribir",
		.Delete          = "Eliminar",
		.Cancel          = "Cancelar",
	},
	.ZH = {
		.Add             = "添加 MCP 服务器“%s”？",
		.Remove          = "移除 MCP 服务器“%s”？",
		.Rename          = "将“%s”重命名为“%s”？",
		.Turn_On         = "开启“%s”？",
		.Turn_Off        = "关闭“%s”？",
		.Wa_Msg          = "发送 WhatsApp 消息给“%s”？",
		.Wa_File         = "发送 WhatsApp 文件给“%s”？",
		.Wa_React        = "在 WhatsApp“%s”中添加表情回应？",
		.Im_Msg          = "发送 iMessage 给“%s”？",
		.Im_File         = "通过 iMessage 发送文件给“%s”？",
		.Tg_Msg          = "发送 Telegram 消息给“%s”？",
		.Tg_File         = "发送 Telegram 文件给“%s”？",
		.Tg_React        = "在 Telegram“%s”中添加表情回应？",
		.Obs_Create      = "创建 Obsidian 笔记“%s”？",
		.Obs_Overwrite   = "覆盖 Obsidian 笔记“%s”？",
		.Obs_Append      = "追加内容到 Obsidian 笔记“%s”？",
		.Obs_Patch       = "修改 Obsidian 笔记“%s”？",
		.Obs_Delete      = "将 Obsidian 笔记“%s”移至废纸篓？",
		.Obs_Delete_Perm = "永久删除 Obsidian 笔记“%s”？",
		.Runs            = "将在这台电脑上运行此命令：",
		.From            = "来自“%s”",
		.From_Agent      = "由一个智能体请求",
		.Allow           = "允许",
		.Deny            = "拒绝",
		.Send            = "发送",
		.Write           = "写入",
		.Delete          = "删除",
		.Cancel          = "取消",
	},
	.JA = {
		.Add             = "MCP サーバー「%s」を追加しますか？",
		.Remove          = "MCP サーバー「%s」を削除しますか？",
		.Rename          = "「%s」の名前を「%s」に変更しますか？",
		.Turn_On         = "「%s」をオンにしますか？",
		.Turn_Off        = "「%s」をオフにしますか？",
		.Wa_Msg          = "「%s」に WhatsApp メッセージを送信しますか？",
		.Wa_File         = "「%s」に WhatsApp ファイルを送信しますか？",
		.Wa_React        = "WhatsApp「%s」にリアクションしますか？",
		.Im_Msg          = "「%s」に iMessage を送信しますか？",
		.Im_File         = "「%s」に iMessage でファイルを送信しますか？",
		.Tg_Msg          = "「%s」に Telegram メッセージを送信しますか？",
		.Tg_File         = "「%s」に Telegram ファイルを送信しますか？",
		.Tg_React        = "Telegram「%s」にリアクションしますか？",
		.Obs_Create      = "Obsidian ノート「%s」を作成しますか？",
		.Obs_Overwrite   = "Obsidian ノート「%s」を上書きしますか？",
		.Obs_Append      = "Obsidian ノート「%s」に追記しますか？",
		.Obs_Patch       = "Obsidian ノート「%s」を編集しますか？",
		.Obs_Delete      = "Obsidian ノート「%s」をゴミ箱に移動しますか？",
		.Obs_Delete_Perm = "Obsidian ノート「%s」を完全に削除しますか？",
		.Runs            = "このコンピュータで次のコマンドを実行します：",
		.From            = "「%s」からのリクエスト",
		.From_Agent      = "エージェントからのリクエスト",
		.Allow           = "許可",
		.Deny            = "拒否",
		.Send            = "送信",
		.Write           = "書き込む",
		.Delete          = "削除",
		.Cancel          = "キャンセル",
	},
	.KO = {
		.Add             = "\"%s\" MCP 서버를 추가할까요?",
		.Remove          = "\"%s\" MCP 서버를 제거할까요?",
		.Rename          = "\"%s\" 이름을 \"%s\"(으)로 변경할까요?",
		.Turn_On         = "\"%s\" 서버를 켤까요?",
		.Turn_Off        = "\"%s\" 서버를 끌까요?",
		.Wa_Msg          = "\"%s\"에게 WhatsApp 메시지를 보낼까요?",
		.Wa_File         = "\"%s\"에게 WhatsApp 파일을 보낼까요?",
		.Wa_React        = "WhatsApp \"%s\"에 반응을 남길까요?",
		.Im_Msg          = "\"%s\"에게 iMessage를 보낼까요?",
		.Im_File         = "\"%s\"에게 iMessage로 파일을 보낼까요?",
		.Tg_Msg          = "\"%s\"에게 Telegram 메시지를 보낼까요?",
		.Tg_File         = "\"%s\"에게 Telegram 파일을 보낼까요?",
		.Tg_React        = "Telegram \"%s\"에 반응을 남길까요?",
		.Obs_Create      = "Obsidian 노트 \"%s\"을(를) 만들까요?",
		.Obs_Overwrite   = "Obsidian 노트 \"%s\"을(를) 덮어쓸까요?",
		.Obs_Append      = "Obsidian 노트 \"%s\"에 추가할까요?",
		.Obs_Patch       = "Obsidian 노트 \"%s\"을(를) 수정할까요?",
		.Obs_Delete      = "Obsidian 노트 \"%s\"을(를) 휴지통으로 옮길까요?",
		.Obs_Delete_Perm = "Obsidian 노트 \"%s\"을(를) 영구 삭제할까요?",
		.Runs            = "이 컴퓨터에서 다음 명령을 실행합니다:",
		.From            = "\"%s\"에서 요청함",
		.From_Agent      = "에이전트가 요청함",
		.Allow           = "허용",
		.Deny            = "거부",
		.Send            = "보내기",
		.Write           = "쓰기",
		.Delete          = "삭제",
		.Cancel          = "취소",
	},
}

mcpx_ask_title :: proc(loc: Locale, a: ^Mcpx_Ask_Item) -> string {
	t := &MCPX_ASK_STRINGS[loc]
	switch a.kind {
	case "add":      return fmt.tprintf(t[.Add], a.name)
	case "remove":   return fmt.tprintf(t[.Remove], a.name)
	case "rename":   return fmt.tprintf(t[.Rename], a.name, a.to)
	case "turn_on":  return fmt.tprintf(t[.Turn_On], a.name)
	case "turn_off": return fmt.tprintf(t[.Turn_Off], a.name)
	case "whatsapp_send":
		switch a.to {
		case "file":     return fmt.tprintf(t[.Wa_File], a.name)
		case "reaction": return fmt.tprintf(t[.Wa_React], a.name)
		}
		return fmt.tprintf(t[.Wa_Msg], a.name)
	case "imessage_send":
		if a.to == "file" do return fmt.tprintf(t[.Im_File], a.name)
		return fmt.tprintf(t[.Im_Msg], a.name)
	case "telegram_send":
		switch a.to {
		case "file":     return fmt.tprintf(t[.Tg_File], a.name)
		case "reaction": return fmt.tprintf(t[.Tg_React], a.name)
		}
		return fmt.tprintf(t[.Tg_Msg], a.name)
	case "obsidian_write":
		switch a.to {
		case "overwrite":        return fmt.tprintf(t[.Obs_Overwrite], a.name)
		case "append":           return fmt.tprintf(t[.Obs_Append], a.name)
		case "patch":            return fmt.tprintf(t[.Obs_Patch], a.name)
		case "delete":           return fmt.tprintf(t[.Obs_Delete], a.name)
		case "delete_permanent": return fmt.tprintf(t[.Obs_Delete_Perm], a.name)
		}
		return fmt.tprintf(t[.Obs_Create], a.name)
	}
	return a.name
}

@(private = "file")
answer :: proc(app: ^App_State, allow: bool) {
	a := first()
	if a == nil do return
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"op":"mcpx_answer","id":`)
	json_write_str(&sb, a.id)
	fmt.sbprintf(&sb, `,"allow":%v}`, allow)
	_ = daemon_client_write_line(&app.client, strings.to_string(sb))
	u := &g_mcpx_ask
	copy(u.answered[1:], u.answered[:len(u.answered) - 1])
	id_set(&u.answered[0], a.id)
}

@(private = "file")
Geom :: struct {
	dlg:                   Rect,
	title_lines, cmd_lines: int,
}

@(private = "file")
LINE_T :: f32(21)
@(private = "file")
LINE_C :: f32(18)

@(private = "file")
geom :: proc(app: ^App_State, a: ^Mcpx_Ask_Item, width, height: f32) -> Geom {
	w := min(width - 48, 440)
	tw := w - 40
	g: Geom
	g.title_lines, _ = measure_text_wrapped(mcpx_ask_title(app.locale, a), tw, 15, LINE_T, .Medium)
	g.cmd_lines, _ = measure_text_wrapped(a.target, tw - 20, 13, LINE_C, .Regular)
	h: f32 = 18 + f32(max(1, g.title_lines)) * LINE_T + 10
	if a.local && a.kind == "add" do h += 20 // "Runs this command…": only adding starts it
	if len(a.target) > 0 do h += f32(max(1, g.cmd_lines)) * LINE_C + 16 + 10
	h += 20 + 18 + 30 + 18
	g.dlg = Rect{(width - w) * 0.5, (height - h) * 0.42, w, h}
	return g
}

mcpx_ask_draw :: proc(dl: ^Draw_List, app: ^App_State, th: ^Theme, width, height, mx, my: f32) -> bool {
	a := current()
	u := &g_mcpx_ask
	if a == nil do return false
	t := &MCPX_ASK_STRINGS[app.locale]
	g := geom(app, a, width, height)
	r := g.dlg
	draw_rect(dl, Rect{0, 0, width, height}, th.backdrop)
	th := skin_draw_alert(dl, r, th, opaque = true) // a question about running code: nothing from behind shows through it
	old := clip_push(dl, r)
	defer dl.clip = old
	x, tw := r.x + 20, r.w - 40
	y := r.y + 18
	y += draw_text_wrapped(dl, mcpx_ask_title(app.locale, a), x, y, tw, 15, LINE_T, skin_task_title_color(th), .Medium) + 10
	if a.local && a.kind == "add" {
		skin_draw_alert_line(dl, t[.Runs], Rect{x, y, tw, 18}, 13.0, th.text_secondary, .Regular, th)
		y += 20
	}
	if len(a.target) > 0 {
		box := Rect{x, y, tw, f32(max(1, g.cmd_lines)) * LINE_C + 16}
		draw_rect(dl, box, th.hover_fill, 8)
		_ = draw_text_wrapped(dl, a.target, x + 10, y + 8, tw - 20, 13, LINE_C, th.text, .Regular)
		y += box.h + 10
	}
	from := len(a.from) > 0 ? fmt.tprintf(t[.From], a.from) : t[.From_Agent]
	skin_draw_alert_line(dl, from, Rect{x, y, tw, 18}, 12.5, th.text_muted, .Regular, th)

	is_send := a.kind == "whatsapp_send" || a.kind == "imessage_send" || a.kind == "telegram_send"
	ok_lbl := t[.Allow]
	no_lbl := t[.Deny]
	if is_send {
		ok_lbl = t[.Send]
		no_lbl = t[.Cancel]
	} else if a.kind == "obsidian_write" {
		ok_lbl = (a.to == "delete" || a.to == "delete_permanent") ? t[.Delete] : t[.Write]
		no_lbl = t[.Cancel]
	}
	u.deny_r, u.allow_r = skin_alert_buttons(r, no_lbl, ok_lbl, th)
	skin_draw_dialog_footer(dl, r, u.allow_r.y - 11, th)
	draw_ff_button(dl, u.deny_r, no_lbl, .Outline, th, .Compact, rect_contains(u.deny_r, mx, my), false, false)
	draw_ff_button(dl, u.allow_r, ok_lbl, .Primary, th, .Compact, rect_contains(u.allow_r, mx, my), false, false)
	return false
}

// ── When Diri is behind other windows ───────────────────────────────────────
// A question nobody sees waits five minutes and then refuses. So when one comes up while Diri
// isn't the frontmost app, or its window is hidden or minimised, a system notification names the
// change (through alerts.odin's bridge) and the Dock icon bounces once. Clicking it brings Diri
// forward with the question on screen, on the asking session. The notification goes as soon as
// the question is answered, times out, or its agent gives up.

Mcpx_Ask_Notify :: struct {
	seen:   Ask_Id, // the question the last decision was made for
	posted: Ask_Id, // the question whose notification is up
}

Mcpx_Ask_Notify_Step :: struct {
	post:   bool,   // notify about the question on screen and bounce the Dock icon
	remove: Ask_Id, // take this question's notification down
}

// Once per frame with the question on screen ("" for none). Decides once per question, when it
// first shows: one that came up while the person was looking at Diri never notifies later.
mcpx_ask_notify_step :: proc(n: ^Mcpx_Ask_Notify, shown: string, frontmost: bool) -> (st: Mcpx_Ask_Notify_Step) {
	if n.posted.n > 0 && !id_is(&n.posted, shown) {
		st.remove = n.posted
		n.posted.n = 0
	}
	if len(shown) == 0 {
		n.seen.n = 0
		return
	}
	if id_is(&n.seen, shown) do return
	id_set(&n.seen, shown)
	if frontmost do return
	st.post = true
	id_set(&n.posted, shown)
	return
}

mcpx_ask_notify_ident :: proc(ask_id: string) -> string {
	return strings.concatenate({"diri-mcp-ask-", ask_id}, context.temp_allocator)
}

Mcpx_Notify_Str :: enum {
	Add, Remove, Rename, Turn_On, Turn_Off, Wa_Send, Im_Send, Tg_Send, Obs_Write, Obs_Delete, Rename_Body, Someone,
}

MCPX_NOTIFY_STRINGS := [Locale][Mcpx_Notify_Str]string{
	.EN = {
		.Add         = "%s wants to add an MCP server",
		.Remove      = "%s wants to remove an MCP server",
		.Rename      = "%s wants to rename an MCP server",
		.Turn_On     = "%s wants to turn on an MCP server",
		.Turn_Off    = "%s wants to turn off an MCP server",
		.Wa_Send     = "%s wants to send on WhatsApp",
		.Im_Send     = "%s wants to send an iMessage",
		.Tg_Send     = "%s wants to send on Telegram",
		.Obs_Write   = "%s wants to edit an Obsidian note",
		.Obs_Delete  = "%s wants to delete an Obsidian note",
		.Rename_Body = "\"%s\" to \"%s\"",
		.Someone     = "An agent",
	},
	.ES = {
		.Add         = "%s quiere añadir un servidor MCP",
		.Remove      = "%s quiere quitar un servidor MCP",
		.Rename      = "%s quiere renombrar un servidor MCP",
		.Turn_On     = "%s quiere activar un servidor MCP",
		.Turn_Off    = "%s quiere desactivar un servidor MCP",
		.Wa_Send     = "%s quiere enviar por WhatsApp",
		.Im_Send     = "%s quiere enviar un iMessage",
		.Tg_Send     = "%s quiere enviar por Telegram",
		.Obs_Write   = "%s quiere editar una nota de Obsidian",
		.Obs_Delete  = "%s quiere eliminar una nota de Obsidian",
		.Rename_Body = "\"%s\" a \"%s\"",
		.Someone     = "Un agente",
	},
	.ZH = {
		.Add         = "%s 想添加一个 MCP 服务器",
		.Remove      = "%s 想移除一个 MCP 服务器",
		.Rename      = "%s 想重命名一个 MCP 服务器",
		.Turn_On     = "%s 想开启一个 MCP 服务器",
		.Turn_Off    = "%s 想关闭一个 MCP 服务器",
		.Wa_Send     = "%s 想发送 WhatsApp 消息",
		.Im_Send     = "%s 想发送 iMessage",
		.Tg_Send     = "%s 想发送 Telegram 消息",
		.Obs_Write   = "%s 想编辑 Obsidian 笔记",
		.Obs_Delete  = "%s 想删除 Obsidian 笔记",
		.Rename_Body = "“%s”改为“%s”",
		.Someone     = "一个智能体",
	},
	.JA = {
		.Add         = "%s が MCP サーバーを追加しようとしています",
		.Remove      = "%s が MCP サーバーを削除しようとしています",
		.Rename      = "%s が MCP サーバーの名前を変更しようとしています",
		.Turn_On     = "%s が MCP サーバーをオンにしようとしています",
		.Turn_Off    = "%s が MCP サーバーをオフにしようとしています",
		.Wa_Send     = "%s が WhatsApp で送信しようとしています",
		.Im_Send     = "%s が iMessage を送信しようとしています",
		.Tg_Send     = "%s が Telegram で送信しようとしています",
		.Obs_Write   = "%s が Obsidian ノートを編集しようとしています",
		.Obs_Delete  = "%s が Obsidian ノートを削除しようとしています",
		.Rename_Body = "「%s」から「%s」へ",
		.Someone     = "エージェント",
	},
	.KO = {
		.Add         = "%s에서 MCP 서버를 추가하려고 합니다",
		.Remove      = "%s에서 MCP 서버를 제거하려고 합니다",
		.Rename      = "%s에서 MCP 서버 이름을 변경하려고 합니다",
		.Turn_On     = "%s에서 MCP 서버를 켜려고 합니다",
		.Turn_Off    = "%s에서 MCP 서버를 끄려고 합니다",
		.Wa_Send     = "%s에서 WhatsApp으로 전송하려고 합니다",
		.Im_Send     = "%s에서 iMessage를 보내려고 합니다",
		.Tg_Send     = "%s에서 Telegram으로 전송하려고 합니다",
		.Obs_Write   = "%s에서 Obsidian 노트를 편집하려고 합니다",
		.Obs_Delete  = "%s에서 Obsidian 노트를 삭제하려고 합니다",
		.Rename_Body = "\"%s\" → \"%s\"",
		.Someone     = "에이전트",
	},
}

// "Claude wants to add an MCP server" / "Slack — Team B". `agent` "" reads as "An agent".
mcpx_ask_notify_text :: proc(loc: Locale, agent: string, a: ^Mcpx_Ask_Item) -> (title, body: string) {
	t := &MCPX_NOTIFY_STRINGS[loc]
	who := len(agent) > 0 ? agent : t[.Someone]
	k := Mcpx_Notify_Str.Add
	switch a.kind {
	case "remove":         k = .Remove
	case "rename":         k = .Rename
	case "turn_on":        k = .Turn_On
	case "turn_off":       k = .Turn_Off
	case "whatsapp_send":  k = .Wa_Send
	case "imessage_send":  k = .Im_Send
	case "telegram_send":  k = .Tg_Send
	case "obsidian_write": k = (a.to == "delete" || a.to == "delete_permanent") ? .Obs_Delete : .Obs_Write
	}
	title = fmt.tprintf(t[k], who)
	body = a.kind == "rename" ? fmt.tprintf(t[.Rename_Body], a.name, a.to) : a.name
	return
}

// The asking session's agent as the sidebar knows it: "Claude", "Codex", "Claude Code", ….
mcpx_ask_agent_name :: proc(app: ^App_State, session: string) -> string {
	if len(session) == 0 do return ""
	for i in 0 ..< app.agent_count {
		a := &app.agents[i]
		if agent_id(a) != session do continue
		if row_kind(a) == .Terminal && row_term_agent(a) != .Shell do return tui_agent_display_name(row_term_agent(a))
		if row_kind(a) == .Chat {
			if th := app_store_thread_for_agent(app, i); th != nil && len(th.model_id) > 0 {
				if p := model_spec_by_id(th.model_id).provider; p != .Acp do return mention_provider_display(p)
			}
		}
		return ""
	}
	return ""
}

// From alerts_tick, once per frame. Free while no question is up.
mcpx_ask_notify_tick :: proc(app: ^App_State, br: ^Notify_Bridge) {
	u := &g_mcpx_ask
	a := current()
	if a == nil && u.notify.posted.n == 0 && u.notify.seen.n == 0 do return
	mcpx_ask_notify_run(app, br, &u.notify, a)
}

// `a` is the question on screen, or nil.
mcpx_ask_notify_run :: proc(app: ^App_State, br: ^Notify_Bridge, n: ^Mcpx_Ask_Notify, a: ^Mcpx_Ask_Item) {
	shown := a != nil ? a.id : ""
	front := a != nil && br.app_active() && br.window_shown()
	st := mcpx_ask_notify_step(n, shown, front)
	if st.remove.n > 0 do br.remove(mcpx_ask_notify_ident(string(st.remove.b[:st.remove.n])))
	if !st.post || notify_quiet_now(app.notify.quiet) do return
	br.attention()
	if !app.alerts_on do return // Settings › Notifications is off: the bounce alone
	title, body := mcpx_ask_notify_text(app.locale, mcpx_ask_agent_name(app, a.session), a)
	// The session id routes a click to that session (alerts_open_thread); the window comes forward either way.
	br.post(mcpx_ask_notify_ident(a.id), len(a.session) > 0 ? a.session : "diri-mcp-ask", title, body)
}

// While a question is up it takes every input. Esc denies; Return does nothing, so typing that
// was under way can't approve a change by accident; clicks right after it appears are ignored.
mcpx_ask_event :: proc(app: ^App_State, ev: Event) -> bool {
	if current() == nil do return false
	u := &g_mcpx_ask
	#partial switch ev.kind {
	case .Key_Down:
		if ev.key == .Escape do answer(app, false)
		return true
	case .Text, .IME_Marked:
		return true
	case .Mouse_Down:
		if time.duration_milliseconds(time.tick_since(u.shown_at)) < MCPX_ASK_ARM_MS do return true
		if rect_contains(u.allow_r, ev.x, ev.y) {
			answer(app, true)
		} else if rect_contains(u.deny_r, ev.x, ev.y) {
			answer(app, false)
		}
		return true
	case .Mouse_Up, .Scroll:
		return true
	}
	return false
}
