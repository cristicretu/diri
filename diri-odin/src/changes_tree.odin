package diri

import "core:fmt"
import "core:strings"

changes_text :: proc(en, es, zh, ja, ko: string) -> string {
	labels := [Locale]string{.EN = en, .ES = es, .ZH = zh, .JA = ja, .KO = ko}
	return labels[g_app.locale]
}

changes_problem :: proc(reason: Changes_Error) -> string {
	switch reason {
	case .None: return ""
	case .Conflict: return changes_text("Merge conflict", "Conflicto de fusión", "合并冲突", "マージの競合", "병합 충돌")
	case .Offset: return changes_text("Staged and unstaged changes cancel each other out", "Los cambios preparados y sin preparar se anulan", "暂存与未暂存的修改相互抵消", "ステージ済みと未ステージの変更が相殺されています", "스테이징된 변경과 나머지 변경이 상쇄됩니다")
	case .Kept: return changes_text("Removed from Git but kept on disk", "Quitado de Git, pero conservado en el disco", "已从 Git 移除，但保留在磁盘上", "Git から削除済み（ディスクには残っています）", "Git에서 제거되었지만 디스크에는 남아 있습니다")
	case .Shared: return changes_text("Shares its history with another clone", "Comparte su historial con otro clon", "与另一个克隆共享历史记录", "別のクローンと履歴を共有しています", "다른 클론과 기록을 공유합니다")
	case .Binary: return changes_text("Binary file", "Archivo binario", "二进制文件", "バイナリファイル", "바이너리 파일")
	case .Large, .Output_Limit: return changes_text("Too large to preview", "Demasiado grande para previsualizar", "内容过大，无法预览", "サイズが大きすぎるためプレビューできません", "크기가 너무 커서 미리 볼 수 없습니다")
	case .Untrusted: return changes_text("Can’t safely preview this change", "No se puede previsualizar de forma segura", "暂无法安全预览", "安全にプレビューできません", "안전하게 미리 볼 수 없습니다")
	case .Changed: return changes_text("File or repository changed", "El archivo o repositorio cambió", "文件或仓库已变化", "ファイルまたはリポジトリが変更されました", "파일 또는 저장소가 변경되었습니다")
	case .Timeout: return changes_text("Check timed out", "Tiempo de espera agotado", "检查超时", "確認がタイムアウトしました", "확인 시간 초과")
	case .Entry_Limit: return changes_text("Only 256 entries checked", "Solo se comprobaron 256 elementos", "仅检查了 256 项", "256 件のみ確認しました", "256개 항목만 확인했습니다")
	case .Repo_Limit: return changes_text("Only 16 repositories checked", "Solo se comprobaron 16 repositorios", "仅检查了 16 个仓库", "16 件のリポジトリのみ確認しました", "저장소 16개만 확인했습니다")
	case .Missing_Git: return changes_text("Git not found", "Git no encontrado", "未找到 Git", "Git が見つかりません", "Git을 찾을 수 없습니다")
	case .Denied: return changes_text("Folder unavailable", "Carpeta no disponible", "无法访问文件夹", "フォルダにアクセスできません", "폴더를 열 수 없습니다")
	case .Broken, .Invalid: return changes_text("Changes unavailable", "Cambios no disponibles", "无法读取变更", "変更を取得できません", "변경 사항을 불러올 수 없습니다")
	}
	return ""
}

changes_issue_text :: proc(issue: Changes_Issue) -> string {
	if issue.name == "" do return changes_problem(issue.reason)
	text := fmt.tprintf(changes_text("Couldn’t check %s", "No se pudo comprobar %s", "未能检查 %s", "%s を確認できませんでした", "%s 확인 실패"), issue.name)
	#partial switch issue.reason {
	case .Timeout, .Changed, .Shared, .Missing_Git: return fmt.tprintf("%s: %s", text, changes_problem(issue.reason))
	}
	return text
}

