package diri

// manifest.json: what a plugin is and what it may do (docs/plugins.md). A permission or server Diri
// doesn't understand is an error, so a person approves all of what they get. A field it doesn't know
// comes from a newer Diri, or is a mistake that `--plugin check` points out.

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

PLUGIN_SCHEMA_VERSION :: 1
PLUGIN_SERVERS_MAX    :: 8

Plugin_Perm_Spec :: struct {
	raw: [dynamic]string, // as written: "git:read", "exec:gh", "fs:read:~/notes"
}

// An MCP server the plugin gives to every agent.
Plugin_Mcp_Server :: struct {
	name:    string,
	url:     string, // a remote one
	command: string, // or one that runs here
	args:    [dynamic]string,
}

Plugin_Manifest :: struct {
	id:          string,
	name:        string,
	version:     string,
	description: string,
	author:      string,
	icon:        UI_Icon,
	entry:       string, // the code behind its tab; "": it has none
	skin:        string, // relative path to skin.json; "": not a skin plugin
	perms:       Plugin_Perm_Spec,
	servers:     [dynamic]Plugin_Mcp_Server,
	unknown:     string, // a field that means nothing here
}

plugin_perm_spec_destroy :: proc(p: ^Plugin_Perm_Spec) {
	for s in p.raw do delete(s)
	delete(p.raw)
	p^ = {}
}

plugin_manifest_destroy :: proc(m: ^Plugin_Manifest) {
	delete(m.id)
	delete(m.name)
	delete(m.version)
	delete(m.description)
	delete(m.author)
	delete(m.entry)
	delete(m.skin)
	delete(m.unknown)
	plugin_perm_spec_destroy(&m.perms)
	for &s in m.servers {
		delete(s.name)
		delete(s.url)
		delete(s.command)
		for a in s.args do delete(a)
		delete(s.args)
	}
	delete(m.servers)
	m^ = {}
}

// ── Reading it ───────────────────────────────────────────────────────────────

plugin_manifest_parse :: proc(data: []u8) -> (m: Plugin_Manifest, ok: bool, err: string) {
	fail :: proc(m: ^Plugin_Manifest, why: string) -> (Plugin_Manifest, bool, string) {
		plugin_manifest_destroy(m)
		return {}, false, why
	}
	if len(data) == 0 || len(data) > 64 << 10 do return {}, false, "manifest.json is empty or larger than 64 KB"
	val, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	obj, is_obj := val.(json.Object)
	if perr != .None || !is_obj do return {}, false, "manifest.json is not a JSON object"

	for key in obj {
		switch key {
		case "schema_version", "id", "name", "version", "description", "author", "homepage", "icon", "entry", "skin", "permissions", "mcpServers", "$schema":
		case:
			replace_str(&m.unknown, plugin_clean_text(key, 48))
		}
	}
	if v := json_obj_int(obj, "schema_version", PLUGIN_SCHEMA_VERSION); v != PLUGIN_SCHEMA_VERSION {
		return fail(&m, fmt.tprintf("manifest.json: schema_version %d needs a newer Diri", v))
	}

	id, name, version := json_obj_str(obj, "id"), plugin_clean_text(json_obj_str(obj, "name"), 48), json_obj_str(obj, "version")
	if !plugin_valid_id(id) do return fail(&m, "manifest.json: \"id\" must be 2 to 48 lowercase letters, digits, - or _")
	if len(name) == 0 do return fail(&m, "manifest.json: \"name\" is missing")
	if !plugin_valid_version(version) do return fail(&m, "manifest.json: \"version\" must look like 1.0.0")
	entry := json_obj_str(obj, "entry")
	if len(entry) > 0 && (!plugin_validate_rel_path(entry) || !strings.has_suffix(entry, ".js")) do return fail(&m, "manifest.json: \"entry\" must be a .js file in the plugin's folder")
	skin := json_obj_str(obj, "skin")
	if len(skin) > 0 && (!plugin_validate_rel_path(skin) || !strings.has_suffix(skin, ".json")) do return fail(&m, "manifest.json: \"skin\" must be a .json file in the plugin's folder")
	m.icon = .Puzzle
	if icon := json_obj_str(obj, "icon"); len(icon) > 0 {
		i := plugin_icon_by_name(icon)
		if i < 0 do return fail(&m, fmt.tprintf("manifest.json: there is no icon named \"%s\"", icon))
		m.icon = UI_Icon(i)
	}

	if perms, has := obj["permissions"]; has {
		list, is_list := perms.(json.Array)
		if !is_list do return fail(&m, "manifest.json: \"permissions\" must be a list")
		for item in list {
			s, is_str := item.(json.String)
			if !is_str do return fail(&m, "manifest.json: every permission must be text")
			if pok, why := plugin_parse_permission(s, &m.perms); !pok do return fail(&m, why)
		}
	}
	if servers, has := obj["mcpServers"]; has {
		list, is_map := servers.(json.Object)
		if !is_map || len(list) > PLUGIN_SERVERS_MAX do return fail(&m, "manifest.json: \"mcpServers\" must be an object of at most 8 servers")
		names, _ := slice.map_keys(list, context.temp_allocator)
		slice.sort(names)
		for key in names do if sok, why := plugin_parse_server(key, list[key], &m); !sok do return fail(&m, why)
	}

	m.id = strings.clone(id)
	m.name = strings.clone(name)
	m.version = strings.clone(version)
	m.description = strings.clone(plugin_clean_text(json_obj_str(obj, "description"), 200))
	m.author = strings.clone(plugin_clean_text(json_obj_str(obj, "author"), 48))
	m.entry = strings.clone(entry)
	m.skin = strings.clone(skin)
	return m, true, ""
}

