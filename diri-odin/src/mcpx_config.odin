package diri

// The MCP servers Diri shares with every agent it starts (docs/mcp-proxy.md).
//
//   ~/.diri-odin/mcp-servers.json   the list: names, URLs or commands, on/off. No secrets.
//   ~/.diri-odin/mcp-secrets.json   header and environment values, OAuth tokens and clients.
//
// Both are owner-only (0600) and written only by the daemon. Agents never read either: they get a
// URL on Diri's own endpoint and a token that names their session (mcpx_inject.odin). The list
// is also read, never written, by whoever starts an agent (the app, the terminal service).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

MCPX_SERVERS_MAX :: 32
MCPX_SLUG_MAX    :: 40

Mcpx_Auth :: enum u8 {
	None,
	OAuth,   // sign in in the browser; Diri keeps and refreshes the token
	Headers, // fixed headers (an API key), kept with the secrets
	Qr,      // local companion device paired via QR code (WhatsApp)
}

Mcpx_Server :: struct {
	id:            string, // stable, never shown
	name:          string, // what people read: "Slack — Team A"
	slug:          string, // what agents read: the server name in tool names ("slack-team-a")
	preset:        string, // "slack", … or "" for a custom one
	url:           string, // remote servers
	command:       string, // local servers
	args:          [dynamic]string,
	enabled:       bool,
	auth:          Mcpx_Auth,
	client_id:     string, // a client registered ahead with the provider; "" = register on sign-in
	callback_port: int,    // fixed loopback port for pre-registered clients (0 = gateway port)
	scopes:        string,
	secret_keys:   [dynamic]string, // names of the headers / environment values it has (not the values)
	plugin:        string, // "acme-review/linear": the plugin that brought it, and its name for it
	plugin_off:    bool,   // that plugin is off, so this is too, and isn't shown
	plugin_was_on: bool,   // turn it on again with the plugin
	cached_tools:  int,    // last discovered tool count (additive, used for >24 auto-compact gating)
}

Mcpx_Config :: struct {
	servers:        [dynamic]Mcpx_Server,
	only_diri:      bool, // agents see only these servers, not the ones in their own settings
	compact:        bool, // agents see compact search/call tools instead of every server's list
	compact_manual: bool, // user explicitly set `compact` (overrides automatic >24 tool gating)
}

Mcpx_Preset :: struct {
	key:           string,
	name:          string,
	url:           string,
	auth:          Mcpx_Auth,
	header:        string, // Headers: the one to ask for
	client_id:     string, // pre-registered public OAuth client (when the server has no DCR)
	callback_port: int,    // fixed loopback callback port for that client (0 = gateway port)
	agent_note:    string, // told to agents with the server's name: what to do with its answers in Diri
}

// Peach runs iPhone and Android simulators. Its paneUrl is the live phone: it works once, within five
// minutes, and needs no sign-in, so the agent has to open it, and has to do it now. Diri has a browser
// pane on the Mac only; elsewhere Peach's own answer has the agent give the link to the person.
PEACH_AGENT_NOTE :: "" when !HAS_BROWSER else "When a Peach tool returns paneUrl, open it right away with diri_open_browser (tab: simulator), so the live simulator runs beside the chat. It works once: for another, call resume_simulator."

// Remote servers their makers run. OAuth ones register Diri on first sign-in unless they require a
// pre-registered client (Slack does not expose RFC 7591 dynamic registration).
// WhatsApp and Telegram QR pairing rely on `diri_os_qr_modules` (macOS only), and iMessage reads
// macOS Messages (`~/Library/Messages/chat.db`) and sends via Messages.app.
when ODIN_OS == .Darwin {
	MCPX_PRESETS := [?]Mcpx_Preset{
		{key = "slack",    name = "Slack",    url = "https://mcp.slack.com/mcp",         auth = .OAuth, client_id = "1601185624273.8899143856786", callback_port = 3118},
		{key = "whatsapp", name = "WhatsApp", auth = .Qr},
		{key = "imessage", name = "iMessage", auth = .None},
		{key = "telegram", name = "Telegram", auth = .Qr},
		{key = "obsidian", name = "Obsidian", auth = .None},
		{key = "linear",   name = "Linear",   url = "https://mcp.linear.app/mcp",        auth = .OAuth},
		{key = "notion",   name = "Notion",   url = "https://mcp.notion.com/mcp",        auth = .OAuth},
		{key = "github",   name = "GitHub",   url = "https://api.githubcopilot.com/mcp/", auth = .Headers, header = "Authorization"},
		{key = "sentry",   name = "Sentry",   url = "https://mcp.sentry.dev/mcp",        auth = .OAuth},
		{key = "vercel",   name = "Vercel",   url = "https://mcp.vercel.com",            auth = .OAuth},
		{key = "posthog",  name = "PostHog",  url = "https://mcp.posthog.com/mcp",       auth = .OAuth},
		{key = "peach",    name = "Peach",    url = "https://peachsim.com/connect",      auth = .OAuth, agent_note = PEACH_AGENT_NOTE},
	}
} else {
	MCPX_PRESETS := [?]Mcpx_Preset{
		{key = "slack",    name = "Slack",    url = "https://mcp.slack.com/mcp",         auth = .OAuth, client_id = "1601185624273.8899143856786", callback_port = 3118},
		{key = "obsidian", name = "Obsidian", auth = .None},
		{key = "linear",   name = "Linear",   url = "https://mcp.linear.app/mcp",        auth = .OAuth},
		{key = "notion",   name = "Notion",   url = "https://mcp.notion.com/mcp",        auth = .OAuth},
		{key = "github",   name = "GitHub",   url = "https://api.githubcopilot.com/mcp/", auth = .Headers, header = "Authorization"},
		{key = "sentry",   name = "Sentry",   url = "https://mcp.sentry.dev/mcp",        auth = .OAuth},
		{key = "vercel",   name = "Vercel",   url = "https://mcp.vercel.com",            auth = .OAuth},
		{key = "posthog",  name = "PostHog",  url = "https://mcp.posthog.com/mcp",       auth = .OAuth},
		{key = "peach",    name = "Peach",    url = "https://peachsim.com/connect",      auth = .OAuth, agent_note = PEACH_AGENT_NOTE},
	}
}

