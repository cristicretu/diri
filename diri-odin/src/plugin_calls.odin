package diri

// What a plugin can ask Diri for (`diri.*` in plugin_api.js). Each call names the permission it needs
// and where it runs:
//
//   Reader  on the plugin's reading thread, in the order they were made (storage, small files)
//   Worker  on a thread of its own, with a time limit (git, tools, MCP servers)
//   Window  on the window's thread, from what Diri already has in memory
//
// So nothing a plugin asks for keeps the window waiting. What acts outside the plugin's own tab
// (opening things, writing to an agent) also needs a click in it just before.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

PLUGIN_WORKERS       :: 4 // per plugin, side by side; more calls wait
PLUGIN_JOBS_MAX      :: 256
PLUGIN_GIT_TIMEOUT   :: 15 * time.Second
PLUGIN_EXEC_TIMEOUT  :: 60 * time.Second
PLUGIN_READ_MAX      :: 256 << 10
PLUGIN_IMAGE_BYTES     :: 32 << 20
PLUGIN_IMAGE_PIXELS    :: 64 << 20
PLUGIN_SEND_IMAGES_MAX :: 8
PLUGIN_GESTURE         :: 5 * time.Second // how long after a click it still counts, so a call can come first

Plugin_Call_At :: enum { Reader, Worker, Window }

Plugin_Call :: struct {
	p:    ^Plugin_Proc,
	id:   u32,
	spec: ^Plugin_Call_Spec,
	text: string, // the argument as it came
	arg:  json.Object,
	app:  ^App_State,       // Window only
	inst: ^Plugin_Instance, // Window only
}

// `reply` is JSON, or what went wrong, for the plugin's author.
Plugin_Call_Fn :: #type proc(c: ^Plugin_Call) -> (reply: string, ok: bool)

Plugin_Call_Spec :: struct {
	name:  string,
	at:    Plugin_Call_At,
	needs: string, // a permission; "": none, or the call checks its argument
	run:   Plugin_Call_Fn,
}

@(private = "file")
SPECS := [?]Plugin_Call_Spec{
	{"on", .Window, "", call_on},
	{"storage.get", .Reader, "", call_storage_get},
	{"storage.set", .Reader, "", call_storage_set},
	{"storage.del", .Reader, "", call_storage_del},
	{"storage.list", .Reader, "", call_storage_list},
	{"fs.read", .Reader, "", call_fs_read},
	{"fs.image", .Reader, "", call_fs_image},
	{"fs.watch", .Reader, "", call_fs_watch},
	{"net.image", .Worker, "images:https", call_net_image},
	{"git.log", .Worker, "git:read", call_git_log},
	{"git.status", .Worker, "git:read", call_git_status},
	{"git.branches", .Worker, "git:read", call_git_branches},
	{"exec", .Worker, "", call_exec},
	{"mcp.call", .Worker, "", call_mcp},
	{"threads.list", .Window, "threads:read", call_threads_list},
	{"threads.active", .Window, "threads:read", call_threads_active},
	{"threads.send", .Window, "threads:send", call_threads_send},
	{"events.list", .Window, "events:read", call_events_list},
	{"notes.list", .Window, "notes:read", call_notes_list},
	{"schedules.list", .Window, "schedules:read", call_schedules_list},
	{"nav.open_thread", .Window, "nav", call_open_thread},
	{"nav.open_note", .Window, "nav", call_open_note},
	{"nav.open_diff", .Window, "nav", call_open_diff},
	{"nav.open_file", .Window, "nav", call_open_file},
	{"nav.open_url", .Window, "", call_open_url},
}

plugin_call_find :: proc(name: string) -> (^Plugin_Call_Spec, bool) {
	for &s in SPECS do if s.name == name do return &s, true
	return nil, false
}

// ── Running them ─────────────────────────────────────────────────────────────

@(private = "file")
plugin_call_run :: proc(c: ^Plugin_Call) {
	reply, ok := "", false
	if len(c.spec.needs) > 0 && !plugin_perm_has(&c.p.perms, c.spec.needs) {
		reply = fmt.tprintf("%s needs the %s permission in manifest.json", c.spec.name, c.spec.needs)
	} else {
		v, err := json.parse(transmute([]u8)c.text, parse_integers = true, allocator = context.temp_allocator)
		if err == .None do c.arg, _ = v.(json.Object)
		reply, ok = c.spec.run(c)
	}
	plugin_proc_reply(c.p, c.id, ok, reply)
}

