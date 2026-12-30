package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// "@" in the iPhone app's message box ("mentions" in /api/health's features):
//
//   GET /api/session/<id>/mentions?q=   agents to tag (chats only), then folders and files of its folder
//   GET /api/mentions?cwd=&q=           folders and files for New Chat
//
// {"items":[{"kind":"agent","name":"@Opus","detail":"…","provider":"claude"},
//           {"kind":"folder","path":"src/"},{"kind":"file","path":"src/a.ts"}],"indexing":false}
//
// The list, its order and what git ignores are the Mac's (mention_files_list, mention_picker.odin).
// The app's own list lives in the app, so the daemon keeps one here: the last folder a phone asked
// about, read on a thread of its own and let go when no phone has asked for a while.

PHONE_MENTION_FILES_MAX :: 200_000
PHONE_MENTION_DIRS_MAX  :: 50_000
PHONE_MENTION_QUERY_MAX :: 127 // the Mac's picker keeps as much (Mention_Popup_State)
PHONE_MENTION_FRESH     :: 30 * time.Second
PHONE_MENTION_IDLE      :: 2 * time.Minute
PHONE_MENTION_WAIT      :: 1200 * time.Millisecond

@(private = "file")
Pm_List :: struct {
	paths:                                [dynamic]string,
	masks, base_masks, path_bg, base_bg:  [dynamic]u64,
	base_offs:                            [dynamic]u16,
}

@(private = "file")
Pm_Index :: struct {
	root:        string,
	blob:        []u8, // every path points into it
	files, dirs: Pm_List,
	whole:       bool, // new files too, not only the ones git tracks
	at:          time.Tick,
}

@(private = "file")
g_pm: struct {
	mu:     sync.Mutex,
	cond:   sync.Cond, // an index arrived, or one is wanted
	idx:    Pm_Index,
	want:   string,    // the folder to read next, "" = none
	worker: bool,
	gen:    int,       // a worker of an older one leaves
	used:   time.Tick,
}

@(private = "file")
pm_list_make :: proc(paths: [dynamic]string, h: runtime.Allocator) -> (l: Pm_List) {
	l.paths = paths
	l.masks, l.base_masks, l.path_bg, l.base_bg, l.base_offs = mention_build_file_index(paths[:], h)
	return
}

@(private = "file")
pm_list_free :: proc(l: ^Pm_List) {
	delete(l.paths)
	delete(l.masks)
	delete(l.base_masks)
	delete(l.path_bg)
	delete(l.base_bg)
	delete(l.base_offs)
	l^ = {}
}

@(private = "file")
pm_free :: proc(x: ^Pm_Index) {
	h := runtime.heap_allocator()
	pm_list_free(&x.files)
	pm_list_free(&x.dirs)
	delete(x.blob, h)
	delete(x.root, h)
	x^ = {}
}

phone_mentions_reset :: proc() {
	sync.mutex_guard(&g_pm.mu)
	g_pm.gen += 1
	g_pm.worker = false
	pm_free(&g_pm.idx)
	delete(g_pm.want, runtime.heap_allocator())
	g_pm.want = ""
	sync.cond_broadcast(&g_pm.cond)
}

// Reads `root`. A folder of its own that git lists as "name/" is a folder here.
@(private = "file")
pm_build :: proc(root: string, whole: bool) -> (x: Pm_Index) {
	h := runtime.heap_allocator()
	x.root = strings.clone(root, h)
	x.whole = whole
	paths: [dynamic]string
	x.blob, paths = mention_files_list(root, h, PHONE_MENTION_FILES_MAX, whole)
	dirs := make([dynamic]string, 0, 256, h)
	seen := make(map[string]bool, 1024, context.temp_allocator)
	add :: proc(dirs: ^[dynamic]string, seen: ^map[string]bool, path: string) {
		d := path
		for len(dirs) < PHONE_MENTION_DIRS_MAX && len(d) > 0 && !(d in seen^) {
			seen[d] = true
			append(dirs, d)
			sl := strings.last_index_byte(d, '/')
			if sl <= 0 do break
			d = d[:sl]
		}
	}
	n := 0
	last := ""
	for p in paths {
		if len(p) > 1 && p[len(p) - 1] == '/' {
			add(&dirs, &seen, p[:len(p) - 1])
			continue
		}
		paths[n] = p
		n += 1
		sl := strings.last_index_byte(p, '/')
		if sl <= 0 || p[:sl] == last do continue
		last = p[:sl]
		add(&dirs, &seen, last)
	}
	resize(&paths, n)
	slice.sort(dirs[:])
	x.files, x.dirs = pm_list_make(paths, h), pm_list_make(dirs, h)
	x.at = time.tick_now()
	return
}