changes_notice :: proc(m: ^Changes_View) -> string {
	if m.scanning do return ""
	if m.snap != nil && len(m.snap.issues) > 0 && len(m.snap.roots) > 0 {
		b := strings.builder_make(context.temp_allocator)
		for issue, i in m.snap.issues {
			if i > 0 do strings.write_string(&b," · ")
			strings.write_string(&b, changes_issue_text(issue))
		}
		return strings.to_string(b)
	}
	return m.missing ? changes_text("The previous file has no changes", "El archivo anterior ya no tiene cambios", "此前的文件已无变更", "以前のファイルには変更がありません", "이전 파일에 변경 사항이 없습니다") : ""
}

changes_message :: proc(m: ^Changes_View) -> string {
	if m.suspended do return changes_text("Folder unavailable", "Carpeta no disponible", "无法访问文件夹", "フォルダにアクセスできません", "폴더를 열 수 없습니다")
	if m.scanning || m.loading do return dterm_now_ms()-m.started >= 150 ? changes_text("Loading…", "Cargando…", "正在载入…", "読み込み中…", "불러오는 중…") : ""
	if m.problem != .None do return changes_problem(m.problem)
	if m.snap == nil do return ""
	if m.snap.kind == .Empty do return changes_text("No repositories found", "No se encontraron repositorios", "未找到仓库", "リポジトリが見つかりません", "저장소를 찾을 수 없습니다")
	if len(m.snap.issues) > 0 do return changes_issue_text(m.snap.issues[0])
	return changes_text("No uncommitted changes", "No hay cambios sin confirmar", "没有未提交的变更", "未コミットの変更はありません", "커밋되지 않은 변경 사항이 없습니다")
}

changes_activate :: proc(app: ^App_State, v: ^Diff_View, i: int, open: bool) {
	m := v.multi
	if m.scanning || m.suspended || i < 0 || i >= len(v.crows) do return
	m.focus = i
	n := &v.ctree.nodes[v.crows[i].node]
	if n.entry < 0 {
		path_keys_toggle(&v.ccollapsed, dv_key(v, n.path))
		m.layout_rev += 1
		v.crows_dirty = true
		dv_ctree_refresh(v)
	} else {
		changes_select(v, int(n.entry))
		if open do dv_open_in_files(app, m.wanted, 0)
	}
}

changes_key :: proc(app: ^App_State, v: ^Diff_View, ev: Event) -> bool {
	m := v.multi
	if ev.kind == .Key_Down && ev.key == .Escape && m.narrow_list {
		m.tree_focus, m.narrow_list = false, false
		return true
	}
	if m.scanning || m.suspended do return true
	dv_ctree_refresh(v)
	if len(v.crows) == 0 do return false
	row := m.focus
	if row < 0 || row >= len(v.crows) || !m.tree_focus {
		row = 0
		for r, i in v.crows do if int(v.ctree.nodes[r.node].entry) == m.selected do row = i
	}
	if ev.kind == .Text && ev.text_len == 1 && (ev.text[0]=='[' || ev.text[0]==']') {
		step := ev.text[0]=='[' ? -1 : 1
		for i := row+step; i >= 0 && i < len(v.crows); i += step {
			if v.ctree.nodes[v.crows[i].node].entry >= 0 {
				changes_activate(app, v, i, false)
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
		changes_activate(app, v, row, true)
		return true
	case .Left:
		if n.entry < 0 && !v.ccollapsed[dv_key(v, n.path)] {
			changes_activate(app, v, row, false)
			return true
		}
		for row > 0 && v.crows[row].depth >= depth && depth > 0 do row -= 1
	case .Right:
		if n.entry >= 0 do return true
		if v.ccollapsed[dv_key(v, n.path)] {
			changes_activate(app, v, row, false)
			return true
		}
		row += 1
	case .Up: row -= 1
	case .Down: row += 1
	case: return false
	}
	m.focus = clamp(row, 0, len(v.crows)-1)
	y := f32(m.focus)*FV_ROW_H
	v.list.offset = max(0, clamp(v.list.offset, y+FV_ROW_H-v.list_r.h, y))
	entry := v.ctree.nodes[v.crows[m.focus].node].entry
	if entry >= 0 && !m.narrow_list do changes_select(v, int(entry))
	return true
}