mcpx_preset :: proc(key: string) -> (Mcpx_Preset, bool) {
	for p in MCPX_PRESETS do if p.key == key do return p, true
	return {}, false
}

mcpx_preset_by_url :: proc(url: string) -> (Mcpx_Preset, bool) {
	want := strings.trim_right(strings.trim_space(url), "/")
	if len(want) == 0 do return {}, false
	for p in MCPX_PRESETS {
		if strings.trim_right(p.url, "/") == want do return p, true
	}
	return {}, false
}

mcpx_server_destroy :: proc(s: ^Mcpx_Server) {
	delete(s.id)
	delete(s.name)
	delete(s.slug)
	delete(s.preset)
	delete(s.url)
	delete(s.command)
	for a in s.args do delete(a)
	delete(s.args)
	delete(s.client_id)
	delete(s.scopes)
	for k in s.secret_keys do delete(k)
	delete(s.secret_keys)
	delete(s.plugin)
	s^ = {}
}

mcpx_server_clone :: proc(s: Mcpx_Server, allocator := context.allocator) -> Mcpx_Server {
	c := Mcpx_Server{
		id            = strings.clone(s.id, allocator),
		name          = strings.clone(s.name, allocator),
		slug          = strings.clone(s.slug, allocator),
		preset        = strings.clone(s.preset, allocator),
		url           = strings.clone(s.url, allocator),
		command       = strings.clone(s.command, allocator),
		enabled       = s.enabled,
		auth          = s.auth,
		client_id     = strings.clone(s.client_id, allocator),
		callback_port = s.callback_port,
		scopes        = strings.clone(s.scopes, allocator),
		plugin        = strings.clone(s.plugin, allocator),
		plugin_off    = s.plugin_off,
		plugin_was_on = s.plugin_was_on,
		cached_tools  = s.cached_tools,
	}
	c.args = make([dynamic]string, 0, len(s.args), allocator)
	for a in s.args do append(&c.args, strings.clone(a, allocator))
	c.secret_keys = make([dynamic]string, 0, len(s.secret_keys), allocator)
	for k in s.secret_keys do append(&c.secret_keys, strings.clone(k, allocator))
	return c
}

mcpx_config_destroy :: proc(c: ^Mcpx_Config) {
	for &s in c.servers do mcpx_server_destroy(&s)
	delete(c.servers)
	c^ = {}
}

mcpx_is_local :: proc(s: ^Mcpx_Server) -> bool {return len(s.command) > 0 || s.preset == WHATSAPP_PRESET_KEY || s.preset == IMESSAGE_PRESET_KEY || s.preset == TELEGRAM_PRESET_KEY || s.preset == OBSIDIAN_PRESET_KEY}

mcpx_find :: proc(c: ^Mcpx_Config, id: string) -> ^Mcpx_Server {
	for &s in c.servers do if s.id == id do return &s
	return nil
}

mcpx_find_slug :: proc(c: ^Mcpx_Config, slug: string) -> ^Mcpx_Server {
	for &s in c.servers do if s.slug == slug do return &s
	return nil
}

// ── Names agents see ─────────────────────────────────────────────────────────

// Names Diri already gives its own servers, and the compact pair's.
@(private = "file")
MCPX_RESERVED := [?]string{"diri", "diri-tools", "computer-use", "cua"}

// "Slack — Team A" → "slack-team-a": letters, digits and dashes, so every agent accepts it as a
// server name and the model reads it in each tool name. Unique among `c`'s other servers.
mcpx_make_slug :: proc(c: ^Mcpx_Config, name, self_id: string, allocator := context.allocator) -> string {
	sb := strings.builder_make(context.temp_allocator)
	dash := false
	for r in name {
		ok := (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9')
		ch := r
		if r >= 'A' && r <= 'Z' {
			ch = r + 32
			ok = true
		}
		if ok {
			if dash && strings.builder_len(sb) > 0 do strings.write_byte(&sb, '-')
			dash = false
			strings.write_rune(&sb, ch)
		} else {
			dash = true
		}
		if strings.builder_len(sb) >= MCPX_SLUG_MAX - 4 do break
	}
	base := strings.to_string(sb)
	if len(base) == 0 do base = "server"
	for r in MCPX_RESERVED do if base == r do base = fmt.tprintf("%s-mcp", base)
	slug := base
	for n := 2; ; n += 1 {
		taken := false
		for &s in c.servers do if s.id != self_id && s.slug == slug do taken = true
		if !taken do break
		slug = fmt.tprintf("%s-%d", base, n)
	}
	return strings.clone(slug, allocator)
}

mcpx_valid_slug :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MCPX_SLUG_MAX do return false
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case:
			return false
		}
	}
	return true
}

// ── Files ────────────────────────────────────────────────────────────────────

mcpx_config_path :: proc(dir: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/mcp-servers.json", dir, allocator = allocator)
}

