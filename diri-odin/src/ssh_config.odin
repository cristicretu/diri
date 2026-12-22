package diri

// The hosts named in ~/.ssh/config, for the composer's "Runs on" menu (remote_checkout.odin) and
// ⌘K's hosts page (remote_ui.odin). Only the names, HostName and User of `Host` blocks are kept. The
// files it includes are followed; a key is never opened, and what a config says about one is not kept.

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

SSH_CONFIG_DEPTH :: 8       // Include inside Include (ssh stops at 16)
SSH_CONFIG_FILES :: 128     // files read in one look
SSH_CONFIG_BYTES :: 1 << 20 // a longer file is not a config

// Where the config is looked for. Tests say which folder; without one they find nothing, never the
// developer's own.
g_ssh_config_home_test: string

ssh_config_home :: proc() -> string {
	when ODIN_TEST {
		return g_ssh_config_home_test
	} else {
		return os.get_env(ODIN_OS == .Windows ? "USERPROFILE" : "HOME", context.temp_allocator)
	}
}

// The words of a line's value: quotes hold one together, and a word starting with # ends the line.
@(private = "file")
ssh_config_words :: proc(val: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	rest := val
	for {
		rest = strings.trim_left(rest, " \t")
		if len(rest) == 0 || rest[0] == '#' do break
		if rest[0] == '"' {
			end := strings.index_byte(rest[1:], '"')
			if end < 0 do break // unbalanced: ssh refuses the line
			append(&out, rest[1:1 + end])
			rest = rest[end + 2:]
			continue
		}
		end := strings.index_any(rest, " \t")
		if end < 0 do end = len(rest)
		append(&out, rest[:end])
		rest = rest[end:]
	}
	return out[:]
}

// Git over ssh gives no shell: nothing can run there.
@(private = "file")
ssh_host_is_git :: proc(name: string) -> bool {
	n := strings.to_lower(name, context.temp_allocator)
	switch n {
	case "github.com", "ssh.github.com", "gist.github.com", "gitlab.com", "altssh.gitlab.com", "bitbucket.org", "altssh.bitbucket.org",
	     "codeberg.org", "git.sr.ht", "ssh.dev.azure.com", "vs-ssh.visualstudio.com", "aur.archlinux.org", "hf.co", "huggingface.co":
		return true
	}
	return false
}

// `Host` aliases (no wildcards or negations), with their block's HostName as detail. `Include` lines
// are returned for the caller to follow, as slices of `text`.
remote_parse_ssh_config :: proc(text: string, out: ^[dynamic]Remote_Cand, includes: ^[dynamic]string, allocator := context.allocator) {
	block_start := len(out)
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_space(raw)
		if len(line) == 0 || line[0] == '#' do continue
		sp := strings.index_any(line, " \t=")
		if sp < 0 do continue
		key := line[:sp]
		val := strings.trim_left(line[sp:], " \t")
		if len(val) > 0 && val[0] == '=' do val = val[1:]
		switch {
		case strings.equal_fold(key, "host"):
			block_start = len(out)
			names: for name in ssh_config_words(val) {
				if strings.index_any(name, "*?!%") >= 0 || !remote_valid_target(name) do continue
				for c in out do if c.name == name do continue names
				append(out, Remote_Cand{name = strings.clone(name, allocator), source = .Ssh_Config, git = ssh_host_is_git(name)})
			}
		case strings.equal_fold(key, "match"):
			block_start = len(out)
		case strings.equal_fold(key, "hostname"):
			w := ssh_config_words(val)
			if len(w) == 0 do continue
			for &c in out[block_start:] {
				if len(c.detail) == 0 do c.detail = strings.clone(w[0], allocator)
				c.git |= ssh_host_is_git(w[0])
			}
		case strings.equal_fold(key, "user"):
			w := ssh_config_words(val)
			if len(w) > 0 && w[0] == "git" do for &c in out[block_start:] do c.git = true
		case strings.equal_fold(key, "include"):
			if includes != nil do for f in ssh_config_words(val) do append(includes, f)
		}
	}
}

// By its name, a key or one of ssh's own lists: `Include ~/.ssh/*` would take these in.
@(private = "file")
ssh_config_not_a_config :: proc(name: string) -> bool {
	if strings.has_prefix(name, "id_") do return true
	if strings.has_prefix(name, "known_hosts") || strings.has_prefix(name, "authorized_keys") do return true
	for ext in ([?]string{".pub", ".pem", ".key", ".ppk", ".crt", ".cer"}) do if strings.has_suffix(name, ext) do return true
	return false
}

@(private = "file")
ssh_config_read :: proc(path: string) -> (text: string, ok: bool) {
	if ssh_config_not_a_config(filepath.base(path)) do return
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil || fi.type != .Regular || fi.size > SSH_CONFIG_BYTES do return // a pipe would never end
	f, err := os.open(path)
	if err != nil do return
	defer os.close(f)
	// A key under another name says so in its first bytes; nothing past them is read.
	head: [10]u8
	n, _ := os.read_at(f, head[:], 0)
	if strings.has_prefix(string(head[:n]), "-----BEGIN") || strings.has_prefix(string(head[:n]), "PuTTY-User") do return
	data := make([]u8, int(fi.size), context.temp_allocator)
	got := 0
	for got < len(data) {
		r, rerr := os.read_at(f, data[got:], i64(got))
		if r <= 0 || rerr != nil do break
		got += r
	}
	return string(data[:got]), true
}

