package diri

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// NATIVE BLOCK NOTES ENGINE (1-to-1 Notion Data Model + Atomic JSON + Markdown)
//
// Shared single source of truth for BOTH the interactive Metal Block Editor
// (`src/notes_view.odin`) AND live Agent MCP document mutations (`src/mcp_diri.odin`):
//   - 14 structured Notion block types with stable block IDs (`b-1`, `b-2`, ...)
//   - Owner-only (`0700`) storage in `~/.diri-odin/notes/<id>.json` via atomic write
//   - Monotonic `version` counter for instant live external reload on Agent edits
//   - Lossless bidirectional Markdown <-> Notion Block Tree parser & serializer
//   - Live Notion Markdown auto-shortcuts (`# `, `- `, `[] `, `> `, ```, `---`, `$$`)
// ═════════════════════════════════════════════════════════════════════════════

Note_Block_Kind :: enum {
	Paragraph,
	Heading_1,
	Heading_2,
	Heading_3,
	Bulleted_List,
	Numbered_List,
	Todo_Item,
	Toggle,
	Quote,
	Callout,
	Code_Block,
	Divider,
	Table,
	Math_Equation,
}

// An inline value so moving a block and taking undo snapshots keep the same reference.
Note_Chat_Link :: struct {
	id: [48]u8,
	n:  int,
	caption: Note_Caption,
}

// The title's byte range in the message that was sent. No title or message
// text in the link. A missing range (old link, dimmed title) gets an icon.
Note_Caption :: struct {
	at, n: u16,
	message: u32,
}

note_chat_link :: proc(tid: string) -> (link: Note_Chat_Link) {
	if thread_id_is_client_proposed(tid) do link.n = copy(link.id[:], tid)
	return
}

note_chat_parse_link :: proc(obj: json.Object) -> Note_Chat_Link {
	if link, ok := obj["handoff"].(json.Object); ok {
		v, is_int := link["v"].(json.Integer)
		f, is_float := link["v"].(json.Float)
		if (is_int && v == 1) || (is_float && f == 1) {
			out := note_chat_link(json_obj_str(link, "thread_id"))
			at, n := json_obj_int(link, "title_at"), json_obj_int(link, "title_len")
			if out.n > 0 && at > 0 && at < NOTE_CHAT_MAX && n > 0 && n <= NOTE_CHAT_MAX-at {
				out.caption = {u16(at), u16(n), u32(json_obj_int(link, "message_hash"))}
			}
			return out
		}
	}
	return {}
}

Note_Block :: struct {
	chat:      Note_Chat_Link,
	id:        string, // Stable block ID ("b-1", "b-2", ...) for Agent MCP updates
	kind:      Note_Block_Kind,
	text:      string, // Main content; pipe-delimited rows for .Table; LaTeX for .Math_Equation; code for .Code_Block
	detail:    string, // Collapsible body text for .Toggle, or optional caption
	lang:      string, // Language label for .Code_Block (default "text")
	icon:      string, // Callout emoji/badge ("💡", "⚡", "⚠️", "📌")
	checked:   bool,   // Completion state for .Todo_Item
	collapsed: bool,   // Fold state for .Toggle
	indent:    int,    // 0..4 nesting level for lists/todos
	col_widths: [NOTE_TBL_MAX_COLS]u16, // .Table: column widths the user dragged to, in points; all zero = fit to content
}

Note_Doc :: struct {
	disk_hash:      u64, // bytes this edit started from, zero for a new file
	id:             string,
	title:          string,
	icon:           string, // Page emoji ("📝")
	project_path:   string,
	parent:         string, // id of the session the note sits under ("" = none)
	created_at:     i64,
	updated_at:     i64,
	last_editor:    string, // "user" or agent name like "Claude Opus 5.5"
	version:        u64,    // Monotonically incremented on every save for live UI reload
	blocks:         [dynamic]Note_Block,
	next_block_seq: int,
}

Note_Summary :: struct {
	id:           string,
	title:        string,
	icon:         string,
	project_path: string,
	parent:       string,
	last_editor:  string,
	updated_at:   i64,
	block_count:  int,
}

// ── Block Kind Names & Lookup ────────────────────────────────────────────────

note_block_kind_name :: proc(k: Note_Block_Kind) -> string {
	switch k {
	case .Paragraph:     return "paragraph"
	case .Heading_1:     return "heading_1"
	case .Heading_2:     return "heading_2"
	case .Heading_3:     return "heading_3"
	case .Bulleted_List: return "bulleted_list"
	case .Numbered_List: return "numbered_list"
	case .Todo_Item:     return "todo_item"
	case .Toggle:        return "toggle"
	case .Quote:         return "quote"
	case .Callout:       return "callout"
	case .Code_Block:    return "code_block"
	case .Divider:       return "divider"
	case .Table:         return "table"
	case .Math_Equation: return "math_equation"
	}
	return "paragraph"
}

note_block_kind_from_name :: proc(s: string) -> (Note_Block_Kind, bool) {
	low := strings.to_lower(strings.trim_space(s), context.temp_allocator)
	switch low {
	case "paragraph", "text", "p":                     return .Paragraph, true
	case "heading_1", "h1", "heading1":                return .Heading_1, true
	case "heading_2", "h2", "heading2":                return .Heading_2, true
	case "heading_3", "h3", "heading3":                return .Heading_3, true
	case "bulleted_list", "bullet", "ul", "bulleted":  return .Bulleted_List, true
	case "numbered_list", "numbered", "ol", "ordered": return .Numbered_List, true
	case "todo_item", "todo", "task", "checkbox":      return .Todo_Item, true
	case "toggle", "details":                          return .Toggle, true
	case "quote", "blockquote":                        return .Quote, true
	case "callout":                                    return .Callout, true
	case "code_block", "code":                         return .Code_Block, true
	case "divider", "hr", "rule":                      return .Divider, true
	case "table":                                      return .Table, true
	case "math_equation", "math", "equation", "latex": return .Math_Equation, true
	}
	return .Paragraph, false
}

// ── Lifecycle & Memory Management ────────────────────────────────────────────

note_replace_str :: proc(dst: ^string, val: string) {
	cloned := strings.clone(val)
	delete(dst^)
	dst^ = cloned
}

note_block_destroy :: proc(b: ^Note_Block) {
	if b == nil do return
	delete(b.id)
	delete(b.text)
	delete(b.detail)
	delete(b.lang)
	delete(b.icon)
	b^ = {}
}

note_doc_destroy :: proc(doc: ^Note_Doc) {
	if doc == nil do return
	delete(doc.id)
	delete(doc.title)
	delete(doc.icon)
	delete(doc.project_path)
	delete(doc.parent)
	delete(doc.last_editor)
	for &b in doc.blocks {
		note_block_destroy(&b)
	}
	delete(doc.blocks)
	doc^ = {}
}

note_doc_init :: proc(doc: ^Note_Doc, id, title, project_path: string) {
	if doc == nil do return
	note_doc_destroy(doc)
	now := diri_now_unix()
	doc^ = Note_Doc{
		id             = strings.clone(len(id) > 0 ? id : "note-1"),
		title          = strings.clone(len(title) > 0 ? title : "Untitled note"),
		icon           = strings.clone("📝"),
		project_path   = strings.clone(project_path),
		created_at     = now,
		updated_at     = now,
		last_editor    = strings.clone("user"),
		version        = 1,
		next_block_seq = 1,
	}
}

// ── Storage Paths & Safe Filenames ───────────────────────────────────────────

notes_dir_path :: proc(allocator := context.temp_allocator) -> string {
	base := diri_data_dir(context.temp_allocator)
	return fmt.aprintf("%s/notes", base, allocator = allocator)
}

note_is_safe_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 128 do return false
	if id == "." || id == ".." do return false
	for i in 0 ..< len(id) {
		b := id[i]
		ok := (b >= 'a' && b <= 'z') ||
			(b >= 'A' && b <= 'Z') ||
			(b >= '0' && b <= '9') ||
			b == '-' || b == '_' || b == '.'
		if !ok do return false
	}
	if strings.contains(id, "..") do return false
	return true
}

note_resolve_dir :: proc(dir: string) -> string {
	if len(dir) > 0 do return strings.trim_right(dir, "/")
	return notes_dir_path(context.temp_allocator)
}