mcpx_secrets_path :: proc(dir: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/mcp-secrets.json", dir, allocator = allocator)
}

mcpx_auth_name :: proc(a: Mcpx_Auth) -> string {
	switch a {
	case .None:    return "none"
	case .OAuth:   return "oauth"
	case .Headers: return "headers"
	case .Qr:      return "qr"
	}
	return "none"
}

mcpx_auth_from :: proc(s: string) -> Mcpx_Auth {
	switch s {
	case "oauth":   return .OAuth
	case "headers": return .Headers
	case "qr":      return .Qr
	}
	return .None
}

mcpx_write_server_json :: proc(sb: ^strings.Builder, s: ^Mcpx_Server) {
	strings.write_string(sb, `{"id":`)
	json_write_str(sb, s.id)
	strings.write_string(sb, `,"name":`)
	json_write_str(sb, s.name)
	strings.write_string(sb, `,"slug":`)
	json_write_str(sb, s.slug)
	if len(s.preset) > 0 {
		strings.write_string(sb, `,"preset":`)
		json_write_str(sb, s.preset)
	}
	if len(s.url) > 0 {
		strings.write_string(sb, `,"url":`)
		json_write_str(sb, s.url)
	}
	if len(s.command) > 0 {
		strings.write_string(sb, `,"command":`)
		json_write_str(sb, s.command)
	}
	if len(s.command) > 0 || len(s.args) > 0 {
		strings.write_string(sb, `,"args":[`)
		for a, i in s.args {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, a)
		}
		strings.write_byte(sb, ']')
	}
	fmt.sbprintf(sb, `,"enabled":%v,"auth":"%s"`, s.enabled, mcpx_auth_name(s.auth))
	if len(s.client_id) > 0 {
		strings.write_string(sb, `,"client_id":`)
		json_write_str(sb, s.client_id)
	}
	if s.callback_port > 0 {
		fmt.sbprintf(sb, `,"callback_port":%d`, s.callback_port)
	}
	if len(s.scopes) > 0 {
		strings.write_string(sb, `,"scopes":`)
		json_write_str(sb, s.scopes)
	}
	if len(s.secret_keys) > 0 {
		strings.write_string(sb, `,"secret_keys":[`)
		for k, i in s.secret_keys {
			if i > 0 do strings.write_byte(sb, ',')
			json_write_str(sb, k)
		}
		strings.write_byte(sb, ']')
	}
	if len(s.plugin) > 0 {
		strings.write_string(sb, `,"plugin":`)
		json_write_str(sb, s.plugin)
		if s.plugin_off do fmt.sbprintf(sb, `,"plugin_off":true,"plugin_was_on":%v`, s.plugin_was_on)
	}
	if s.cached_tools > 0 do fmt.sbprintf(sb, `,"cached_tools":%d`, s.cached_tools)
	strings.write_byte(sb, '}')
}

mcpx_config_enabled_tools :: proc(c: ^Mcpx_Config) -> int {
	if c == nil do return 0
	total := 0
	for &s in c.servers {
		if s.enabled && !s.plugin_off && s.cached_tools > 0 do total += s.cached_tools
	}
	return total
}

