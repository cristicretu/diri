package diri

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

// Saying so when one of Diri's own files couldn't be used (store_file.odin): a line at the top of the
// window, once per launch. The daemon's files reach the app with its state, as
// "file_problems":[{"file":"state.json","is":"newer"}], a key that is there only when there are any.
// "unsaved":"full" (or "blocked") is there while something can't be written (save_keep.odin).

Store_Problem :: enum u8 {
	Newer,   // from a later version, left as it is
	Corrupt, // kept under another name
	Blocked, // couldn't be opened
}

@(private = "file")
NAMES := [Store_Problem]string{.Newer = "newer", .Corrupt = "unreadable", .Blocked = "blocked"}

@(private = "file")
Entry :: struct {
	is:   Store_Problem,
	file: string, // heap, its name alone; Corrupt: the name it is kept under
}

@(private = "file")
g_mu: sync.Mutex // noted on background threads too
@(private = "file")
g_list: [dynamic]Entry

// Main thread: what the window is showing.
@(private = "file")
g_shown: int // entries already said
@(private = "file")
g_text: string // heap
@(private = "file")
g_left: f32

@(private = "file")
g_daemon_trouble: Save_Trouble // what the daemon can't save (save_keep.odin), with its last state

@(private = "file")
SECS :: f32(8)
@(private = "file")
CAP :: 32

store_problem_note :: proc(is: Store_Problem, path: string) {
	context.allocator = runtime.heap_allocator()
	file := filepath.base(path)
	sync.mutex_guard(&g_mu)
	for e in g_list do if e.is == is && e.file == file do return
	if len(g_list) < CAP do append(&g_list, Entry{is, strings.clone(file)})
}

store_problems_write :: proc(sb: ^strings.Builder) {
	if is := save_trouble(); is != .None do fmt.sbprintf(sb, `,"unsaved":"%s"`, is == .Full ? "full" : "blocked")
	sync.mutex_guard(&g_mu)
	if len(g_list) == 0 do return
	strings.write_string(sb, `,"file_problems":[`)
	for e, i in g_list {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, `{"file":`)
		json_write_str(sb, e.file)
		fmt.sbprintf(sb, `,"is":"%s"}}`, NAMES[e.is])
	}
	strings.write_byte(sb, ']')
}

store_problems_take :: proc(ev: json.Object) {
	switch json_obj_str(ev, "unsaved") {
	case "":     g_daemon_trouble = .None
	case "full": g_daemon_trouble = .Full
	case:        g_daemon_trouble = .Blocked
	}
	arr, _ := ev["file_problems"].(json.Array)
	for v in arr {
		o := v.(json.Object) or_continue
		file := json_obj_str(o, "file")
		if len(file) == 0 do continue
		for name, is in NAMES do if json_obj_str(o, "is") == name do store_problem_note(is, file)
	}
}

// Every file from a newer Diri is one story, so they share a line.
store_problem_text :: proc(is: Store_Problem, file: string, loc: Locale, allocator := context.temp_allocator) -> string {
	switch is {
	case .Newer:   return strings.clone(tr(loc, .File_Newer), allocator)
	case .Blocked: return fmt.aprintf(tr(loc, .File_Blocked), file, allocator = allocator)
	case .Corrupt: return fmt.aprintf(tr(loc, .File_Unreadable), file[:max(0, strings.last_index(file, ".unreadable"))], file, allocator = allocator)
	}
	return ""
}

save_trouble_text :: proc(is: Save_Trouble, loc: Locale) -> string {
	switch is {
	case .None:
	case .Blocked: return tr(loc, .Save_Blocked)
	case .Full:    return tr(loc, .Save_Full)
	}
	return ""
}

@(private = "file")
next_text :: proc(loc: Locale) -> bool {
	context.allocator = runtime.heap_allocator()
	sync.mutex_guard(&g_mu)
	for g_shown < len(g_list) {
		at := g_shown
		g_shown += 1
		again := false
		if g_list[at].is == .Newer do for e in g_list[:at] do again ||= e.is == .Newer
		if again do continue
		delete(g_text)
		g_text = store_problem_text(g_list[at].is, g_list[at].file, loc, context.allocator)
		return true
	}
	return false
}

store_notice_draw :: proc(dl: ^Draw_List, th: ^Theme, sheet: Rect, top_y: f32, dt: f32, loc: Locale) -> (anim: bool) {
	// Stays for as long as it is true, and asks for no frames of its own.
	if is := max(save_trouble(), g_daemon_trouble); is != .None {
		notice_capsule_draw(dl, th, sheet, top_y, save_trouble_text(is, loc), SECS)
		return false
	}
	if g_left <= 0 {
		if !next_text(loc) do return false
		g_left = SECS
	} else {
		g_left = max(0, g_left - dt)
	}
	notice_capsule_draw(dl, th, sheet, top_y, g_text, g_left)
	return true
}
