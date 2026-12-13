#+build !windows
package cua

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// SEAMLESS REMOTE SSH COMPUTER USE PROXY & AUTO-BOOTSTRAP
//
// Lets any local Mac agent drive a remote VPS / Linux / macOS host (e.g. `forge`)
// transparently via `host: "forge"` on cua_open / cua_list_surfaces / cua_skills /
// check_permissions, and automatically routes every follow-up call referencing
// `r:<host>:<remote_surface>` (including cua_observe, cua_act, cua_find, cua_close,
// cua_skills, and local H.264 cua_record) over a persistent `ssh -T` MCP link.
//
// Security & durability invariants:
//   - Strict host validation (rejects flags, whitespace, shell metacharacters).
//   - Fixed internally generated bootstrap commands; no remote tmux/node/python/curl.
//   - Idempotent versioned upload: nonce temp file -> mode 0700 -> sha256 verify -> atomic mv.
//   - Reuses finite-lived OpenSSH ControlMaster (ControlPersist=120) for ~20 ms round-trips.
// ═════════════════════════════════════════════════════════════════════════════

REMOTE_CUA_MAX_PEERS :: 8

Remote_Cua_Artifact :: struct {
	platform: string,
	build_id: string,
	sha256:   string,
	path:     string,
}

Remote_Cua_Peer :: struct {
	host:        string,
	remote_bin:  string,
	pid:         posix.pid_t,
	in_fd:       posix.FD,
	out_fd:      posix.FD,
	rx_buf:      [dynamic]u8,
	next_id:     int,
	alive:       bool,
}

Remote_Cua_Manager :: struct {
	mu:    sync.Mutex,
	peers: [dynamic]Remote_Cua_Peer,
}

g_remote_cua: Remote_Cua_Manager

// Test hook: override ssh executable (defaults to "ssh").
g_remote_cua_ssh_bin: string
// Test hook: override manifest directory.
g_remote_cua_dist_dir: string

// Validates an SSH host alias or user@host target (strictly forbids flags & shell metacharacters).
remote_cua_valid_host :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > 128 do return false
	if host[0] == '-' do return false
	for i := 0; i < len(host); i += 1 {
		c := host[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
		      c == '.' || c == '-' || c == '_' || c == '@' || c == ':'
		if !ok do return false
	}
	return true
}

// Parses `r:<host>:<inner_surface>` into (host, inner_surface, true).
remote_cua_parse_surface :: proc(surface: string) -> (host, inner: string, is_remote: bool) {
	if !strings.has_prefix(surface, "r:") do return "", surface, false
	rest := surface[2:]
	colon := strings.index_byte(rest, ':')
	if colon <= 0 || colon + 1 >= len(rest) do return "", surface, false
	h := rest[:colon]
	if !remote_cua_valid_host(h) do return "", surface, false
	return h, rest[colon + 1:], true
}

remote_cua_wrap_surface :: proc(host, inner: string, allocator := context.temp_allocator) -> string {
	if strings.has_prefix(inner, "r:") do return strings.clone(inner, allocator)
	return fmt.aprintf("r:%s:%s", host, inner, allocator = allocator)
}

// Rewrites raw `tab:...` / `win:...` surface IDs returned by a remote `diri-cua` into `r:<host>:...`
// so agents can pass them directly back into cua_observe / cua_act / cua_close / cua_record.
remote_cua_rewrite_surfaces :: proc(host, text: string, allocator := context.allocator) -> (rewritten: string, first_wrapped: string) {
	if len(text) == 0 do return strings.clone("", allocator), ""
	sb := strings.builder_make(allocator)
	first := ""
	i := 0
	n := len(text)
	for i < n {
		matched_prefix := ""
		if strings.has_prefix(text[i:], "tab:") do matched_prefix = "tab:"
		else if strings.has_prefix(text[i:], "win:") do matched_prefix = "win:"
		if len(matched_prefix) > 0 {
			// Ensure boundary before prefix (start, whitespace, [, ", ', (, =) and NOT already `r:<host>:`.
			boundary := i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n' || text[i - 1] == '\t' ||
			            text[i - 1] == '[' || text[i - 1] == '"' || text[i - 1] == '\'' ||
			            text[i - 1] == '(' || text[i - 1] == '='
			if boundary {
				j := i + len(matched_prefix)
				for j < n {
					c := text[j]
					if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
					   c == ':' || c == '_' || c == '-' {
						j += 1
					} else {
						break
					}
				}
				if j > i + len(matched_prefix) {
					raw_sid := text[i:j]
					wrapped := remote_cua_wrap_surface(host, raw_sid, context.temp_allocator)
					if len(first) == 0 do first = strings.clone(wrapped, allocator)
					strings.write_string(&sb, wrapped)
					i = j
					continue
				}
			}
		}
		strings.write_byte(&sb, text[i])
		i += 1
	}
	return strings.to_string(sb), first
}