mcpx_config_json :: proc(c: ^Mcpx_Config, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"only_diri":%v,"compact":%v`, STORE_VERSION[.Mcp_Servers], c.only_diri, c.compact)
	if c.compact_manual do strings.write_string(&sb, `,"compact_manual":true`)
	strings.write_string(&sb, `,"servers":[`)
	for &s, i in c.servers {
		if i > 0 do strings.write_byte(&sb, ',')
		mcpx_write_server_json(&sb, &s)
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

mcpx_parse_server :: proc(o: json.Object, allocator := context.allocator) -> Mcpx_Server {
	s := Mcpx_Server{
		id            = strings.clone(json_obj_str(o, "id"), allocator),
		name          = strings.clone(json_obj_str(o, "name"), allocator),
		slug          = strings.clone(json_obj_str(o, "slug"), allocator),
		preset        = strings.clone(json_obj_str(o, "preset"), allocator),
		url           = strings.clone(json_obj_str(o, "url"), allocator),
		command       = strings.clone(json_obj_str(o, "command"), allocator),
		enabled       = json_obj_bool(o, "enabled", true),
		auth          = mcpx_auth_from(json_obj_str(o, "auth")),
		client_id     = strings.clone(json_obj_str(o, "client_id"), allocator),
		callback_port = json_obj_int(o, "callback_port"),
		scopes        = strings.clone(json_obj_str(o, "scopes"), allocator),
		plugin        = strings.clone(json_obj_str(o, "plugin"), allocator),
		plugin_off    = json_obj_bool(o, "plugin_off"),
		plugin_was_on = json_obj_bool(o, "plugin_was_on"),
		cached_tools  = max(0, json_obj_int(o, "cached_tools", 0)),
	}
	if len(s.plugin) == 0 {
		s.plugin_off = false
		s.plugin_was_on = false
	} else if s.plugin_off {
		s.enabled = false
	}
	s.args = make([dynamic]string, allocator)
	s.secret_keys = make([dynamic]string, allocator)
	if av, ok := o["args"].(json.Array); ok do for a in av do if as, is_s := a.(json.String); is_s do append(&s.args, strings.clone(as, allocator))
	if kv, ok := o["secret_keys"].(json.Array); ok do for k in kv do if ks, is_s := k.(json.String); is_s do append(&s.secret_keys, strings.clone(ks, allocator))
	return s
}

// Reads the list. A missing or unreadable file is an empty list. `read`: store_open for the daemon,
// which keeps the file; everyone else only looks (store_file.odin).
mcpx_config_load :: proc(dir: string, out: ^Mcpx_Config, allocator := context.allocator, read := store_read) -> bool {
	out^ = {}
	out.servers = make([dynamic]Mcpx_Server, allocator)
	root, _ := read(.Mcp_Servers, mcpx_config_path(dir), context.temp_allocator)
	if root == nil do return false
	out.only_diri = json_obj_bool(root, "only_diri")
	out.compact = json_obj_bool(root, "compact")
	out.compact_manual = json_obj_bool(root, "compact_manual")
	if arr, is_a := root["servers"].(json.Array); is_a {
		for e in arr {
			o, is_o := e.(json.Object)
			if !is_o || len(out.servers) >= MCPX_SERVERS_MAX do continue
			s := mcpx_parse_server(o, allocator)
			if len(s.id) == 0 || !mcpx_valid_slug(s.slug) || (len(s.url) == 0 && len(s.command) == 0 && s.preset != WHATSAPP_PRESET_KEY && s.preset != IMESSAGE_PRESET_KEY && s.preset != TELEGRAM_PRESET_KEY && s.preset != OBSIDIAN_PRESET_KEY) {
				mcpx_server_destroy(&s)
				continue
			}
			append(&out.servers, s)
		}
	}
	return true
}

mcpx_write_private :: proc(path, contents: string) -> bool {
	return store_save(path, contents)
}

mcpx_config_save :: proc(dir: string, c: ^Mcpx_Config) -> bool {
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	return mcpx_write_private(mcpx_config_path(dir), mcpx_config_json(c))
}

// ── Servers that plugins bring (plugin_agents.odin) ──────────────────────────

Mcpx_Plugin_Server :: struct {
	key:     string, // Mcpx_Server.plugin
	name:    string,
	url:     string,
	command: string,
	args:    []string,
}

// Ids (temp).
Mcpx_Plugin_Changes :: struct {
	any:     bool,
	added:   [dynamic]string,
	gone:    [dynamic]string, // their sign-ins and keys go too
	stopped: [dynamic]string,
}

// Makes the list hold `want`, what the plugins that are on bring. `off`: the plugins that are only
// turned off, whose servers wait with their sign-ins. What a person turned off themselves stays off.
mcpx_plugin_servers_apply :: proc(c: ^Mcpx_Config, want: []Mcpx_Plugin_Server, off: []string) -> (ch: Mcpx_Plugin_Changes) {
	ch.added, ch.gone, ch.stopped = make([dynamic]string, context.temp_allocator), make([dynamic]string, context.temp_allocator), make([dynamic]string, context.temp_allocator)
	same :: proc(s: ^Mcpx_Server, w: Mcpx_Plugin_Server) -> bool {
		if strings.trim_right(s.url, "/") != strings.trim_right(w.url, "/") || s.command != w.command || len(s.args) != len(w.args) do return false
		for a, i in s.args do if a != w.args[i] do return false
		return true
	}
	for i := len(c.servers) - 1; i >= 0; i -= 1 {
		s := &c.servers[i]
		if len(s.plugin) == 0 do continue
		wanted := false
		for w in want do if w.key == s.plugin do wanted = same(s, w) // it runs something else now: a new one, without this one's keys
		id, _, _ := strings.partition(s.plugin, "/")
		switch {
		case wanted:
			if !s.plugin_off do continue
			s.plugin_off, s.enabled, s.plugin_was_on = false, s.plugin_was_on, false
		case slice.contains(off, id):
			if s.plugin_off && !s.enabled do continue
			s.plugin_was_on = s.enabled || (s.plugin_off && s.plugin_was_on)
			s.plugin_off, s.enabled = true, false
			append(&ch.stopped, strings.clone(s.id, context.temp_allocator))
		case:
			append(&ch.gone, strings.clone(s.id, context.temp_allocator))
			mcpx_server_destroy(s)
			ordered_remove(&c.servers, i)
		}
		ch.any = true
	}
	next: for w in want {
		// One the person already has does the same job: twice would only cost every agent the room.
		for &s in c.servers do if s.plugin == w.key || (s.enabled && same(&s, w)) do continue next
		if len(c.servers) >= MCPX_SERVERS_MAX do break
		n := Mcpx_Server{id = mcpx_new_id(), url = strings.clone(w.url), command = strings.clone(w.command), plugin = strings.clone(w.key), enabled = true}
		n.auth = len(w.url) > 0 ? .OAuth : .None // asks for a sign-in only if the server wants one
		name := w.name
		if p, has := mcpx_preset_by_url(w.url); has {
			name, n.auth, n.callback_port = p.name, p.auth, p.callback_port
			n.preset, n.client_id = strings.clone(p.key), strings.clone(p.client_id)
		}
		n.name = strings.clone(name)
		n.slug = mcpx_make_slug(c, name, n.id)
		for a in w.args do append(&n.args, strings.clone(a))
		append(&c.servers, n)
		append(&ch.added, strings.clone(n.id, context.temp_allocator))
		ch.any = true
	}
	return
}

// ── Secrets ──────────────────────────────────────────────────────────────────

Mcpx_Pair :: struct {
	key:   string,
	value: string,
}

Mcpx_Token :: struct {
	access:         string,
	refresh:        string,
	expires_at:     i64, // unix seconds; 0 = unknown
	refreshed_at:   i64, // unix seconds when token was last obtained/refreshed; 0 = unknown
	token_endpoint: string,
	client_id:      string,
	client_secret:  string,
	scope:          string,
	resource:       string,
}

Mcpx_Secret :: struct {
	id:      string,
	headers: [dynamic]Mcpx_Pair, // remote servers
	env:     [dynamic]Mcpx_Pair, // local servers
	token:   Mcpx_Token,
}

// A client Diri registered with an authorization server, kept so a second sign-in (another Slack
// workspace) reuses it instead of registering again.
Mcpx_Client :: struct {
	key:           string, // issuer + " " + redirect URI
	client_id:     string,
	client_secret: string,
}

Mcpx_Secrets :: struct {
	servers: [dynamic]Mcpx_Secret,
	clients: [dynamic]Mcpx_Client,
}

mcpx_pairs_destroy :: proc(p: ^[dynamic]Mcpx_Pair) {
	for e in p {
		delete(e.key)
		delete(e.value)
	}
	delete(p^)
	p^ = nil
}

mcpx_token_destroy :: proc(t: ^Mcpx_Token) {
	delete(t.access)
	delete(t.refresh)
	delete(t.token_endpoint)
	delete(t.client_id)
	delete(t.client_secret)
	delete(t.scope)
	delete(t.resource)
	t^ = {}
}

mcpx_token_clone :: proc(t: Mcpx_Token, allocator := context.allocator) -> Mcpx_Token {
	return Mcpx_Token{
		access         = strings.clone(t.access, allocator),
		refresh        = strings.clone(t.refresh, allocator),
		expires_at     = t.expires_at,
		refreshed_at   = t.refreshed_at,
		token_endpoint = strings.clone(t.token_endpoint, allocator),
		client_id      = strings.clone(t.client_id, allocator),
		client_secret  = strings.clone(t.client_secret, allocator),
		scope          = strings.clone(t.scope, allocator),
		resource       = strings.clone(t.resource, allocator),
	}
}

mcpx_secret_destroy :: proc(s: ^Mcpx_Secret) {
	delete(s.id)
	mcpx_pairs_destroy(&s.headers)
	mcpx_pairs_destroy(&s.env)
	mcpx_token_destroy(&s.token)
	s^ = {}
}

mcpx_secrets_destroy :: proc(s: ^Mcpx_Secrets) {
	for &e in s.servers do mcpx_secret_destroy(&e)
	delete(s.servers)
	for c in s.clients {
		delete(c.key)
		delete(c.client_id)
		delete(c.client_secret)
	}
	delete(s.clients)
	s^ = {}
}

mcpx_secret_for :: proc(s: ^Mcpx_Secrets, id: string, create := false) -> ^Mcpx_Secret {
	for &e in s.servers do if e.id == id do return &e
	if !create do return nil
	append(&s.servers, Mcpx_Secret{id = strings.clone(id)})
	return &s.servers[len(s.servers) - 1]
}

mcpx_secret_remove :: proc(s: ^Mcpx_Secrets, id: string) {
	for &e, i in s.servers do if e.id == id {
		mcpx_secret_destroy(&e)
		ordered_remove(&s.servers, i)
		return
	}
}

@(private = "file")
write_pairs :: proc(sb: ^strings.Builder, p: []Mcpx_Pair) {
	strings.write_byte(sb, '{')
	for e, i in p {
		if i > 0 do strings.write_byte(sb, ',')
		json_write_str(sb, e.key)
		strings.write_byte(sb, ':')
		json_write_str(sb, e.value)
	}
	strings.write_byte(sb, '}')
}

@(private = "file")
read_pairs :: proc(o: json.Object, key: string) -> [dynamic]Mcpx_Pair {
	out: [dynamic]Mcpx_Pair
	if po, ok := o[key].(json.Object); ok {
		for k, v in po do if vs, is_s := v.(json.String); is_s do append(&out, Mcpx_Pair{strings.clone(k), strings.clone(vs)})
	}
	return out
}

mcpx_secrets_json :: proc(s: ^Mcpx_Secrets, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":%d,"servers":{{`, STORE_VERSION[.Mcp_Secrets])
	for &e, i in s.servers {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, e.id)
		strings.write_string(&sb, `:{"headers":`)
		write_pairs(&sb, e.headers[:])
		strings.write_string(&sb, `,"env":`)
		write_pairs(&sb, e.env[:])
		t := &e.token
		if len(t.access) > 0 || len(t.refresh) > 0 {
			strings.write_string(&sb, `,"oauth":{"access_token":`)
			json_write_str(&sb, t.access)
			strings.write_string(&sb, `,"refresh_token":`)
			json_write_str(&sb, t.refresh)
			fmt.sbprintf(&sb, `,"expires_at":%d`, t.expires_at)
			if t.refreshed_at > 0 do fmt.sbprintf(&sb, `,"refreshed_at":%d`, t.refreshed_at)
			strings.write_string(&sb, `,"token_endpoint":`)
			json_write_str(&sb, t.token_endpoint)
			strings.write_string(&sb, `,"client_id":`)
			json_write_str(&sb, t.client_id)
			strings.write_string(&sb, `,"client_secret":`)
			json_write_str(&sb, t.client_secret)
			strings.write_string(&sb, `,"scope":`)
			json_write_str(&sb, t.scope)
			strings.write_string(&sb, `,"resource":`)
			json_write_str(&sb, t.resource)
			strings.write_byte(&sb, '}')
		}
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, `},"clients":[`)
	for c, i in s.clients {
		if i > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `{"key":`)
		json_write_str(&sb, c.key)
		strings.write_string(&sb, `,"client_id":`)
		json_write_str(&sb, c.client_id)
		strings.write_string(&sb, `,"client_secret":`)
		json_write_str(&sb, c.client_secret)
		strings.write_byte(&sb, '}')
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