note_ensure_dir :: proc(dir: string) {
	if len(dir) == 0 do return
	// Ensure parent ~/.diri-odin exists when saving under the default path
	if last_slash := strings.last_index_byte(dir, '/'); last_slash > 0 {
		parent := dir[:last_slash]
		cparent := strings.clone_to_cstring(parent, context.temp_allocator)
		diri_posix_mkdir_0700(cparent)
	}
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	diri_posix_mkdir_0700(cdir)
}

note_file_path :: proc(id: string, dir := "", allocator := context.temp_allocator) -> (path: string, ok: bool) {
	if !note_is_safe_id(id) do return "", false
	d := note_resolve_dir(dir)
	return fmt.aprintf("%s/%s.json", d, id, allocator = allocator), true
}

// ── JSON Serialization & Deserialization ─────────────────────────────────────

note_doc_to_json :: proc(sb: ^strings.Builder, doc: ^Note_Doc, local := true) {
	if sb == nil || doc == nil do return
	strings.write_string(sb, "{\"id\":")
	json_write_str(sb, doc.id)
	strings.write_string(sb, ",\"title\":")
	json_write_str(sb, doc.title)
	strings.write_string(sb, ",\"icon\":")
	json_write_str(sb, len(doc.icon) > 0 ? doc.icon : "📝")
	strings.write_string(sb, ",\"project_path\":")
	json_write_str(sb, doc.project_path)
	if len(doc.parent) > 0 {
		strings.write_string(sb, ",\"parent\":")
		json_write_str(sb, doc.parent)
	}
	fmt.sbprintf(sb, ",\"created_at\":%d", doc.created_at)
	fmt.sbprintf(sb, ",\"updated_at\":%d", doc.updated_at)
	strings.write_string(sb, ",\"last_editor\":")
	json_write_str(sb, len(doc.last_editor) > 0 ? doc.last_editor : "user")
	fmt.sbprintf(sb, ",\"version\":%d", doc.version)
	fmt.sbprintf(sb, ",\"next_block_seq\":%d", max(1, doc.next_block_seq))

	strings.write_string(sb, ",\"blocks\":[")
	for &b, bi in doc.blocks {
		if bi > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"id\":")
		json_write_str(sb, b.id)
		strings.write_string(sb, ",\"kind\":")
		json_write_str(sb, note_block_kind_name(b.kind))
		strings.write_string(sb, ",\"text\":")
		json_write_str(sb, b.text)
		if len(b.detail) > 0 {
			strings.write_string(sb, ",\"detail\":")
			json_write_str(sb, b.detail)
		}
		if len(b.lang) > 0 {
			strings.write_string(sb, ",\"lang\":")
			json_write_str(sb, b.lang)
		}
		if len(b.icon) > 0 {
			strings.write_string(sb, ",\"icon\":")
			json_write_str(sb, b.icon)
		}
		if local && b.kind == .Todo_Item && b.chat.n > 0 {
			strings.write_string(sb, ",\"handoff\":{\"v\":1,\"thread_id\":")
			json_write_str(sb, string(b.chat.id[:b.chat.n]))
			if c := b.chat.caption; c.n > 0 do fmt.sbprintf(sb, `,"title_at":%d,"title_len":%d,"message_hash":%d`, c.at, c.n, c.message)
			strings.write_byte(sb, '}')
		}
		if b.checked {
			strings.write_string(sb, ",\"checked\":true")
		}
		if b.collapsed {
			strings.write_string(sb, ",\"collapsed\":true")
		}
		if b.indent > 0 {
			fmt.sbprintf(sb, ",\"indent\":%d", clamp(b.indent, 0, 4))
		}
		if b.kind == .Table && b.col_widths[0] > 0 {
			strings.write_string(sb, ",\"col_widths\":[")
			for w, wi in b.col_widths {
				if w == 0 do break
				if wi > 0 do strings.write_byte(sb, ',')
				fmt.sbprintf(sb, "%d", w)
			}
			strings.write_byte(sb, ']')
		}
		strings.write_byte(sb, '}')
	}
	strings.write_string(sb, "]}")
}

note_doc_parse_json :: proc(data: []u8, out: ^Note_Doc) -> bool {
	if out == nil || len(data) == 0 do return false
	val, err := json.parse(data)
	if err != .None do return false
	defer json.destroy_value(val)

	root, is_obj := val.(json.Object)
	if !is_obj do return false

	note_doc_destroy(out)

	id_s := json_obj_str(root, "id", "")
	if len(id_s) == 0 do return false

	title_s := json_obj_str(root, "title", "Untitled note")
	icon_s := json_obj_str(root, "icon", "📝")
	if len(icon_s) == 0 do icon_s = "📝"
	proj_s := json_obj_str(root, "project_path", "")
	editor_s := json_obj_str(root, "last_editor", "user")
	if len(editor_s) == 0 do editor_s = "user"
	ver_i64 := json_obj_i64(root, "version", 1)
	if ver_i64 < 1 do ver_i64 = 1

	out^ = Note_Doc{
		id             = strings.clone(id_s),
		title          = strings.clone(title_s),
		icon           = strings.clone(icon_s),
		project_path   = strings.clone(proj_s),
		parent         = strings.clone(json_obj_str(root, "parent", "")),
		created_at     = json_obj_i64(root, "created_at", 0),
		updated_at     = json_obj_i64(root, "updated_at", 0),
		last_editor    = strings.clone(editor_s),
		version        = u64(ver_i64),
		next_block_seq = max(1, json_obj_int(root, "next_block_seq", 1)),
	}

	max_seq := out.next_block_seq - 1
	if bv, has_b := root["blocks"]; has_b {
		if barr, is_arr := bv.(json.Array); is_arr {
			for item in barr {
				bobj, is_bo := item.(json.Object)
				if !is_bo do continue

				kind_s := json_obj_str(bobj, "kind", "paragraph")
				kind, _ := note_block_kind_from_name(kind_s)

				bid := json_obj_str(bobj, "id", "")
				bid_owned: string
				if len(bid) > 0 {
					bid_owned = strings.clone(bid)
					if strings.has_prefix(bid, "b-") {
						if n, ok := strconv.parse_int(bid[2:]); ok && n > max_seq {
							max_seq = n
						}
					}
				} else {
					max_seq += 1
					bid_owned = fmt.aprintf("b-%d", max_seq)
				}

				lang_s := json_obj_str(bobj, "lang", "")
				if kind == .Code_Block && len(lang_s) == 0 do lang_s = "text"
				bicon_s := json_obj_str(bobj, "icon", "")
				if kind == .Callout && len(bicon_s) == 0 do bicon_s = "💡"

				blk := Note_Block{
					id        = bid_owned,
					kind      = kind,
					text      = strings.clone(json_obj_str(bobj, "text", "")),
					detail    = strings.clone(json_obj_str(bobj, "detail", "")),
					lang      = strings.clone(lang_s),
					icon      = strings.clone(bicon_s),
					checked   = json_obj_bool(bobj, "checked", false),
					collapsed = json_obj_bool(bobj, "collapsed", false),
					indent    = clamp(json_obj_int(bobj, "indent", 0), 0, 4),
				}
				if kind == .Todo_Item && len(bid) > 0 do blk.chat = note_chat_parse_link(bobj)
				if cwv, has_cw := bobj["col_widths"]; has_cw {
					if cwa, is_cwa := cwv.(json.Array); is_cwa {
						for wv, wi in cwa {
							if wi >= len(blk.col_widths) do break
							wf, is_num := wv.(json.Float)
							if !is_num {
								if wn, is_int := wv.(json.Integer); is_int do wf = json.Float(wn)
							}
							blk.col_widths[wi] = u16(clamp(wf, 0, 4000))
						}
					}
				}
				append(&out.blocks, blk)
			}
		}
	}
	out.next_block_seq = max(out.next_block_seq, max_seq + 1)
	// Neither duplicate block IDs nor duplicate owners establish a unique link.
	ids, tids := make(map[string]int, context.temp_allocator), make(map[string]int, context.temp_allocator)
	for &b in out.blocks {
		ids[b.id] += 1
		if b.chat.n > 0 do tids[string(b.chat.id[:b.chat.n])] += 1
	}
	for &b in out.blocks {
		if b.chat.n > 0 && (ids[b.id] != 1 || tids[string(b.chat.id[:b.chat.n])] != 1) do b.chat = {}
	}
	return true
}

