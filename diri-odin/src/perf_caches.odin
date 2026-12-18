package diri

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// RESTORE & PERFORMANCE PARITY:
//   1. Parked-chat restore without switching the selected worktree or stealing
//      active selection / focus (`restore_parked_session`).
//   2. Conversation summary & ID->index lookup cache (`Conv_Summary_Cache`).
//   3. Project/worktree git metadata cache (`Project_Meta_Cache`) with HEAD
//      mtime + TTL invalidation to avoid repeated filesystem/git lookups.
// ═════════════════════════════════════════════════════════════════════════════

// ── 1. Parked-chat restore (preserves active selection, worktree & focus) ────

// Restores the most recently closed session (or a specific closed chat by `tid`)
// back into the sidebar WITHOUT switching `app.active_agent`, `app.checkout`
// (selected worktree/branch), `app.new_chat_group`, or `app.beh.focused_id`.
restore_parked_session :: proc(app: ^App_State, tid := "") -> bool {
	if app == nil do return false

	// Snapshot active selection, selected worktree/branch, and UI focus so nothing steals them.
	saved_active_tid_buf: [64]u8
	saved_active_tid_len := 0
	if cur := app_active_thread_id(app); len(cur) > 0 {
		saved_active_tid_len = min(len(cur), len(saved_active_tid_buf))
		copy(saved_active_tid_buf[:saved_active_tid_len], cur[:saved_active_tid_len])
	}
	saved_checkout := app.checkout
	saved_group := app.new_chat_group
	saved_focus := app.beh.focused_id
	saved_prev_active := app.prev_active_agent

	defer {
		app.checkout = saved_checkout
		app.new_chat_group = saved_group
		app.beh.focused_id = saved_focus
		app.prev_active_agent = saved_prev_active
		// Never arm pending auto-select when restoring parked.
		app.pending_select_newest = false
		app.pending_select_tid_len = 0
		if saved_active_tid_len > 0 {
			want := string(saved_active_tid_buf[:saved_active_tid_len])
			if idx := find_agent_idx_by_id(app, want); idx >= 0 {
				app.active_agent = idx
				app_set_active_thread_id(app, want)
			}
		}
	}

	// Specific thread ID from journal/daemon (parked reopen).
	if len(tid) > 0 {
		if find_agent_idx_by_id(app, tid) >= 0 do return true
		// Check local undo stack first for matching tid.
		found_undo := -1
		for i := app.undo_closed_count - 1; i >= 0; i -= 1 {
			if agent_id(&app.undo_closed[i].agent) == tid {
				found_undo = i
				break
			}
		}
		if found_undo >= 0 {
			entry := app.undo_closed[found_undo]
			for i := found_undo; i < app.undo_closed_count - 1; i += 1 {
				app.undo_closed[i] = app.undo_closed[i + 1]
			}
			app.undo_closed_count -= 1
			if daemon_client_connected(&app.client) && row_kind(&entry.agent) == .Chat {
				_ = daemon_client_journal_reopen_parked(&app.client, tid)
			}
			return parked_insert_restored_entry(app, entry)
		}
		if daemon_client_connected(&app.client) {
			return daemon_client_journal_reopen_parked(&app.client, tid)
		}
		return false
	}

	// No specific tid: restore newest closed entry as parked.
	if app.undo_closed_count <= 0 {
		if daemon_client_connected(&app.client) {
			return daemon_client_restore_closed_parked(&app.client)
		}
		return false
	}
	app.undo_closed_count -= 1
	entry := app.undo_closed[app.undo_closed_count]
	if row_kind(&entry.agent) == .Chat && daemon_client_connected(&app.client) {
		_ = daemon_client_restore_closed_parked(&app.client)
	}
	return parked_insert_restored_entry(app, entry)
}