// On the plugin's reading thread.
plugin_call_start :: proc(p: ^Plugin_Proc, id: u32, name, arg: string) {
	spec, known := plugin_call_find(name)
	if !known {
		plugin_proc_reply(p, id, false, fmt.tprintf("diri.call: there is no %s", name))
		return
	}
	c := Plugin_Call{p = p, id = id, spec = spec, text = arg}
	if spec.at == .Reader {
		plugin_call_run(&c)
		return
	}
	job := new_clone(c)
	job.text = strings.clone(arg)
	sync.mutex_lock(&p.mu)
	full := len(p.jobs) >= PLUGIN_JOBS_MAX
	start := !full && p.workers < PLUGIN_WORKERS
	if !full do append(&p.jobs, job)
	if start do p.workers += 1
	sync.mutex_unlock(&p.mu)
	if full {
		plugin_call_free(job)
		plugin_proc_reply(p, id, false, "too many calls are waiting")
		return
	}
	if start {
		plugin_proc_ref(p)
		if thread.create_and_start_with_poly_data(p, plugin_call_worker, runtime.default_context(), .Normal, true) == nil do plugin_call_worker(p)
	}
}

// Takes calls until none is left.
@(private = "file")
plugin_call_worker :: proc(p: ^Plugin_Proc) {
	defer plugin_proc_unref(p)
	for {
		sync.mutex_lock(&p.mu)
		if len(p.jobs) == 0 || p.closed || p.io_done {
			p.workers -= 1
			sync.mutex_unlock(&p.mu)
			return
		}
		job := p.jobs[0]
		ordered_remove(&p.jobs, 0)
		sync.mutex_unlock(&p.mu)
		plugin_call_run(job)
		plugin_call_free(job)
		free_all(context.temp_allocator)
	}
}

plugin_call_free :: proc(c: ^Plugin_Call) {
	delete(c.text)
	free(c)
}

// On the window's thread: what plugin_proc_run left for it.
plugin_call_in_window :: proc(app: ^App_State, inst: ^Plugin_Instance, body: []u8) {
	r := Wire_Reader{data = body}
	id, name, arg := wire_get(&r, u32), wire_get_str(&r), wire_get_str(&r)
	spec, known := plugin_call_find(name)
	if r.bad || !known do return
	c := Plugin_Call{p = inst.running, id = id, spec = spec, text = arg, app = app, inst = inst}
	plugin_call_run(&c)
}

// ── JSON ─────────────────────────────────────────────────────────────────────

@(private = "file")
js_new :: proc(open: string) -> strings.Builder {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, open)
	return b
}

@(private = "file")
js_sep :: proc(b: ^strings.Builder) {
	if n := len(b.buf); n > 0 && b.buf[n - 1] != '{' && b.buf[n - 1] != '[' do strings.write_byte(b, ',')
}

@(private = "file")
js_key :: proc(b: ^strings.Builder, key: string) {
	js_sep(b)
	json_write_str(b, key)
	strings.write_byte(b, ':')
}

@(private = "file")
js_put :: proc {js_put_str, js_put_int, js_put_bool}

@(private = "file")
js_put_str :: proc(b: ^strings.Builder, key, v: string) {
	js_key(b, key)
	json_write_str(b, v)
}

@(private = "file")
js_put_int :: proc(b: ^strings.Builder, key: string, v: i64) {
	js_key(b, key)
	strings.write_i64(b, v)
}

@(private = "file")
js_put_bool :: proc(b: ^strings.Builder, key: string, v: bool) {
	js_key(b, key)
	strings.write_string(b, v ? "true" : "false")
}

@(private = "file")
js_open :: proc(b: ^strings.Builder) {
	js_sep(b)
	strings.write_byte(b, '{')
}

@(private = "file")
js_end :: proc(b: ^strings.Builder, close: string) -> string {
	strings.write_string(b, close)
	return strings.to_string(b^)
}

// ── Storage: the plugin's own, no permission needed ──────────────────────────

@(private = "file")
call_storage_get :: proc(c: ^Plugin_Call) -> (string, bool) {
	val, found := plugin_storage_get(c.p.entry.id, json_obj_str(c.arg, "scope"), json_obj_str(c.arg, "key"))
	return found && len(val) > 0 ? val : "null", true
}