Note_Write :: enum {Saved, Busy, Changed, Failed}

note_doc_save :: proc(doc: ^Note_Doc, dir := "") -> bool {
	return note_doc_write(doc, dir, wait = false) == .Saved
}

note_doc_write :: proc(doc: ^Note_Doc, dir: string, wait: bool) -> Note_Write {
	if doc == nil || !note_is_safe_id(doc.id) do return .Failed
	target_dir := note_resolve_dir(dir)
	note_ensure_dir(target_dir)
	path, ok := note_file_path(doc.id, target_dir, context.temp_allocator)
	if !ok do return .Failed

	old_version, old_updated := doc.version, doc.updated_at
	doc.version += 1
	doc.updated_at = diri_now_unix()
	if doc.created_at == 0 do doc.created_at = doc.updated_at

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	note_doc_to_json(&sb, doc)

	bytes := transmute([]u8)strings.to_string(sb)
	if result := save_note(path, string(bytes), doc.disk_hash, wait); result != .Saved {
		doc.version, doc.updated_at = old_version, old_updated
		return result
	}
	doc.disk_hash = hash.fnv64a(bytes)
	return .Saved
}

// For a note nobody will try to save again (its editor is closing): save_keep.odin does.
note_doc_keep :: proc(doc, read: ^Note_Doc, stamp: u64) {
	path, ok := note_file_path(doc.id, note_resolve_dir(""), context.temp_allocator)
	if !ok do return
	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)
	note_doc_to_json(&sb, doc)
	base: strings.Builder
	strings.builder_init(&base)
	defer strings.builder_destroy(&base)
	note_doc_to_json(&base, read)
	_ = save_note_or_keep(path, strings.to_string(sb), strings.to_string(base), stamp, doc.disk_hash)
}

// `base` says whether these words still wait for the disk, and what they were changed from.
note_doc_load :: proc(id: string, out: ^Note_Doc, dir := "", disk := false, base: ^Kept_Base = nil) -> bool {
	if out == nil do return false
	path, ok := note_file_path(id, dir, context.temp_allocator)
	if !ok do return false
	if !disk {
		kept_hash: u64
		if kept, has := save_kept_body(path, note_hash = &kept_hash, base = base); has {
			defer delete(kept)
			if !note_doc_parse_json(kept, out) do return false
			out.disk_hash = kept_hash
			return true
		}
	}
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return false
	defer delete(data)
	if !note_doc_parse_json(data, out) || out.id != id do return false
	out.disk_hash = hash.fnv64a(data)
	return true
}

// Fast version check for external Agent MCP live reload (zero persistent heap alloc).
note_doc_peek_version :: proc(id: string, dir := "") -> (version: u64, ok: bool) {
	path, path_ok := note_file_path(id, dir, context.temp_allocator)
	if !path_ok do return 0, false
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return 0, false
	val, jerr := json.parse(data, allocator = context.temp_allocator)
	if jerr != .None do return 0, false
	root, is_obj := val.(json.Object)
	if !is_obj do return 0, false
	v := json_obj_i64(root, "version", 0)
	if v <= 0 do return 0, false
	return u64(v), true
}

// Cheap change stamp (mtime ns ^ size) so the editor re-parses a note file only after it changed.
note_doc_stamp :: proc(id: string, dir := "") -> u64 {
	path, ok := note_file_path(id, dir, context.temp_allocator)
	if !ok do return 0
	return note_path_stamp(path)
}

note_path_stamp :: proc(path: string) -> u64 {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil do return 0
	return u64(time.to_unix_nanoseconds(info.modification_time)) ~ (u64(info.size) << 40)
}

note_doc_delete_file :: proc(id: string, dir := "") -> bool {
	path, ok := note_file_path(id, dir, context.temp_allocator)
	if !ok do return false
	fd := note_lock(path)
	if fd == NOTE_LOCK_HELD do return false
	defer diri_lock_file_release(fd)
	save_note_drop(path)
	if !os.exists(path) do return false
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	diri_unlink_file(cpath)
	return !os.exists(path)
}

notes_list_summaries :: proc(dir := "", allocator := context.temp_allocator, sources: ^Note_Sources = nil) -> [dynamic]Note_Summary {
	out := make([dynamic]Note_Summary, 0, 8, allocator)
	target_dir := note_resolve_dir(dir)
	entries, err := os.read_all_directory_by_path(target_dir, context.temp_allocator)
	if err != nil do return out

	for e in entries {
		if e.type != .Regular || !strings.has_suffix(e.name, ".json") do continue
		data, rerr := os.read_entire_file_from_path(e.fullpath, context.temp_allocator)
		if rerr != nil || len(data) == 0 do continue
		val, jerr := json.parse(data, allocator = context.temp_allocator)
		if jerr != .None do continue
		root, is_obj := val.(json.Object)
		if !is_obj do continue

		id_s := json_obj_str(root, "id", "")
		if len(id_s) == 0 do continue
		bcount := 0
		if bv, has_b := root["blocks"]; has_b {
			if barr, is_a := bv.(json.Array); is_a {
				bcount = len(barr)
				if sources != nil && len(id_s) <= 64 && e.name == fmt.tprintf("%s.json", id_s) {
					for val in barr {
						obj, ok := val.(json.Object)
						if !ok || json_obj_str(obj, "kind") != "todo_item" do continue
						note_source_add(sources, note_chat_parse_link(obj), id_s, json_obj_str(obj, "id"))
					}
				}
			}
		}
		icon_s := json_obj_str(root, "icon", "📝")
		if len(icon_s) == 0 do icon_s = "📝"
		editor_s := json_obj_str(root, "last_editor", "user")
		if len(editor_s) == 0 do editor_s = "user"

		append(&out, Note_Summary{
			id           = strings.clone(id_s, allocator),
			title        = strings.clone(json_obj_str(root, "title", "Untitled note"), allocator),
			icon         = strings.clone(icon_s, allocator),
			project_path = strings.clone(json_obj_str(root, "project_path", ""), allocator),
			parent       = strings.clone(json_obj_str(root, "parent", ""), allocator),
			last_editor  = strings.clone(editor_s, allocator),
			updated_at   = json_obj_i64(root, "updated_at", 0),
			block_count  = bcount,
		})
	}

	slice.sort_by(out[:], proc(a, b: Note_Summary) -> bool {
		if a.updated_at != b.updated_at do return a.updated_at > b.updated_at
		return a.id < b.id
	})
	return out
}

// ── Block CRUD Operations (Shared by Interactive UI & Agent MCP) ─────────────

note_find_block :: proc(doc: ^Note_Doc, block_id: string) -> int {
	if doc == nil || len(block_id) == 0 do return -1
	for &b, i in doc.blocks {
		if b.id == block_id do return i
	}
	return -1
}

note_next_block_id :: proc(doc: ^Note_Doc) -> string {
	seq := max(1, doc.next_block_seq)
	for {
		cand := fmt.aprintf("b-%d", seq)
		if note_find_block(doc, cand) < 0 {
			doc.next_block_seq = seq + 1
			return cand
		}
		delete(cand)
		seq += 1
	}
}

note_insert_block :: proc(
	doc: ^Note_Doc,
	idx: int,
	kind: Note_Block_Kind,
	text := "",
	lang := "",
	icon := "",
	checked := false,
	indent := 0,
	detail := "",
) -> string {
	if doc == nil do return ""
	pos := clamp(idx, 0, len(doc.blocks))

	eff_lang := lang
	if kind == .Code_Block && len(eff_lang) == 0 do eff_lang = "text"
	eff_icon := icon
	if kind == .Callout && len(eff_icon) == 0 do eff_icon = "💡"

	blk := Note_Block{
		id        = note_next_block_id(doc),
		kind      = kind,
		text      = strings.clone(text),
		detail    = strings.clone(detail),
		lang      = strings.clone(eff_lang),
		icon      = strings.clone(eff_icon),
		checked   = checked,
		collapsed = (kind == .Toggle),
		indent    = clamp(indent, 0, 4),
	}
	inject_at(&doc.blocks, pos, blk)
	doc.updated_at = diri_now_unix()
	return doc.blocks[pos].id
}