mcpx_secrets_load :: proc(dir: string, out: ^Mcpx_Secrets) {
	out^ = {}
	root, _ := store_open(.Mcp_Secrets, mcpx_secrets_path(dir))
	if root == nil do return
	if so, is_o := root["servers"].(json.Object); is_o {
		for id, ev in so {
			eo, is_eo := ev.(json.Object)
			if !is_eo do continue
			e := Mcpx_Secret{id = strings.clone(id), headers = read_pairs(eo, "headers"), env = read_pairs(eo, "env")}
			if to, has := eo["oauth"].(json.Object); has {
				e.token = Mcpx_Token{
					access         = strings.clone(json_obj_str(to, "access_token")),
					refresh        = strings.clone(json_obj_str(to, "refresh_token")),
					expires_at     = json_obj_i64(to, "expires_at"),
					refreshed_at   = json_obj_i64(to, "refreshed_at"),
					token_endpoint = strings.clone(json_obj_str(to, "token_endpoint")),
					client_id      = strings.clone(json_obj_str(to, "client_id")),
					client_secret  = strings.clone(json_obj_str(to, "client_secret")),
					scope          = strings.clone(json_obj_str(to, "scope")),
					resource       = strings.clone(json_obj_str(to, "resource")),
				}
			}
			append(&out.servers, e)
		}
	}
	if ca, is_a := root["clients"].(json.Array); is_a {
		for cv in ca {
			co, is_co := cv.(json.Object)
			if !is_co do continue
			append(&out.clients, Mcpx_Client{
				key           = strings.clone(json_obj_str(co, "key")),
				client_id     = strings.clone(json_obj_str(co, "client_id")),
				client_secret = strings.clone(json_obj_str(co, "client_secret")),
			})
		}
	}
}

