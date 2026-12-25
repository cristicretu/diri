package diri

// ═════════════════════════════════════════════════════════════════════════════
// LOCAL SANDBOXES (Apple Container & Tart VM)
//
// Local-first Apple Silicon isolation targets alongside Local and New worktree
// checkouts:
//   - Apple Container (`container` CLI): lightweight Linux microVM containers
//     via Apple's Virtualization framework.
//   - Tart (`tart` CLI): full macOS / Linux Virtualization VMs cloned from a
//     base template and reclaimed automatically on session archive.
//
// Security invariants:
//   - Never construct commands by concatenating shell strings. Every runtime
//     invocation builds a structured argv slice and direct-execs `container`,
//     `tart`, or `git`.
//   - Validate all image names, VM template names, sandbox IDs, memory specs,
//     and mount paths (reject `..`, control chars, shell metacharacters,
//     leading `-` flags, and `:` in mount paths).
//   - Persist `~/.diri-odin/sandboxes.json` atomically with `0600` permissions.
//   - Never run `sudo`, auto-install packages, or mutate host services.
//   - Cross-platform safe: compiles cleanly on Linux and Windows with
//     `sandbox_platform_supported() == false`.
// ═════════════════════════════════════════════════════════════════════════════

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "../sysport/posix"

SANDBOX_CONFIG_VERSION :: 1
SANDBOX_ID_PREFIX      :: "diri-sb-"
SANDBOX_MAX_PROFILES   :: 32
SANDBOX_MAX_INSTANCES  :: 64
SANDBOX_DEFAULT_CPUS   :: 4
SANDBOX_DEFAULT_MEM    :: "4G"

Sandbox_Runtime :: enum u8 {
	Apple_Container,
	Tart_VM,
}

SANDBOX_RUNTIME_COUNT :: 2

Sandbox_Runtime_Status :: struct {
	runtime:   Sandbox_Runtime,
	installed: bool,
	bin_path:  string,
	version:   string,
	probed:    bool,
}

Sandbox_Tart_Image :: struct {
	source: string,
	name:   string,
	size:   string,
	state:  string,
}

Sandbox_Profile :: struct {
	id:            string,
	name:          string,
	runtime:       Sandbox_Runtime,
	image:         string, // OCI image ("ubuntu:24.04") or Tart VM template ("macos-sequoia-base")
	cpus:          int,
	memory:        string, // e.g. "4G", "8G", "2048M"
	allow_network: bool,
	auto_cleanup:  bool,
}

Sandbox_Instance :: struct {
	sandbox_id:   string, // "diri-sb-<hex>"
	session_id:   string, // Diri session / thread ID
	profile_id:   string,
	profile_name: string,
	runtime:      Sandbox_Runtime,
	image:        string,
	worktree_dir: string, // Backing isolated git worktree under ~/.diri-odin/worktrees/
	repo_path:    string, // Owning git repository path
	branch:       string, // Base or checkout branch label
	created_at:   i64,
	running:      bool,
}

Sandbox_Config :: struct {
	version:          int,
	selected_profile: string,
	auto_cleanup:     bool,
	profiles:         [dynamic]Sandbox_Profile,
	instances:        [dynamic]Sandbox_Instance,
	allocator:        runtime.Allocator,
}

Sandbox_Global :: struct {
	mu:               sync.Mutex,
	loaded:           bool,
	probing:          bool,
	probed_at:        time.Tick,
	cfg:              Sandbox_Config,
	statuses:         [Sandbox_Runtime]Sandbox_Runtime_Status,
	tart_images:      [dynamic]Sandbox_Tart_Image,
	no_persist:       bool, // tests: do not hit disk
}

g_sandbox: Sandbox_Global

// Optional test hook: 0 = real platform check, 1 = force supported, -1 = force unsupported.
g_sandbox_platform_override: int

// ── Platform & provider metadata ─────────────────────────────────────────────

sandbox_platform_supported :: proc() -> bool {
	if g_sandbox_platform_override > 0 do return true
	if g_sandbox_platform_override < 0 do return false
	when ODIN_OS == .Darwin && ODIN_ARCH == .arm64 {
		return true
	} else {
		return false
	}
}

sandbox_runtime_name :: proc(rt: Sandbox_Runtime) -> string {
	switch rt {
	case .Apple_Container: return "Apple Container"
	case .Tart_VM:         return "Tart"
	}
	return "Apple Container"
}

sandbox_runtime_key :: proc(rt: Sandbox_Runtime) -> string {
	switch rt {
	case .Apple_Container: return "apple_container"
	case .Tart_VM:         return "tart"
	}
	return "apple_container"
}

sandbox_runtime_from_key :: proc(s: string) -> (Sandbox_Runtime, bool) {
	switch strings.trim_space(s) {
	case "apple_container", "container": return .Apple_Container, true
	case "tart", "tart_vm":              return .Tart_VM, true
	}
	return .Apple_Container, false
}

sandbox_runtime_bin_name :: proc(rt: Sandbox_Runtime) -> string {
	switch rt {
	case .Apple_Container: return "container"
	case .Tart_VM:         return "tart"
	}
	return "container"
}

sandbox_runtime_env_override :: proc(rt: Sandbox_Runtime) -> string {
	switch rt {
	case .Apple_Container: return "DIRI_CONTAINER_BIN"
	case .Tart_VM:         return "DIRI_TART_BIN"
	}
	return "DIRI_CONTAINER_BIN"
}

sandbox_runtime_install_cmd :: proc(rt: Sandbox_Runtime) -> string {
	switch rt {
	case .Apple_Container: return "brew install --cask container"
	case .Tart_VM:         return "brew install cirruslabs/cli/tart"
	}
	return "brew install --cask container"
}

// ── Strict input validation (zero flag / path / shell injection) ─────────────

sandbox_has_shell_meta_or_ctrl :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		b := s[i]
		if b < 0x20 || b == 0x7F do return true
		switch b {
		case ';', '&', '|', '$', '`', '(', ')', '<', '>', '\\', '"', '\'', '*', '?', '[', ']', '{', '}', '!', '~', '#':
			return true
		}
	}
	return false
}

sandbox_is_valid_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 64 do return false
	if id[0] == '-' || id[0] == '.' do return false
	if strings.contains(id, "..") do return false
	for i in 0 ..< len(id) {
		b := id[i]
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.'
		if !ok do return false
	}
	return true
}

sandbox_is_valid_image :: proc(img: string) -> bool {
	if len(img) == 0 || len(img) > 256 do return false
	if img[0] == '-' || img[0] == '/' || img[len(img) - 1] == '/' || img[0] == ':' || img[len(img) - 1] == ':' do return false
	if strings.contains(img, "..") || strings.contains(img, "//") do return false
	if sandbox_has_shell_meta_or_ctrl(img) do return false
	for i in 0 ..< len(img) {
		b := img[i]
		if b == ' ' || b == '\t' do return false
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') ||
			b == '.' || b == '_' || b == '-' || b == '/' || b == ':' || b == '@'
		if !ok do return false
	}
	return true
}