@(private = "file")
plugin_parse_server :: proc(name: string, v: json.Value, m: ^Plugin_Manifest) -> (ok: bool, err: string) {
	o, is_obj := v.(json.Object)
	if !is_obj || !plugin_valid_slug(name) || name[0] == '_' do return false, fmt.tprintf("mcpServers: \"%s\" is not a server", name)
	for key in o {
		switch key {
		case "url", "command", "args", "type":
		case: // values such as API keys are the person's to fill in, in Settings
			return false, fmt.tprintf("mcpServers: \"%s\" can't have \"%s\"", name, key)
		}
	}
	url, command := json_obj_str(o, "url"), json_obj_str(o, "command")
	if (len(url) > 0) == (len(command) > 0) do return false, fmt.tprintf("mcpServers: \"%s\" needs a url or a command", name)
	if len(url) > 0 {
		if uok, uwhy := plugin_validate_https_url(url); !uok {
			return false, fmt.tprintf("mcpServers: the url of \"%s\": %s", name, uwhy)
		}
	}
	if len(command) > 0 {
		if len(command) > 256 || !plugin_safe_arg_text(command) {
			return false, fmt.tprintf("mcpServers: the command of \"%s\" has characters it can't have", name)
		}
	}
	append(&m.servers, Plugin_Mcp_Server{name = strings.clone(name), url = strings.clone(url), command = strings.clone(command)})
	s := &m.servers[len(m.servers) - 1]
	if args, has := o["args"]; has {
		list, is_list := args.(json.Array)
		if !is_list || len(list) > 64 do return false, fmt.tprintf("mcpServers: the args of \"%s\" must be a list of at most 64 items", name)
		for item in list {
			a, is_str := item.(json.String)
			if !is_str do return false, fmt.tprintf("mcpServers: every argument of \"%s\" must be text", name)
			if len(a) > 1024 || !plugin_safe_arg_text(a) do return false, fmt.tprintf("mcpServers: an argument of \"%s\" is too long or has characters it can't have", name)
			append(&s.args, strings.clone(a))
		}
	}
	// What it runs is part of what is approved, so a change to it is asked about again.
	append(&m.perms.raw, fmt.aprintf("server:%s=%s", name, plugin_server_line(s)))
	return true, ""
}

@(private = "file")
plugin_server_line :: proc(s: ^Plugin_Mcp_Server) -> string {
	if len(s.url) > 0 do return s.url
	put_arg :: proc(b: ^strings.Builder, a: string) {
		if len(a) == 0 || strings.contains_any(a, " \t\r\n\"\\") {
			fmt.sbprintf(b, "%q", a)
		} else {
			strings.write_string(b, a)
		}
	}
	b := strings.builder_make(context.temp_allocator)
	put_arg(&b, s.command)
	for a in s.args {
		strings.write_byte(&b, ' ')
		put_arg(&b, a)
	}
	return strings.to_string(b)
}

// One line a person can read: no control, direction or invisible characters.
plugin_clean_text :: proc(s: string, max_runes: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	n := 0
	for r in s {
		if r < 0x20 || r == 0x7f || plugin_hidden_rune(r) do continue
		if n >= max_runes do break
		strings.write_rune(&b, r)
		n += 1
	}
	return strings.trim_space(strings.to_string(b))
}

plugin_valid_id :: proc(id: string) -> bool {
	if len(id) < 2 || len(id) > 48 || id[0] == '-' || id[0] == '_' do return false
	for c in transmute([]u8)id do if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_') do return false
	return true
}

plugin_valid_slug :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 48 || s[0] == '-' do return false
	for c in transmute([]u8)s do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_') do return false
	return true
}

plugin_valid_version :: proc(v: string) -> bool {
	if len(v) < 3 || len(v) > 32 || v[0] < '0' || v[0] > '9' || !strings.contains(v, ".") do return false
	for c in transmute([]u8)v do if !((c >= '0' && c <= '9') || c == '.' || c == '-' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) do return false
	return true
}

// ── Permissions ──────────────────────────────────────────────────────────────