@(private = "file")
call_storage_set :: proc(c: ^Plugin_Call) -> (string, bool) {
	ok, err := plugin_storage_set(c.p.entry.id, json_obj_str(c.arg, "scope"), json_obj_str(c.arg, "key"), json_obj_str(c.arg, "json"))
	return ok ? "null" : err, ok
}

@(private = "file")
call_storage_del :: proc(c: ^Plugin_Call) -> (string, bool) {
	if !plugin_storage_del(c.p.entry.id, json_obj_str(c.arg, "scope"), json_obj_str(c.arg, "key")) do return "the storage couldn't be written", false
	return "null", true
}

@(private = "file")
call_storage_list :: proc(c: ^Plugin_Call) -> (string, bool) {
	b := js_new("[")
	for it in plugin_storage_list(c.p.entry.id, json_obj_str(c.arg, "scope"), json_obj_str(c.arg, "prefix")) {
		js_open(&b)
		js_put(&b, "key", it.key)
		js_key(&b, "value")
		strings.write_string(&b, len(it.val) > 0 ? it.val : "null")
		strings.write_byte(&b, '}')
	}
	return js_end(&b, "]"), true
}

// ── The project's files and history ──────────────────────────────────────────

// The project the tab is in, as the window last said.
@(private = "file")
plugin_call_cwd :: proc(c: ^Plugin_Call) -> string {
	sync.mutex_guard(&c.p.mu)
	return strings.clone(c.p.cwd, context.temp_allocator)
}

// `rel` inside `root`, reached without a link and not a file that holds keys.
plugin_project_file :: proc(root, rel: string) -> (path: string, size: i64, err: string) {
	if len(root) == 0 do return "", 0, "no project is open"
	if !plugin_validate_rel_path(rel) do return "", 0, "the path must be inside the project, or the folder it may read"
	if plugin_is_secret_path(rel) do return "", 0, "files that hold keys can't be read"
	path = strings.trim_right(path_own(root), "/")
	rest := rel
	last: os.File_Info
	for seg in strings.split_iterator(&rest, "/") {
		path = fmt.tprintf("%s/%s", path, seg)
		st, serr := os.lstat(path, context.temp_allocator)
		if serr != nil do return "", 0, "no such file"
		if st.type == .Symlink do return "", 0, "links are not followed"
		last = st
	}
	if last.type != .Regular do return "", 0, "not a file"
	return path, last.size, ""
}

@(private = "file")
call_fs_read :: proc(c: ^Plugin_Call) -> (string, bool) {
	path, size, err := plugin_file_for(&c.p.perms, plugin_call_cwd(c), json_obj_str(c.arg, "path"))
	if len(err) > 0 do return err, false
	if size > PLUGIN_READ_MAX do return "the file is larger than 256 KB", false
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil || len(data) > PLUGIN_READ_MAX do return "the file couldn't be read", false
	b := js_new("{")
	js_put(&b, "content", string(data))
	return js_end(&b, "}"), true
}

// A picture to draw or send. The plugin gets its size and a number that stands for it, never what is in it.
@(private = "file")
call_fs_image :: proc(c: ^Plugin_Call) -> (string, bool) {
	path, size, err := plugin_file_for(&c.p.perms, plugin_call_cwd(c), json_obj_str(c.arg, "path"))
	if len(err) > 0 do return err, false
	if size > PLUGIN_IMAGE_BYTES do return "the picture is larger than 32 MB", false
	f, ferr := os.open(path)
	if ferr != nil do return "the file couldn't be read", false
	defer os.close(f)
	head := make([]u8, min(int(size), PLUGIN_READ_MAX), context.temp_allocator) // a photo's own thumbnail can come before its size
	n, _ := os.read_full(f, head)
	w, h, ok, webp := wn_image_dims(head[:max(n, 0)])
	if !ok || (webp && ODIN_OS != .Darwin) do return "the file is not a picture Diri can show here", false
	if w * h > PLUGIN_IMAGE_PIXELS do return "the picture is larger than 64 megapixels", false
	id := plugin_proc_image_add(c.p, path, w, h)
	if id < 0 do return "a plugin can use 4,096 pictures at most", false
	b := js_new("{")
	js_put(&b, "id", i64(id))
	js_put(&b, "w", i64(w))
	js_put(&b, "h", i64(h))
	return js_end(&b, "}"), true
}

// Optional test hook so tests can serve PNG/JPEG bytes for net.image without touching the network.
g_plugin_net_image_test_fn: proc(url: string) -> (bytes: []u8, ok: bool)