sandbox_is_valid_profile_name :: proc(name: string) -> bool {
	tr := strings.trim_space(name)
	if len(tr) == 0 || len(tr) > 64 do return false
	for i in 0 ..< len(tr) {
		b := tr[i]
		if b < 0x20 || b == 0x7F do return false
	}
	return true
}

sandbox_is_valid_mount_path :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > 1024 do return false
	if path[0] != '/' do return false // must be an absolute POSIX path; also rejects leading '-'
	if sandbox_has_shell_meta_or_ctrl(path) do return false
	// ':' separates host:guest in both `container -v` and `tart --dir=name:path`.
	if strings.index_byte(path, ':') >= 0 do return false
	// Reject any `..` path segment.
	rest := path
	for seg in strings.split_iterator(&rest, "/") {
		if seg == ".." do return false
	}
	return true
}

sandbox_is_valid_cpus :: proc(cpus: int) -> bool {
	return cpus >= 1 && cpus <= 64
}

sandbox_is_valid_memory :: proc(mem: string) -> bool {
	if len(mem) < 2 || len(mem) > 16 do return false
	if mem[0] < '1' || mem[0] > '9' do return false
	i := 0
	for i < len(mem) && mem[i] >= '0' && mem[i] <= '9' {
		i += 1
	}
	if i == 0 || i >= len(mem) do return false
	unit := mem[i:]
	switch unit {
	case "M", "m", "MB", "MiB", "G", "g", "GB", "GiB":
		return true
	}
	return false
}

// Converts a validated memory string (e.g. "4G", "2048M") to megabytes for `tart set --memory`.
sandbox_memory_to_mb :: proc(mem: string) -> (int, bool) {
	if !sandbox_is_valid_memory(mem) do return 0, false
	i := 0
	for i < len(mem) && mem[i] >= '0' && mem[i] <= '9' do i += 1
	val, ok := strconv.parse_int(mem[:i], 10)
	if !ok || val <= 0 do return 0, false
	u := mem[i]
	if u == 'G' || u == 'g' {
		if val > 512 do return 0, false
		return val * 1024, true
	}
	if val < 256 || val > 524288 do return 0, false
	return val, true
}

sandbox_is_valid_agent_argv :: proc(argv: []string) -> bool {
	if len(argv) == 0 do return false
	if len(argv[0]) == 0 do return false
	for a in argv {
		for i in 0 ..< len(a) {
			if a[i] == 0 do return false
		}
	}
	return true
}

sandbox_new_id :: proc(allocator := context.allocator) -> string {
	b: [4]u8
	crypto.rand_bytes(b[:])
	return fmt.aprintf("%s%02x%02x%02x%02x", SANDBOX_ID_PREFIX, b[0], b[1], b[2], b[3], allocator = allocator)
}

sandbox_new_profile_id :: proc(allocator := context.allocator) -> string {
	b: [4]u8
	crypto.rand_bytes(b[:])
	return fmt.aprintf("sb-p-%02x%02x%02x%02x", b[0], b[1], b[2], b[3], allocator = allocator)
}

// ── Binary discovery & runtime probing (direct-exec only) ────────────────────

@(private = "file")
sandbox_is_exec_file :: proc(path: string) -> bool {
	if len(path) == 0 || path[0] == '-' do return false
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil || fi.type != .Regular do return false
	when ODIN_OS == .Windows {
		return true
	} else {
		return posix.access(strings.clone_to_cstring(path, context.temp_allocator), {.X_OK}) == .OK
	}
}

// Discovers the runtime CLI binary. When DIRI_CONTAINER_BIN or DIRI_TART_BIN is
// set in the environment, it is authoritative (an empty or non-executable value
// reports not installed, giving tests deterministic control regardless of host).
sandbox_find_bin :: proc(rt: Sandbox_Runtime, allocator := context.allocator) -> string {
	if !sandbox_platform_supported() do return ""
	env_key := sandbox_runtime_env_override(rt)
	if val, set := os.lookup_env(env_key, context.temp_allocator); set {
		tr := strings.trim_space(val)
		if len(tr) == 0 || !sandbox_is_exec_file(tr) do return ""
		return strings.clone(tr, allocator)
	}
	bin_name := sandbox_runtime_bin_name(rt)
	if found := workspace_find_bin(bin_name); len(found) > 0 && sandbox_is_exec_file(found) {
		return strings.clone(found, allocator)
	}
	// Standard Apple Silicon Homebrew / pkg install paths when PATH is minimal.
	cands: []string
	switch rt {
	case .Apple_Container:
		cands = {"/usr/local/bin/container", "/opt/homebrew/bin/container", "/usr/bin/container"}
	case .Tart_VM:
		cands = {"/opt/homebrew/bin/tart", "/usr/local/bin/tart"}
	}
	for c in cands {
		if sandbox_is_exec_file(c) do return strings.clone(c, allocator)
	}
	return ""
}

// Extracts a concise version string (e.g. "0.4.1" or "2.24.0") from CLI --version output.
sandbox_parse_version :: proc(raw: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return ""
	// Only inspect the first non-empty line.
	first := trimmed
	if nl := strings.index_byte(first, '\n'); nl >= 0 do first = strings.trim_space(first[:nl])
	// Look for a semver-like token (digits + '.' + digits).
	for tok in strings.fields(first, context.temp_allocator) {
		clean := strings.trim_prefix(tok, "v")
		clean = strings.trim_right(clean, ",;)")
		clean = strings.trim_left(clean, "(")
		if len(clean) >= 3 && clean[0] >= '0' && clean[0] <= '9' && strings.index_byte(clean, '.') > 0 {
			ok := true
			for i in 0 ..< len(clean) {
				b := clean[i]
				if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '.' || b == '-' || b == '+') {
					ok = false
					break
				}
			}
			if ok do return strings.clone(clean, allocator)
		}
	}
	if len(first) > 32 do first = first[:32]
	return strings.clone(first, allocator)
}

sandbox_status_destroy :: proc(st: ^Sandbox_Runtime_Status, allocator := context.allocator) {
	delete(st.bin_path, allocator)
	delete(st.version, allocator)
	st.bin_path = ""
	st.version = ""
	st.installed = false
	st.probed = false
}

sandbox_probe_runtime :: proc(rt: Sandbox_Runtime, allocator := context.allocator) -> Sandbox_Runtime_Status {
	st := Sandbox_Runtime_Status{runtime = rt, probed = true}
	if !sandbox_platform_supported() do return st
	bin := sandbox_find_bin(rt, allocator)
	if len(bin) == 0 do return st
	st.bin_path = bin
	st.installed = true
	pstate, so, se, err := proc_exec(os.Process_Desc{command = {bin, "--version"}}, context.temp_allocator)
	if err == nil && pstate.exited && pstate.exit_code == 0 {
		out := len(strings.trim_space(string(so))) > 0 ? string(so) : string(se)
		st.version = sandbox_parse_version(out, allocator)
	}
	return st
}

// ── Tart image list parsing (JSON and tabular) ───────────────────────────────

sandbox_tart_image_destroy :: proc(img: ^Sandbox_Tart_Image, allocator := context.allocator) {
	delete(img.source, allocator)
	delete(img.name, allocator)
	delete(img.size, allocator)
	delete(img.state, allocator)
	img^ = {}
}