@(private = "file")
parked_insert_restored_entry :: proc(app: ^App_State, entry_in: Closed_Local_Entry) -> bool {
	if app.agent_count >= MAX_AGENTS do return false
	entry := entry_in
	if app.group_count > 0 && entry.agent.group >= 0 {
		entry.agent.group = clamp(entry.agent.group, 0, app.group_count - 1)
	}
	ins := clamp(entry.orig_idx, 0, app.agent_count)
	for i := app.agent_count; i > ins; i -= 1 {
		app.agents[i] = app.agents[i - 1]
	}
	app.agents[ins] = entry.agent
	app.agent_count += 1
	dterm_client_mark_closed(app, &app.agents[ins], false)
	if row_kind(&entry.agent) == .Note && len(row_note_id(&entry.agent)) > 0 {
		notes_closed_forget(&g_notes_closed, row_note_id(&entry.agent))
	}
	for si in 0 ..< MAX_SPLITS {
		if !app.splits[si].active do continue
		for pi in 0 ..< app.splits[si].pane_count {
			if app.splits[si].panes[pi] >= ins {
				app.splits[si].panes[pi] += 1
			}
		}
	}
	if app.active_agent >= ins {
		app.active_agent += 1
	}
	if app.redo_closed_count >= MAX_UNDO_CLOSED {
		for i in 0 ..< MAX_UNDO_CLOSED - 1 {
			app.redo_closed[i] = app.redo_closed[i + 1]
		}
		app.redo_closed_count = MAX_UNDO_CLOSED - 1
	}
	app.redo_closed[app.redo_closed_count] = Closed_Local_Entry{orig_idx = ins, agent = entry.agent}
	app.redo_closed_count += 1
	return true
}

// ── 2. Conversation Summary & Index Cache ────────────────────────────────────

Conv_Meta :: struct {
	idx:            int,
	group_idx:      int,
	msg_count:      int,
	updated_at:     i64,
	title_hash:     u64,
	running:        bool,
	pinned:         bool,
	archived:       bool,
	cwd:            string,
	team_id:        string,
	owned_worktree: string,
}

Conv_Summary_Cache :: struct {
	mu:             sync.Mutex,
	roster_version: u64,
	thread_count:   int,
	fingerprint:    u64,
	by_id:          map[string]Conv_Meta,
	by_group:       map[int]int, // group_idx -> active non-archived chat count
	hits:           u64,
	rebuilds:       u64,
}

g_conv_cache: Conv_Summary_Cache

conv_cache_destroy :: proc(c: ^Conv_Summary_Cache) {
	for k, v in c.by_id {
		delete(k)
		delete(v.cwd)
		delete(v.team_id)
		delete(v.owned_worktree)
	}
	delete(c.by_id)
	delete(c.by_group)
	c^ = {}
}

@(private = "file")
conv_threads_fp :: proc(threads: []Store_Thread) -> u64 {
	h: u64 = 0xcbf29ce484222325
	h = (h ~ u64(len(threads))) * 0x100000001b3
	for &th in threads {
		h = (h ~ hash.fnv64a(transmute([]u8)th.id)) * 0x100000001b3
		h = (h ~ u64(th.updated_at)) * 0x100000001b3
		h = (h ~ u64(len(th.messages))) * 0x100000001b3
		flags: u64 = (th.running ? 1 : 0) | (th.pinned ? 2 : 0) | (th.archived ? 4 : 0)
		h = (h ~ flags) * 0x100000001b3
	}
	return h
}

conv_cache_sync :: proc(c: ^Conv_Summary_Cache, threads: []Store_Thread, roster_version: u64) {
	if c == nil do return
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	fp := conv_threads_fp(threads)
	if c.rebuilds > 0 && c.roster_version == roster_version && c.thread_count == len(threads) && c.fingerprint == fp {
		c.hits += 1
		return
	}
	for k, v in c.by_id {
		delete(k)
		delete(v.cwd)
		delete(v.team_id)
		delete(v.owned_worktree)
	}
	clear(&c.by_id)
	clear(&c.by_group)
	if c.by_id == nil do c.by_id = make(map[string]Conv_Meta, max(16, len(threads) * 2))
	if c.by_group == nil do c.by_group = make(map[int]int, 16)

	for &th, i in threads {
		if len(th.id) == 0 do continue
		c.by_id[strings.clone(th.id)] = Conv_Meta{
			idx            = i,
			group_idx      = th.group_idx,
			msg_count      = len(th.messages),
			updated_at     = th.updated_at,
			title_hash     = hash.fnv64a(transmute([]u8)th.title),
			running        = thread_working(&th),
			pinned         = th.pinned,
			archived       = th.archived,
			cwd            = strings.clone(th.cwd),
			team_id        = strings.clone(th.team_id),
			owned_worktree = strings.clone(th.owned_worktree),
		}
		if !th.archived {
			c.by_group[th.group_idx] = c.by_group[th.group_idx] + 1
		}
	}
	c.roster_version = roster_version
	c.thread_count = len(threads)
	c.fingerprint = fp
	c.rebuilds += 1
}

conv_cache_find :: proc(c: ^Conv_Summary_Cache, tid: string) -> (meta: Conv_Meta, ok: bool) {
	if c == nil || len(tid) == 0 do return {}, false
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	if c.by_id == nil do return {}, false
	m, found := c.by_id[tid]
	if found do c.hits += 1
	return m, found
}