@(private = "file")
remote_cua_ssh_cmd :: proc() -> string {
	if len(g_remote_cua_ssh_bin) > 0 do return g_remote_cua_ssh_bin
	if env := os.get_env("DIRI_CUA_SSH", context.temp_allocator); len(env) > 0 do return env
	return "ssh"
}

@(private = "file")
remote_cua_cm_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("/tmp/diri-cua-cm-%d-%%C", i32(posix.getuid()), allocator = allocator)
}

// Locates the directory containing `manifest.tsv` and packaged `diri-cua-<platform>` binaries.
remote_cua_dist_dir :: proc(allocator := context.temp_allocator) -> string {
	if len(g_remote_cua_dist_dir) > 0 do return strings.clone(g_remote_cua_dist_dir, allocator)
	if env := os.get_env("DIRI_CUA_DIST_DIR", context.temp_allocator); len(env) > 0 && os.exists(fmt.tprintf("%s/manifest.tsv", env)) {
		return strings.clone(env, allocator)
	}
	if len(os.args) > 0 && len(os.args[0]) > 0 {
		dir := filepath.dir(os.args[0])
		if os.exists(fmt.tprintf("%s/manifest.tsv", dir)) {
			return strings.clone(dir, allocator)
		}
	}
	for cand in ([?]string{"../build/cua", "build/cua", "diri-odin/build/cua"}) {
		if os.exists(fmt.tprintf("%s/manifest.tsv", cand)) {
			return strings.clone(cand, allocator)
		}
	}
	return ""
}

remote_cua_load_manifest :: proc(allocator := context.temp_allocator) -> ([]Remote_Cua_Artifact, string) {
	dir := remote_cua_dist_dir(context.temp_allocator)
	if len(dir) == 0 do return nil, "remote_cua_unavailable: manifest.tsv not found next to diri-cua; rebuild with cua/build.sh"
	mpath := fmt.tprintf("%s/manifest.tsv", dir)
	raw, rerr := os.read_entire_file(mpath, context.temp_allocator)
	if rerr != nil || len(raw) == 0 do return nil, fmt.tprintf("remote_cua_unavailable: could not read %s", mpath)

	out := make([dynamic]Remote_Cua_Artifact, 0, 4, allocator)
	it := string(raw)
	for line in strings.split_lines_iterator(&it) {
		t := strings.trim_space(line)
		if len(t) == 0 || t[0] == '#' do continue
		cols := strings.split(t, "\t", context.temp_allocator)
		if len(cols) < 4 do continue
		fpath := fmt.aprintf("%s/%s", dir, cols[3], allocator = allocator)
		if !os.exists(fpath) do continue
		append(&out, Remote_Cua_Artifact{
			platform = strings.clone(cols[0], allocator),
			build_id = strings.clone(cols[1], allocator),
			sha256   = strings.clone(cols[2], allocator),
			path     = fpath,
		})
	}
	if len(out) == 0 do return nil, "remote_cua_unavailable: no packaged remote helper artifacts found in manifest.tsv"
	return out[:], ""
}

// Normalizes `uname -sm` output (e.g. "Linux x86_64", "Linux aarch64", "Darwin arm64") -> platform key.
remote_cua_parse_platform :: proc(uname_sm: string) -> (platform: string, ok: bool) {
	s := strings.to_lower(strings.trim_space(uname_sm), context.temp_allocator)
	if strings.contains(s, "linux") {
		if strings.contains(s, "x86_64") || strings.contains(s, "amd64") do return "linux-amd64", true
		if strings.contains(s, "aarch64") || strings.contains(s, "arm64") do return "linux-arm64", true
		return "", false
	}
	if strings.contains(s, "darwin") {
		if strings.contains(s, "arm64") do return "darwin-arm64", true
		return "", false
	}
	return "", false
}