note_update_block :: proc(
	doc: ^Note_Doc,
	block_id: string,
	has_kind: bool,
	kind: Note_Block_Kind,
	has_text: bool,
	text: string,
	has_checked: bool,
	checked: bool,
	has_lang: bool,
	lang: string,
	has_detail: bool,
	detail: string,
	has_icon: bool,
	icon: string,
) -> bool {
	idx := note_find_block(doc, block_id)
	if idx < 0 do return false
	b := &doc.blocks[idx]

	if has_kind {
		b.kind = kind
		if kind != .Todo_Item do b.chat = {}
		if kind == .Code_Block && len(b.lang) == 0 && !has_lang {
			note_replace_str(&b.lang, "text")
		}
		if kind == .Callout && len(b.icon) == 0 && !has_icon {
			note_replace_str(&b.icon, "💡")
		}
	}
	if has_text {
		note_replace_str(&b.text, text)
	}
	if has_checked {
		b.checked = checked
	}
	if has_lang {
		note_replace_str(&b.lang, len(lang) > 0 ? lang : "text")
	}
	if has_detail {
		note_replace_str(&b.detail, detail)
	}
	if has_icon {
		note_replace_str(&b.icon, icon)
	}
	doc.updated_at = diri_now_unix()
	return true
}

note_delete_block :: proc(doc: ^Note_Doc, block_id: string) -> bool {
	idx := note_find_block(doc, block_id)
	if idx < 0 do return false
	note_block_destroy(&doc.blocks[idx])
	ordered_remove(&doc.blocks, idx)
	doc.updated_at = diri_now_unix()
	return true
}

note_move_block :: proc(doc: ^Note_Doc, from_idx, to_idx: int) -> bool {
	if doc == nil do return false
	n := len(doc.blocks)
	if from_idx < 0 || from_idx >= n || to_idx < 0 || to_idx >= n do return false
	if from_idx == to_idx do return true
	blk := doc.blocks[from_idx]
	ordered_remove(&doc.blocks, from_idx)
	inject_at(&doc.blocks, to_idx, blk)
	doc.updated_at = diri_now_unix()
	return true
}

// ── Live Notion Markdown Auto-Shortcuts ──────────────────────────────────────

note_try_markdown_shortcut :: proc(text: string) -> (kind: Note_Block_Kind, rest: string, checked: bool, lang: string, matched: bool) {
	if len(text) == 0 do return .Paragraph, text, false, "", false

	if strings.has_prefix(text, "### ") {
		return .Heading_3, text[4:], false, "", true
	}
	if strings.has_prefix(text, "## ") {
		return .Heading_2, text[3:], false, "", true
	}
	if strings.has_prefix(text, "# ") {
		return .Heading_1, text[2:], false, "", true
	}

	// Todo shortcuts
	if strings.has_prefix(text, "- [x] ") || strings.has_prefix(text, "- [X] ") {
		return .Todo_Item, text[6:], true, "", true
	}
	if strings.has_prefix(text, "- [ ] ") {
		return .Todo_Item, text[6:], false, "", true
	}
	if strings.has_prefix(text, "[x] ") || strings.has_prefix(text, "[X] ") {
		return .Todo_Item, text[4:], true, "", true
	}
	if strings.has_prefix(text, "[ ] ") {
		return .Todo_Item, text[4:], false, "", true
	}
	if strings.has_prefix(text, "[] ") {
		return .Todo_Item, text[3:], false, "", true
	}

	// Lists
	if strings.has_prefix(text, "- ") || strings.has_prefix(text, "* ") {
		return .Bulleted_List, text[2:], false, "", true
	}
	// Numbered list (`1. `, `2. `, ...)
	di := 0
	for di < len(text) && text[di] >= '0' && text[di] <= '9' && di < 4 {
		di += 1
	}
	if di > 0 && di + 1 < len(text) && text[di] == '.' && text[di + 1] == ' ' {
		return .Numbered_List, text[di + 2:], false, "", true
	}

	// Toggle (`>> ` or `▶ `)
	if strings.has_prefix(text, ">> ") {
		return .Toggle, text[3:], false, "", true
	}
	if strings.has_prefix(text, "▶ ") {
		return .Toggle, text[len("▶ "):], false, "", true
	}

	// Blockquote
	if strings.has_prefix(text, "> ") {
		return .Quote, text[2:], false, "", true
	}

	// Callout shortcut
	if strings.has_prefix(text, "/callout ") {
		return .Callout, text[9:], false, "", true
	}

	// Divider (`---` or `--- `)
	if text == "---" || text == "--- " {
		return .Divider, "", false, "", true
	}

	// Code block (```` ``` ```` or ```` ```lang  ````)
	if text == "```" {
		return .Code_Block, "", false, "text", true
	}
	if strings.has_prefix(text, "```") && len(text) > 3 {
		tail := text[3:]
		if sp := strings.index_byte(tail, ' '); sp >= 0 {
			l := strings.trim_space(tail[:sp])
			if len(l) == 0 do l = "text"
			return .Code_Block, tail[sp + 1:], false, l, true
		}
	}

	// Display Math equation (`$$` or `$$ `)
	if text == "$$" || text == "$$ " {
		return .Math_Equation, "", false, "", true
	}
	if strings.has_prefix(text, "$$ ") {
		return .Math_Equation, text[3:], false, "", true
	}

	return .Paragraph, text, false, "", false
}

// ── Bidirectional Markdown <-> Notion Block Tree ─────────────────────────────

@(private = "file")
note_md_is_divider :: proc(trimmed: string) -> bool {
	if len(trimmed) < 3 do return false
	ch := trimmed[0]
	if ch != '-' && ch != '*' && ch != '_' do return false
	cnt := 0
	for i in 0 ..< len(trimmed) {
		b := trimmed[i]
		if b == ch {
			cnt += 1
		} else if b != ' ' && b != '\t' {
			return false
		}
	}
	return cnt >= 3
}

@(private = "file")
note_md_is_table_sep :: proc(line: string) -> bool {
	t := strings.trim_space(line)
	if len(t) == 0 || strings.index_byte(t, '|') < 0 || strings.index_byte(t, '-') < 0 do return false
	for i in 0 ..< len(t) {
		b := t[i]
		if b != '|' && b != '-' && b != ':' && b != ' ' && b != '\t' do return false
	}
	return true
}

@(private = "file")
note_md_clean_table_row :: proc(line: string, allocator := context.temp_allocator) -> string {
	t := strings.trim_space(line)
	if strings.has_prefix(t, "|") do t = t[1:]
	if strings.has_suffix(t, "|") do t = t[:len(t) - 1]
	parts := strings.split(t, "|", context.temp_allocator)
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	for p, i in parts {
		if i > 0 do strings.write_string(&sb, " | ")
		strings.write_string(&sb, strings.trim_space(p))
	}
	return strings.to_string(sb)
}

@(private = "file")
note_md_leading_indent :: proc(line: string) -> (indent: int, rest: string) {
	spaces := 0
	i := 0
	for i < len(line) {
		if line[i] == ' ' {
			spaces += 1
			i += 1
		} else if line[i] == '\t' {
			spaces += 2
			i += 1
		} else {
			break
		}
	}
	return clamp(spaces / 2, 0, 4), line[i:]
}

@(private = "file")
note_md_parse_callout_prefix :: proc(body: string) -> (icon: string, text: string, is_callout: bool) {
	t := strings.trim_left_space(body)
	if strings.has_prefix(t, "[!NOTE]")      do return "📌", strings.trim_left_space(t[7:]), true
	if strings.has_prefix(t, "[!TIP]")       do return "💡", strings.trim_left_space(t[6:]), true
	if strings.has_prefix(t, "[!IMPORTANT]") do return "⚡", strings.trim_left_space(t[12:]), true
	if strings.has_prefix(t, "[!WARNING]")   do return "⚠️", strings.trim_left_space(t[10:]), true
	if strings.has_prefix(t, "[!CAUTION]")   do return "🔥", strings.trim_left_space(t[10:]), true

	// Emoji badge prefix like `💡 text`, `⚡ text`, `⚠️ text`, `📌 text`
	if sp := strings.index_byte(t, ' '); sp > 0 && sp <= 12 {
		tok := t[:sp]
		b0 := tok[0]
		is_emoji := b0 >= 0xF0 ||
			tok == "⚠️" || tok == "⚠" || tok == "⚡" || tok == "✅" || tok == "❗" || tok == "⭐" || tok == "ℹ" || tok == "ℹ️"
		if is_emoji {
			return tok, strings.trim_left_space(t[sp + 1:]), true
		}
	}
	return "", body, false
}