sandbox_tart_images_destroy :: proc(imgs: ^[dynamic]Sandbox_Tart_Image, allocator := context.allocator) {
	for &img in imgs do sandbox_tart_image_destroy(&img, allocator)
	delete(imgs^)
	imgs^ = {}
}

// Parses output from `tart list --format json` or tabular `tart list`.
sandbox_tart_list_parse :: proc(raw: string, allocator := context.allocator) -> [dynamic]Sandbox_Tart_Image {
	out := make([dynamic]Sandbox_Tart_Image, 0, 8, allocator)
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return out

	// 1. JSON array format (`tart list --format json`)
	if trimmed[0] == '[' {
		v, err := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
		if err == .None {
			if arr, ok := v.(json.Array); ok {
				for item in arr {
					o := item.(json.Object) or_continue
					name := json_obj_str(o, "Name", "")
					if len(name) == 0 do name = json_obj_str(o, "name", "")
					if !sandbox_is_valid_image(name) do continue
					src := json_obj_str(o, "Source", "")
					if len(src) == 0 do src = json_obj_str(o, "source", "local")
					state := json_obj_str(o, "State", "")
					if len(state) == 0 do state = json_obj_str(o, "state", "stopped")
					size := json_obj_str(o, "Size", "")
					if len(size) == 0 {
						if sz := json_obj_int(o, "Size", 0); sz > 0 do size = fmt.tprintf("%dG", sz)
					}
					append(&out, Sandbox_Tart_Image{
						source = strings.clone(src, allocator),
						name   = strings.clone(name, allocator),
						size   = strings.clone(size, allocator),
						state  = strings.clone(strings.to_lower(state, context.temp_allocator), allocator),
					})
				}
				return out
			}
		}
	}

	// 2. Tabular format (`Source  Name  Disk  Size  State`)
	rest := trimmed
	for line in strings.split_lines_iterator(&rest) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) < 2 do continue
		first_low := strings.to_lower(f[0], context.temp_allocator)
		if first_low == "source" || strings.has_prefix(f[0], "---") do continue
		src := f[0]
		name := f[1]
		if !sandbox_is_valid_image(name) do continue
		state := len(f) >= 3 ? strings.to_lower(f[len(f) - 1], context.temp_allocator) : "stopped"
		size := ""
		if len(f) >= 4 do size = f[2]
		append(&out, Sandbox_Tart_Image{
			source = strings.clone(src, allocator),
			name   = strings.clone(name, allocator),
			size   = strings.clone(size, allocator),
			state  = strings.clone(state, allocator),
		})
	}
	return out
}

sandbox_tart_list :: proc(bin: string, allocator := context.allocator) -> ([dynamic]Sandbox_Tart_Image, bool) {
	if len(bin) == 0 || !sandbox_is_exec_file(bin) do return {}, false
	st, so, _, err := proc_exec(os.Process_Desc{command = {bin, "list", "--format", "json"}}, context.temp_allocator)
	if err == nil && st.exited && st.exit_code == 0 && len(strings.trim_space(string(so))) > 0 {
		return sandbox_tart_list_parse(string(so), allocator), true
	}
	st2, so2, _, err2 := proc_exec(os.Process_Desc{command = {bin, "list"}}, context.temp_allocator)
	if err2 == nil && st2.exited && st2.exit_code == 0 {
		return sandbox_tart_list_parse(string(so2), allocator), true
	}
	return {}, false
}

// Parses running Diri sandbox IDs (`diri-sb-*`) from `container list` (JSON or table).
sandbox_container_list_parse :: proc(raw: string, allocator := context.allocator) -> [dynamic]string {
	out := make([dynamic]string, 0, 8, allocator)
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return out

	if trimmed[0] == '[' {
		v, err := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator)
		if err == .None {
			if arr, ok := v.(json.Array); ok {
				for item in arr {
					o := item.(json.Object) or_continue
					id := ""
					if cfg, cok := o["configuration"].(json.Object); cok {
						id = json_obj_str(cfg, "id", "")
					}
					if len(id) == 0 do id = json_obj_str(o, "id", "")
					if len(id) == 0 do id = json_obj_str(o, "name", "")
					if strings.has_prefix(id, SANDBOX_ID_PREFIX) && sandbox_is_valid_id(id) {
						append(&out, strings.clone(id, allocator))
					}
				}
				return out
			}
		}
	}

	rest := trimmed
	for line in strings.split_lines_iterator(&rest) {
		f := strings.fields(line, context.temp_allocator)
		if len(f) == 0 do continue
		if strings.has_prefix(f[0], SANDBOX_ID_PREFIX) && sandbox_is_valid_id(f[0]) {
			append(&out, strings.clone(f[0], allocator))
		}
	}
	return out
}

// ── Exact direct-exec argv builders (NEVER shell-concatenated) ───────────────

sandbox_argv_free :: proc(argv: []string, allocator := context.allocator) {
	for a in argv do delete(a, allocator)
	delete(argv, allocator)
}

// Builds:
//   container run --rm -i --name <sandbox_id> --cpus <n> --memory <mem>
//     [--network none] -v <host_dir>:/workspace -w /workspace <image> <agent_argv...>
sandbox_build_container_run_argv :: proc(
	bin, sandbox_id, host_dir: string,
	profile: ^Sandbox_Profile,
	agent_argv: []string,
	allocator := context.allocator,
) -> ([]string, bool) {
	if profile == nil || len(bin) == 0 || bin[0] == '-' do return nil, false
	if !sandbox_is_valid_id(sandbox_id) do return nil, false
	if !sandbox_is_valid_mount_path(host_dir) do return nil, false
	if !sandbox_is_valid_image(profile.image) do return nil, false
	if !sandbox_is_valid_cpus(profile.cpus) do return nil, false
	if !sandbox_is_valid_memory(profile.memory) do return nil, false
	if !sandbox_is_valid_agent_argv(agent_argv) do return nil, false

	out := make([dynamic]string, 0, 18 + len(agent_argv), allocator)
	append(&out, strings.clone(bin, allocator))
	append(&out, strings.clone("run", allocator))
	append(&out, strings.clone("--rm", allocator))
	append(&out, strings.clone("-i", allocator))
	append(&out, strings.clone("--name", allocator))
	append(&out, strings.clone(sandbox_id, allocator))
	append(&out, strings.clone("--cpus", allocator))
	append(&out, fmt.aprintf("%d", profile.cpus, allocator = allocator))
	append(&out, strings.clone("--memory", allocator))
	append(&out, strings.clone(profile.memory, allocator))
	if !profile.allow_network {
		append(&out, strings.clone("--network", allocator))
		append(&out, strings.clone("none", allocator))
	}
	append(&out, strings.clone("-v", allocator))
	append(&out, fmt.aprintf("%s:/workspace", host_dir, allocator = allocator))
	append(&out, strings.clone("-w", allocator))
	append(&out, strings.clone("/workspace", allocator))
	append(&out, strings.clone(profile.image, allocator))
	for a in agent_argv {
		append(&out, strings.clone(a, allocator))
	}
	return out[:], true
}