@(private = "file")
pm_worker :: proc(gen: int) {
	h := runtime.heap_allocator()
	sync.mutex_lock(&g_pm.mu)
	for g_pm.gen == gen {
		if len(g_pm.want) == 0 {
			if time.tick_since(g_pm.used) > PHONE_MENTION_IDLE {
				pm_free(&g_pm.idx)
				g_pm.worker = false
				break
			}
			_ = sync.cond_wait_with_timeout(&g_pm.cond, &g_pm.mu, PHONE_MENTION_IDLE)
			continue
		}
		root := strings.clone(g_pm.want, h)
		defer delete(root, h)
		first := g_pm.idx.root != root
		sync.mutex_unlock(&g_pm.mu)
		// In a large repository git takes seconds to look for new files, and none to say which it has.
		for whole in ([2]bool{false, true}) {
			if !whole && !first do continue
			x := pm_build(root, whole)
			free_all(context.temp_allocator)
			sync.mutex_lock(&g_pm.mu)
			if g_pm.gen != gen || (!whole && len(x.files.paths) == 0) {
				pm_free(&x)
			} else {
				pm_free(&g_pm.idx)
				g_pm.idx = x
			}
			sync.cond_broadcast(&g_pm.cond)
			sync.mutex_unlock(&g_pm.mu)
		}
		sync.mutex_lock(&g_pm.mu)
		if g_pm.gen == gen {
			delete(g_pm.want, h)
			g_pm.want = ""
			sync.cond_broadcast(&g_pm.cond) // someone may wait to ask for another folder
		}
	}
	sync.mutex_unlock(&g_pm.mu)
}

// Asks for `root` unless what is here is fresh. Under the lock.
@(private = "file")
pm_want_locked :: proc(root: string) {
	h := runtime.heap_allocator()
	g_pm.used = time.tick_now()
	if len(g_pm.want) > 0 do return // one at a time; whoever waits asks again
	if g_pm.idx.root == root && g_pm.idx.whole && time.tick_since(g_pm.idx.at) < PHONE_MENTION_FRESH do return
	g_pm.want = strings.clone(root, h)
	if g_pm.worker {
		sync.cond_broadcast(&g_pm.cond)
		return
	}
	g_pm.worker = true
	if thread.create_and_start_with_poly_data(g_pm.gen, pm_worker, self_cleanup = true) == nil {
		g_pm.worker = false
		delete(g_pm.want, h)
		g_pm.want = ""
	}
}

// The home folder and the disk are no project: listing them would go through everything the person has.
@(private = "file")
pm_root_ok :: proc(root: string) -> bool {
	if len(root) < 2 || !path_abs(root) do return false
	home := strings.trim_right(os.get_env("HOME", context.temp_allocator), "/")
	return strings.trim_right(root, "/") != home && os.is_dir(root)
}

@(private = "file")
pm_index :: proc(l: ^Pm_List) -> Mention_File_Index {
	return {l.paths[:], l.masks[:], l.base_masks[:], l.path_bg[:], l.base_bg[:], l.base_offs[:]}
}

@(private = "file")
pm_write :: proc(sb: ^strings.Builder, n: ^int, path: string, folder: bool) {
	if n^ > 0 do strings.write_byte(sb, ',')
	n^ += 1
	strings.write_string(sb, folder ? `{"kind":"folder","path":` : `{"kind":"file","path":`)
	phone_json_str(sb, folder ? strings.concatenate({path, "/"}, context.temp_allocator) : path)
	strings.write_byte(sb, '}')
}

// Writes up to `room` folders and files that fit `q`, best first. True while more may come.
@(private = "file")
pm_write_paths :: proc(sb: ^strings.Builder, n: ^int, root, q: string, room: int) -> (indexing: bool) {
	if !pm_root_ok(root) do return false
	deadline := time.tick_now()
	sync.mutex_guard(&g_pm.mu)
	for {
		pm_want_locked(root)
		if g_pm.idx.root == root do break
		left := PHONE_MENTION_WAIT - time.tick_since(deadline)
		if left <= 0 do return true
		if !sync.cond_wait_with_timeout(&g_pm.cond, &g_pm.mu, left) && g_pm.idx.root != root do return true
	}
	x := &g_pm.idx
	end := n^ + room
	if len(q) == 0 { // what is at the top, folders first
		for d in x.dirs.paths do if n^ < end && strings.index_byte(d, '/') < 0 do pm_write(sb, n, d, true)
		top := make([dynamic]string, context.temp_allocator)
		for f in x.files.paths do if strings.index_byte(f, '/') < 0 do append(&top, f)
		slice.sort(top[:])
		for f in top do if n^ < end do pm_write(sb, n, f, false)
		return !x.whole
	}
	files, dirs: [MAX_MENTION_CANDIDATES]Mention_Candidate
	dq := strings.trim_right(q, "/")
	nf := mention_rank_file_candidates(q, pm_index(&x.files), files[:], 0)
	nd := mention_rank_file_candidates(dq == q ? q : "", pm_index(&x.dirs), dirs[:], 0) // "src/": what is in it
	i, j := 0, 0
	for n^ < end && (i < nf || j < nd) {
		folder := i >= nf || (j < nd && dirs[j].score > files[i].score)
		c := folder ? &dirs[j] : &files[i]
		if folder do j += 1
		else do i += 1
		f, _ := c.payload.(Mention_File)
		pm_write(sb, n, mention_path(&f), folder)
	}
	return !x.whole
}