// A whole new text for a note that may be open on the Mac. What is still the same block keeps its
// id, so the merge there (notes_merge.odin) can tell what changed, and keeps its chat.
note_doc_replace_markdown :: proc(doc: ^Note_Doc, md: string) {
	if doc == nil do return
	old := doc.blocks
	doc.blocks = {}
	note_doc_from_markdown(doc, md)
	note_keep_blocks(old[:], doc.blocks[:])
	for &b in old do note_block_destroy(&b)
	delete(old)
}

@(private = "file")
NOTE_KEEP_CELLS :: 1 << 20 // past this many pairs only the unchanged ends and unique lines are matched

@(private = "file")
note_keep_blocks :: proc(old, new: []Note_Block) {
	same :: proc(a, b: ^Note_Block) -> bool {return a.kind == b.kind && a.text == b.text}
	from := make([]int, len(new), context.temp_allocator) // where in `old` each came from
	used := make([]bool, len(old), context.temp_allocator)
	slice.fill(from, -1)
	pair :: proc(from: []int, used: []bool, o, n: int) {from[n], used[o] = o, true}

	lo, ho, hn := 0, len(old), len(new)
	for lo < ho && lo < hn && same(&old[lo], &new[lo]) {
		pair(from, used, lo, lo)
		lo += 1
	}
	for ho > lo && hn > lo && same(&old[ho - 1], &new[hn - 1]) {
		ho -= 1
		hn -= 1
		pair(from, used, ho, hn)
	}
	// Longest run of unchanged blocks between the ends.
	if h, w := ho - lo, hn - lo; h > 0 && w > 0 && h * w <= NOTE_KEEP_CELLS {
		best := make([]i32, (h + 1) * (w + 1), context.temp_allocator)
		for i := h - 1; i >= 0; i -= 1 do for j := w - 1; j >= 0; j -= 1 {
			best[i * (w + 1) + j] = same(&old[lo + i], &new[lo + j]) ? best[(i + 1) * (w + 1) + j + 1] + 1 : max(best[(i + 1) * (w + 1) + j], best[i * (w + 1) + j + 1])
		}
		for i, j := 0, 0; i < h && j < w; {
			if same(&old[lo + i], &new[lo + j]) {
				pair(from, used, lo + i, lo + j)
				i += 1
				j += 1
			} else if best[(i + 1) * (w + 1) + j] >= best[i * (w + 1) + j + 1] {
				i += 1
			} else {
				j += 1
			}
		}
	}
	// Moved: the same words elsewhere, once on each side.
	key :: proc(b: ^Note_Block) -> string {return fmt.tprintf("%d %s", int(b.kind), b.text)}
	at, olds, news := make(map[string]int, context.temp_allocator), make(map[string]int, context.temp_allocator), make(map[string]int, context.temp_allocator)
	for &b, i in old do if !used[i] {
		k := key(&b)
		at[k] = i
		olds[k] += 1
	}
	for &b, j in new do if from[j] < 0 do news[key(&b)] += 1
	for &b, j in new do if from[j] < 0 && len(b.text) > 0 {
		k := key(&b)
		if olds[k] == 1 && news[k] == 1 do pair(from, used, at[k], j)
	}
	// Edited: between the same two neighbours, one for one.
	for j := 0; j < len(new); {
		if from[j] >= 0 {
			j += 1
			continue
		}
		end := j
		for end < len(new) && from[end] < 0 do end += 1
		o := j > 0 ? from[j - 1] + 1 : 0
		stop := end < len(new) ? from[end] : len(old)
		if stop - o == end - j {
			whole := true
			for k in 0 ..< end - j do if used[o + k] || old[o + k].kind != new[j + k].kind do whole = false
			if whole do for k in 0 ..< end - j do pair(from, used, o + k, j + k)
		}
		j = end
	}

	count :: proc(blocks: []Note_Block, b: ^Note_Block) -> (n: int) {
		for &x in blocks do if same(&x, b) do n += 1
		return
	}
	for &b, j in new do if from[j] >= 0 {
		a := &old[from[j]]
		note_replace_str(&b.id, a.id)
		if a.chat.n == 0 || b.kind != .Todo_Item do continue
		// A chat goes only where there is no doubt: not to one of several twins when their number
		// changed, and not to other words that took the line.
		if same(a, &b) ? count(old, a) == count(new, a) : note_text_edited(a.text, b.text) do b.chat = a.chat
	}
}

// Whether `b` is `a` with something changed in it, rather than another text: what they start and end
// with alike is at least half of the longer one.
@(private = "file")
note_text_edited :: proc(a, b: string) -> bool {
	n := min(len(a), len(b))
	head, tail := 0, 0
	for head < n && a[head] == b[head] do head += 1
	for tail < n - head && a[len(a) - 1 - tail] == b[len(b) - 1 - tail] do tail += 1
	return (head + tail) * 2 >= max(len(a), len(b))
}