// Runs a short synchronous argv with optional stdin bytes, capturing stdout (with timeout).
@(private = "file")
remote_cua_run_cmd :: proc(argv: []string, stdin_data: []u8, timeout_ms: int, allocator := context.temp_allocator) -> (stdout_str: string, exit_code: int) {
	in_p, out_p: [2]posix.FD
	if posix.pipe(&in_p) != .OK do return "", -1
	if posix.pipe(&out_p) != .OK {
		posix.close(in_p[0]); posix.close(in_p[1])
		return "", -1
	}
	cargs := make([dynamic]cstring, 0, len(argv) + 1, context.temp_allocator)
	for a in argv do append(&cargs, strings.clone_to_cstring(a, context.temp_allocator))
	append(&cargs, nil)

	pid := posix.fork()
	if pid < 0 {
		posix.close(in_p[0]); posix.close(in_p[1]); posix.close(out_p[0]); posix.close(out_p[1])
		return "", -1
	}
	if pid == 0 {
		posix.close(in_p[1])
		posix.close(out_p[0])
		_ = posix.dup2(in_p[0], posix.STDIN_FILENO)
		_ = posix.dup2(out_p[1], posix.STDOUT_FILENO)
		if dn := posix.open("/dev/null", {.RDWR}); dn >= 0 {
			_ = posix.dup2(dn, posix.STDERR_FILENO)
			if dn > 2 do posix.close(dn)
		}
		posix.close(in_p[0])
		posix.close(out_p[1])
		_ = posix.execvp(cargs[0], raw_data(cargs))
		posix._exit(127)
	}
	posix.close(in_p[0])
	posix.close(out_p[1])

	// Write optional stdin payload (e.g., uploading binary over `ssh -T`).
	if len(stdin_data) > 0 {
		written := 0
		for written < len(stdin_data) {
			rem := len(stdin_data) - written
			n := posix.write(in_p[1], raw_data(stdin_data[written:]), uint(rem))
			if n <= 0 do break
			written += int(n)
		}
	}
	posix.close(in_p[1])

	// Read stdout with poll timeout so a dead network never hangs forever.
	out_buf := make([dynamic]u8, 0, 1024, allocator)
	t0 := time.tick_now()
	tmp: [4096]u8
	status: i32
	reaped := false
	for {
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(t0)))
		if left <= 0 {
			_ = posix.kill(pid, .SIGKILL)
			break
		}
		pfd := posix.pollfd{fd = out_p[0], events = {.IN}}
		pr := posix.poll(&pfd, 1, i32(min(left, 100)))
		if pr < 0 do break
		if pr == 0 {
			if posix.waitpid(pid, &status, {.NOHANG}) == pid {
				reaped = true
				break
			}
			continue
		}
		n := posix.read(out_p[0], raw_data(tmp[:]), len(tmp))
		if n <= 0 do break
		append(&out_buf, ..tmp[:int(n)])
		if len(out_buf) > 256 * 1024 do break
	}
	posix.close(out_p[0])
	if !reaped {
		_ = posix.waitpid(pid, &status, {})
	}
	code := (status >> 8) & 0xFF
	if (status & 0x7F) != 0 do code = -1
	return string(out_buf[:]), int(code)
}

@(private = "file")
remote_cua_ssh_base_args :: proc(host: string, allocator := context.temp_allocator) -> [dynamic]string {
	args := make([dynamic]string, 0, 16, allocator)
	append(&args,
		remote_cua_ssh_cmd(),
		"-T",
		"-o", "BatchMode=yes",
		"-o", "ConnectTimeout=8",
		"-o", "ServerAliveInterval=15",
		"-o", "ServerAliveCountMax=3",
		"-o", "ControlMaster=auto",
		"-o", "ControlPersist=120",
		"-o", fmt.aprintf("ControlPath=%s", remote_cua_cm_path(allocator), allocator = allocator),
		"--",
		host,
	)
	return args
}