sandbox_build_container_stop_argv :: proc(bin, sandbox_id: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) do return nil, false
	out := make([]string, 3, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("stop", allocator)
	out[2] = strings.clone(sandbox_id, allocator)
	return out, true
}

sandbox_build_container_rm_argv :: proc(bin, sandbox_id: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) do return nil, false
	out := make([]string, 4, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("rm", allocator)
	out[2] = strings.clone("--force", allocator)
	out[3] = strings.clone(sandbox_id, allocator)
	return out, true
}

// Tart VM lifecycle argv builders:
//   1. tart clone <template> <sandbox_id>
//   2. tart set <sandbox_id> --cpu <n> --memory <mb>
//   3. tart run --no-graphics --dir=workspace:<host_dir> <sandbox_id>
//   4. tart exec <sandbox_id> <agent_argv...>
//   5. tart stop <sandbox_id>
//   6. tart delete <sandbox_id>
sandbox_build_tart_clone_argv :: proc(bin, template, sandbox_id: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_image(template) || !sandbox_is_valid_id(sandbox_id) do return nil, false
	out := make([]string, 4, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("clone", allocator)
	out[2] = strings.clone(template, allocator)
	out[3] = strings.clone(sandbox_id, allocator)
	return out, true
}

sandbox_build_tart_set_argv :: proc(bin, sandbox_id: string, cpus: int, memory: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) || !sandbox_is_valid_cpus(cpus) do return nil, false
	mb, ok := sandbox_memory_to_mb(memory)
	if !ok do return nil, false
	out := make([]string, 7, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("set", allocator)
	out[2] = strings.clone(sandbox_id, allocator)
	out[3] = strings.clone("--cpu", allocator)
	out[4] = fmt.aprintf("%d", cpus, allocator = allocator)
	out[5] = strings.clone("--memory", allocator)
	out[6] = fmt.aprintf("%d", mb, allocator = allocator)
	return out, true
}

sandbox_build_tart_run_argv :: proc(bin, sandbox_id, host_dir: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) || !sandbox_is_valid_mount_path(host_dir) do return nil, false
	out := make([]string, 5, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("run", allocator)
	out[2] = strings.clone("--no-graphics", allocator)
	out[3] = fmt.aprintf("--dir=workspace:%s", host_dir, allocator = allocator)
	out[4] = strings.clone(sandbox_id, allocator)
	return out, true
}

sandbox_build_tart_exec_argv :: proc(bin, sandbox_id: string, agent_argv: []string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) || !sandbox_is_valid_agent_argv(agent_argv) do return nil, false
	out := make([dynamic]string, 0, 3 + len(agent_argv), allocator)
	append(&out, strings.clone(bin, allocator))
	append(&out, strings.clone("exec", allocator))
	append(&out, strings.clone(sandbox_id, allocator))
	for a in agent_argv do append(&out, strings.clone(a, allocator))
	return out[:], true
}

sandbox_build_tart_stop_argv :: proc(bin, sandbox_id: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) do return nil, false
	out := make([]string, 3, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("stop", allocator)
	out[2] = strings.clone(sandbox_id, allocator)
	return out, true
}

sandbox_build_tart_delete_argv :: proc(bin, sandbox_id: string, allocator := context.allocator) -> ([]string, bool) {
	if len(bin) == 0 || bin[0] == '-' || !sandbox_is_valid_id(sandbox_id) do return nil, false
	out := make([]string, 3, allocator)
	out[0] = strings.clone(bin, allocator)
	out[1] = strings.clone("delete", allocator)
	out[2] = strings.clone(sandbox_id, allocator)
	return out, true
}

// Unified launcher argv builder for a session targeting a Sandbox profile.
sandbox_build_launch_argv :: proc(
	bin, sandbox_id, host_dir: string,
	profile: ^Sandbox_Profile,
	agent_argv: []string,
	allocator := context.allocator,
) -> ([]string, bool) {
	if profile == nil do return nil, false
	switch profile.runtime {
	case .Apple_Container:
		return sandbox_build_container_run_argv(bin, sandbox_id, host_dir, profile, agent_argv, allocator)
	case .Tart_VM:
		return sandbox_build_tart_exec_argv(bin, sandbox_id, agent_argv, allocator)
	}
	return nil, false
}

// Inner command argv for a TUI agent / shell inside a sandbox.
sandbox_agent_argv_for_tui :: proc(agent: Tui_Agent_Kind, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, 2, allocator)
	switch agent {
	case .Shell, .Generic:
		append(&out, strings.clone("/bin/sh", allocator))
	case .Gemini:
		append(&out, strings.clone("agy", allocator))
	case .Claude, .Codex, .Pi, .OpenCode, .Cursor, .Amp, .Antigravity,
	     .Aider, .Cline, .Copilot, .Devin, .Droid, .Grok, .Hermes,
	     .Kilo, .Kimi, .Kiro, .Maki, .Qoder:
		bin := term_manifest_binary(agent)
		if len(bin) > 0 {
			append(&out, strings.clone(string(bin), allocator))
		} else {
			append(&out, strings.clone("/bin/sh", allocator))
		}
	}
	return out[:]
}

// Prepares a Tart VM clone and boots it headless with the shared workspace directory.
sandbox_prepare_tart_vm :: proc(bin, sandbox_id, host_dir: string, profile: ^Sandbox_Profile) -> bool {
	if profile == nil || profile.runtime != .Tart_VM do return false
	clone_argv, ok1 := sandbox_build_tart_clone_argv(bin, profile.image, sandbox_id, context.temp_allocator)
	if !ok1 do return false
	st1, _, _, err1 := proc_exec(os.Process_Desc{command = clone_argv}, context.temp_allocator)
	if err1 != nil || !st1.exited || st1.exit_code != 0 do return false

	if set_argv, ok2 := sandbox_build_tart_set_argv(bin, sandbox_id, profile.cpus, profile.memory, context.temp_allocator); ok2 {
		_, _, _, _ = proc_exec(os.Process_Desc{command = set_argv}, context.temp_allocator)
	}

	run_argv, ok3 := sandbox_build_tart_run_argv(bin, sandbox_id, host_dir, context.temp_allocator)
	if !ok3 do return false
	_, err3 := proc_start(os.Process_Desc{command = run_argv}, own_group = true)
	return err3 == nil
}

// ── Config persistence (~/.diri-odin/sandboxes.json, atomic 0600) ────────────

sandbox_config_path :: proc(allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s/sandboxes.json", diri_data_dir(context.temp_allocator), allocator = allocator)
}

sandbox_profile_destroy :: proc(p: ^Sandbox_Profile, allocator := context.allocator) {
	delete(p.id, allocator)
	delete(p.name, allocator)
	delete(p.image, allocator)
	delete(p.memory, allocator)
	p^ = {}
}

sandbox_instance_destroy :: proc(inst: ^Sandbox_Instance, allocator := context.allocator) {
	delete(inst.sandbox_id, allocator)
	delete(inst.session_id, allocator)
	delete(inst.profile_id, allocator)
	delete(inst.profile_name, allocator)
	delete(inst.image, allocator)
	delete(inst.worktree_dir, allocator)
	delete(inst.repo_path, allocator)
	delete(inst.branch, allocator)
	inst^ = {}
}