mcpx_secrets_save :: proc(dir: string, s: ^Mcpx_Secrets) -> bool {
	_ = diri_posix_mkdir_0700(strings.clone_to_cstring(dir, context.temp_allocator))
	return mcpx_write_private(mcpx_secrets_path(dir), mcpx_secrets_json(s))
}

// ── Importing from the agents' own settings (read only) ──────────────────────

Mcpx_Import :: struct {
	from:          string, // "Claude Code", "Claude plugin", "Codex", "Cursor", "OpenCode", "Gemini", "Claude Desktop", "Project"
	name:          string,
	url:           string,
	command:       string,
	args:          [dynamic]string,
	headers:       [dynamic]Mcpx_Pair,
	env:           [dynamic]Mcpx_Pair,
	client_id:     string,
	callback_port: int,
	disabled:      bool,
}

mcpx_import_destroy :: proc(m: ^Mcpx_Import) {
	delete(m.name)
	delete(m.url)
	delete(m.command)
	delete(m.client_id)
	for a in m.args do delete(a)
	delete(m.args)
	mcpx_pairs_destroy(&m.headers)
	mcpx_pairs_destroy(&m.env)
	m^ = {}
}

mcpx_imports_destroy :: proc(list: ^[dynamic]Mcpx_Import) {
	for &m in list do mcpx_import_destroy(&m)
	delete(list^)
	list^ = nil
}

@(private = "file")
mcpx_norm_url :: proc(u: string) -> string {
	return strings.trim_right(strings.trim_space(u), "/")
}

@(private = "file")
mcpx_same_cmd :: proc(c1: string, a1: []string, c2: string, a2: []string) -> bool {
	if len(c1) == 0 || c1 != c2 || len(a1) != len(a2) do return false
	for x, i in a1 do if x != a2[i] do return false
	return true
}

@(private = "file")
mcpx_import_reserved :: proc(name: string) -> bool {
	low := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	if low == MCP_SERVER_NAME || low == "diri-computer-use" || low == "diri-tools" || low == "cua" do return true
	return false
}

// Skips relative "./…" internal helper binaries (e.g. Codex's "./Codex Computer Use.app/…") that
// cannot be started outside their parent bundle.
@(private = "file")
mcpx_unusable_local :: proc(home, cmd: string) -> bool {
	if !strings.has_prefix(cmd, "./") && !strings.has_prefix(cmd, "../") do return false
	return !os.exists(fmt.tprintf("%s/%s", home, cmd))
}

@(private = "file")
mcpx_import_known :: proc(have: ^Mcpx_Config, out: []Mcpx_Import, url, cmd: string, args: []string) -> bool {
	nu := mcpx_norm_url(url)
	for &s in have.servers {
		if len(nu) > 0 && mcpx_norm_url(s.url) == nu do return true
		if len(cmd) > 0 && mcpx_same_cmd(s.command, s.args[:], cmd, args) do return true
	}
	for &m in out {
		if len(nu) > 0 && mcpx_norm_url(m.url) == nu do return true
		if len(cmd) > 0 && mcpx_same_cmd(m.command, m.args[:], cmd, args) do return true
	}
	return false
}