// Idempotently probes `host` and uploads the exact matching static `diri-cua` binary if missing.
// Returns the remote binary path (`$HOME/.diri-odin/cua/bin/diri-cua-<build_id>`).
remote_cua_ensure_bootstrapped :: proc(host: string, allocator := context.temp_allocator) -> (remote_bin: string, err: string) {
	if !remote_cua_valid_host(host) {
		return "", fmt.tprintf("invalid remote host %q", host)
	}
	arts, merr := remote_cua_load_manifest(context.temp_allocator)
	if len(merr) > 0 do return "", merr

	// All artifacts from one build share the same build_id.
	bid := arts[0].build_id
	probe_cmd := fmt.tprintf(
		`u=$(uname -sm 2>/dev/null); b="$HOME/.diri-odin/cua/bin/diri-cua-%s"; if [ -x "$b" ]; then printf 'PLAT=%%s\nREADY=%%s\n' "$u" "$b"; else printf 'PLAT=%%s\nNEED=%%s\n' "$u" "$b"; fi`,
		bid,
	)
	probe_argv := remote_cua_ssh_base_args(host, context.temp_allocator)
	append(&probe_argv, probe_cmd)
	out, rc := remote_cua_run_cmd(probe_argv[:], nil, 12_000, context.temp_allocator)
	if rc != 0 || len(out) == 0 {
		return "", fmt.tprintf("could not reach remote host %q over ssh (exit %d)", host, rc)
	}

	plat_raw := ""
	ready_path := ""
	need_path := ""
	it := out
	for line in strings.split_lines_iterator(&it) {
		t := strings.trim_space(line)
		if strings.has_prefix(t, "PLAT=") do plat_raw = strings.trim_space(t[5:])
		else if strings.has_prefix(t, "READY=") do ready_path = strings.trim_space(t[6:])
		else if strings.has_prefix(t, "NEED=") do need_path = strings.trim_space(t[5:])
	}
	if len(ready_path) > 0 {
		return strings.clone(ready_path, allocator), ""
	}
	plat, pok := remote_cua_parse_platform(plat_raw)
	if !pok {
		return "", fmt.tprintf("unsupported remote platform on %q: %q", host, plat_raw)
	}
	art_idx := -1
	for a, i in arts {
		if a.platform == plat {
			art_idx = i
			break
		}
	}
	if art_idx < 0 {
		return "", fmt.tprintf("remote_cua_unavailable: no packaged binary for %s (rebuild with cua/build.sh)", plat)
	}
	art := arts[art_idx]
	bin_bytes, rerr := os.read_entire_file(art.path, context.temp_allocator)
	if rerr != nil || len(bin_bytes) == 0 {
		return "", fmt.tprintf("could not read local artifact %s", art.path)
	}

	nonce := fmt.tprintf("%d-%x", i32(posix.getpid()), u64(time.to_unix_nanoseconds(time.now())))
	upload_cmd := fmt.tprintf(
		`set -e; umask 077; d="$HOME/.diri-odin/cua/bin"; mkdir -p "$d"; tmp="$d/.tmp-%s"; trap 'rm -f "$tmp"' EXIT; cat > "$tmp"; chmod 700 "$tmp"; ` +
		`sz=$(wc -c < "$tmp" | tr -d ' '); if [ "$sz" != "%d" ]; then echo "BAD_SIZE:$sz"; exit 3; fi; ` +
		`if command -v sha256sum >/dev/null 2>&1; then got=$(sha256sum "$tmp" | cut -d' ' -f1); else got=$(shasum -a 256 "$tmp" | cut -d' ' -f1); fi; ` +
		`if [ "$got" != "%s" ]; then echo "BAD_SHA:$got"; exit 4; fi; ` +
		`dst="$d/diri-cua-%s"; mv -f "$tmp" "$dst"; ln -sfn "$dst" "$d/diri-cua"; trap - EXIT; printf 'OK=%%s\n' "$dst"`,
		nonce, len(bin_bytes), art.sha256, art.build_id,
	)
	up_argv := remote_cua_ssh_base_args(host, context.temp_allocator)
	append(&up_argv, upload_cmd)
	up_out, up_rc := remote_cua_run_cmd(up_argv[:], bin_bytes, 45_000, context.temp_allocator)
	if up_rc != 0 {
		return "", fmt.tprintf("failed to upload diri-cua (%s) to %q (exit %d: %s)", plat, host, up_rc, strings.trim_space(up_out))
	}
	up_it := up_out
	for line in strings.split_lines_iterator(&up_it) {
		t := strings.trim_space(line)
		if strings.has_prefix(t, "OK=") {
			return strings.clone(strings.trim_space(t[3:]), allocator), ""
		}
	}
	if len(need_path) > 0 do return strings.clone(need_path, allocator), ""
	return "", fmt.tprintf("unexpected bootstrap output from %q: %s", host, strings.trim_space(up_out))
}