note_doc_from_markdown :: proc(doc: ^Note_Doc, md: string) {
	if doc == nil do return
	for &b in doc.blocks {
		note_block_destroy(&b)
	}
	clear(&doc.blocks)
	// Never an id the note had before: note_doc_replace_markdown gives those back where they belong.
	doc.next_block_seq = max(1, doc.next_block_seq)

	if len(md) == 0 do return
	lines := strings.split_lines(md, context.temp_allocator)

	para_sb: strings.Builder
	strings.builder_init(&para_sb, context.temp_allocator)
	flush_para :: proc(doc: ^Note_Doc, psb: ^strings.Builder) {
		if strings.builder_len(psb^) == 0 do return
		txt := strings.trim_space(strings.to_string(psb^))
		if len(txt) > 0 {
			note_insert_block(doc, len(doc.blocks), .Paragraph, txt)
		}
		strings.builder_reset(psb)
	}

	li := 0
	for li < len(lines) {
		line := lines[li]
		trimmed := strings.trim_space(line)

		if len(trimmed) == 0 {
			flush_para(doc, &para_sb)
			li += 1
			continue
		}

		// 1. Fenced Code Block (```lang ... ``` or ~~~lang ... ~~~)
		if strings.has_prefix(trimmed, "```") || strings.has_prefix(trimmed, "~~~") {
			flush_para(doc, &para_sb)
			fence_ch := trimmed[0]
			fence_in := len(line) - len(strings.trim_left(line, " ")) // in a list item the code is as far in
			fc := 0
			for fc < len(trimmed) && trimmed[fc] == fence_ch do fc += 1
			lang := strings.trim_space(trimmed[fc:])
			if sp := strings.index_byte(lang, ' '); sp >= 0 do lang = lang[:sp]
			li += 1
			csb: strings.Builder
			strings.builder_init(&csb, context.temp_allocator)
			first := true
			for li < len(lines) {
				ct := strings.trim_space(lines[li])
				if len(ct) >= fc && ct[0] == fence_ch {
					cc := 0
					for cc < len(ct) && ct[cc] == fence_ch do cc += 1
					if cc >= fc && len(strings.trim_space(ct[cc:])) == 0 {
						li += 1
						break
					}
				}
				if !first do strings.write_byte(&csb, '\n')
				code := lines[li]
				for _ in 0 ..< fence_in do code = strings.trim_prefix(code, " ")
				strings.write_string(&csb, code)
				first = false
				li += 1
			}
			body := strings.to_string(csb)
			if lang == "math" || lang == "latex" || lang == "tex" {
				note_insert_block(doc, len(doc.blocks), .Math_Equation, strings.trim_space(body))
			} else {
				note_insert_block(doc, len(doc.blocks), .Code_Block, body, len(lang) > 0 ? lang : "text")
			}
			continue
		}

		// 2. Display Math Equation ($$ ... $$)
		if strings.has_prefix(trimmed, "$$") {
			flush_para(doc, &para_sb)
			rest := strings.trim_space(trimmed[2:])
			if len(rest) >= 2 && strings.has_suffix(rest, "$$") {
				tex := strings.trim_space(rest[:len(rest) - 2])
				note_insert_block(doc, len(doc.blocks), .Math_Equation, tex)
				li += 1
				continue
			}
			msb: strings.Builder
			strings.builder_init(&msb, context.temp_allocator)
			if len(rest) > 0 do strings.write_string(&msb, rest)
			li += 1
			for li < len(lines) {
				lt := strings.trim_space(lines[li])
				if strings.has_suffix(lt, "$$") {
					before := strings.trim_space(lt[:len(lt) - 2])
					if len(before) > 0 {
						if strings.builder_len(msb) > 0 do strings.write_byte(&msb, '\n')
						strings.write_string(&msb, before)
					}
					li += 1
					break
				}
				if strings.builder_len(msb) > 0 do strings.write_byte(&msb, '\n')
				strings.write_string(&msb, lt)
				li += 1
			}
			note_insert_block(doc, len(doc.blocks), .Math_Equation, strings.trim_space(strings.to_string(msb)))
			continue
		}

		// 3. Toggle (<details><summary>...</summary>...</details>)
		if strings.has_prefix(trimmed, "<details") {
			flush_para(doc, &para_sb)
			dsb: strings.Builder
			strings.builder_init(&dsb, context.temp_allocator)
			for li < len(lines) {
				if strings.builder_len(dsb) > 0 do strings.write_byte(&dsb, '\n')
				strings.write_string(&dsb, lines[li])
				has_end := strings.contains(lines[li], "</details>")
				li += 1
				if has_end do break
			}
			raw := strings.to_string(dsb)
			summary_txt := ""
			detail_txt := ""
			if s0 := strings.index(raw, "<summary>"); s0 >= 0 {
				after_s0 := raw[s0 + len("<summary>"):]
				if s1 := strings.index(after_s0, "</summary>"); s1 >= 0 {
					summary_txt = strings.trim_space(after_s0[:s1])
					rem := after_s0[s1 + len("</summary>"):]
					if end_d := strings.index(rem, "</details>"); end_d >= 0 {
						rem = rem[:end_d]
					}
					detail_txt = strings.trim_space(rem)
				}
			}
			note_insert_block(doc, len(doc.blocks), .Toggle, summary_txt, detail = detail_txt)
			continue
		}

		// 3b. Toggle shorthand (`▶ Title` or `▼ Title` with optional indented body lines)
		if strings.has_prefix(trimmed, "▶ ") || strings.has_prefix(trimmed, "▼ ") {
			flush_para(doc, &para_sb)
			open := strings.has_prefix(trimmed, "▼ ")
			prefix_len := open ? len("▼ ") : len("▶ ")
			title_txt := strings.trim_space(trimmed[prefix_len:])
			li += 1
			dsb: strings.Builder
			strings.builder_init(&dsb, context.temp_allocator)
			for li < len(lines) {
				if len(lines[li]) > 0 && (lines[li][0] == ' ' || lines[li][0] == '\t') {
					if strings.builder_len(dsb) > 0 do strings.write_byte(&dsb, '\n')
					strings.write_string(&dsb, strings.trim_left_space(lines[li]))
					li += 1
				} else {
					break
				}
			}
			note_insert_block(doc, len(doc.blocks), .Toggle, title_txt, detail = strings.to_string(dsb))
			if len(doc.blocks) > 0 {
				doc.blocks[len(doc.blocks) - 1].collapsed = !open
			}
			continue
		}

		// 4. Divider (`---`, `***`, `___`)
		if note_md_is_divider(trimmed) {
			flush_para(doc, &para_sb)
			note_insert_block(doc, len(doc.blocks), .Divider, "")
			li += 1
			continue
		}

		// 5. Headings (`# `, `## `, `### `)
		if trimmed[0] == '#' {
			hc := 0
			for hc < len(trimmed) && trimmed[hc] == '#' && hc < 6 do hc += 1
			if hc < len(trimmed) && trimmed[hc] == ' ' {
				flush_para(doc, &para_sb)
				htxt := strings.trim_space(trimmed[hc + 1:])
				hkind: Note_Block_Kind = .Heading_3
				if hc == 1 do hkind = .Heading_1
				else if hc == 2 do hkind = .Heading_2
				note_insert_block(doc, len(doc.blocks), hkind, htxt)
				li += 1
				continue
			}
		}

		// 6. GFM Pipe Table (`| a | b |` + `|---|---|`)
		if strings.index_byte(trimmed, '|') >= 0 && li + 1 < len(lines) && note_md_is_table_sep(lines[li + 1]) {
			flush_para(doc, &para_sb)
			tsb: strings.Builder
			strings.builder_init(&tsb, context.temp_allocator)
			strings.write_string(&tsb, note_md_clean_table_row(line))
			li += 2
			for li < len(lines) {
				rt := strings.trim_space(lines[li])
				if len(rt) == 0 || strings.index_byte(rt, '|') < 0 do break
				strings.write_byte(&tsb, '\n')
				strings.write_string(&tsb, note_md_clean_table_row(lines[li]))
				li += 1
			}
			note_insert_block(doc, len(doc.blocks), .Table, strings.to_string(tsb))
			continue
		}

		// 7. Blockquote & Callout (`> ...`)
		if trimmed[0] == '>' {
			flush_para(doc, &para_sb)
			strip_q :: proc(l: string) -> (body: string, ok: bool) {
				t := strings.trim_left_space(l)
				if len(t) == 0 || t[0] != '>' do return "", false
				r := t[1:]
				if len(r) > 0 && r[0] == ' ' do r = r[1:]
				return r, true
			}
			first_body, _ := strip_q(line)
			icon, c_first, is_callout := note_md_parse_callout_prefix(first_body)

			qsb: strings.Builder
			strings.builder_init(&qsb, context.temp_allocator)
			if is_callout {
				if len(c_first) > 0 do strings.write_string(&qsb, c_first)
			} else {
				strings.write_string(&qsb, first_body)
			}
			li += 1
			for li < len(lines) {
				next_body, ok := strip_q(lines[li])
				if !ok do break
				// Do not absorb a new callout/quote after a distinct callout header line
				if strings.builder_len(qsb) > 0 do strings.write_byte(&qsb, '\n')
				strings.write_string(&qsb, next_body)
				li += 1
			}
			if is_callout {
				note_insert_block(doc, len(doc.blocks), .Callout, strings.to_string(qsb), icon = icon)
			} else {
				note_insert_block(doc, len(doc.blocks), .Quote, strings.to_string(qsb))
			}
			continue
		}

		// 8. Todo / Bulleted / Numbered Lists (with indent)
		indent, rest := note_md_leading_indent(line)
		if strings.has_prefix(rest, "- [x] ") || strings.has_prefix(rest, "- [X] ") ||
		   strings.has_prefix(rest, "* [x] ") || strings.has_prefix(rest, "* [X] ") {
			flush_para(doc, &para_sb)
			note_insert_block(doc, len(doc.blocks), .Todo_Item, rest[6:], checked = true, indent = indent)
			li += 1
			continue
		}
		if strings.has_prefix(rest, "- [ ] ") || strings.has_prefix(rest, "* [ ] ") {
			flush_para(doc, &para_sb)
			note_insert_block(doc, len(doc.blocks), .Todo_Item, rest[6:], checked = false, indent = indent)
			li += 1
			continue
		}
		if strings.has_prefix(rest, "- ") || strings.has_prefix(rest, "* ") || strings.has_prefix(rest, "+ ") {
			flush_para(doc, &para_sb)
			note_insert_block(doc, len(doc.blocks), .Bulleted_List, rest[2:], indent = indent)
			li += 1
			continue
		}
		di := 0
		for di < len(rest) && rest[di] >= '0' && rest[di] <= '9' && di < 5 do di += 1
		if di > 0 && di + 1 < len(rest) && (rest[di] == '.' || rest[di] == ')') && rest[di + 1] == ' ' {
			flush_para(doc, &para_sb)
			note_insert_block(doc, len(doc.blocks), .Numbered_List, rest[di + 2:], indent = indent)
			li += 1
			continue
		}

		// 9. Paragraph line
		if strings.builder_len(para_sb) > 0 do strings.write_byte(&para_sb, ' ')
		strings.write_string(&para_sb, trimmed)
		if strings.has_suffix(line, "  ") do flush_para(doc, &para_sb) // a line break: the next line is a block of its own
		li += 1
	}

	flush_para(doc, &para_sb)
}

