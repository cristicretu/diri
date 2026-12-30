package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import "../sysport/posix"

// A new project from the iPhone: an empty folder with git set up, or a clone.
//
//   GET  /api/projects/new               what is being made, and what was made lately
//   POST /api/projects/new               {"id","kind":"empty"|"clone","parent","name"?,"url"?}
//   POST /api/projects/new/<id>/cancel
//
// The phone makes the id, so asking twice makes one. A clone has a thread of its own: it goes on while
// the phone is away, and the phone finds it again in the list.
//
// The folder is made here first and must not exist, so nothing is ever written over. Only that folder
// (the same inode) is removed when a clone fails or is cancelled. A small record in <state folder>/phone-new
// says a clone is running; one that is still there when the daemon starts was cut off, and its folder goes.
//
// The address comes from the network. clone_source takes https, ssh and GitHub's owner/name and rebuilds
// the address from the parts it checked; git may use nothing but https and ssh, sees no `-` it could read
// as an option, asks nobody for a password, and skips submodules. Its own words never reach the phone:
// they can hold an address with a token in it.

CLONE_RUNNING_MAX :: 2
CLONE_KEPT        :: 16
CLONE_STALL_MS    :: i64(5 * 60_000)

New_Project_State :: enum u8 {
	Running,
	Done,
	Failed,
	Cancelled,
}

New_Project_Step :: enum u8 {
	Connecting,
	Downloading,
	Unpacking,
	Writing,
}

@(private = "file")
STEPS := [New_Project_Step]string{.Connecting = "Connecting", .Downloading = "Downloading", .Unpacking = "Unpacking", .Writing = "Writing files"}
@(private = "file")
STATES := [New_Project_State]string{.Running = "running", .Done = "done", .Failed = "failed", .Cancelled = "cancelled"}

// Strings are on the heap and don't change once the job is listed. The rest is under g_new.mu.
@(private = "file")
Job :: struct {
	id, name, path: string,
	clone:          bool,
	src:            Clone_Source,
	inode:          u128,
	state:          New_Project_State,
	step:           New_Project_Step,
	percent:        int, // -1 = not known
	error:          string, // heap
	project:        string, // heap
	pid:            int,
	cancel:         bool, // atomic
	halted:         bool, // Diri is stopping, nobody asked for the cancel
}

@(private = "file")
g_new: struct {
	mu:   sync.Mutex,
	jobs: [dynamic]^Job, // oldest first
	dir:  string, // the records; "" = beside the phone's other files
}

// ── The address ──────────────────────────────────────────────────────────────

Clone_Source :: struct {
	url:   string, // what git gets
	other: string, // GitHub over ssh, tried when https has no login for it
	host:  string,
	name:  string, // the folder's name when the phone gave none
}

CLONE_ADDRESS_HELP :: "Enter an https or ssh address, or owner/name for GitHub."

@(private = "file")
host_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 253 || s[0] == '-' || s[0] == '.' do return false
	for b in transmute([]u8)s do switch b {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_':
	case: return false
	}
	return true
}

// A repository's path: no option, no `..`, nothing a shell or git reads as more than a name.
@(private = "file")
path_ok :: proc(s: string) -> bool {
	if len(s) == 0 || s[0] == '-' do return false
	for b in transmute([]u8)s do switch b {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '-', '_', '/', '~', '+', '%', '@':
	case: return false
	}
	rest := s
	for part in strings.split_iterator(&rest, "/") do if part == ".." || part == "." || strings.has_prefix(part, "-") do return false
	return true
}

@(private = "file")
gh_ident_ok :: proc(s: string) -> bool {
	return path_ok(s) && len(s) <= 100 && s[0] != '.' && strings.index_any(s, "/~+%@") < 0
}

@(private = "file")
port_ok :: proc(s: string) -> bool {
	n, ok := phone_parse_uint(s, 65535)
	return ok && n > 0
}