@(private = "file")
remote_peer_close :: proc(p: ^Remote_Cua_Peer) {
	if p.in_fd >= 0 { posix.close(p.in_fd); p.in_fd = -1 }
	if p.out_fd >= 0 { posix.close(p.out_fd); p.out_fd = -1 }
	if p.pid > 0 {
		_ = posix.kill(p.pid, .SIGTERM)
		status: i32
		_ = posix.waitpid(p.pid, &status, {})
		p.pid = 0
	}
	p.alive = false
	clear(&p.rx_buf)
}

@(private = "file")
remote_peer_write_line :: proc(p: ^Remote_Cua_Peer, line: string) -> bool {
	if !p.alive || p.in_fd < 0 do return false
	payload := fmt.tprintf("%s\n", line)
	data := transmute([]u8)payload
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.write(p.in_fd, raw_data(data[written:]), uint(rem))
		if n <= 0 {
			p.alive = false
			return false
		}
		written += int(n)
	}
	return true
}

@(private = "file")
remote_peer_read_line :: proc(p: ^Remote_Cua_Peer, timeout_ms: int, allocator := context.temp_allocator) -> (line: string, ok: bool) {
	if !p.alive || p.out_fd < 0 do return "", false
	t0 := time.tick_now()
	tmp: [16384]u8
	for {
		// Check buffered line first.
		for i := 0; i < len(p.rx_buf); i += 1 {
			if p.rx_buf[i] == '\n' {
				out := strings.clone(strings.trim_right(string(p.rx_buf[:i]), "\r"), allocator)
				rem := len(p.rx_buf) - (i + 1)
				if rem > 0 {
					copy(p.rx_buf[:rem], p.rx_buf[i + 1:])
				}
				resize(&p.rx_buf, rem)
				return out, true
			}
		}
		left := timeout_ms - int(time.duration_milliseconds(time.tick_since(t0)))
		if left <= 0 do return "", false
		pfd := posix.pollfd{fd = p.out_fd, events = {.IN}}
		pr := posix.poll(&pfd, 1, i32(min(left, 250)))
		if pr < 0 { p.alive = false; return "", false }
		if pr == 0 do continue
		n := posix.read(p.out_fd, raw_data(tmp[:]), len(tmp))
		if n <= 0 { p.alive = false; return "", false }
		append(&p.rx_buf, ..tmp[:int(n)])
		if len(p.rx_buf) > 32 * 1024 * 1024 {
			p.alive = false
			return "", false
		}
	}
}

