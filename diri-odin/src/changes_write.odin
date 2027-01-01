package diri

import "base:runtime"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:sync"

// The snapshot is immutable and retained until completion. Only cancelled
// crosses the UI/worker boundary while the action is running.
Changes_Write :: struct {
	snap: ^Changes_Snapshot,
	selected: int,
	seq, generation: u64,
	tid, message, error: string,
	version: Changes_Selection,
	op: Diff_Git_Op,
	cancelled, ok: bool,
}

g_changes_write: ^Changes_Write

changes_digest :: proc(data: string) -> (sum: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)data)
	sha2.final(&ctx, sum[:])
	return
}

changes_index_digest :: proc(r: ^Changes_Root) -> ([32]u8, bool) {
	if r.index.id == {} do return {}, true
	data, ok := changes_read(fmt.tprintf("%s/index", r.id.git_dir), r.index, 16<<20)
	if !ok do return {}, false
	return changes_digest(data), true
}

changes_permits :: proc(r: ^Changes_Root, f: ^Changes_File, op: Diff_Git_Op) -> bool {
	if f.problem != .None || f.binary || !changes_relative(f.rel) || f.old != "" && !changes_relative(f.old) do return false
	#partial switch op {
	case .Commit: return r.staged
	case .Stage_File: return f.unstaged
	case .Unstage_File: return f.staged
	case .Discard_File: return f.staged || f.unstaged
	}
	return false
}

changes_writable :: proc(v: ^Diff_View) -> bool {
	m := v.multi
	return m != nil && v.mode == .Changes && !m.scanning && !m.loading && !m.suspended && !m.stale &&
	       !m.narrow_list && m.snap != nil && m.snap.kind == .Parent && m.problem == .None &&
	       m.selected >= 0 && m.selected < len(m.snap.files) && m.version.writable && v.res != nil &&
	       v.res.cwd == m.snap.roots[m.snap.files[m.selected].root].id.top && !v.editing
}

// The commit form stays up, and keeps taking text, while a refresh runs behind it.
changes_form_open :: proc(v: ^Diff_View) -> bool {
	m := v.multi
	return m != nil && m.commit && v.mode == .Changes && !v.editing && !m.suspended && !m.narrow_list &&
	       m.snap != nil && m.snap.kind == .Parent && m.selected >= 0 && m.selected < len(m.snap.files)
}

changes_set_error :: proc(m: ^Changes_View, failed: bool, text := "") {
	m.failed = failed
	changes_own(&m.error, text)
}

changes_cancel_form :: proc(m: ^Changes_View) {
	m.bar = {}
	changes_set_error(m, false)
	field_clear(&m.input)
	m.commit, m.confirm = false, false
}

changes_prepare_write :: proc(app: ^App_State, v: ^Diff_View, op: Diff_Git_Op) -> ^Changes_Write {
	if !changes_writable(v) || g_changes_write != nil || g_dga.busy_op != .None do return nil
	m := v.multi
	if !changes_owner_valid(app, m) do return nil
	f := &m.snap.files[m.selected]
	if !changes_permits(&m.snap.roots[f.root], f, op) do return nil
	if op == .Discard_File && !m.confirm do return nil
	msg := strings.trim_space(field_str(&m.input))
	if op == .Commit && (!m.commit || msg == "" || strings.contains(msg,"\x00")) do return nil
	h := runtime.heap_allocator()
	j := new(Changes_Write, h)
	j.snap, j.selected, j.seq, j.generation = m.snap, m.selected, m.seq, m.generation
	j.snap.refs += 1
	j.tid, j.message = strings.clone(m.tid, h), strings.clone(msg, h)
	j.version, j.op = m.version, op
	m.bar, m.confirm = {}, false
	changes_set_error(m, false)
	return j
}

changes_start :: proc(app: ^App_State, v: ^Diff_View, op: Diff_Git_Op) {
	j := changes_prepare_write(app, v, op)
	if j == nil do return
	g_changes_write = j
	diri_os_dispatch_async_bg(changes_write_work, changes_write_done, j)
}

