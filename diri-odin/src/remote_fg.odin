package diri

// Remote terminals get the same program names, icons and plain-program dots as local ones. The
// holder owns the PTY, so it reads the foreground program on the host (after output or input,
// debounced) and sends an Fg frame only when it changes. The link thread keeps the latest per
// session; the main thread applies it through term_fg_tick, which is where local terminals run
// tcgetpgrp. No polling: a changed program bumps one counter and requests a frame.
//
// Branches for the ⌘T checkout menu: Repo_Find asks the host for its clone of a project (by
// origin URL) and its current branch; answers are cached per host for the session.

import "core:strings"
import "core:sync"
import rp "../rproto"

Remote_Fg :: struct {
	sid:  string,
	gen:  u32,
	pid:  i32,
	exe:  string,
	argv: []string,
	cwd:  string,
	jobs: int,
}

Remote_Repo_State :: enum u8 {
	Pending,
	Found,
	Missing,
}

Remote_Repo :: struct {
	key:    string, // origin key
	state:  Remote_Repo_State,
	path:   string,
	branch: string,
}

g_remote_fg_gen: u32 // bumped by link threads on any Fg change (atomic)

@(private = "file")
remote_fg_free :: proc(f: ^Remote_Fg) {
	delete(f.exe)
	delete(f.cwd)
	for a in f.argv do delete(a)
	delete(f.argv)
}

// Link thread: an Fg frame from a holder.
remote_on_fg :: proc(cn: ^Remote_Conn, payload: []u8) {
	f, ok := rp.read_fg(payload)
	if !ok do return
	sync.mutex_lock(&cn.mu)
	slot := -1
	for e, i in cn.fgs do if e.sid == f.sid { slot = i; break }
	if slot < 0 {
		append(&cn.fgs, Remote_Fg{sid = strings.clone(f.sid)})
		slot = len(cn.fgs) - 1
	}
	e := &cn.fgs[slot]
	remote_fg_free(e)
	e.gen += 1
	e.pid = f.pid
	e.exe = strings.clone(f.exe)
	e.cwd = strings.clone(f.cwd)
	e.jobs = int(f.jobs)
	e.argv = make([]string, len(f.argv))
	for a, i in f.argv do e.argv[i] = strings.clone(a)
	sync.mutex_unlock(&cn.mu)
	sync.atomic_add(&g_remote_fg_gen, 1)
	remote_request_render()
}

// Link thread teardown.
remote_fgs_destroy :: proc(cn: ^Remote_Conn) {
	for &e in cn.fgs {
		remote_fg_free(&e)
		delete(e.sid)
	}
	delete(cn.fgs)
	for r in cn.repos {
		delete(r.key)
		delete(r.path)
		delete(r.branch)
	}
	delete(cn.repos)
	for k in cn.repo_reqs do delete(k)
	delete(cn.repo_reqs)
}

// term_fg_tick for a remote terminal: applies the host's latest report. True when it changed.
remote_fg_tick :: proc(ts: ^Term_Session, now_sec: f64) -> bool {
	gen := sync.atomic_load(&g_remote_fg_gen)
	li := -1
	for l, i in g_remote.links do if l.app_fd == ts.master_fd { li = i; break }
	if li < 0 do return false
	link := &g_remote.links[li]
	if link.fg_seen == gen do return false
	link.fg_seen = gen
	cn := remote_host_conn(link.host)
	if cn == nil do return false
	sync.mutex_lock(&cn.mu)
	defer sync.mutex_unlock(&cn.mu)
	for &e in cn.fgs {
		if e.sid != link.sid do continue
		if e.gen == link.fg_gen do return false
		link.fg_gen = e.gen
		return remote_fg_apply(ts, e.pid, e.exe, e.argv, e.cwd, now_sec, e.jobs)
	}
	return false
}

// Same bookkeeping as term_fg_tick after a local inspection.
remote_fg_apply :: proc(ts: ^Term_Session, pid: i32, exe: string, argv: []string, cwd: string, now_sec: f64, jobs := 0) -> (changed: bool) {
	fg := &ts.tn
	fg.jobs = jobs
	p := term_prog_classify(exe, argv)
	prev_checked := fg.checked_sec
	fg.checked_sec = now_sec
	fg.checks += 1
	if !(fg.valid && pid == fg.pid && term_prog_label(&p) == term_prog_label(&fg.prog)) {
		fg.since_sec = fg.valid ? prev_checked : 0
		fg.gen += 1
		changed = true
	}
	if len(cwd) > 0 && cwd != string(fg.cwd_buf[:fg.cwd_len]) {
		fg.cwd_len = copy(fg.cwd_buf[:], cwd)
		fg.gen += 1
		changed = true
	}
	fg.prog = p
	fg.pid = pid
	fg.valid = true
	return
}

// ── Remote clones for the checkout menu ──────────────────────────────────────

// Link thread: queue a Repo_Find (sent now if online, else when the link comes up).
remote_repo_request :: proc(cn: ^Remote_Conn, key: string) {
	append(&cn.repo_reqs, strings.clone(key))
}

// Link thread: flush queued requests onto the link.
remote_repo_flush :: proc(cn: ^Remote_Conn) {
	for k in cn.repo_reqs {
		w, s := rp.begin(&cn.out, .Repo_Find)
		rp.put_u32(w, 0)
		rp.put_str(w, k)
		rp.end(w, s)
		append(&cn.repo_sent, k)
	}
	clear(&cn.repo_reqs)
}

// Link thread: Repo_Found answers arrive in request order.
remote_on_repo_found :: proc(cn: ^Remote_Conn, payload: []u8) {
	r := rp.reader(payload)
	_ = rp.get_u32(&r)
	path := rp.get_str(&r)
	branch := ""
	if r.off < len(r.data) do branch = rp.get_str(&r)
	if !r.ok || len(cn.repo_sent) == 0 do return
	key := cn.repo_sent[0]
	ordered_remove(&cn.repo_sent, 0)
	sync.mutex_lock(&cn.mu)
	for &e in cn.repos {
		if e.key != key do continue
		e.state = len(path) > 0 ? .Found : .Missing
		e.path = strings.clone(path)
		e.branch = strings.clone(branch)
	}
	sync.mutex_unlock(&cn.mu)
	delete(key)
	remote_request_render()
}

// Main thread: the host's clone of the project with origin `key`. Asks once; Pending until the
// host answers (or while it is unreachable).
remote_repo_lookup :: proc(cn: ^Remote_Conn, key: string) -> (state: Remote_Repo_State, path, branch: string) {
	if cn == nil || len(key) == 0 do return .Missing, "", ""
	sync.mutex_lock(&cn.mu)
	for e in cn.repos {
		if e.key == key {
			state, path, branch = e.state, e.path, e.branch
			sync.mutex_unlock(&cn.mu)
			return
		}
	}
	append(&cn.repos, Remote_Repo{key = strings.clone(key), state = .Pending})
	sync.mutex_unlock(&cn.mu)
	remote_conn_push(cn, Remote_Cmd{kind = .Repo_Find, sid = strings.clone(key)})
	return .Pending, "", ""
}