@(private = "file")
note_is_list_kind :: proc(k: Note_Block_Kind) -> bool {
	return k == .Bulleted_List || k == .Numbered_List || k == .Todo_Item
}

note_doc_to_markdown :: proc(doc: ^Note_Doc, allocator := context.temp_allocator) -> string {
	if doc == nil do return ""
	sb: strings.Builder
	strings.builder_init(&sb, allocator)

	num_counters: [5]int
	for &b, bi in doc.blocks {
		if bi > 0 {
			prev := doc.blocks[bi - 1].kind
			if note_is_list_kind(prev) && prev == b.kind {
				strings.write_byte(&sb, '\n')
			} else {
				strings.write_string(&sb, "\n\n")
			}
		}

		if b.kind != .Numbered_List {
			num_counters = {}
		}

		switch b.kind {
		case .Paragraph:
			strings.write_string(&sb, b.text)

		case .Heading_1:
			strings.write_string(&sb, "# ")
			strings.write_string(&sb, b.text)

		case .Heading_2:
			strings.write_string(&sb, "## ")
			strings.write_string(&sb, b.text)

		case .Heading_3:
			strings.write_string(&sb, "### ")
			strings.write_string(&sb, b.text)

		case .Bulleted_List:
			ind := clamp(b.indent, 0, 4)
			for _ in 0 ..< ind do strings.write_string(&sb, "  ")
			strings.write_string(&sb, "- ")
			strings.write_string(&sb, b.text)

		case .Numbered_List:
			ind := clamp(b.indent, 0, 4)
			for k := ind + 1; k < len(num_counters); k += 1 do num_counters[k] = 0
			num_counters[ind] += 1
			for _ in 0 ..< ind do strings.write_string(&sb, "  ")
			fmt.sbprintf(&sb, "%d. %s", num_counters[ind], b.text)

		case .Todo_Item:
			ind := clamp(b.indent, 0, 4)
			for _ in 0 ..< ind do strings.write_string(&sb, "  ")
			strings.write_string(&sb, b.checked ? "- [x] " : "- [ ] ")
			strings.write_string(&sb, b.text)

		case .Toggle:
			strings.write_string(&sb, "<details>\n<summary>")
			strings.write_string(&sb, b.text)
			strings.write_string(&sb, "</summary>\n")
			if len(b.detail) > 0 {
				strings.write_string(&sb, b.detail)
				strings.write_byte(&sb, '\n')
			}
			strings.write_string(&sb, "</details>")

		case .Quote:
			qlines := strings.split_lines(b.text, context.temp_allocator)
			if len(qlines) == 0 {
				strings.write_string(&sb, "> ")
			} else {
				for ql, qi in qlines {
					if qi > 0 do strings.write_byte(&sb, '\n')
					strings.write_string(&sb, "> ")
					strings.write_string(&sb, ql)
				}
			}

		case .Callout:
			ic := len(b.icon) > 0 ? b.icon : "💡"
			clines := strings.split_lines(b.text, context.temp_allocator)
			if len(clines) == 0 {
				fmt.sbprintf(&sb, "> %s ", ic)
			} else {
				for cl, ci in clines {
					if ci == 0 {
						fmt.sbprintf(&sb, "> %s %s", ic, cl)
					} else {
						strings.write_string(&sb, "\n> ")
						strings.write_string(&sb, cl)
					}
				}
			}

		case .Code_Block:
			lang := len(b.lang) > 0 ? b.lang : "text"
			fmt.sbprintf(&sb, "```%s\n%s\n```", lang, b.text)

		case .Divider:
			strings.write_string(&sb, "---")

		case .Table:
			trows := strings.split_lines(b.text, context.temp_allocator)
			if len(trows) == 0 {
				strings.write_string(&sb, "| Column 1 | Column 2 |\n| --- | --- |")
			} else {
				cols := 1
				for row, ri in trows {
					cells := strings.split(row, "|", context.temp_allocator)
					if ri == 0 do cols = max(1, len(cells))
					if ri > 0 do strings.write_byte(&sb, '\n')
					strings.write_byte(&sb, '|')
					for ci in 0 ..< cols {
						cell := ci < len(cells) ? strings.trim_space(cells[ci]) : ""
						strings.write_byte(&sb, ' ')
						strings.write_string(&sb, cell)
						strings.write_string(&sb, " |")
					}
					if ri == 0 {
						strings.write_string(&sb, "\n|")
						for _ in 0 ..< cols do strings.write_string(&sb, " --- |")
					}
				}
			}

		case .Math_Equation:
			strings.write_string(&sb, "$$\n")
			strings.write_string(&sb, b.text)
			strings.write_string(&sb, "\n$$")
		}
	}

	return strings.to_string(sb)
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

@(test)
test_notes_crud_persistence_and_markdown_roundtrip :: proc(t: ^testing.T) {
	test_dir := "/tmp/diri_odin_notes_test"
	note_ensure_dir(test_dir)
	defer {
		_ = note_doc_delete_file("note-all-14", test_dir)
		_ = note_doc_delete_file("note-second", test_dir)
	}

	doc: Note_Doc
	note_doc_init(&doc, "note-all-14", "Architecture Spec", "/tmp/project")
	defer note_doc_destroy(&doc)

	id_p  := note_insert_block(&doc, 0, .Paragraph, "Intro **bold** and `code`.")
	id_h1 := note_insert_block(&doc, 1, .Heading_1, "Overview")
	id_h2 := note_insert_block(&doc, 2, .Heading_2, "Details")
	id_h3 := note_insert_block(&doc, 3, .Heading_3, "Sub-section")
	id_bl := note_insert_block(&doc, 4, .Bulleted_List, "Bullet item", indent = 1)
	id_nl := note_insert_block(&doc, 5, .Numbered_List, "First step", indent = 0)
	id_td := note_insert_block(&doc, 6, .Todo_Item, "Ship Metal notes", checked = true, indent = 1)
	id_tg := note_insert_block(&doc, 7, .Toggle, "Release checklist", detail = "Verify 0 leaks and 120fps")
	id_qt := note_insert_block(&doc, 8, .Quote, "Simplicity is prerequisite for reliability.")
	id_co := note_insert_block(&doc, 9, .Callout, "Live Agent MCP edits sync automatically.", icon = "⚡")
	id_cb := note_insert_block(&doc, 10, .Code_Block, "main :: proc() {\n\tfmt.println(\"hi\")\n}", lang = "odin")
	id_dv := note_insert_block(&doc, 11, .Divider, "")
	id_tb := note_insert_block(&doc, 12, .Table, "Engine | FPS\nMetal | 120")
	id_mt := note_insert_block(&doc, 13, .Math_Equation, "\\int_0^1 x^2 \\, dx = \\frac{1}{3}")

	testing.expect_value(t, len(doc.blocks), 14)
	testing.expect_value(t, id_p, "b-1")
	testing.expect_value(t, id_mt, "b-14")
	testing.expect_value(t, note_find_block(&doc, id_h1), 1)
	testing.expect_value(t, note_find_block(&doc, id_h2), 2)
	testing.expect_value(t, note_find_block(&doc, id_h3), 3)
	testing.expect_value(t, note_find_block(&doc, id_bl), 4)
	testing.expect_value(t, note_find_block(&doc, id_nl), 5)
	testing.expect_value(t, note_find_block(&doc, id_td), 6)
	testing.expect_value(t, note_find_block(&doc, id_tg), 7)
	testing.expect_value(t, note_find_block(&doc, id_qt), 8)
	testing.expect_value(t, note_find_block(&doc, id_co), 9)
	testing.expect_value(t, note_find_block(&doc, id_cb), 10)
	testing.expect_value(t, note_find_block(&doc, id_dv), 11)
	testing.expect_value(t, note_find_block(&doc, id_tb), 12)

	// 1. Atomic save + reload verification
	ok_save := note_doc_save(&doc, test_dir)
	testing.expect(t, ok_save, "note_doc_save must succeed")
	testing.expect_value(t, doc.version, u64(2))

	reloaded: Note_Doc
	defer note_doc_destroy(&reloaded)
	ok_load := note_doc_load("note-all-14", &reloaded, test_dir)
	testing.expect(t, ok_load, "note_doc_load must succeed")
	testing.expect_value(t, reloaded.title, "Architecture Spec")
	testing.expect_value(t, reloaded.project_path, "/tmp/project")
	testing.expect_value(t, reloaded.version, u64(2))
	testing.expect_value(t, len(reloaded.blocks), 14)
	testing.expect_value(t, reloaded.blocks[4].indent, 1)
	testing.expect_value(t, reloaded.blocks[6].checked, true)
	testing.expect_value(t, reloaded.blocks[7].detail, "Verify 0 leaks and 120fps")
	testing.expect_value(t, reloaded.blocks[9].icon, "⚡")
	testing.expect_value(t, reloaded.blocks[10].lang, "odin")
	testing.expect_value(t, reloaded.blocks[12].kind, Note_Block_Kind.Table)
	testing.expect_value(t, reloaded.blocks[13].kind, Note_Block_Kind.Math_Equation)

	// Version peek helper
	peek_v, peek_ok := note_doc_peek_version("note-all-14", test_dir)
	testing.expect(t, peek_ok, "peek version should succeed")
	testing.expect_value(t, peek_v, u64(2))

	// Summaries listing (newest first)
	doc2: Note_Doc
	note_doc_init(&doc2, "note-second", "Second Note", "/tmp/project")
	defer note_doc_destroy(&doc2)
	_ = note_insert_block(&doc2, 0, .Paragraph, "hello")
	testing.expect(t, note_doc_save(&doc2, test_dir), "second save must succeed")

	sums := notes_list_summaries(test_dir, context.temp_allocator)
	testing.expect(t, len(sums) >= 2, "should list saved notes")

	// 2. Bidirectional Markdown roundtrip across all 14 block kinds
	md := note_doc_to_markdown(&reloaded, context.temp_allocator)
	rt: Note_Doc
	note_doc_init(&rt, "note-rt", "RT", "")
	defer note_doc_destroy(&rt)
	note_doc_from_markdown(&rt, md)

	testing.expect_value(t, len(rt.blocks), 14)
	testing.expect_value(t, rt.blocks[0].kind, Note_Block_Kind.Paragraph)
	testing.expect_value(t, rt.blocks[1].kind, Note_Block_Kind.Heading_1)
	testing.expect_value(t, rt.blocks[2].kind, Note_Block_Kind.Heading_2)
	testing.expect_value(t, rt.blocks[3].kind, Note_Block_Kind.Heading_3)
	testing.expect_value(t, rt.blocks[4].kind, Note_Block_Kind.Bulleted_List)
	testing.expect_value(t, rt.blocks[4].indent, 1)
	testing.expect_value(t, rt.blocks[5].kind, Note_Block_Kind.Numbered_List)
	testing.expect_value(t, rt.blocks[6].kind, Note_Block_Kind.Todo_Item)
	testing.expect_value(t, rt.blocks[6].checked, true)
	testing.expect_value(t, rt.blocks[7].kind, Note_Block_Kind.Toggle)
	testing.expect_value(t, rt.blocks[7].text, "Release checklist")
	testing.expect_value(t, rt.blocks[7].detail, "Verify 0 leaks and 120fps")
	testing.expect_value(t, rt.blocks[8].kind, Note_Block_Kind.Quote)
	testing.expect_value(t, rt.blocks[9].kind, Note_Block_Kind.Callout)
	testing.expect_value(t, rt.blocks[9].icon, "⚡")
	testing.expect_value(t, rt.blocks[10].kind, Note_Block_Kind.Code_Block)
	testing.expect_value(t, rt.blocks[10].lang, "odin")
	testing.expect_value(t, rt.blocks[11].kind, Note_Block_Kind.Divider)
	testing.expect_value(t, rt.blocks[12].kind, Note_Block_Kind.Table)
	testing.expect_value(t, rt.blocks[12].text, "Engine | FPS\nMetal | 120")
	testing.expect_value(t, rt.blocks[13].kind, Note_Block_Kind.Math_Equation)

	// 3. Block update, move, and delete operations
	upd_ok := note_update_block(
		&reloaded, "b-7",
		false, .Paragraph,
		true, "Shipped Metal notes!",
		true, false,
		false, "",
		false, "",
		false, "",
	)
	testing.expect(t, upd_ok, "update block b-7 should succeed")
	testing.expect_value(t, reloaded.blocks[6].text, "Shipped Metal notes!")
	testing.expect_value(t, reloaded.blocks[6].checked, false)

	testing.expect(t, note_move_block(&reloaded, 0, 2), "move block 0 -> 2 should succeed")
	testing.expect_value(t, reloaded.blocks[2].id, "b-1")
	testing.expect_value(t, reloaded.blocks[0].id, "b-2")

	testing.expect(t, note_delete_block(&reloaded, "b-1"), "delete block b-1 should succeed")
	testing.expect_value(t, len(reloaded.blocks), 13)
	testing.expect_value(t, note_find_block(&reloaded, "b-1"), -1)

	// 4. Live Markdown shortcuts
	{
		k, r, _, _, ok := note_try_markdown_shortcut("# Hello")
		testing.expect(t, ok && k == .Heading_1 && r == "Hello", "# shortcut")
	}
	{
		k, r, _, _, ok := note_try_markdown_shortcut("## Sub")
		testing.expect(t, ok && k == .Heading_2 && r == "Sub", "## shortcut")
	}
	{
		k, r, _, _, ok := note_try_markdown_shortcut("### Mini")
		testing.expect(t, ok && k == .Heading_3 && r == "Mini", "### shortcut")
	}
	{
		k, r, _, _, ok := note_try_markdown_shortcut("- Item")
		testing.expect(t, ok && k == .Bulleted_List && r == "Item", "- shortcut")
	}
	{
		k, r, _, _, ok := note_try_markdown_shortcut("1. Step")
		testing.expect(t, ok && k == .Numbered_List && r == "Step", "1. shortcut")
	}
	{
		k, r, chk, _, ok := note_try_markdown_shortcut("[x] Done")
		testing.expect(t, ok && k == .Todo_Item && chk && r == "Done", "[x] shortcut")
	}
	{
		k, r, chk, _, ok := note_try_markdown_shortcut("[] Todo")
		testing.expect(t, ok && k == .Todo_Item && !chk && r == "Todo", "[] shortcut")
	}
	{
		k, r, _, _, ok := note_try_markdown_shortcut("> Wise")
		testing.expect(t, ok && k == .Quote && r == "Wise", "> shortcut")
	}
	{
		k, _, _, _, ok := note_try_markdown_shortcut("---")
		testing.expect(t, ok && k == .Divider, "--- shortcut")
	}
	{
		k, _, _, l, ok := note_try_markdown_shortcut("```rust ")
		testing.expect(t, ok && k == .Code_Block && l == "rust", "```lang shortcut")
	}
	{
		k, _, _, _, ok := note_try_markdown_shortcut("$$")
		testing.expect(t, ok && k == .Math_Equation, "$$ shortcut")
	}
	{
		k, r, _, _, ok := note_try_markdown_shortcut("/callout Heads up")
		testing.expect(t, ok && k == .Callout && r == "Heads up", "/callout shortcut")
	}

	// 5. Block kind name roundtrip
	for kind in Note_Block_Kind {
		nm := note_block_kind_name(kind)
		parsed, ok := note_block_kind_from_name(nm)
		testing.expect(t, ok && parsed == kind, "kind name roundtrip")
	}

	// Delete file verification
	testing.expect(t, note_doc_delete_file("note-all-14", test_dir), "delete file should succeed")
	testing.expect(t, !note_doc_delete_file("note-all-14", test_dir), "second delete should return false")
}