sandbox_config_destroy :: proc(cfg: ^Sandbox_Config) {
	a := cfg.allocator.procedure != nil ? cfg.allocator : context.allocator
	delete(cfg.selected_profile, a)
	for &p in cfg.profiles do sandbox_profile_destroy(&p, a)
	delete(cfg.profiles)
	for &inst in cfg.instances do sandbox_instance_destroy(&inst, a)
	delete(cfg.instances)
	cfg^ = {}
}

sandbox_config_seed_defaults :: proc(cfg: ^Sandbox_Config, allocator := context.allocator) {
	a := allocator.procedure != nil ? allocator : context.allocator
	cfg.version = SANDBOX_CONFIG_VERSION
	cfg.auto_cleanup = true
	cfg.allocator = a
	if cfg.profiles == nil do cfg.profiles = make([dynamic]Sandbox_Profile, 0, 8, a)
	if cfg.instances == nil do cfg.instances = make([dynamic]Sandbox_Instance, 0, 8, a)
	if len(cfg.profiles) == 0 {
		append(&cfg.profiles, Sandbox_Profile{
			id            = strings.clone("default-container", a),
			name          = strings.clone("Ubuntu 24.04", a),
			runtime       = .Apple_Container,
			image         = strings.clone("ubuntu:24.04", a),
			cpus          = 4,
			memory        = strings.clone("4G", a),
			allow_network = true,
			auto_cleanup  = true,
		})
		append(&cfg.profiles, Sandbox_Profile{
			id            = strings.clone("default-node", a),
			name          = strings.clone("Node 22", a),
			runtime       = .Apple_Container,
			image         = strings.clone("node:22", a),
			cpus          = 4,
			memory        = strings.clone("4G", a),
			allow_network = true,
			auto_cleanup  = true,
		})
		append(&cfg.profiles, Sandbox_Profile{
			id            = strings.clone("default-tart", a),
			name          = strings.clone("macOS Sequoia", a),
			runtime       = .Tart_VM,
			image         = strings.clone("macos-sequoia-base", a),
			cpus          = 4,
			memory        = strings.clone("8G", a),
			allow_network = true,
			auto_cleanup  = true,
		})
	}
	if len(cfg.selected_profile) == 0 && len(cfg.profiles) > 0 {
		cfg.selected_profile = strings.clone(cfg.profiles[0].id, a)
	}
}

sandbox_config_write_json :: proc(sb: ^strings.Builder, cfg: ^Sandbox_Config) {
	strings.write_string(sb, `{"version":1,"selected_profile":`)
	json_write_str(sb, cfg.selected_profile)
	fmt.sbprintf(sb, `,"auto_cleanup":%v,"profiles":[`, cfg.auto_cleanup)
	for p, i in cfg.profiles {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"id":`)
		json_write_str(sb, p.id)
		strings.write_string(sb, `,"name":`)
		json_write_str(sb, p.name)
		strings.write_string(sb, `,"runtime":`)
		json_write_str(sb, sandbox_runtime_key(p.runtime))
		strings.write_string(sb, `,"image":`)
		json_write_str(sb, p.image)
		fmt.sbprintf(sb, `,"cpus":%d,"memory":`, clamp(p.cpus, 1, 64))
		json_write_str(sb, p.memory)
		fmt.sbprintf(sb, `,"allow_network":%v,"auto_cleanup":%v}`, p.allow_network, p.auto_cleanup)
	}
	strings.write_string(sb, `],"instances":[`)
	for inst, i in cfg.instances {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"sandbox_id":`)
		json_write_str(sb, inst.sandbox_id)
		strings.write_string(sb, `,"session_id":`)
		json_write_str(sb, inst.session_id)
		strings.write_string(sb, `,"profile_id":`)
		json_write_str(sb, inst.profile_id)
		strings.write_string(sb, `,"profile_name":`)
		json_write_str(sb, inst.profile_name)
		strings.write_string(sb, `,"runtime":`)
		json_write_str(sb, sandbox_runtime_key(inst.runtime))
		strings.write_string(sb, `,"image":`)
		json_write_str(sb, inst.image)
		strings.write_string(sb, `,"worktree_dir":`)
		json_write_str(sb, inst.worktree_dir)
		strings.write_string(sb, `,"repo_path":`)
		json_write_str(sb, inst.repo_path)
		strings.write_string(sb, `,"branch":`)
		json_write_str(sb, inst.branch)
		fmt.sbprintf(sb, `,"created_at":%d,"running":%v}`, inst.created_at, inst.running)
	}
	strings.write_string(sb, "]}")
}

sandbox_config_parse :: proc(data: string, cfg: ^Sandbox_Config, allocator := context.allocator) {
	a := allocator.procedure != nil ? allocator : context.allocator
	sandbox_config_destroy(cfg)
	cfg.version = SANDBOX_CONFIG_VERSION
	cfg.auto_cleanup = true
	cfg.allocator = a
	cfg.profiles = make([dynamic]Sandbox_Profile, 0, 8, a)
	cfg.instances = make([dynamic]Sandbox_Instance, 0, 8, a)

	v, err := json.parse(transmute([]u8)data, allocator = context.temp_allocator)
	if err != .None {
		sandbox_config_seed_defaults(cfg, a)
		return
	}
	o, ok := v.(json.Object)
	if !ok {
		sandbox_config_seed_defaults(cfg, a)
		return
	}
	cfg.version = json_obj_int(o, "version", SANDBOX_CONFIG_VERSION)
	cfg.auto_cleanup = json_obj_bool(o, "auto_cleanup", true)
	sel := json_obj_str(o, "selected_profile", "")
	if len(sel) > 0 && sandbox_is_valid_id(sel) {
		cfg.selected_profile = strings.clone(sel, a)
	}

	if arr, pok := o["profiles"].(json.Array); pok {
		for item in arr {
			if len(cfg.profiles) >= SANDBOX_MAX_PROFILES do break
			po := item.(json.Object) or_continue
			id := json_obj_str(po, "id", "")
			name := strings.trim_space(json_obj_str(po, "name", ""))
			img := strings.trim_space(json_obj_str(po, "image", ""))
			rt, rtok := sandbox_runtime_from_key(json_obj_str(po, "runtime", ""))
			if !rtok || !sandbox_is_valid_id(id) || !sandbox_is_valid_profile_name(name) || !sandbox_is_valid_image(img) do continue
			cpus := json_obj_int(po, "cpus", SANDBOX_DEFAULT_CPUS)
			if !sandbox_is_valid_cpus(cpus) do cpus = SANDBOX_DEFAULT_CPUS
			mem := strings.trim_space(json_obj_str(po, "memory", SANDBOX_DEFAULT_MEM))
			if !sandbox_is_valid_memory(mem) do mem = SANDBOX_DEFAULT_MEM
			append(&cfg.profiles, Sandbox_Profile{
				id            = strings.clone(id, a),
				name          = strings.clone(name, a),
				runtime       = rt,
				image         = strings.clone(img, a),
				cpus          = cpus,
				memory        = strings.clone(mem, a),
				allow_network = json_obj_bool(po, "allow_network", true),
				auto_cleanup  = json_obj_bool(po, "auto_cleanup", cfg.auto_cleanup),
			})
		}
	}

	if arr, iok := o["instances"].(json.Array); iok {
		for item in arr {
			if len(cfg.instances) >= SANDBOX_MAX_INSTANCES do break
			io := item.(json.Object) or_continue
			sid := json_obj_str(io, "sandbox_id", "")
			rt, rtok := sandbox_runtime_from_key(json_obj_str(io, "runtime", ""))
			if !rtok || !sandbox_is_valid_id(sid) do continue
			wt := json_obj_str(io, "worktree_dir", "")
			if len(wt) > 0 && !sandbox_is_valid_mount_path(wt) do wt = ""
			rp := json_obj_str(io, "repo_path", "")
			if len(rp) > 0 && !sandbox_is_valid_mount_path(rp) do rp = ""
			append(&cfg.instances, Sandbox_Instance{
				sandbox_id   = strings.clone(sid, a),
				session_id   = strings.clone(json_obj_str(io, "session_id", ""), a),
				profile_id   = strings.clone(json_obj_str(io, "profile_id", ""), a),
				profile_name = strings.clone(json_obj_str(io, "profile_name", ""), a),
				runtime      = rt,
				image        = strings.clone(json_obj_str(io, "image", ""), a),
				worktree_dir = strings.clone(wt, a),
				repo_path    = strings.clone(rp, a),
				branch       = strings.clone(json_obj_str(io, "branch", ""), a),
				created_at   = i64(json_obj_int(io, "created_at", 0)),
				running      = json_obj_bool(io, "running", true),
			})
		}
	}

	if len(cfg.profiles) == 0 {
		sandbox_config_seed_defaults(cfg, a)
	} else if sandbox_find_profile(cfg, cfg.selected_profile) == nil {
		delete(cfg.selected_profile, a)
		cfg.selected_profile = strings.clone(cfg.profiles[0].id, a)
	}
}