@(private = "file")
mcpx_scan_mcp_servers_obj :: proc(from, home: string, servers: json.Object, have: ^Mcpx_Config, out: ^[dynamic]Mcpx_Import) {
	for name, sv in servers {
		so, is_o := sv.(json.Object)
		if !is_o || mcpx_import_reserved(name) do continue
		if json_obj_bool(so, "disabled", false) || !json_obj_bool(so, "enabled", true) do continue
		url := strings.trim_space(json_obj_str(so, "url"))
		if len(url) == 0 do url = strings.trim_space(json_obj_str(so, "serverUrl"))
		cmd := strings.trim_space(json_obj_str(so, "command"))
		if len(url) == 0 && (len(cmd) == 0 || mcpx_unusable_local(home, cmd)) do continue
		m := Mcpx_Import{
			from    = from,
			name    = strings.clone(name),
			url     = strings.clone(url),
			command = strings.clone(cmd),
		}
		if av, is_a := so["args"].(json.Array); is_a do for a in av do if as, s_ok := a.(json.String); s_ok do append(&m.args, strings.clone(as))
		m.headers = read_pairs(so, "headers")
		m.env = read_pairs(so, "env")
		if oa, is_oa := so["oauth"].(json.Object); is_oa {
			m.client_id = strings.clone(json_obj_str(oa, "clientId"))
			if len(m.client_id) == 0 do m.client_id = strings.clone(json_obj_str(oa, "client_id"))
			m.callback_port = json_obj_int(oa, "callbackPort")
			if m.callback_port == 0 do m.callback_port = json_obj_int(oa, "callback_port")
		}
		if mcpx_import_known(have, out[:], m.url, m.command, m.args[:]) {
			mcpx_import_destroy(&m)
			continue
		}
		append(out, m)
	}
}

@(private = "file")
mcpx_scan_json_file :: proc(from, home, path, key: string, have: ^Mcpx_Config, out: ^[dynamic]Mcpx_Import) {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	root, ok := v.(json.Object)
	if !ok do return
	if servers, has := root[key].(json.Object); has {
		mcpx_scan_mcp_servers_obj(from, home, servers, have, out)
	}
}

// Enabled Claude Code plugins (~/.claude/settings.json + ~/.claude/plugins/installed_plugins.json)
// whose install folder contains a .mcp.json (e.g. Slack and Figma official plugins).
@(private = "file")
mcpx_scan_claude_plugins :: proc(home: string, have: ^Mcpx_Config, out: ^[dynamic]Mcpx_Import) {
	sdata, serr := os.read_entire_file_from_path(fmt.tprintf("%s/.claude/settings.json", home), context.temp_allocator)
	if serr != nil do return
	sv, sperr := json.parse(sdata, allocator = context.temp_allocator)
	if sperr != .None do return
	sroot, sok := sv.(json.Object)
	if !sok do return
	enabled, eok := sroot["enabledPlugins"].(json.Object)
	if !eok do return

	idata, ierr := os.read_entire_file_from_path(fmt.tprintf("%s/.claude/plugins/installed_plugins.json", home), context.temp_allocator)
	if ierr != nil do return
	iv, iperr := json.parse(idata, allocator = context.temp_allocator)
	if iperr != .None do return
	iroot, iok := iv.(json.Object)
	if !iok do return
	plugins, pok := iroot["plugins"].(json.Object)
	if !pok do return

	for plugin_key, ev in enabled {
		if on, is_b := ev.(json.Boolean); !is_b || !bool(on) do continue
		arr, aok := plugins[plugin_key].(json.Array)
		if !aok || len(arr) == 0 do continue
		entry, eok2 := arr[0].(json.Object)
		if !eok2 do continue
		install_path := json_obj_str(entry, "installPath")
		if len(install_path) == 0 do continue
		mcpx_scan_json_file("Claude plugin", home, fmt.tprintf("%s/.mcp.json", install_path), "mcpServers", have, out)
	}
}

// OpenCode's ~/.config/opencode/opencode.json: `mcp.<name>` with `type:"remote"` (url, headers) or
// `type:"local"` (command: [cmd, args...], environment).
@(private = "file")
mcpx_scan_opencode :: proc(home: string, have: ^Mcpx_Config, out: ^[dynamic]Mcpx_Import) {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/.config/opencode/opencode.json", home), context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return
	root, ok := v.(json.Object)
	if !ok do return
	mcp, mok := root["mcp"].(json.Object)
	if !mok do return
	for name, sv in mcp {
		so, is_o := sv.(json.Object)
		if !is_o || mcpx_import_reserved(name) do continue
		if !json_obj_bool(so, "enabled", true) do continue
		m := Mcpx_Import{from = "OpenCode", name = strings.clone(name)}
		typ := json_obj_str(so, "type")
		if typ == "remote" || len(json_obj_str(so, "url")) > 0 {
			m.url = strings.clone(strings.trim_space(json_obj_str(so, "url")))
			m.headers = read_pairs(so, "headers")
		} else if carr, is_a := so["command"].(json.Array); is_a && len(carr) > 0 {
			if first, is_s := carr[0].(json.String); is_s do m.command = strings.clone(strings.trim_space(string(first)))
			for a in carr[1:] do if as, s_ok := a.(json.String); s_ok do append(&m.args, strings.clone(string(as)))
			m.env = read_pairs(so, "environment")
			if len(m.env) == 0 do m.env = read_pairs(so, "env")
		}
		if (len(m.url) == 0 && (len(m.command) == 0 || mcpx_unusable_local(home, m.command))) || mcpx_import_known(have, out[:], m.url, m.command, m.args[:]) {
			mcpx_import_destroy(&m)
			continue
		}
		append(out, m)
	}
}

