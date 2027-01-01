package diri

import "core:fmt"
import "core:strings"

changes_problem :: proc(reason: Changes_Error) -> string {
	switch reason {
	case .None: return ""
	case .Conflict: return "Merge conflict"
	case .Offset: return "Staged and unstaged changes cancel each other out"
	case .Binary: return "Binary file"
	case .Large, .Output_Limit: return "Too large to preview"
	case .Untrusted: return "Can’t safely preview this change"
	case .Changed: return "File or repository changed"
	case .Timeout: return "Check timed out"
	case .Entry_Limit: return "Only 256 entries checked"
	case .Repo_Limit: return "Only 16 repositories checked"
	case .Missing_Git: return "Git not found"
	case .Denied: return "Folder unavailable"
	case .Broken, .Invalid: return "Changes unavailable"
	}
	return ""
}

changes_notice :: proc(m: ^Changes_View) -> string {
	if m.scanning do return ""
	if m.snap != nil && len(m.snap.issues)>0 && len(m.snap.roots)>0 {
		b := strings.builder_make(context.temp_allocator)
		for issue,i in m.snap.issues {
			if i > 0 do strings.write_string(&b," · ")
			if issue.name != "" do fmt.sbprintf(&b,"Couldn’t check %s",issue.name)
			else do strings.write_string(&b,changes_problem(issue.reason))
		}
		return strings.to_string(b)
	}
	return m.missing ? "The previous file has no changes" : ""
}

changes_message :: proc(m: ^Changes_View) -> string {
	if m.suspended do return "Folder unavailable"
	if m.scanning || m.loading do return dterm_now_ms()-m.started >= 150 ? "Loading…" : ""
	if m.problem != .None do return changes_problem(m.problem)
	if m.snap == nil do return ""
	if m.snap.kind == .Empty do return "No repositories found"
	if len(m.snap.issues) > 0 {
		i := m.snap.issues[0]
		return i.name == "" ? changes_problem(i.reason) : fmt.tprintf("Couldn’t check %s",i.name)
	}
	return "No uncommitted changes"
}

changes_activate :: proc(app: ^App_State, v: ^Diff_View, i: int, open: bool) {
	m := v.multi
	if m.scanning || m.suspended || i < 0 || i >= len(v.crows) do return
	m.focus = i
	n := &v.ctree.nodes[v.crows[i].node]
	if n.entry < 0 {
		path_keys_toggle(&v.ccollapsed,dv_key(v,n.path))
		m.layout_rev += 1
		v.crows_dirty = true
		dv_ctree_refresh(v)
	} else {
		changes_select(v,int(n.entry))
		if open do dv_open_in_files(app,m.wanted,0)
	}
}

changes_key :: proc(app: ^App_State,v: ^Diff_View,ev: Event) -> bool {
	m := v.multi
	if ev.kind == .Key_Down && ev.key == .Escape && m.narrow_list {
		m.tree_focus, m.narrow_list = false,false
		return true
	}
	if m.scanning || m.suspended do return true
	dv_ctree_refresh(v)
	if len(v.crows)==0 do return false
	row := m.focus
	if row < 0 || row >= len(v.crows) || !m.tree_focus {
		row = 0
		for r,i in v.crows do if int(v.ctree.nodes[r.node].entry)==m.selected do row = i
	}
	if ev.kind == .Text && ev.text_len == 1 && (ev.text[0]=='[' || ev.text[0]==']') {
		step := ev.text[0]=='[' ? -1 : 1
		for i:=row+step; i>=0 && i<len(v.crows); i+=step {
			if v.ctree.nodes[v.crows[i].node].entry >= 0 {
				changes_activate(app,v,i,false)
				break
			}
		}
		return true
	}
	if !m.tree_focus || ev.kind != .Key_Down do return false
	n := &v.ctree.nodes[v.crows[row].node]
	depth := v.crows[row].depth
	#partial switch ev.key {
	case .Enter:
		changes_activate(app,v,row,true)
		return true
	case .Left:
		if n.entry < 0 && !v.ccollapsed[dv_key(v,n.path)] {
			changes_activate(app,v,row,false)
			return true
		}
		for row>0 && v.crows[row].depth>=depth && depth>0 do row-=1
	case .Right:
		if n.entry >= 0 do return true
		if v.ccollapsed[dv_key(v,n.path)] {
			changes_activate(app,v,row,false)
			return true
		}
		row += 1
	case .Up: row -= 1
	case .Down: row += 1
	case: return false
	}
	m.focus = clamp(row,0,len(v.crows)-1)
	y := f32(m.focus)*FV_ROW_H
	v.list.offset = max(0,clamp(v.list.offset,y+FV_ROW_H-v.list_r.h,y))
	entry := v.ctree.nodes[v.crows[m.focus].node].entry
	if entry >= 0 && !m.narrow_list do changes_select(v,int(entry))
	return true
}