sandbox_config_load_from :: proc(path: string, cfg: ^Sandbox_Config, allocator := context.allocator) -> bool {
	a := allocator.procedure != nil ? allocator : context.allocator
	if raw, err := os.read_entire_file_from_path(path, context.temp_allocator); err == nil && len(raw) > 0 {
		sandbox_config_parse(string(raw), cfg, a)
		return true
	}
	sandbox_config_destroy(cfg)
	sandbox_config_seed_defaults(cfg, a)
	return false
}

// Writes sandboxes.json atomically with 0600 permissions (0700 parent directory).
sandbox_config_save_to :: proc(path: string, cfg: ^Sandbox_Config) -> bool {
	if len(path) == 0 do return false
	if sl := strings.last_index_byte(path, '/'); sl > 0 {
		dir := path[:sl]
		when ODIN_OS == .Darwin || ODIN_OS == .Linux {
			_ = os.make_directory_all(dir)
			_ = posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), posix.S_IRWXU)
		} else {
			_ = os.make_directory_all(dir)
		}
	}
	sb := strings.builder_make(0, 1024, context.temp_allocator)
	sandbox_config_write_json(&sb, cfg)
	body := strings.to_string(sb)
	return diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(body), i32(len(body))) == 0
}

// ── Profile & instance CRUD ──────────────────────────────────────────────────

sandbox_find_profile :: proc(cfg: ^Sandbox_Config, id: string) -> ^Sandbox_Profile {
	if cfg == nil || len(id) == 0 do return nil
	for &p in cfg.profiles do if p.id == id do return &p
	return nil
}

sandbox_selected_profile :: proc(cfg: ^Sandbox_Config) -> ^Sandbox_Profile {
	if cfg == nil || len(cfg.profiles) == 0 do return nil
	if p := sandbox_find_profile(cfg, cfg.selected_profile); p != nil do return p
	return &cfg.profiles[0]
}

sandbox_select_profile :: proc(cfg: ^Sandbox_Config, id: string) -> bool {
	if cfg == nil || sandbox_find_profile(cfg, id) == nil do return false
	a := cfg.allocator.procedure != nil ? cfg.allocator : context.allocator
	delete(cfg.selected_profile, a)
	cfg.selected_profile = strings.clone(id, a)
	return true
}

sandbox_upsert_profile :: proc(
	cfg: ^Sandbox_Config,
	id, name: string,
	rt: Sandbox_Runtime,
	image: string,
	cpus: int,
	memory: string,
	allow_network: bool,
) -> (out_id: string, err_msg: string) {
	if cfg == nil do return "", "Configuration unavailable"
	tr_name := strings.trim_space(name)
	tr_img := strings.trim_space(image)
	tr_mem := strings.trim_space(memory)
	if !sandbox_is_valid_profile_name(tr_name) do return "", "Enter a valid profile name"
	if !sandbox_is_valid_image(tr_img) do return "", "Invalid image or template name"
	if !sandbox_is_valid_cpus(cpus) do return "", "CPUs must be between 1 and 64"
	if !sandbox_is_valid_memory(tr_mem) do return "", "Memory must look like 4G or 2048M"

	a := cfg.allocator.procedure != nil ? cfg.allocator : context.allocator
	if len(id) > 0 {
		if existing := sandbox_find_profile(cfg, id); existing != nil {
			delete(existing.name, a)
			delete(existing.image, a)
			delete(existing.memory, a)
			existing.name = strings.clone(tr_name, a)
			existing.runtime = rt
			existing.image = strings.clone(tr_img, a)
			existing.cpus = cpus
			existing.memory = strings.clone(tr_mem, a)
			existing.allow_network = allow_network
			existing.auto_cleanup = cfg.auto_cleanup
			return existing.id, ""
		}
	}
	if len(cfg.profiles) >= SANDBOX_MAX_PROFILES do return "", "Maximum number of profiles reached"
	nid := len(id) > 0 && sandbox_is_valid_id(id) ? strings.clone(id, a) : sandbox_new_profile_id(a)
	append(&cfg.profiles, Sandbox_Profile{
		id            = nid,
		name          = strings.clone(tr_name, a),
		runtime       = rt,
		image         = strings.clone(tr_img, a),
		cpus          = cpus,
		memory        = strings.clone(tr_mem, a),
		allow_network = allow_network,
		auto_cleanup  = cfg.auto_cleanup,
	})
	if len(cfg.selected_profile) == 0 {
		cfg.selected_profile = strings.clone(nid, a)
	}
	return nid, ""
}

sandbox_remove_profile :: proc(cfg: ^Sandbox_Config, id: string) -> bool {
	if cfg == nil || len(id) == 0 do return false
	a := cfg.allocator.procedure != nil ? cfg.allocator : context.allocator
	for &p, i in cfg.profiles {
		if p.id != id do continue
		was_sel := cfg.selected_profile == id
		sandbox_profile_destroy(&p, a)
		ordered_remove(&cfg.profiles, i)
		if was_sel {
			delete(cfg.selected_profile, a)
			cfg.selected_profile = len(cfg.profiles) > 0 ? strings.clone(cfg.profiles[0].id, a) : ""
		}
		return true
	}
	return false
}

