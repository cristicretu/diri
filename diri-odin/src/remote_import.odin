package diri

// Diri 1.0 hosts brought over by the welcome import (welcome_import.odin) that this app already
// has under another name. 1.0 kept a host as {"id":"forge","ssh":"cristi@forge"}; Odin keeps the
// ssh target, so someone who had added "forge" by hand got "cristi@forge" as a second host: one
// machine listed twice, two ssh links, and every session asked which one it runs on.
//
// Two targets are the same host when ssh resolves them to the same user, host name and port.
// `ssh -G` prints that resolution from ~/.ssh/config without connecting. Runs on the welcome's
// background scan only.

import "core:fmt"
import "core:os"
import "core:strings"

// "user@hostname:port" as ssh resolves `target`; "" when ssh can't say.
remote_ssh_identity :: proc(target: string, ssh_path := "", allocator := context.temp_allocator) -> string {
	if !remote_valid_target(target) do return ""
	ssh := len(ssh_path) > 0 ? ssh_path : "/usr/bin/ssh"
	st, out, _, err := proc_exec({command = {ssh, "-G", "--", target}}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return ""
	return remote_ssh_identity_parse(string(out), allocator)
}

remote_ssh_identity_parse :: proc(out: string, allocator := context.temp_allocator) -> string {
	user, host, port := "", "", "22"
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		sp := strings.index_byte(line, ' ')
		if sp <= 0 do continue
		k, v := line[:sp], strings.trim_space(line[sp + 1:])
		switch k {
		case "user":     user = v
		case "hostname": host = v
		case "port":     port = v
		}
	}
	if len(host) == 0 do return ""
	return fmt.aprintf("%s@%s:%s", user, strings.to_lower(host, context.temp_allocator), port, allocator = allocator)
}

// Drops from `targets` (1.0's hosts) every one this app already has, by name or by what ssh
// resolves it to, and repeats within the list. `ssh_path` = tests' fake ssh. `existing` = the names in ~/.diri-odin/hosts.json.
remote_import_drop_known :: proc(targets: ^[dynamic]string, existing: []string, ssh_path := "") {
	seen := make(map[string]bool, allocator = context.temp_allocator)
	names := make(map[string]bool, allocator = context.temp_allocator)
	for e in existing {
		names[e] = true
		if id := remote_ssh_identity(e, ssh_path); len(id) > 0 do seen[id] = true
	}
	i := 0
	for i < len(targets) {
		t := targets[i]
		id := names[t] ? "" : remote_ssh_identity(t, ssh_path)
		if names[t] || (len(id) > 0 && seen[id]) {
			delete(t)
			ordered_remove(targets, i)
			continue
		}
		names[t] = true
		if len(id) > 0 do seen[id] = true
		i += 1
	}
}

// The host names this app has saved (read-only).
remote_saved_host_names :: proc(allocator := context.temp_allocator) -> []string {
	data, err := os.read_entire_file_from_path(fmt.tprintf("%s/hosts.json", diri_data_dir(context.temp_allocator)), context.temp_allocator)
	if err != nil do return nil
	hosts := remote_parse_hosts(data, context.temp_allocator)
	out := make([]string, len(hosts), allocator)
	for h, i in hosts do out[i] = h.name
	return out
}