@(private = "file")
remote_peer_spawn :: proc(p: ^Remote_Cua_Peer) -> (err: string) {
	remote_peer_close(p)
	rbin, berr := remote_cua_ensure_bootstrapped(p.host, context.allocator)
	if len(berr) > 0 do return berr
	delete(p.remote_bin)
	p.remote_bin = rbin

	in_p, out_p: [2]posix.FD
	if posix.pipe(&in_p) != .OK do return "pipe failed"
	if posix.pipe(&out_p) != .OK {
		posix.close(in_p[0]); posix.close(in_p[1])
		return "pipe failed"
	}

	argv := remote_cua_ssh_base_args(p.host, context.temp_allocator)
	// Fixed internally generated command; remote_bin comes from validated build_id path.
	append(&argv, fmt.tprintf("DIRI_CUA_FAST_WORKER=1 exec '%s' mcp", p.remote_bin))
	cargs := make([dynamic]cstring, 0, len(argv) + 1, context.temp_allocator)
	for a in argv do append(&cargs, strings.clone_to_cstring(a, context.temp_allocator))
	append(&cargs, nil)

	pid := posix.fork()
	if pid < 0 {
		posix.close(in_p[0]); posix.close(in_p[1]); posix.close(out_p[0]); posix.close(out_p[1])
		return "fork failed"
	}
	if pid == 0 {
		posix.close(in_p[1])
		posix.close(out_p[0])
		_ = posix.dup2(in_p[0], posix.STDIN_FILENO)
		_ = posix.dup2(out_p[1], posix.STDOUT_FILENO)
		if dn := posix.open("/dev/null", {.RDWR}); dn >= 0 {
			_ = posix.dup2(dn, posix.STDERR_FILENO)
			if dn > 2 do posix.close(dn)
		}
		posix.close(in_p[0])
		posix.close(out_p[1])
		_ = posix.execvp(cargs[0], raw_data(cargs))
		posix._exit(127)
	}
	posix.close(in_p[0])
	posix.close(out_p[1])

	p.pid = pid
	p.in_fd = in_p[1]
	p.out_fd = out_p[0]
	p.alive = true
	p.next_id = 1

	// MCP initialize handshake
	init_req := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"diri-cua-remote-proxy","version":"1"}}}`
	p.next_id = 2
	if !remote_peer_write_line(p, init_req) {
		remote_peer_close(p)
		return fmt.tprintf("remote diri-cua on %q closed during initialize", p.host)
	}
	// Skip any noisy shell banner lines before the JSON-RPC object.
	for tries := 0; tries < 20; tries += 1 {
		line, ok := remote_peer_read_line(p, 15_000, context.temp_allocator)
		if !ok {
			remote_peer_close(p)
			return fmt.tprintf("remote diri-cua on %q did not respond to initialize", p.host)
		}
		trimmed := strings.trim_space(line)
		if strings.has_prefix(trimmed, "{") && strings.contains(trimmed, `"result"`) {
			return ""
		}
	}
	remote_peer_close(p)
	return fmt.tprintf("remote diri-cua on %q produced unexpected initialize output", p.host)
}

@(private = "file")
remote_cua_get_peer :: proc(host: string) -> (peer: ^Remote_Cua_Peer, err: string) {
	for &p in g_remote_cua.peers {
		if p.host == host {
			if !p.alive {
				if serr := remote_peer_spawn(&p); len(serr) > 0 do return nil, serr
			}
			return &p, ""
		}
	}
	if len(g_remote_cua.peers) >= REMOTE_CUA_MAX_PEERS {
		remote_peer_close(&g_remote_cua.peers[0])
		delete(g_remote_cua.peers[0].host)
		delete(g_remote_cua.peers[0].remote_bin)
		delete(g_remote_cua.peers[0].rx_buf)
		ordered_remove(&g_remote_cua.peers, 0)
	}
	append(&g_remote_cua.peers, Remote_Cua_Peer{
		host   = strings.clone(host),
		in_fd  = -1,
		out_fd = -1,
	})
	p := &g_remote_cua.peers[len(g_remote_cua.peers) - 1]
	if serr := remote_peer_spawn(p); len(serr) > 0 do return nil, serr
	return p, ""
}

// Marshals an arguments JSON object while removing `host` and unwrapping `r:<host>:` from `surface`.
@(private = "file")
remote_cua_clean_args_json :: proc(host: string, args: json.Object, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	first := true
	for k, v in args {
		if k == "host" do continue
		if !first do strings.write_byte(&sb, ',')
		first = false
		write_json_string(&sb, k)
		strings.write_byte(&sb, ':')
		if k == "surface" {
			if s, ok_s := v.(json.String); ok_s {
				if h, inner, is_r := remote_cua_parse_surface(s); is_r && h == host {
					write_json_string(&sb, inner)
					continue
				}
			}
		}
		if mb, merr := json.marshal(v, allocator = context.temp_allocator); merr == nil {
			strings.write_string(&sb, string(mb))
		} else {
			strings.write_string(&sb, "null")
		}
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// Calls a tool on a remote host's `diri-cua mcp` process over `ssh -T`, automatically
// bootstrapping the remote binary on first use and rewriting surface IDs to `r:<host>:...`.
remote_cua_call :: proc(
	host: string,
	tool_name: string,
	args: json.Object,
	allocator := context.allocator,
	out_image_b64: ^string = nil,
	out_first_surface: ^string = nil,
) -> (payload: string, is_err: bool) {
	if !remote_cua_valid_host(host) {
		return fmt.aprintf("invalid remote host %q", host, allocator = allocator), true
	}
	sync.mutex_lock(&g_remote_cua.mu)
	defer sync.mutex_unlock(&g_remote_cua.mu)

	clean_args := remote_cua_clean_args_json(host, args, context.temp_allocator)

	for attempt := 0; attempt < 2; attempt += 1 {
		peer, perr := remote_cua_get_peer(host)
		if len(perr) > 0 {
			return strings.clone(perr, allocator), true
		}
		req_id := peer.next_id
		peer.next_id += 1

		req_sb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&req_sb, `{{"jsonrpc":"2.0","id":%d,"method":"tools/call","params":{{"name":`, req_id)
		write_json_string(&req_sb, tool_name)
		strings.write_string(&req_sb, `,"arguments":`)
		strings.write_string(&req_sb, clean_args)
		strings.write_string(&req_sb, "}}}")

		if !remote_peer_write_line(peer, strings.to_string(req_sb)) {
			remote_peer_close(peer)
			if attempt == 0 do continue
			return fmt.aprintf("remote host %q disconnected during %s", host, tool_name, allocator = allocator), true
		}

		timeout := tool_name == "cua_skills" || tool_name == "cua_run_task" ? 90_000 : 45_000
		line, rok := remote_peer_read_line(peer, timeout, context.temp_allocator)
		if !rok {
			remote_peer_close(peer)
			if attempt == 0 do continue
			return fmt.aprintf("remote host %q timed out during %s", host, tool_name, allocator = allocator), true
		}

		val, jerr := json.parse(transmute([]u8)line, allocator = context.temp_allocator)
		if jerr != .None {
			return fmt.aprintf("invalid response from remote host %q", host, allocator = allocator), true
		}
		root, ok_r := val.(json.Object)
		if !ok_r do return fmt.aprintf("unexpected response from remote host %q", host, allocator = allocator), true
		res_v, has_res := root["result"]
		if !has_res {
			return fmt.aprintf("remote error from %q: %s", host, line, allocator = allocator), true
		}
		res, ok_res := res_v.(json.Object)
		if !ok_res do return fmt.aprintf("unexpected result from %q", host, allocator = allocator), true

		r_err := jbool(res, "isError", false)
		txt_sb := strings.builder_make(context.temp_allocator)
		if cv, has_c := res["content"]; has_c {
			if carr, ok_c := cv.(json.Array); ok_c {
				for item in carr {
					cobj := item.(json.Object) or_continue
					ctype := jstr(cobj, "type")
					if ctype == "text" {
						strings.write_string(&txt_sb, jstr(cobj, "text"))
					} else if ctype == "image" && out_image_b64 != nil {
						data := jstr(cobj, "data")
						if len(data) > 0 do out_image_b64^ = strings.clone(data, allocator)
					}
				}
			}
		}

		rewritten, first_sid := remote_cua_rewrite_surfaces(host, strings.to_string(txt_sb), allocator)
		if out_first_surface != nil && len(first_sid) > 0 {
			out_first_surface^ = first_sid
		} else {
			delete(first_sid, allocator)
		}
		return rewritten, r_err
	}
	return fmt.aprintf("remote call %s to %q failed", tool_name, host, allocator = allocator), true
}

// Captures a raw base64 JPEG screenshot of a remote `r:<host>:<inner>` surface (used by local cua_record).
remote_cua_capture_screenshot_b64 :: proc(surface: string, allocator := context.temp_allocator) -> (b64: string, ok: bool) {
	host, inner, is_r := remote_cua_parse_surface(surface)
	if !is_r do return "", false
	args := make(json.Object, 4, context.temp_allocator)
	args["surface"] = inner
	args["mode"] = "screenshot"
	img := ""
	_, is_err := remote_cua_call(host, "cua_observe", args, context.temp_allocator, &img, nil)
	if is_err || len(img) == 0 do return "", false
	return strings.clone(img, allocator), true
}

remote_cua_shutdown_all :: proc() {
	sync.mutex_lock(&g_remote_cua.mu)
	defer sync.mutex_unlock(&g_remote_cua.mu)
	for &p in g_remote_cua.peers {
		remote_peer_close(&p)
		delete(p.host)
		delete(p.remote_bin)
		delete(p.rx_buf)
	}
	delete(g_remote_cua.peers)
	g_remote_cua.peers = nil
}