sandbox_register_instance :: proc(cfg: ^Sandbox_Config, inst: Sandbox_Instance) -> bool {
	if cfg == nil || !sandbox_is_valid_id(inst.sandbox_id) do return false
	if len(cfg.instances) >= SANDBOX_MAX_INSTANCES do return false
	a := cfg.allocator.procedure != nil ? cfg.allocator : context.allocator
	for &ex in cfg.instances {
		if ex.sandbox_id == inst.sandbox_id {
			ex.running = inst.running
			return true
		}
	}
	append(&cfg.instances, Sandbox_Instance{
		sandbox_id   = strings.clone(inst.sandbox_id, a),
		session_id   = strings.clone(inst.session_id, a),
		profile_id   = strings.clone(inst.profile_id, a),
		profile_name = strings.clone(inst.profile_name, a),
		runtime      = inst.runtime,
		image        = strings.clone(inst.image, a),
		worktree_dir = strings.clone(inst.worktree_dir, a),
		repo_path    = strings.clone(inst.repo_path, a),
		branch       = strings.clone(inst.branch, a),
		created_at   = inst.created_at > 0 ? inst.created_at : diri_now_unix(),
		running      = inst.running,
	})
	return true
}

// ── Stop, remove & backing worktree cleanup ──────────────────────────────────

// Verifies `wt_dir` is strictly inside `<data_dir>/worktrees/` (never removes a main checkout).
sandbox_is_diri_worktree_path :: proc(wt_dir: string) -> bool {
	if !sandbox_is_valid_mount_path(wt_dir) do return false
	wt_root := fmt.tprintf("%s/worktrees", diri_data_dir(context.temp_allocator))
	if !wtc_inside(wt_dir, wt_root) || wtc_path_key(wt_dir) == wtc_path_key(wt_root) do return false
	fi, err := os.lstat(wt_dir, context.temp_allocator)
	if err != nil || fi.type == .Symlink do return false
	return true
}

sandbox_cleanup_worktree :: proc(repo_path, wt_dir: string) -> bool {
	if !sandbox_is_diri_worktree_path(wt_dir) do return false
	if len(repo_path) > 0 && sandbox_is_valid_mount_path(repo_path) && os.exists(repo_path) {
		// --force also forgets it when the folder is already gone. Not `prune`: that forgets every
		// worktree whose folder is missing right now, a drive that isn't plugged in too.
		_, ok, _ := wtc_git("git", repo_path, "worktree", "remove", "--force", wt_dir)
		if ok do return true
	}
	return os.remove_all(wt_dir) == nil
}

// Stops and removes one tracked sandbox instance and optionally its backing Diri worktree.
sandbox_stop_and_remove :: proc(cfg: ^Sandbox_Config, sandbox_id: string, remove_worktree := true) -> bool {
	if cfg == nil || !sandbox_is_valid_id(sandbox_id) do return false
	idx := -1
	for inst, i in cfg.instances {
		if inst.sandbox_id == sandbox_id {
			idx = i
			break
		}
	}
	if idx < 0 do return false
	inst := &cfg.instances[idx]

	bin := sandbox_find_bin(inst.runtime, context.temp_allocator)
	if len(bin) > 0 {
		switch inst.runtime {
		case .Apple_Container:
			if argv, ok := sandbox_build_container_stop_argv(bin, inst.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
			if argv, ok := sandbox_build_container_rm_argv(bin, inst.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
		case .Tart_VM:
			if argv, ok := sandbox_build_tart_stop_argv(bin, inst.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
			if argv, ok := sandbox_build_tart_delete_argv(bin, inst.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
		}
	}

	if remove_worktree && len(inst.worktree_dir) > 0 {
		_ = sandbox_cleanup_worktree(inst.repo_path, inst.worktree_dir)
	}

	a := cfg.allocator.procedure != nil ? cfg.allocator : context.allocator
	sandbox_instance_destroy(inst, a)
	ordered_remove(&cfg.instances, idx)
	return true
}

// Reclaims all sandboxes associated with `session_id` (synchronous helper for worker & tests).
sandbox_cleanup_session_in :: proc(cfg: ^Sandbox_Config, session_id: string, remove_worktree := true) -> int {
	if cfg == nil || len(session_id) == 0 do return 0
	removed := 0
	for i := len(cfg.instances) - 1; i >= 0; i -= 1 {
		if cfg.instances[i].session_id != session_id do continue
		sid := strings.clone(cfg.instances[i].sandbox_id, context.temp_allocator)
		if sandbox_stop_and_remove(cfg, sid, remove_worktree) do removed += 1
	}
	return removed
}

// ── Global app state & async probing / cleanup ───────────────────────────────

sandbox_ensure_loaded :: proc() {
	if g_sandbox.loaded do return
	g_sandbox.loaded = true
	h := runtime.heap_allocator()
	if g_sandbox.no_persist {
		sandbox_config_seed_defaults(&g_sandbox.cfg, h)
		return
	}
	_ = sandbox_config_load_from(sandbox_config_path(context.temp_allocator), &g_sandbox.cfg, h)
}

sandbox_save_global :: proc() {
	if g_sandbox.no_persist do return
	_ = sandbox_config_save_to(sandbox_config_path(context.temp_allocator), &g_sandbox.cfg)
}

sandbox_any_runtime_installed :: proc() -> bool {
	if !sandbox_platform_supported() do return false
	for st in g_sandbox.statuses {
		if st.installed do return true
	}
	return false
}

sandbox_runtime_installed :: proc(rt: Sandbox_Runtime) -> bool {
	if !sandbox_platform_supported() do return false
	return g_sandbox.statuses[rt].installed
}

sandbox_active_count :: proc() -> int {
	n := 0
	for inst in g_sandbox.cfg.instances do if inst.running do n += 1
	return n
}

@(private = "file")
Sandbox_Probe_Job :: struct {
	statuses:    [Sandbox_Runtime]Sandbox_Runtime_Status,
	tart_images: [dynamic]Sandbox_Tart_Image,
}

@(private = "file")
sandbox_probe_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Sandbox_Probe_Job)(p)
	h := runtime.heap_allocator()
	j.statuses[.Apple_Container] = sandbox_probe_runtime(.Apple_Container, h)
	j.statuses[.Tart_VM] = sandbox_probe_runtime(.Tart_VM, h)
	if j.statuses[.Tart_VM].installed {
		j.tart_images, _ = sandbox_tart_list(j.statuses[.Tart_VM].bin_path, h)
	}
}

@(private = "file")
sandbox_probe_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Sandbox_Probe_Job)(p)
	h := runtime.heap_allocator()
	defer free(j, h)

	for rt in Sandbox_Runtime {
		sandbox_status_destroy(&g_sandbox.statuses[rt], h)
		g_sandbox.statuses[rt] = j.statuses[rt]
	}
	sandbox_tart_images_destroy(&g_sandbox.tart_images, h)
	g_sandbox.tart_images = j.tart_images
	g_sandbox.probing = false
	g_sandbox.probed_at = time.tick_now()
	diri_os_request_render()
}