// "/owner/My%20Repo.git/" names "My Repo".
@(private = "file")
name_from :: proc(path: string) -> string {
	p := strings.trim_right(path, "/")
	p = p[strings.last_index_byte(p, '/') + 1:]
	p = strings.trim_suffix(p, ".git")
	if d, ok := phone_percent_decode(p, false); ok do p = d
	return strings.trim_prefix(p, "~")
}

@(private = "file")
github :: proc(owner, repo_in: string) -> (src: Clone_Source, ok: bool) {
	repo := strings.trim_suffix(repo_in, ".git")
	if !gh_ident_ok(owner) || !gh_ident_ok(repo) do return
	src.url = fmt.tprintf("https://github.com/%s/%s.git", owner, repo)
	src.other = fmt.tprintf("git@github.com:%s/%s.git", owner, repo)
	src.host, src.name = "github.com", repo
	return src, true
}

// Everything is in the temp allocator. `err` is for the person.
clone_source :: proc(raw: string) -> (src: Clone_Source, err: string) {
	s := strings.trim_space(raw)
	if len(s) == 0 || len(s) > 1024 do return {}, CLONE_ADDRESS_HELP
	if s[0] == '-' || strings.contains(s, "::") do return {}, CLONE_ADDRESS_HELP
	low := strings.to_lower(s, context.temp_allocator)

	// What a browser's address bar gives, down to a page inside the repository.
	gh := low
	for p in ([?]string{"https://", "www."}) do gh = strings.trim_prefix(gh, p)
	if strings.has_prefix(gh, "github.com/") {
		rest := s[len(s) - len(gh) + len("github.com/"):]
		if i := strings.index_any(rest, "?#"); i >= 0 do rest = rest[:i]
		parts := strings.split(strings.trim_right(rest, "/"), "/", context.temp_allocator)
		if len(parts) < 2 do return {}, CLONE_ADDRESS_HELP
		g, ok := github(parts[0], parts[1])
		if !ok do return {}, CLONE_ADDRESS_HELP
		if strings.has_prefix(low, "https://") do g.other = "" // https is what was asked for
		return g, ""
	}

	https, ssh := strings.has_prefix(low, "https://"), strings.has_prefix(low, "ssh://")
	if https || ssh {
		rest := s[https ? 8 : 6:]
		slash := strings.index_byte(rest, '/')
		if slash <= 0 do return {}, CLONE_ADDRESS_HELP
		auth, path := rest[:slash], rest[slash:]
		user := ""
		if at := strings.last_index_byte(auth, '@'); at >= 0 {
			user, auth = auth[:at], auth[at + 1:]
			if strings.index_byte(user, ':') >= 0 do return {}, "Take the password out of the address. Your Mac uses its own Git login."
			if !gh_ident_ok(user) do return {}, CLONE_ADDRESS_HELP
		}
		host, port := auth, ""
		if c := strings.index_byte(auth, ':'); c >= 0 {
			host, port = auth[:c], auth[c + 1:]
			if !port_ok(port) do return {}, CLONE_ADDRESS_HELP
		}
		path = strings.trim_right(path, "/")
		if !host_ok(host) || len(path) < 2 || !path_ok(path[1:]) do return {}, CLONE_ADDRESS_HELP
		sb := strings.builder_make(context.temp_allocator)
		strings.write_string(&sb, https ? "https://" : "ssh://")
		if ssh && len(user) > 0 do fmt.sbprintf(&sb, "%s@", user) // on https it could be a token, and git would keep it
		strings.write_string(&sb, host)
		if len(port) > 0 do fmt.sbprintf(&sb, ":%s", port)
		strings.write_string(&sb, path)
		return {url = strings.to_string(sb), host = host, name = name_from(path)}, ""
	}
	if strings.contains(s, "://") do return {}, CLONE_ADDRESS_HELP

	// user@host:path, as ssh writes it
	if colon := strings.index_byte(s, ':'); colon > 0 && strings.index_byte(s[:colon], '/') < 0 {
		host, path := s[:colon], strings.trim_right(s[colon + 1:], "/")
		user := ""
		if at := strings.index_byte(host, '@'); at >= 0 {
			user, host = host[:at], host[at + 1:]
			if !gh_ident_ok(user) do return {}, CLONE_ADDRESS_HELP
		}
		switch strings.to_lower(host, context.temp_allocator) {
		case "file", "ext", "fd", "http", "https", "ssh", "git", "ftp", "ftps": return {}, CLONE_ADDRESS_HELP
		}
		if !host_ok(host) || !path_ok(path) do return {}, CLONE_ADDRESS_HELP
		return {url = len(user) > 0 ? fmt.tprintf("%s@%s:%s", user, host, path) : fmt.tprintf("%s:%s", host, path), host = host, name = name_from(path)}, ""
	}

	if i := strings.index_byte(s, '/'); i > 0 && strings.count(s, "/") == 1 {
		if g, ok := github(s[:i], s[i + 1:]); ok do return g, ""
	}
	return {}, CLONE_ADDRESS_HELP
}