@(private = "file")
g_plugin_img_seq: u64

@(private = "file")
call_net_image :: proc(c: ^Plugin_Call) -> (string, bool) {
	url := json_obj_str(c.arg, "url")
	if ok, why := plugin_validate_https_url(url); !ok do return why, false
	cache_dir := pjoin(plugins_root_dir(), "image-cache")
	_ = os.make_directory_all(cache_dir)
	h1 := xxhash.XXH3_64_default(transmute([]u8)url)
	h2 := xxhash.XXH3_64_with_seed(transmute([]u8)url, 0x9e3779b97f4a7c15)
	cache_path := pjoin(cache_dir, fmt.tprintf("%016x%016x.img", h1, h2))

	w, h: int
	ok, webp: bool
	if f, ferr := os.open(cache_path); ferr == nil {
		defer os.close(f)
		head := make([]u8, PLUGIN_READ_MAX, context.temp_allocator)
		n, _ := os.read_full(f, head)
		w, h, ok, webp = wn_image_dims(head[:max(n, 0)])
		if ok && webp && ODIN_OS != .Darwin do ok = false
	}
	if !ok {
		body: []u8
		owned: string
		got: bool
		if g_plugin_net_image_test_fn != nil {
			body, got = g_plugin_net_image_test_fn(url)
		} else {
			when ODIN_TEST {
				return "network image fetch disabled in tests", false
			} else {
				resp := mcpx_http("GET", url, {"Accept: image/png,image/jpeg,image/webp,image/gif,*/*;q=0.5"}, "", 15)
				delete(resp.headers)
				owned = resp.body
				if resp.status == 200 {
					body = transmute([]u8)owned
					got = true
				}
			}
		}
		defer delete(owned)
		if !got || len(body) == 0 do return "couldn't load the picture", false
		if len(body) > PLUGIN_IMAGE_BYTES do return "the picture is larger than 32 MB", false
		w, h, ok, webp = wn_image_dims(body)
		if !ok || (webp && ODIN_OS != .Darwin) do return "the link isn't a picture Diri can show here", false
		if w * h > PLUGIN_IMAGE_PIXELS do return "the picture is larger than 64 megapixels", false
		tmp := fmt.tprintf("%s.%d.tmp", cache_path, sync.atomic_add(&g_plugin_img_seq, 1))
		if os.write_entire_file(tmp, body) != nil do return "couldn't save the picture", false
		if os.rename(tmp, cache_path) != nil {
			_ = os.remove(tmp)
			if !os.exists(cache_path) do return "couldn't save the picture", false
		}
	}
	if w * h > PLUGIN_IMAGE_PIXELS do return "the picture is larger than 64 megapixels", false
	id := plugin_proc_image_add(c.p, cache_path, w, h)
	if id < 0 do return "a plugin can use 4,096 pictures at most", false
	b := js_new("{")
	js_put(&b, "id", i64(id))
	js_put(&b, "w", i64(w))
	js_put(&b, "h", i64(h))
	return js_end(&b, "}"), true
}

// diri.on("files"): watches the folders it may read, also those that aren't there yet.
@(private = "file")
call_fs_watch :: proc(c: ^Plugin_Call) -> (string, bool) {
	any := false
	for perm in c.p.perms.raw {
		if !strings.has_prefix(perm, PLUGIN_FOLDER_PERM) do continue
		any = true
		plugin_proc_watch(c.p, perm[len(PLUGIN_FOLDER_PERM):])
	}
	return any ? "null" : "diri.on(\"files\") needs a permission to read a folder in manifest.json, such as fs:read:~/notes", any
}

@(private = "file")
call_git_log :: proc(c: ^Plugin_Call) -> (string, bool) {
	limit := clamp(json_obj_int(c.arg, "limit", 100), 1, 1000)
	cwd := plugin_call_cwd(c)
	if len(cwd) == 0 do return "[]", true
	// Parents always come after their children, or a graph drawn from it has loose ends.
	out, _, code, ok := plugin_git({"log", "HEAD", "--branches", "--topo-order", fmt.tprintf("-n%d", limit), "--pretty=format:%H%x1f%h%x1f%P%x1f%D%x1f%an%x1f%at%x1f%s"}, cwd)
	if !ok do return "git didn't answer in time", false
	return code == 0 ? plugin_git_log_json(out) : "[]", true // not a repository, or nothing committed yet
}