@(private = "file")
Ssh_Walk :: struct {
	dir:  string, // ~/.ssh
	home: string,
	seen: [dynamic]string,
	out:  ^[dynamic]Remote_Cand,
}

@(private = "file")
ssh_config_walk :: proc(w: ^Ssh_Walk, path: string, depth: int, allocator: runtime.Allocator) {
	if depth > SSH_CONFIG_DEPTH || len(w.seen) >= SSH_CONFIG_FILES || slice.contains(w.seen[:], path) do return
	append(&w.seen, path)
	text, ok := ssh_config_read(path)
	if !ok do return
	incs := make([dynamic]string, context.temp_allocator)
	remote_parse_ssh_config(text, w.out, &incs, allocator)
	for inc in incs {
		p := inc
		if strings.has_prefix(p, "~/") do p = strings.concatenate({w.home, p[1:]}, context.temp_allocator)
		else if !path_abs(p) do p = strings.concatenate({w.dir, "/", p}, context.temp_allocator)
		if strings.index_any(p, "*?[") < 0 {
			ssh_config_walk(w, p, depth + 1, allocator)
			continue
		}
		files, gerr := os.glob(p, context.temp_allocator)
		if gerr != nil do continue
		slice.sort(files)
		for f in files do if !strings.has_prefix(filepath.base(f), ".") do ssh_config_walk(w, f, depth + 1, allocator)
	}
}

// Every host in ~/.ssh/config and what it includes that a session can run on, in the files' order.
ssh_config_hosts :: proc(home: string, out: ^[dynamic]Remote_Cand, allocator := context.allocator) {
	if len(home) == 0 do return
	w := Ssh_Walk{home = home, out = out}
	w.dir = strings.concatenate({home, "/.ssh"}, context.temp_allocator)
	w.seen = make([dynamic]string, context.temp_allocator)
	start := len(out)
	ssh_config_walk(&w, strings.concatenate({w.dir, "/config"}, context.temp_allocator), 0, allocator)
	for i := len(out) - 1; i >= start; i -= 1 {
		if !out[i].git do continue
		delete(out[i].name, allocator)
		delete(out[i].detail, allocator)
		ordered_remove(out, i)
	}
}

// ── The composer's list ──────────────────────────────────────────────────────

SSH_FOUND_SHOWN :: 5 // the rest are one row down, under Connect a host…

@(private = "file")
g_found: struct {
	cands:   [dynamic]Remote_Cand, // heap
	loading: bool,
	home:    bool, // the new-session page was on screen last frame
}

// Hosts to offer, by index: named in the config and not added yet.
ssh_found_shown :: proc() -> []int {
	out := make([dynamic]int, 0, SSH_FOUND_SHOWN, context.temp_allocator)
	for c, i in g_found.cands {
		if len(out) == SSH_FOUND_SHOWN do break
		if remote_host_index(c.name) < 0 do append(&out, i)
	}
	return out[:]
}

ssh_found_name :: proc(i: int) -> string {
	return i >= 0 && i < len(g_found.cands) ? g_found.cands[i].name : ""
}

ssh_found_clear :: proc() {
	for c in g_found.cands {
		delete(c.name, runtime.heap_allocator())
		delete(c.detail, runtime.heap_allocator())
	}
	delete(g_found.cands)
	g_found.cands = nil
	g_found.home = false
}

@(private = "file")
Found_Job :: struct {
	home:  string,
	cands: [dynamic]Remote_Cand,
}

// Once a frame: the config is read each time the new-session page comes up, in the background, so a
// host added to it meanwhile is there and the menu never changes under the pointer.
ssh_found_tick :: proc(on_home: bool) {
	came := on_home && !g_found.home
	g_found.home = on_home
	if !came || g_found.loading do return
	home := ssh_config_home()
	if len(home) == 0 do return
	j := new(Found_Job, runtime.heap_allocator())
	j.home = strings.clone(home, runtime.heap_allocator())
	j.cands = make([dynamic]Remote_Cand, runtime.heap_allocator())
	g_found.loading = true
	when ODIN_TEST { // off the main thread, nothing would come back
		found_work(j)
		found_done(j)
	} else {
		diri_os_dispatch_async_bg(found_work, found_done, j)
	}
}

@(private = "file")
found_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	j := (^Found_Job)(p)
	ssh_config_hosts(j.home, &j.cands, context.allocator)
}

@(private = "file")
found_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	j := (^Found_Job)(p)
	home := g_found.home
	ssh_found_clear()
	g_found.cands, g_found.home, g_found.loading = j.cands, home, false
	delete(j.home)
	free(j)
	diri_os_request_render()
}