// Servers in Claude Code (user, project & plugins), Codex, Cursor, OpenCode, Gemini / Antigravity
// and Claude Desktop that Diri doesn't have yet. Deduplicated across every source. Reads only;
// never writes any external file.
mcpx_scan_imports :: proc(home: string, have: ^Mcpx_Config, out: ^[dynamic]Mcpx_Import, cwd: string = "") {
	// 1. Claude Code (~/.claude.json user scope + active project scope)
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/.claude.json", home), context.temp_allocator); err == nil {
		if v, perr := json.parse(data, allocator = context.temp_allocator); perr == .None {
			if root, ok := v.(json.Object); ok {
				if servers, has := root["mcpServers"].(json.Object); has {
					mcpx_scan_mcp_servers_obj("Claude Code", home, servers, have, out)
				}
				if len(cwd) > 0 {
					if projs, has_p := root["projects"].(json.Object); has_p {
						clean_cwd := strings.trim_right(strings.trim_space(cwd), "/")
						if po, ok_p := projs[clean_cwd].(json.Object); ok_p {
							if pservers, has_ps := po["mcpServers"].(json.Object); has_ps {
								mcpx_scan_mcp_servers_obj("Claude Code", home, pservers, have, out)
							}
						}
					}
				}
			}
		}
	}
	// 2. Claude Code enabled plugins (Slack, Figma, …)
	mcpx_scan_claude_plugins(home, have, out)
	// 3. Project .mcp.json
	if len(cwd) > 0 {
		clean_cwd := strings.trim_right(strings.trim_space(cwd), "/")
		mcpx_scan_json_file("Project", home, fmt.tprintf("%s/.mcp.json", clean_cwd), "mcpServers", have, out)
	}
	// 4. Codex (~/.codex/config.toml)
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/.codex/config.toml", home), context.temp_allocator); err == nil {
		own := mcpx_codex_servers(string(data))
		for &m in own {
			if m.disabled || mcpx_import_reserved(m.name) || (len(m.url) == 0 && (len(m.command) == 0 || mcpx_unusable_local(home, m.command))) || mcpx_import_known(have, out[:], m.url, m.command, m.args[:]) {
				mcpx_import_destroy(&m)
				continue
			}
			append(out, m)
		}
		delete(own)
	}
	// 5. Cursor (~/.cursor/mcp.json)
	mcpx_scan_json_file("Cursor", home, fmt.tprintf("%s/.cursor/mcp.json", home), "mcpServers", have, out)
	// 6. OpenCode (~/.config/opencode/opencode.json)
	mcpx_scan_opencode(home, have, out)
	// 7. Gemini CLI & Antigravity
	mcpx_scan_json_file("Gemini", home, fmt.tprintf("%s/.gemini/settings.json", home), "mcpServers", have, out)
	mcpx_scan_json_file("Gemini", home, fmt.tprintf("%s/.gemini/antigravity/mcp_config.json", home), "mcpServers", have, out)
	mcpx_scan_json_file("Gemini", home, fmt.tprintf("%s/.gemini/config/mcp_config.json", home), "mcpServers", have, out)
	// 8. Claude Desktop
	when ODIN_OS == .Darwin {
		mcpx_scan_json_file("Claude Desktop", home, fmt.tprintf("%s/Library/Application Support/Claude/claude_desktop_config.json", home), "mcpServers", have, out)
	} else when ODIN_OS == .Linux {
		mcpx_scan_json_file("Claude Desktop", home, fmt.tprintf("%s/.config/Claude/claude_desktop_config.json", home), "mcpServers", have, out)
	}
}

// The [mcp_servers.<name>] tables of a Codex config: enough TOML for name, url, command, args,
// enabled and env, which is all an import needs. Anything it doesn't understand is skipped.
mcpx_codex_servers :: proc(toml: string) -> [dynamic]Mcpx_Import {
	out: [dynamic]Mcpx_Import
	cur := -1
	sub := "" // "", "env", "http_headers"
	rest := toml
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 || line[0] == '#' do continue
		if line[0] == '[' {
			cur, sub = -1, ""
			hdr := strings.trim(line, "[] ")
			if !strings.has_prefix(hdr, "mcp_servers.") do continue
			name := hdr[len("mcp_servers."):]
			if dot := strings.index_byte(name, '.'); dot >= 0 {
				sub = name[dot + 1:]
				name = name[:dot]
			}
			name = strings.trim(name, `"`)
			for &m, i in out do if m.name == name do cur = i
			if cur < 0 {
				append(&out, Mcpx_Import{from = "Codex", name = strings.clone(name)})
				cur = len(out) - 1
			}
			continue
		}
		if cur < 0 do continue
		eq := strings.index_byte(line, '=')
		if eq <= 0 do continue
		key := strings.trim(strings.trim_space(line[:eq]), `"`)
		val := strings.trim_space(line[eq + 1:])
		m := &out[cur]
		switch sub {
		case "env":
			append(&m.env, Mcpx_Pair{strings.clone(key), strings.clone(toml_unquote(val))})
		case "http_headers":
			append(&m.headers, Mcpx_Pair{strings.clone(key), strings.clone(toml_unquote(val))})
		case "":
			switch key {
			case "enabled":
				if val == "false" do m.disabled = true
			case "url":
				delete(m.url)
				m.url = strings.clone(toml_unquote(val))
			case "command":
				delete(m.command)
				m.command = strings.clone(toml_unquote(val))
			case "args":
				inner := strings.trim(val, "[] ")
				for part in strings.split_iterator(&inner, ",") {
					p := strings.trim_space(part)
					if len(p) > 0 do append(&m.args, strings.clone(toml_unquote(p)))
				}
			}
		}
	}
	return out
}

@(private = "file")
toml_unquote :: proc(v: string) -> string {
	s := strings.trim_space(v)
	if len(s) >= 2 && (s[0] == '"' || s[0] == '\'') && s[len(s) - 1] == s[0] do return s[1:len(s) - 1]
	return s
}