plugin_git_log_json :: proc(out: string) -> string {
	b := js_new("[")
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		f := strings.split(line, "\x1f", context.temp_allocator)
		if len(f) < 7 do continue
		js_open(&b)
		js_put(&b, "sha", f[0])
		js_put(&b, "short", f[1])
		for list, i in ([?]string{f[2], f[3]}) {
			js_key(&b, i == 0 ? "parents" : "refs")
			strings.write_byte(&b, '[')
			items := list
			for raw in strings.split_iterator(&items, i == 0 ? " " : ",") {
				item := strings.trim_space(raw)
				if len(item) == 0 do continue
				js_sep(&b)
				json_write_str(&b, item)
			}
			strings.write_byte(&b, ']')
		}
		js_put(&b, "author", f[4])
		js_key(&b, "time")
		strings.write_string(&b, len(f[5]) > 0 ? f[5] : "0")
		strings.write_string(&b, "000")
		js_put(&b, "subject", f[6])
		strings.write_byte(&b, '}')
	}
	return js_end(&b, "]")
}

@(private = "file")
call_git_status :: proc(c: ^Plugin_Call) -> (string, bool) {
	cwd := plugin_call_cwd(c)
	if len(cwd) == 0 do return "null", true
	out, _, code, ok := plugin_git({"status", "--porcelain=v1", "-b"}, cwd)
	if !ok do return "git didn't answer in time", false
	if code != 0 do return "null", true
	branch, dirty := "", i64(0)
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "## ") {
			if len(line) > 0 do dirty += 1
			continue
		}
		branch = strings.trim_prefix(line[3:], "No commits yet on ")
		if dots := strings.index(branch, "..."); dots >= 0 do branch = branch[:dots]
	}
	b := js_new("{")
	js_put(&b, "branch", branch)
	js_put(&b, "dirty", dirty)
	js_put(&b, "cwd", cwd)
	return js_end(&b, "}"), true
}

@(private = "file")
call_git_branches :: proc(c: ^Plugin_Call) -> (string, bool) {
	cwd := plugin_call_cwd(c)
	if len(cwd) == 0 do return "[]", true
	out, _, code, ok := plugin_git({"branch", "--format=%(HEAD)%09%(refname:short)%09%(objectname)"}, cwd)
	if !ok do return "git didn't answer in time", false
	b := js_new("[")
	rest := code == 0 ? out : ""
	for line in strings.split_lines_iterator(&rest) {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 3 do continue
		js_open(&b)
		js_put(&b, "name", f[1])
		js_put(&b, "sha", f[2])
		js_put(&b, "current", f[0] == "*")
		strings.write_byte(&b, '}')
	}
	return js_end(&b, "]"), true
}

// ── Other programs ───────────────────────────────────────────────────────────

@(private = "file")
call_exec :: proc(c: ^Plugin_Call) -> (string, bool) {
	bin := json_obj_str(c.arg, "bin")
	args := make([dynamic]string, 1, 8, context.temp_allocator)
	args[0] = bin
	if list, is_list := c.arg["args"].(json.Array); is_list {
		for v in list {
			s, is_str := v.(json.String)
			if !is_str do return "exec: every argument must be text", false
			append(&args, s)
		}
	}
	if ok, why := plugin_validate_exec(bin, args[1:], &c.p.perms); !ok do return why, false
	if len(cli_find_bin(bin)) == 0 do return fmt.tprintf("%s isn't installed", bin), false
	cwd := plugin_call_cwd(c)
	out, err: string
	code: int
	ran: bool
	if bin == "git" do out, err, code, ran = plugin_git(args[1:], cwd)
	else do out, err, code, ran = plugin_run(args[:], cwd, PLUGIN_EXEC_TIMEOUT)
	if !ran do return fmt.tprintf("%s didn't start, or didn't end in time", bin), false
	b := js_new("{")
	js_put(&b, "code", i64(code))
	js_put(&b, "stdout", plugin_redact_secrets(out[:min(len(out), 2 << 20)]))
	js_put(&b, "stderr", plugin_redact_secrets(err[:min(len(err), 64 << 10)]))
	return js_end(&b, "}"), true
}