sandbox_probe_async :: proc(force := false) {
	sandbox_ensure_loaded()
	if !sandbox_platform_supported() {
		for rt in Sandbox_Runtime {
			g_sandbox.statuses[rt].runtime = rt
			g_sandbox.statuses[rt].installed = false
			g_sandbox.statuses[rt].probed = true
		}
		return
	}
	if g_sandbox.probing do return
	if !force && g_sandbox.probed_at != {} && time.duration_seconds(time.tick_diff(g_sandbox.probed_at, time.tick_now())) < 15.0 {
		return
	}
	g_sandbox.probing = true
	j := new(Sandbox_Probe_Job, runtime.heap_allocator())
	diri_os_dispatch_async_bg(sandbox_probe_work, sandbox_probe_done, j)
}

// Synchronous probe helper for tests.
sandbox_probe_all_sync :: proc() {
	sandbox_ensure_loaded()
	h := runtime.heap_allocator()
	for rt in Sandbox_Runtime {
		sandbox_status_destroy(&g_sandbox.statuses[rt], h)
		g_sandbox.statuses[rt] = sandbox_probe_runtime(rt, h)
	}
	sandbox_tart_images_destroy(&g_sandbox.tart_images, h)
	if g_sandbox.statuses[.Tart_VM].installed {
		g_sandbox.tart_images, _ = sandbox_tart_list(g_sandbox.statuses[.Tart_VM].bin_path, h)
	}
	g_sandbox.probed_at = time.tick_now()
}

@(private = "file")
Sandbox_Cleanup_Job :: struct {
	sandbox_id:      string,
	runtime:         Sandbox_Runtime,
	worktree_dir:    string,
	repo_path:       string,
	remove_worktree: bool,
}

@(private = "file")
sandbox_cleanup_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Sandbox_Cleanup_Job)(p)
	bin := sandbox_find_bin(j.runtime, context.temp_allocator)
	if len(bin) > 0 {
		switch j.runtime {
		case .Apple_Container:
			if argv, ok := sandbox_build_container_stop_argv(bin, j.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
			if argv, ok := sandbox_build_container_rm_argv(bin, j.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
		case .Tart_VM:
			if argv, ok := sandbox_build_tart_stop_argv(bin, j.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
			if argv, ok := sandbox_build_tart_delete_argv(bin, j.sandbox_id, context.temp_allocator); ok {
				_, _, _, _ = proc_exec(os.Process_Desc{command = argv}, context.temp_allocator)
			}
		}
	}
	if j.remove_worktree && len(j.worktree_dir) > 0 {
		_ = sandbox_cleanup_worktree(j.repo_path, j.worktree_dir)
	}
}

@(private = "file")
sandbox_cleanup_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	j := (^Sandbox_Cleanup_Job)(p)
	h := runtime.heap_allocator()
	delete(j.sandbox_id, h)
	delete(j.worktree_dir, h)
	delete(j.repo_path, h)
	free(j, h)
	diri_os_request_render()
}

// Removes `sandbox_id` from state immediately and stops/reclaims its runtime + worktree in background.
sandbox_stop_and_remove_async :: proc(sandbox_id: string, remove_worktree := true) -> bool {
	sandbox_ensure_loaded()
	idx := -1
	for inst, i in g_sandbox.cfg.instances {
		if inst.sandbox_id == sandbox_id {
			idx = i
			break
		}
	}
	if idx < 0 do return false
	h := runtime.heap_allocator()
	inst := &g_sandbox.cfg.instances[idx]
	j := new(Sandbox_Cleanup_Job, h)
	j^ = Sandbox_Cleanup_Job{
		sandbox_id      = strings.clone(inst.sandbox_id, h),
		runtime         = inst.runtime,
		worktree_dir    = strings.clone(inst.worktree_dir, h),
		repo_path       = strings.clone(inst.repo_path, h),
		remove_worktree = remove_worktree,
	}
	sandbox_instance_destroy(inst, h)
	ordered_remove(&g_sandbox.cfg.instances, idx)
	sandbox_save_global()
	diri_os_dispatch_async_bg(sandbox_cleanup_work, sandbox_cleanup_done, j)
	return true
}

// Hook called when archiving or permanently closing a Diri session.
sandbox_on_session_archived :: proc(session_id: string) {
	if len(session_id) == 0 do return
	if !g_sandbox.loaded {
		if g_sandbox.no_persist do return
		sandbox_ensure_loaded()
	}
	if !g_sandbox.cfg.auto_cleanup do return
	for i := len(g_sandbox.cfg.instances) - 1; i >= 0; i -= 1 {
		if g_sandbox.cfg.instances[i].session_id != session_id do continue
		sid := strings.clone(g_sandbox.cfg.instances[i].sandbox_id, context.temp_allocator)
		_ = sandbox_stop_and_remove_async(sid, remove_worktree = true)
	}
}

// Clones a Sandbox_Profile for safe cross-thread handoff to a background worker.
sandbox_profile_clone :: proc(p: ^Sandbox_Profile, allocator := context.allocator) -> Sandbox_Profile {
	if p == nil do return {}
	return Sandbox_Profile{
		id            = strings.clone(p.id, allocator),
		name          = strings.clone(p.name, allocator),
		runtime       = p.runtime,
		image         = strings.clone(p.image, allocator),
		cpus          = p.cpus,
		memory        = strings.clone(p.memory, allocator),
		allow_network = p.allow_network,
		auto_cleanup  = p.auto_cleanup,
	}
}

// Prepares a sandbox for launch (cloning & booting a Tart VM when needed) and builds
// its exact direct-exec argv for `agent`. Safe to call on a background worker thread.
sandbox_prepare_launch_argv :: proc(
	profile: ^Sandbox_Profile,
	mount_dir: string,
	agent: Tui_Agent_Kind,
	allocator := context.allocator,
) -> (argv: []string, sandbox_id: string, ok: bool) {
	if profile == nil || !sandbox_platform_supported() do return nil, "", false
	if !sandbox_is_valid_mount_path(mount_dir) do return nil, "", false
	bin := sandbox_find_bin(profile.runtime, context.temp_allocator)
	if len(bin) == 0 do return nil, "", false
	sid := sandbox_new_id(allocator)
	if profile.runtime == .Tart_VM {
		if !sandbox_prepare_tart_vm(bin, sid, mount_dir, profile) {
			delete(sid, allocator)
			return nil, "", false
		}
	}
	agent_argv := sandbox_agent_argv_for_tui(agent, context.temp_allocator)
	built, bok := sandbox_build_launch_argv(bin, sid, mount_dir, profile, agent_argv, allocator)
	if !bok {
		delete(sid, allocator)
		return nil, "", false
	}
	return built, sid, true
}

// Resets global sandbox state cleanly (for tests).
sandbox_reset_global :: proc() {
	h := runtime.heap_allocator()
	sandbox_config_destroy(&g_sandbox.cfg)
	for rt in Sandbox_Runtime do sandbox_status_destroy(&g_sandbox.statuses[rt], h)
	sandbox_tart_images_destroy(&g_sandbox.tart_images, h)
	g_sandbox = {}
}