// A name for a new folder: one visible folder, on every system Diri runs on.
new_project_name_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 || s[0] == '.' || s[0] == '-' || s[0] == ' ' || !utf8.valid_string(s) do return false
	if last := s[len(s) - 1]; last == ' ' || last == '.' do return false
	for b in transmute([]u8)s do switch b {
	case 0 ..< 0x20, 0x7f, '/', '\\', ':', '*', '?', '"', '<', '>', '|': return false
	}
	return true
}

// ── Requests ─────────────────────────────────────────────────────────────────

phone_new_projects :: proc(res: ^Phone_Response) {
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"jobs":[`)
	sync.mutex_lock(&g_new.mu)
	#reverse for j, i in g_new.jobs { // newest first
		if i < len(g_new.jobs) - 1 do strings.write_byte(&sb, ',')
		job_json(&sb, j)
	}
	sync.mutex_unlock(&g_new.mu)
	strings.write_string(&sb, "]}")
	phone_ok(res, strings.to_string(sb))
}

phone_new_project_cancel :: proc(res: ^Phone_Response, id: string) {
	sync.mutex_guard(&g_new.mu)
	j := find(id)
	if j == nil {
		phone_error(res, 404, "your Mac isn't making that project")
		return
	}
	if j.state == .Running do sync.atomic_store(&j.cancel, true) // its thread stops git and clears up
	answer(res, j)
}

phone_new_project :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	o, ok := phone_body_json(r)
	if !ok {
		phone_error(res, 400, "the request isn't valid JSON")
		return
	}
	id := json_obj_str(o, "id", "")
	if !sched_id_ok(id) {
		phone_error(res, 400, "id must be 2 to 48 letters, digits or dashes")
		return
	}
	kind := json_obj_str(o, "kind", "")
	if kind != "empty" && kind != "clone" {
		phone_error(res, 400, "say what to make")
		return
	}
	src: Clone_Source
	if kind == "clone" {
		msg: string
		if src, msg = clone_source(json_obj_str(o, "url", "")); len(msg) > 0 {
			phone_error(res, 400, msg)
			return
		}
	}
	name := strings.trim_space(json_obj_str(o, "name", ""))
	if len(name) == 0 do name = src.name
	if !new_project_name_ok(name) {
		phone_error(res, 400, len(name) == 0 ? "Enter a name." : "A folder can't have that name.")
		return
	}
	parent := strings.trim_space(json_obj_str(o, "parent", ""))
	for c in transmute([]u8)parent do if c < 0x20 || c == 0x7f {
		phone_error(res, 400, "that isn't a folder path")
		return
	}
	parent = phone_expand_home(parent)
	for part in strings.split(parent, "/", context.temp_allocator) do if part == ".." {
		phone_error(res, 400, "that isn't a folder path")
		return
	}
	if len(parent) > 1 do parent = strings.trim_right(parent, "/")

	sync.mutex_lock(&g_new.mu)
	defer sync.mutex_unlock(&g_new.mu)
	if j := find(id); j != nil { // asked before
		answer(res, j)
		return
	}
	if !path_abs(parent) || !os.is_dir(parent) {
		phone_error(res, 404, "that folder isn't on your Mac")
		return
	}
	running := 0
	for j in g_new.jobs do if j.state == .Running do running += 1
	if running >= CLONE_RUNNING_MAX {
		phone_error(res, 409, "Two repositories are being cloned. Wait for one to finish.")
		return
	}
	path := strings.concatenate({parent == "/" ? "" : parent, "/", name}, context.temp_allocator)
	if err := os.make_directory(path); err != nil {
		if _, e := os.lstat(path, context.temp_allocator); e == nil do phone_error(res, 409, fmt.tprintf("There is already a “%s” in that folder.", name))
		else do phone_error(res, 403, "Diri can't make a folder there.")
		return
	}
	fi, serr := os.lstat(path, context.temp_allocator)
	if serr != nil {
		phone_error(res, 500, "Diri can't read the folder it made.")
		return
	}

	al := runtime.heap_allocator()
	j := new(Job, al)
	j^ = {
		id = strings.clone(id, al), name = strings.clone(name, al), path = strings.clone(path, al), clone = kind == "clone", inode = fi.inode, percent = -1,
		src = {url = strings.clone(src.url, al), other = strings.clone(src.other, al), host = strings.clone(src.host, al)},
	}
	append_job(j)
	record_write(j)
	if thread.create_and_start_with_poly_data(j, work, self_cleanup = true) == nil {
		remove_made(j)
		record_remove(j.id)
		j.state, j.error = .Failed, strings.clone("Your Mac is too busy. Try again.", al)
	}
	answer(res, j)
}

@(private = "file")
find :: proc(id: string) -> ^Job {
	for j in g_new.jobs do if j.id == id do return j
	return nil
}

@(private = "file")
append_job :: proc(j: ^Job) {
	al := runtime.heap_allocator()
	if g_new.jobs == nil do g_new.jobs = make([dynamic]^Job, 0, CLONE_KEPT + 1, al)
	for i := 0; i < len(g_new.jobs) && len(g_new.jobs) >= CLONE_KEPT; {
		if g_new.jobs[i].state == .Running {
			i += 1
			continue
		}
		job_free(g_new.jobs[i])
		ordered_remove(&g_new.jobs, i)
	}
	append(&g_new.jobs, j)
}

@(private = "file")
job_free :: proc(j: ^Job) {
	al := runtime.heap_allocator()
	for s in ([?]string{j.id, j.name, j.path, j.src.url, j.src.other, j.src.host, j.error, j.project}) do delete(s, al)
	free(j, al)
}

@(private = "file")
answer :: proc(res: ^Phone_Response, j: ^Job) {
	sb := strings.builder_make(context.temp_allocator)
	job_json(&sb, j)
	phone_ok(res, strings.to_string(sb))
}

@(private = "file")
job_json :: proc(sb: ^strings.Builder, j: ^Job) {
	put :: proc(sb: ^strings.Builder, key, v: string) {
		if len(v) == 0 do return
		fmt.sbprintf(sb, `,"%s":`, key)
		phone_json_str(sb, v)
	}
	strings.write_string(sb, `{"id":`)
	phone_json_str(sb, j.id)
	put(sb, "kind", j.clone ? "clone" : "empty")
	put(sb, "name", j.name)
	put(sb, "path", j.path)
	put(sb, "state", STATES[j.state])
	if j.state == .Running && j.clone {
		put(sb, "step", STEPS[j.step])
		if j.percent >= 0 do fmt.sbprintf(sb, `,"percent":%d`, j.percent)
	}
	put(sb, "error", j.error)
	put(sb, "projectID", j.project)
	strings.write_byte(sb, '}')
}

// ── The work ─────────────────────────────────────────────────────────────────

@(private = "file")
Git_End :: enum u8 {
	Ok,
	Failed,
	Cancelled,
	Stalled,
	No_Git,
}

@(private = "file")
work :: proc(j: ^Job) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	env := git_env()
	end: Git_End
	said: string // git's own words: read here, never sent on
	if j.clone {
		end, said = git_run(j, {"clone", "--progress", "--no-recurse-submodules", "--", j.src.url, j.path}, env)
		if end == .Failed && len(j.src.other) > 0 && clone_needs_login(said) {
			first := said
			set_step(j, .Connecting, -1)
			end, said = git_run(j, {"clone", "--progress", "--no-recurse-submodules", "--", j.src.other, j.path}, env)
			if end == .Failed do said = first // ssh wasn't asked for, so its reason would only confuse
		}
	} else {
		end, said = git_run(j, {"init", "--quiet", "--", j.path}, env)
	}

	msg := ""
	switch end {
	case .Ok:
	case .Cancelled:
	case .Stalled: msg = fmt.tprintf("Nothing came from %s for 5 minutes, so Diri stopped.", j.src.host)
	case .No_Git:  msg = "Git isn't installed on your Mac."
	case .Failed:  msg = j.clone ? clone_error_words(said, j.src.host) : "Git couldn't set up that folder."
	}
	project := ""
	if end == .Ok {
		record_remove(j.id)
		project = add_project(j)
	} else {
		remove_made(j)
		record_remove(j.id)
	}
	sync.mutex_lock(&g_new.mu)
	if j.halted && end != .Ok do end, msg = .Failed, CUT_OFF
	j.state = end == .Ok ? .Done : end == .Cancelled ? .Cancelled : .Failed
	j.error = strings.clone(msg)
	j.project = project
	sync.mutex_unlock(&g_new.mu)
	phone_list_changed()
}

@(private = "file")
CUT_OFF :: "Diri restarted on your Mac before this was done."

@(private = "file")
set_step :: proc(j: ^Job, step: New_Project_Step, percent: int) {
	sync.mutex_guard(&g_new.mu)
	j.step, j.percent = step, percent
}

// The new folder is a project of its own, also inside the folder of another one.
@(private = "file")
add_project :: proc(j: ^Job) -> string {
	Add :: struct {
		j:  ^Job,
		id: string,
	}
	a := Add{j = j}
	_ = phone_on_main(&a, proc(d: ^Daemon, a: ^Add) {
		at :: proc(d: ^Daemon, path: string) -> int {
			for &g, i in d.state.groups do if strings.trim_right(g.path, "/") == path do return i
			return -1
		}
		if at(d, a.j.path) < 0 {
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, `{"op":"add_group","name":`)
			phone_json_str(&sb, a.j.name)
			strings.write_string(&sb, `,"path":`)
			phone_json_str(&sb, a.j.path)
			strings.write_byte(&sb, '}')
			phone_chat_line(d, strings.to_string(sb))
		}
		if gi := at(d, a.j.path); gi >= 0 do a.id = strings.clone(phone_group_id(&d.state.groups[gi]), runtime.heap_allocator())
	})
	return a.id
}

// The folder this job made, and no other: gone or replaced since, it is someone else's.
@(private = "file")
remove_made :: proc(j: ^Job) {
	remove_folder(j.path, j.inode)
}

@(private = "file")
remove_folder :: proc(path: string, inode: u128) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil || fi.type != .Directory || fi.inode != inode || !path_abs(path) do return
	_ = os.remove_all(path)
}

// ── git ──────────────────────────────────────────────────────────────────────

@(private = "file")
git_env :: proc() -> []string {
	base, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, 0, len(base) + 10, context.temp_allocator)
	ssh := ""
	for kv in base {
		if strings.has_prefix(kv, "GIT_SSH_COMMAND=") do ssh = kv[len("GIT_SSH_COMMAND="):]
		if strings.has_prefix(kv, "GIT_") {
			keep := false // where the person's own config and certificates are
			for k in ([?]string{"GIT_CONFIG_GLOBAL=", "GIT_CONFIG_SYSTEM=", "GIT_CONFIG_NOSYSTEM=", "GIT_EXEC_PATH=", "GIT_SSH=", "GIT_SSL_"}) do keep |= strings.has_prefix(kv, k)
			if !keep do continue
		}
		skip := false
		for k in ([?]string{"LC_ALL=", "LANGUAGE=", "SSH_ASKPASS=", "SSH_ASKPASS_REQUIRE=", "GCM_INTERACTIVE="}) do skip |= strings.has_prefix(kv, k)
		if !skip do append(&out, kv)
	}
	if len(ssh) == 0 {
		st, o, _, err := proc_exec(os.Process_Desc{command = {checkpoint_git_bin(), "config", "--get", "core.sshCommand"}, working_dir = "/" when ODIN_OS != .Windows else ""}, context.temp_allocator)
		if err == nil && st.exit_code == 0 do ssh = strings.trim_space(string(o))
	}
	// A wrapper with a name of its own may not take ssh's options. It has no terminal to ask on either way.
	prog := len(ssh) > 0 ? ssh : "ssh"
	if i := strings.index_byte(prog, ' '); i > 0 do prog = prog[:i]
	prog = strings.trim_suffix(prog[max(strings.last_index_byte(prog, '/'), strings.last_index_byte(prog, '\\')) + 1:], ".exe")
	if prog == "ssh" do ssh = fmt.tprintf("%s -o BatchMode=yes", len(ssh) > 0 ? ssh : "ssh")
	append(&out, fmt.tprintf("GIT_SSH_COMMAND=%s", ssh))
	append(&out, "GIT_TERMINAL_PROMPT=0", "GIT_ASKPASS=", "SSH_ASKPASS=", "SSH_ASKPASS_REQUIRE=never", "GCM_INTERACTIVE=never")
	append(&out, "GIT_ALLOW_PROTOCOL=https:ssh", "LC_ALL=C") // its errors in English, for clone_error_words
	return out[:]
}

@(private = "file")
git_run :: proc(j: ^Job, args: []string, env: []string) -> (end: Git_End, said: string) {
	argv := make([dynamic]string, 0, len(args) + 4, context.temp_allocator)
	append(&argv, checkpoint_git_bin(), "-c", "submodule.recurse=false")
	append(&argv, ..args)
	er, ew, perr := os.pipe()
	if perr != nil do return .Failed, ""
	defer os.close(er)
	p, serr := proc_start(os.Process_Desc{command = argv[:], env = env, stderr = ew, working_dir = "/" when ODIN_OS != .Windows else ""}, own_group = true)
	os.close(ew)
	if serr != nil do return .No_Git, ""
	sync.mutex_lock(&g_new.mu)
	j.pid = p.pid
	sync.mutex_unlock(&g_new.mu)

	tail := make([dynamic]u8, 0, 32 << 10, context.temp_allocator)
	buf: [4096]u8 = ---
	heard := dterm_now_ms()
	end = .Ok
	for {
		if sync.atomic_load(&j.cancel) {
			end = .Cancelled
			break
		}
		if dterm_now_ms() - heard > CLONE_STALL_MS {
			end = .Stalled
			break
		}
		pfd := posix.pollfd{fd = posix.FD(os.fd(er)), events = {.IN}}
		if posix.poll(&pfd, 1, 200) <= 0 || pfd.revents == {} do continue
		n := posix.read(pfd.fd, raw_data(buf[:]), len(buf))
		if n <= 0 do break
		heard = dterm_now_ms()
		if len(tail) > 24 << 10 do remove_range(&tail, 0, len(tail) - 8 << 10)
		append(&tail, ..buf[:n])
		if step, pct, ok := clone_progress(string(tail[:])); ok do set_step(j, step, pct)
	}
	if end != .Ok do diri_proc_kill_group(i32(p.pid))
	st, werr := os.process_wait(p, end == .Ok ? 60 * time.Second : 3 * time.Second)
	if werr != nil || !st.exited {
		diri_proc_kill_group_hard(i32(p.pid))
		st, _ = os.process_wait(p)
	}
	sync.mutex_lock(&g_new.mu)
	j.pid = 0
	sync.mutex_unlock(&g_new.mu)
	if end == .Ok && st.exit_code != 0 do end = .Failed
	return end, string(tail[:])
}

// The last thing git said about how far it is: "Receiving objects:  42% (421/1002), 3.1 MiB".
clone_progress :: proc(said: string) -> (step: New_Project_Step, percent: int, ok: bool) {
	Named :: struct {
		words: string,
		step:  New_Project_Step,
	}
	best := -1
	for w in ([?]Named{{"Receiving objects:", .Downloading}, {"Resolving deltas:", .Unpacking}, {"Updating files:", .Writing}}) {
		i := strings.last_index(said, w.words)
		if i <= best do continue
		rest := strings.trim_left(said[i + len(w.words):], " ")
		pc := strings.index_byte(rest, '%')
		if pc < 1 || pc > 3 do continue // half a line: the rest is on its way
		n, is := phone_parse_uint(rest[:pc], 100)
		if !is do continue
		best, step, percent, ok = i, w.step, n, true
	}
	return
}

@(private = "file")
has_any :: proc(said: string, words: []string) -> bool {
	for w in words do if strings.contains(said, w) do return true
	return false
}

clone_needs_login :: proc(said: string) -> bool {
	return has_any(said, {"terminal prompts disabled", "Authentication failed", "could not read Username", "could not read Password", "Access denied", "Repository not found", "returned error: 401", "returned error: 403"})
}

// Why git stopped, in a sentence of ours. Git's own can hold the address, a login or a server's text.
clone_error_words :: proc(said, host: string) -> string {
	switch {
	case has_any(said, {"No space left on device"}):
		return "Your Mac's disk is full."
	case has_any(said, {"Host key verification failed", "REMOTE HOST IDENTIFICATION HAS CHANGED"}):
		return fmt.tprintf("Your Mac hasn't confirmed %s's SSH key. Connect to it once in a terminal there.", host)
	case has_any(said, {"Permission denied (", "Permission denied, please try again"}):
		return fmt.tprintf("%s didn't accept your Mac's SSH key.", host)
	case has_any(said, {"Could not resolve", "Couldn't resolve", "Connection refused", "Connection timed out", "Operation timed out", "Failed to connect", "Couldn't connect", "Network is unreachable", "No route to host", "Could not connect"}):
		return fmt.tprintf("Your Mac couldn't reach %s.", host)
	case has_any(said, {"SSL certificate", "certificate verify", "server certificate"}):
		return fmt.tprintf("Your Mac doesn't trust the certificate of %s.", host)
	case has_any(said, {"terminal prompts disabled", "Authentication failed", "could not read Username", "could not read Password", "Access denied", "returned error: 401", "returned error: 403"}):
		return fmt.tprintf("There is no such repository on %s, or your Mac isn't signed in to it.", host)
	case has_any(said, {"not found", "does not exist", "does not appear to be a git repository", "Could not read from remote repository"}):
		return fmt.tprintf("There is no such repository on %s, or your Mac can't see it.", host)
	case has_any(said, {"early EOF", "unexpected disconnect", "The remote end hung up", "Connection reset", "RPC failed"}):
		return fmt.tprintf("The connection to %s was lost.", host)
	}
	return "Git couldn't clone that repository."
}

// ── Stops and starts of the daemon ───────────────────────────────────────────

@(private = "file")
records_dir :: proc() -> string {
	if len(g_new.dir) > 0 do return g_new.dir
	return fmt.tprintf("%s/phone-new", phone_data_dir())
}

@(private = "file")
record_write :: proc(j: ^Job) {
	dir := records_dir()
	_ = os.make_directory(dir)
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"path":`)
	json_write_str(&sb, j.path)
	strings.write_string(&sb, `,"name":`)
	json_write_str(&sb, j.name)
	fmt.sbprintf(&sb, `,"clone":%v,"inode":"%d"}}`, j.clone, j.inode) // text: a JSON number may lose its end
	_ = os.write_entire_file(fmt.tprintf("%s/%s.json", dir, j.id), sb.buf[:])
}

@(private = "file")
record_remove :: proc(id: string) {
	_ = os.remove(fmt.tprintf("%s/%s.json", records_dir(), id))
}

// The daemon is ending or replacing itself: git goes too. What isn't cleared up in time is by the next start.
// Returns the processes the next daemon has to wait for.
phone_new_halt :: proc() -> []int {
	sync.mutex_guard(&g_new.mu)
	pids := make([dynamic]int, context.temp_allocator)
	for j in g_new.jobs do if j.state == .Running {
		j.halted = true
		sync.atomic_store(&j.cancel, true)
		if j.pid > 0 {
			diri_proc_kill_group(i32(j.pid))
			append(&pids, j.pid)
		}
	}
	return pids[:]
}

phone_new_boot :: proc(state_dir: string) {
	al := runtime.heap_allocator()
	if len(g_new.dir) == 0 do g_new.dir = fmt.aprintf("%s/phone-new", state_dir, allocator = al)
	ents, err := os.read_all_directory_by_path(g_new.dir, context.temp_allocator)
	if err != nil do return
	Left :: struct {
		id, path: string,
		inode:    u128,
	}
	left := make([dynamic]Left, al)
	for e in ents {
		id := strings.trim_suffix(e.name, ".json")
		if len(id) == len(e.name) || !sched_id_ok(id) do continue
		data, rerr := os.read_entire_file_from_path(e.fullpath, context.temp_allocator)
		v, perr := json.parse(data, allocator = context.temp_allocator)
		o, _ := v.(json.Object)
		inode: u128
		for b in transmute([]u8)json_obj_str(o, "inode", "") do if b >= '0' && b <= '9' do inode = inode * 10 + u128(b - '0')
		path := json_obj_str(o, "path", "")
		if rerr != nil || perr != .None || inode == 0 || !path_abs(path) {
			record_remove(id)
			continue
		}
		append(&left, Left{strings.clone(id, al), strings.clone(path, al), inode})
		j := new(Job, al)
		j^ = {id = strings.clone(id, al), name = strings.clone(json_obj_str(o, "name", ""), al), path = strings.clone(path, al), clone = json_obj_bool(o, "clone", true), state = .Failed, error = strings.clone(CUT_OFF, al)}
		sync.mutex_lock(&g_new.mu)
		append_job(j)
		sync.mutex_unlock(&g_new.mu)
	}
	if len(left) == 0 {
		delete(left)
		return
	}
	box := new([dynamic]Left, al)
	box^ = left
	clear_up :: proc(box: ^[dynamic]Left) { // half a big clone takes a while to delete
		al := runtime.heap_allocator()
		for l in box {
			remove_folder(l.path, l.inode)
			record_remove(l.id)
			delete(l.id, al)
			delete(l.path, al)
		}
		delete(box^)
		free(box, al)
		free_all(context.temp_allocator)
	}
	if thread.create_and_start_with_poly_data(box, clear_up, self_cleanup = true) == nil do clear_up(box)
}

// Tests.
phone_new_reset :: proc() {
	sync.mutex_guard(&g_new.mu)
	for j in g_new.jobs do job_free(j)
	delete(g_new.jobs)
	g_new.jobs = nil
	delete(g_new.dir, runtime.heap_allocator())
	g_new.dir = ""
}