// A tool of an MCP server the person has on in Diri, through the same gateway agents use.
@(private = "file")
call_mcp :: proc(c: ^Plugin_Call) -> (string, bool) {
	server, tool := json_obj_str(c.arg, "server"), json_obj_str(c.arg, "tool")
	if !mcpx_valid_slug(server) || !plugin_perm_has(&c.p.perms, fmt.tprintf("mcp:%s", server)) do return fmt.tprintf("mcp.call needs the mcp:%s permission in manifest.json", server), false
	if len(tool) == 0 do return "mcp.call needs a tool name", false
	plan, on := mcpx_inject_plan(fmt.tprintf("plugin-%s", c.p.entry.id))
	if !on do return "no MCP servers are on in Diri", false
	args := mcpx_raw(c.arg, "args")
	b := js_new(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{`)
	js_put(&b, "name", tool)
	js_key(&b, "arguments")
	strings.write_string(&b, len(args) > 0 && args[0] == '{' ? args : "{}")
	body := js_end(&b, "}}")
	r := mcpx_http("POST", fmt.tprintf("http://127.0.0.1:%d/mcp/%s", plan.port, server), {"Content-Type: application/json", fmt.tprintf("Authorization: Bearer %s", plan.token)}, body, 300)
	defer mcpx_http_resp_destroy(&r)
	if r.status == 404 do return fmt.tprintf("the MCP server %s is not on in Diri", server), false
	v, perr := json.parse(transmute([]u8)r.body, parse_integers = true, allocator = context.temp_allocator)
	o, is_obj := v.(json.Object)
	if r.status != 200 || perr != .None || !is_obj do return "Diri's MCP servers couldn't be reached", false
	if e, failed := o["error"].(json.Object); failed do return json_obj_str(e, "message", "the MCP server refused the call"), false
	return mcpx_raw(o, "result"), true
}

// ── What Diri has in memory ──────────────────────────────────────────────────

@(private = "file")
put_thread :: proc(b: ^strings.Builder, th: ^Store_Thread) {
	js_open(b)
	js_put(b, "id", th.id)
	js_put(b, "title", th.title)
	js_put(b, "cwd", th.cwd)
	js_put(b, "running", th.running)
	js_put(b, "updated", th.updated_at * 1000)
	js_put(b, "messages", i64(len(th.messages)))
	last := len(th.messages) > 0 ? th.messages[len(th.messages) - 1].text : ""
	js_put(b, "preview", last[:utf8_prefix_len(last, 160)])
	strings.write_byte(b, '}')
}

@(private = "file")
call_threads_list :: proc(c: ^Plugin_Call) -> (string, bool) {
	b := js_new("[")
	n := 0
	for &th in c.app.client.state.threads {
		if th.archived do continue
		if n += 1; n > 200 do break
		put_thread(&b, &th)
	}
	return js_end(&b, "]"), true
}

@(private = "file")
call_threads_active :: proc(c: ^Plugin_Call) -> (string, bool) {
	th := app_active_store_thread(c.app)
	if th == nil do th = plugin_neighbour_thread(c.app, c.inst)
	if th == nil do return "null", true
	b := js_new("")
	put_thread(&b, th)
	return strings.to_string(b), true
}

@(private = "file")
call_events_list :: proc(c: ^Plugin_Call) -> (string, bool) {
	b := js_new("[")
	log := c.app.client.events.log
	#reverse for &ev, i in log {
		if len(log) - i > 100 do break
		js_open(&b)
		js_put(&b, "id", ev.id)
		js_put(&b, "source", ev.source)
		js_put(&b, "type", ev.event_type)
		js_put(&b, "summary", ev.summary)
		js_put(&b, "time", ev.timestamp_ms)
		js_put(&b, "threadId", ev.thread_id)
		strings.write_byte(&b, '}')
	}
	return js_end(&b, "]"), true
}

@(private = "file")
call_notes_list :: proc(c: ^Plugin_Call) -> (string, bool) {
	b := js_new("[")
	for &a in c.app.agents[:c.app.agent_count] {
		if row_kind(&a) != .Note || a.archived do continue
		js_open(&b)
		js_put(&b, "id", len(row_note_id(&a)) > 0 ? row_note_id(&a) : agent_id(&a))
		js_put(&b, "title", string(a.title_buf[:a.title_len]))
		js_put(&b, "updated", a.sort_ts * 1000)
		strings.write_byte(&b, '}')
	}
	return js_end(&b, "]"), true
}

@(private = "file")
call_schedules_list :: proc(c: ^Plugin_Call) -> (string, bool) {
	b := js_new("[")
	for &s in g_sched_ui.list {
		js_open(&b)
		js_put(&b, "id", s.id)
		js_put(&b, "name", s.name)
		js_put(&b, "on", !s.paused)
		js_put(&b, "next", s.next_due * 1000)
		strings.write_byte(&b, '}')
	}
	return js_end(&b, "]"), true
}

// ── Acting for the person ────────────────────────────────────────────────────

// True once per click in the plugin's tab, and only soon after it.
@(private = "file")
plugin_use_click :: proc(inst: ^Plugin_Instance) -> bool {
	fresh := inst.click_unused && time.tick_since(inst.clicked_at) <= PLUGIN_GESTURE
	inst.click_unused = false
	return fresh
}

@(private = "file") NEEDS_CLICK :: "this only works right after a click in the plugin"

@(private = "file")
call_threads_send :: proc(c: ^Plugin_Call) -> (string, bool) {
	id, text := json_obj_str(c.arg, "thread_id"), strings.trim_space(json_obj_str(c.arg, "text"))
	if len(id) == 0 || len(text) == 0 do return "threads.send needs a thread id and a message", false
	if len(text) > 16 << 10 do return "the message is longer than 16 KB", false
	th: ^Store_Thread
	for &t in c.app.client.state.threads do if t.id == id do th = &t
	if th == nil do return "there is no such thread", false
	images := make([dynamic]string, context.temp_allocator)
	if list, given := c.arg["images"].(json.Array); given {
		if len(list) > PLUGIN_SEND_IMAGES_MAX do return fmt.tprintf("a message can have %d pictures at most", PLUGIN_SEND_IMAGES_MAX), false
		for v in list {
			id, is_id := v.(json.Integer)
			path := is_id ? plugin_proc_image(c.p, int(id)).path : ""
			if len(path) == 0 do return "threads.send: every picture must come from fs.image", false
			append(&images, path)
		}
	}
	if !daemon_client_connected(&c.app.client) do return "Diri isn't connected to its agents right now", false
	if !plugin_use_click(c.inst) do return NEEDS_CLICK, false
	sent := &c.inst.sent_at
	oldest := 0
	for t, i in sent do if time.tick_diff(t, sent[oldest]) > 0 do oldest = i
	if sent[oldest] != {} && time.tick_since(sent[oldest]) < time.Minute do return "a plugin can send three messages a minute", false
	// The agent has to know who is talking.
	if !daemon_client_send_prompt(&c.app.client, id, -1, "", fmt.tprintf("[From the %s plugin] %s", c.p.entry.name, text), th.cwd, images[:]) do return "the message couldn't be sent", false
	sent[oldest] = time.tick_now()
	return "null", true
}

@(private = "file")
call_open_thread :: proc(c: ^Plugin_Call) -> (string, bool) {
	i := find_agent_idx_by_id(c.app, json_obj_str(c.arg, "id"))
	if i < 0 do return "there is no such thread", false
	if !plugin_use_click(c.inst) do return NEEDS_CLICK, false
	select_agent(c.app, i)
	return "null", true
}

@(private = "file")
call_open_note :: proc(c: ^Plugin_Call) -> (string, bool) {
	id := json_obj_str(c.arg, "id")
	for &a, i in c.app.agents[:c.app.agent_count] {
		if row_kind(&a) != .Note || len(id) == 0 || (row_note_id(&a) != id && agent_id(&a) != id) do continue
		if !plugin_use_click(c.inst) do return NEEDS_CLICK, false
		select_agent(c.app, i)
		return "null", true
	}
	return "there is no such note", false
}

@(private = "file")
call_open_diff :: proc(c: ^Plugin_Call) -> (string, bool) {
	cwd := plugin_call_cwd(c)
	if len(cwd) == 0 do return "no project is open", false
	sha := json_obj_str(c.arg, "sha")
	for ch in transmute([]u8)sha do if !((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')) do return "nav.openDiff needs a commit's full id", false
	if len(sha) != 0 && len(sha) != 40 && len(sha) != 64 do return "nav.openDiff needs a commit's full id", false
	if !plugin_use_click(c.inst) do return NEEDS_CLICK, false
	diff_view_open(c.app, cwd, false)
	if len(sha) > 0 do diff_commits_show(cwd, sha)
	return "null", true
}

@(private = "file")
call_open_file :: proc(c: ^Plugin_Call) -> (string, bool) {
	root := plugin_call_cwd(c)
	path, _, err := plugin_project_file(root, json_obj_str(c.arg, "path"))
	if len(err) > 0 do return err, false
	if !plugin_use_click(c.inst) do return NEEDS_CLICK, false
	if !diff_view_open_file(c.app, path_own(root), path, i32(max(1, json_obj_int(c.arg, "line"))), 1) do return "the file couldn't be opened", false
	return "null", true
}

@(private = "file")
call_open_url :: proc(c: ^Plugin_Call) -> (string, bool) {
	url := json_obj_str(c.arg, "url")
	if ok, why := plugin_validate_open_url(url, &c.p.perms); !ok do return why, false
	if !plugin_use_click(c.inst) do return NEEDS_CLICK, false
	diri_os_open_url(strings.clone_to_cstring(url, context.temp_allocator))
	return "null", true
}

// ── Events ───────────────────────────────────────────────────────────────────

// `diri.on(name, fn)`. The event says that something changed; the plugin reads it again.
Plugin_Event :: enum { Threads, Events, Notes, Schedules, Git, Project, Shown, Files }

@(rodata, private = "file")
EVENT_NAMES := [Plugin_Event]string{.Threads = "threads", .Events = "events", .Notes = "notes", .Schedules = "schedules", .Git = "git", .Project = "project", .Shown = "shown", .Files = "files"}

@(private = "file")
call_on :: proc(c: ^Plugin_Call) -> (string, bool) {
	name := json_obj_str(c.arg, "name")
	for n, ev in EVENT_NAMES {
		if n != name do continue
		if ev <= .Git {
			needs := fmt.tprintf("%s:read", name)
			if !plugin_perm_has(&c.p.perms, needs) do return fmt.tprintf("diri.on(\"%s\") needs the %s permission in manifest.json", name, needs), false
		}
		if ev == .Files {
			has_folder := false
			for perm in c.p.perms.raw do if strings.has_prefix(perm, PLUGIN_FOLDER_PERM) { has_folder = true; break }
			if !has_folder do return "diri.on(\"files\") needs a permission to read a folder in manifest.json, such as fs:read:~/notes", false
		}
		c.inst.wants += {ev}
		c.inst.seen[ev] = plugin_event_stamp(c.app, c.inst, ev)
		return "null", true
	}
	return fmt.tprintf("diri.on: there is no event named \"%s\"", name), false
}

// Changes whenever files or commits may have: an agent or a terminal's program began or ended, Diri did
// something with git, or the person came back from another app.
plugin_work_stamp :: proc(app: ^App_State) -> (stamp: u64) {
	stamp = g_dga.done_rev + g_plugin_returns
	for &t in app.client.state.threads do if thread_working(&t) do stamp = stamp * 31 + u64(len(t.id)) + 1
	for t in app.terms do if t != nil do stamp = stamp * 31 + u64(t.tn.gen)
	return
}

@(private = "file")
plugin_event_stamp :: proc(app: ^App_State, inst: ^Plugin_Instance, ev: Plugin_Event) -> (stamp: u64) {
	switch ev {
	case .Threads: // and which one threads.active says
		th := app_active_store_thread(app)
		if th == nil do th = plugin_neighbour_thread(app, inst)
		return app.client.dirty_version * 31 + (th != nil ? xxhash.XXH3_64_default(transmute([]u8)th.id) : 0)
	case .Events:  return app.client.events_version
	case .Notes:
		for &a in app.agents[:app.agent_count] do if row_kind(&a) == .Note do stamp = stamp * 31 + u64(a.sort_ts) + u64(a.title_len) + 1
	case .Schedules:
		for &s in g_sched_ui.list do stamp = stamp * 31 + u64(s.next_due) + (s.paused ? 2 : 1)
	case .Git: return plugin_work_stamp(app)
	case .Project: return inst.cwd_rev
	case .Shown:   return inst.shown_rev + g_plugin_returns
	case .Files:   return sync.atomic_load(&inst.running.files_rev)
	}
	return
}

// Tells the plugin about what it listens to and has changed since.
plugin_events_push :: proc(app: ^App_State, inst: ^Plugin_Instance) {
	for ev in inst.wants {
		stamp := plugin_event_stamp(app, inst, ev)
		if stamp == inst.seen[ev] do continue
		if wait := PLUGIN_EVENT_EVERY - time.tick_since(inst.told_at[ev]); inst.told_at[ev] != {} && wait > 0 {
			frame_wake_after(time.duration_seconds(wait))
			continue
		}
		inst.told_at[ev] = time.tick_now()
		inst.seen[ev] = stamp
		plugin_proc_event(inst.running, EVENT_NAMES[ev])
	}
}