changes_execute :: proc(j: ^Changes_Write) -> bool {
	if sync.atomic_load(&j.cancelled) || j.snap == nil || j.snap.kind != .Parent || !j.version.writable || j.selected < 0 || j.selected >= len(j.snap.files) do return false
	f := &j.snap.files[j.selected]
	r := &j.snap.roots[f.root]
	if !changes_permits(r, f, j.op) do return false
	g := Changes_Git{cwd = r.id.top, deadline = dterm_now_ms()+4000}
	if !changes_prepare(&g, r.id) || !changes_unchanged(&g, r) do return false
	attr := f^
	// Check attributes again against the current worktree, including the
	// destination of a rename. A configured driver may have changed.
	checked := [1]Changes_File{attr}
	if !changes_check_attrs(&g, checked[:]) || checked[0].problem != .None do return false
	versions, valid := changes_versions(r, f)
	if !valid || versions.file != j.version.file || versions.old != j.version.old do return false
	if versions.file.id != {} {
		body, ok := changes_read(fmt.tprintf("%s/%s", g.cwd, f.rel), versions.file, DIFF_FILE_MAX_BYTES)
		if !ok || changes_digest(body) != j.version.digest do return false
	}
	idx, ok := changes_index_digest(r)
	if !ok || idx != j.version.index_digest do return false
	args := make([dynamic]string, context.temp_allocator)
	#partial switch j.op {
	case .Commit:
		if strings.trim_space(j.message) == "" || strings.contains(j.message,"\x00") do return false
		staged := changes_git(&g, {"diff","--cached","--name-only","--no-ext-diff","--no-textconv","-z", r.base,"--"})
		if staged == "" do return false
	case .Stage_File:
		// In a staged rename the old name is already absent from the index.
		append(&args,"add","--", f.rel)
	case .Unstage_File:
		append(&args,"reset","-q", r.base,"--", f.rel)
	case .Discard_File:
		if f.status == '?' {
			// No recursive flag and no filesystem unlink. Only a still
			// untracked, non-ignored regular file is eligible.
			if changes_git(&g, {"ls-files","-z","--others","--exclude-standard","--", f.rel}) != fmt.tprintf("%s\x00", f.rel) do return false
			append(&args,"clean","-f","--", f.rel)
		} else {
			append(&args,"restore", fmt.tprintf("--source=%s", r.base),"--staged","--worktree","--", f.rel)
		}
	case: return false
	}
	if f.old != "" && (j.op == .Unstage_File || j.op == .Discard_File) do append(&args, f.old)
	if !changes_unchanged(&g, r) do return false
	after, still := changes_versions(r, f)
	if !still || after.file != versions.file || after.old != versions.old || sync.atomic_load(&j.cancelled) do return false
	if j.op == .Commit {
		// The person's own commit: their hooks, signature and time, as in any other repository.
		done, why, _ := diff_git_commit_run(r.id.top, j.message, staged_only = true)
		changes_own(&j.error, why)
		return done
	}
	_ = changes_git(&g, args[:])
	changes_own(&j.error, g.said)
	return g.err == .None
}

changes_write_work :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Changes_Write)(p)
	j.ok = changes_execute(j)
}

changes_write_done :: proc "c" (p: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	j := (^Changes_Write)(p)
	h := runtime.heap_allocator()
	defer free(j, h)
	defer delete(j.message, h)
	defer delete(j.error, h)
	defer delete(j.tid, h)
	defer changes_release(j.snap)
	g_changes_write = nil
	if j.ok do g_dga.done_rev += 1
	if m := g_dv.multi; m != nil {
		id := j.snap.roots[j.snap.files[j.selected].root].id.work_id
		shown := false
		if m.snap != nil do for r in m.snap.roots do shown |= r.id.work_id == id
		// Hooks can outlast a refresh. The form that asked is still the one on screen.
		asked := shown && m.tid == j.tid && j.op == .Commit && m.commit && strings.trim_space(field_str(&m.input)) == j.message
		if j.ok {
			if asked do changes_cancel_form(m)
			m.stale |= shown
		} else if asked || m.generation == j.generation && m.seq == j.seq && m.tid == j.tid && m.snap == j.snap {
			changes_set_error(m, true, j.error)
		}
	} else if j.ok && diff_view_cwd() == j.snap.roots[j.snap.files[j.selected].root].id.top {
		diff_view_refresh()
		diff_git_status_request(diff_view_cwd())
	}
	diri_os_request_render()
}