@(private = "file")
Pm_Query :: struct {
	id, q:     string,
	found:     bool,
	cwd, host: string,          // heap
	agents:    strings.Builder, // heap
	n:         int,
}

@(private = "file")
pm_query :: proc(r: ^Phone_Request, res: ^Phone_Response) -> (q: string, ok: bool) {
	q, _ = phone_query(r, "q")
	if len(q) > PHONE_MENTION_QUERY_MAX {
		phone_error(res, 400, "that's too long to look for")
		return
	}
	for c in transmute([]u8)q do if c <= ' ' || c == 0x7f {
		phone_error(res, 400, "a mention has no spaces")
		return
	}
	return q, true
}

@(private = "file")
pm_answer :: proc(res: ^Phone_Response, agents: string, n_agents: int, root, q: string) {
	paths := strings.builder_make(context.temp_allocator)
	n := 0
	indexing := pm_write_paths(&paths, &n, root, q, MAX_MENTION_CANDIDATES - min(n_agents, MENTION_AGENTS_WITH_FILES))
	sb := strings.builder_make(context.temp_allocator)
	strings.write_string(&sb, `{"items":[`)
	// As on the Mac: a few agents when files fit too.
	left := n > 0 ? MENTION_AGENTS_WITH_FILES : MAX_MENTION_CANDIDATES
	rows := agents
	k := 0
	for row in strings.split_lines_iterator(&rows) {
		if k >= left do break
		if k > 0 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, row)
		k += 1
	}
	if k > 0 && n > 0 do strings.write_byte(&sb, ',')
	strings.write_string(&sb, strings.to_string(paths))
	fmt.sbprintf(&sb, `],"indexing":%v}`, indexing)
	phone_ok(res, strings.to_string(sb))
}

phone_mentions :: proc(r: ^Phone_Request, res: ^Phone_Response) {
	q, ok := pm_query(r, res)
	if !ok do return
	raw, _ := phone_query(r, "cwd")
	cwd, cwd_ok := phone_skills_validate_cwd(raw)
	if !cwd_ok {
		phone_error(res, 400, "that isn't a valid folder")
		return
	}
	pm_answer(res, "", 0, cwd, q)
}

phone_session_mentions :: proc(r: ^Phone_Request, res: ^Phone_Response, id: string, surface: Phone_Surface) {
	text, ok := pm_query(r, res)
	if !ok do return
	#partial switch surface {
	case .Chat:
		q := Pm_Query{id = id, q = text, agents = strings.builder_make()}
		defer {
			delete(q.cwd)
			delete(q.host)
			strings.builder_destroy(&q.agents)
		}
		reached := phone_on_main(&q, proc(d: ^Daemon, q: ^Pm_Query) {
			ti := store_find_thread(&d.state, q.id)
			if ti < 0 || d.state.threads[ti].closed_bg do return
			th := &d.state.threads[ti]
			q.found = true
			q.cwd, q.host = strings.clone(daemon_thread_cwd(d, th, "")), strings.clone(th.host)
			found: [MAX_MENTION_CANDIDATES]Mention_Candidate
			names := [Agent_Provider]string{.Claude = "claude", .Codex = "codex", .Gemini = "gemini", .Grok = "grok", .Acp = "acp"}
			for &c in found[:mention_build_candidates(q.q, found[:])] {
				a := c.payload.(Mention_Agent) or_continue
				if model_provider_status(a.model.provider) == .Unavailable do continue
				strings.write_string(&q.agents, `{"kind":"agent","name":`)
				phone_json_str(&q.agents, mention_candidate_handle(&c))
				strings.write_string(&q.agents, `,"detail":`)
				phone_json_str(&q.agents, mention_candidate_subtitle(&c))
				fmt.sbprintf(&q.agents, `,"provider":"%s"}}%s`, names[a.model.provider], "\n")
				q.n += 1
			}
		})
		if !reached {
			phone_unavailable(res)
			return
		}
		if !q.found {
			phone_error(res, 404, "no such session")
			return
		}
		pm_answer(res, strings.to_string(q.agents), q.n, len(q.host) > 0 ? "" : q.cwd, text)
	case .Term:
		cwd, host := phone_session_dir(id, surface)
		pm_answer(res, "", 0, len(host) > 0 ? "" : cwd, text)
	case:
		phone_error(res, 400, "a note has nothing to mention")
	}
}

// The agents tagged in what the person typed. "@codex/readme.md" is a path, whatever it starts with.
phone_mention_targets :: proc(typed: string) -> []Model_Spec {
	if strings.index_byte(typed, '@') < 0 do return nil
	out := make([dynamic]Model_Spec, context.temp_allocator)
	next: for m in mention_parse_all(typed, context.temp_allocator) {
		if m.end < len(typed) && typed[m.end] == '/' do continue
		for t in out do if t.id == m.model.id do continue next
		append(&out, m.model)
	}
	return out[:]
}