plugin_parse_permission :: proc(perm: string, out: ^Plugin_Perm_Spec) -> (ok: bool, err: string) {
	head, _, rest := strings.partition(perm, ":")
	switch perm {
	case "threads:read", "threads:send", "events:read", "notes:read", "schedules:read", "nav", "git:read", "git:write", "fs:read", "skills", "images:https":
	case:
		switch head {
		case "fs":
			if !strings.has_prefix(rest, "read:") do return false, fmt.tprintf("there is no permission named \"%s\"", perm)
			if !plugin_valid_home_folder(rest[len("read:"):]) do return false, fmt.tprintf("the permission \"%s\" must name a folder of one program, such as fs:read:~/notes", perm)
		case "mcp":
			if !mcpx_valid_slug(rest) do return false, fmt.tprintf("the permission \"%s\" must name one MCP server", perm)
		case "exec":
			if !plugin_valid_slug(rest) do return false, fmt.tprintf("the permission \"%s\" must name one program, without a folder", perm)
			if plugin_exec_bin_banned(rest) do return false, fmt.tprintf("plugins can't run %s: it could run anything", rest)
		case "url":
			if !plugin_url_scheme(rest) do return false, fmt.tprintf("plugins can't open %s links", rest)
		case:
			return false, fmt.tprintf("there is no permission named \"%s\"", perm)
		}
	}
	if !slice.contains(out.raw[:], perm) do append(&out.raw, strings.clone(perm))
	return true, ""
}

plugin_perm_has :: proc(p: ^Plugin_Perm_Spec, perm: string) -> bool {
	return slice.contains(p.raw[:], perm)
}

@(private = "file")
plugin_url_scheme :: proc(s: string) -> bool {
	switch s {
	case "https", "slack", "linear", "notion", "figma", "vscode", "cursor", "zed": return true
	}
	return false
}

// Programs that run whatever they are told, or talk to the network by themselves.
@(rodata, private = "file")
BANNED := [?]string{
	"sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "cmd", "powershell", "pwsh", "wscript", "cscript",
	"osascript", "open", "xdg-open", "launchctl", "systemctl", "python", "python2", "python3", "node", "nodejs", "deno", "bun", "npx", "npm",
	"perl", "ruby", "php", "lua", "luajit", "awk", "gawk", "sed", "xargs", "find", "curl", "wget", "nc", "ncat", "netcat", "socat", "telnet", "ftp",
	"ssh", "scp", "sftp", "rsync", "sudo", "su", "doas", "env", "chmod", "chown", "rm", "dd",
}

plugin_exec_bin_banned :: proc(bin: string) -> bool {
	return slice.contains(BANNED[:], strings.to_lower(bin, context.temp_allocator))
}

// How much harm it could do, so the review can put the worst first.
Plugin_Risk_Level :: enum u8 { Low, Medium, High, Blocked }

plugin_perm_risk :: proc(perm: string) -> Plugin_Risk_Level {
	switch perm {
	case "fs:read": return .Medium
	case "threads:send", "git:write", "skills", "images:https": return .High
	}
	head, _, rest := strings.partition(perm, ":")
	switch head {
	case "fs": return .Medium
	case "exec", "mcp", "server": return .High
	case "url": return rest == "https" ? .Medium : .Low
	}
	return .Low
}

// What the person is asked to allow, in their words.
plugin_perm_say :: proc(loc: Locale, perm: string) -> string {
	switch perm {
	case "threads:read":   return pltr(loc, .Perm_Threads_Read)
	case "threads:send":   return pltr(loc, .Perm_Threads_Send)
	case "events:read":    return pltr(loc, .Perm_Events_Read)
	case "notes:read":     return pltr(loc, .Perm_Notes_Read)
	case "schedules:read": return pltr(loc, .Perm_Schedules_Read)
	case "nav":            return pltr(loc, .Perm_Nav)
	case "git:read":       return pltr(loc, .Perm_Git_Read)
	case "git:write":      return pltr(loc, .Perm_Git_Write)
	case "fs:read":        return pltr(loc, .Perm_Fs_Read)
	case "skills":         return pltr(loc, .Perm_Skills)
	case "url:https":      return pltr(loc, .Perm_Url_Https)
	case "images:https":   return pltr(loc, .Perm_Images_Https)
	}
	head, _, rest := strings.partition(perm, ":")
	switch head {
	case "fs":   return plugin_say(loc, .Perm_Fs_Folder, strings.trim_prefix(rest, "read:"))
	case "exec": return plugin_say(loc, .Perm_Exec, rest)
	case "mcp":  return plugin_say(loc, .Perm_Mcp, rest)
	case "url":  return plugin_say(loc, .Perm_Url_App, strings.to_pascal_case(rest, context.temp_allocator))
	case "server":
		name, _, line := strings.partition(rest, "=")
		return fmt.tprintf("%s %s", plugin_say(loc, strings.has_prefix(line, "https://") ? .Perm_Server_Url : .Perm_Server_Run, name), line)
	}
	return perm
}