// ── 3. Project / Worktree Metadata Cache ─────────────────────────────────────

PROJECT_CACHE_MAX    :: 128
PROJECT_CACHE_TTL_MS :: i64(5_000)

Project_Meta_Entry :: struct {
	path:           string,
	is_git_repo:    bool,
	git_dir:        string,
	common_dir:     string,
	head_branch:    string,
	default_branch: string,
	head_mtime_ns:  i64,
	cached_at_ms:   i64,
	last_used:      u64,
}

Project_Meta_Cache :: struct {
	mu:      sync.Mutex,
	entries: map[string]Project_Meta_Entry,
	clock:   u64,
	hits:    u64,
	misses:  u64,
}

g_project_cache: Project_Meta_Cache

@(private = "file")
project_meta_entry_destroy :: proc(e: ^Project_Meta_Entry) {
	delete(e.path)
	delete(e.git_dir)
	delete(e.common_dir)
	delete(e.head_branch)
	delete(e.default_branch)
	e^ = {}
}

project_cache_destroy :: proc(c: ^Project_Meta_Cache) {
	for k, &v in c.entries {
		delete(k)
		project_meta_entry_destroy(&v)
	}
	delete(c.entries)
	c^ = {}
}

project_cache_invalidate :: proc(c: ^Project_Meta_Cache, raw_path: string) {
	if c == nil || c.entries == nil do return
	key := strings.trim_right(strings.trim_space(raw_path), "/")
	if len(key) == 0 do return
	if e, ok := &c.entries[key]; ok {
		project_meta_entry_destroy(e)
		// Find owned key to delete cleanly
		for k in c.entries {
			if k == key {
				delete_key(&c.entries, k)
				delete(k)
				break
			}
		}
	}
}

@(private = "file")
project_head_mtime :: proc(git_dir: string) -> i64 {
	if len(git_dir) == 0 do return 0
	hp := fmt.tprintf("%s/HEAD", git_dir)
	if info, err := os.stat(hp, context.temp_allocator); err == nil {
		return time.time_to_unix_nano(info.modification_time)
	}
	return 0
}

// Returns cached git/branch metadata for `raw_path`, refreshing only when TTL expired or `.git/HEAD` changed.
project_cache_lookup :: proc(c: ^Project_Meta_Cache, raw_path: string, now_ms: i64 = 0) -> (entry: Project_Meta_Entry, hit: bool) {
	if c == nil do return {}, false
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	key := strings.trim_right(strings.trim_space(raw_path), "/")
	if len(key) == 0 do return {}, false
	now := now_ms > 0 ? now_ms : time.to_unix_nanoseconds(time.now()) / 1_000_000
	if c.entries == nil do c.entries = make(map[string]Project_Meta_Entry, 16)

	if e, ok := &c.entries[key]; ok {
		fresh := (now - e.cached_at_ms) < PROJECT_CACHE_TTL_MS
		if fresh && (!e.is_git_repo || project_head_mtime(e.git_dir) == e.head_mtime_ns) {
			c.clock += 1
			e.last_used = c.clock
			c.hits += 1
			return e^, true
		}
		// Stale entry: drop before rebuilding.
		project_cache_invalidate(c, key)
	}

	c.misses += 1
	// Evict least-recently-used entry if at capacity.
	if len(c.entries) >= PROJECT_CACHE_MAX {
		oldest_k := ""
		oldest_u := max(u64)
		for k, &v in c.entries {
			if v.last_used < oldest_u {
				oldest_u = v.last_used
				oldest_k = k
			}
		}
		if len(oldest_k) > 0 {
			project_cache_invalidate(c, oldest_k)
		}
	}

	gd, cd, is_git := checkout_resolve_git_dirs(key, context.temp_allocator)
	cur_br, def_br := "", ""
	mtime: i64 = 0
	if is_git {
		mtime = project_head_mtime(gd)
		cs: Checkout_State
		checkout_sync_for_path(&cs, key)
		cur_br = checkout_current_branch(&cs)
		def_br = checkout_default_branch(&cs)
	}
	c.clock += 1
	rec := Project_Meta_Entry{
		path           = strings.clone(key),
		is_git_repo    = is_git,
		git_dir        = strings.clone(gd),
		common_dir     = strings.clone(cd),
		head_branch    = strings.clone(cur_br),
		default_branch = strings.clone(def_br),
		head_mtime_ns  = mtime,
		cached_at_ms   = now,
		last_used      = c.clock,
	}
	c.entries[strings.clone(key)] = rec
	return rec, false
}
