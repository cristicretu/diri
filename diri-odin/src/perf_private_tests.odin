package diri

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Puts `word` in every string of a value, and one entry in every list, whatever fields it has or gets.
@(private = "file")
fill_strings :: proc(p: rawptr, id: typeid, word: string) {
	ti := runtime.type_info_base(type_info_of(id))
	#partial switch v in ti.variant {
	case runtime.Type_Info_String:
		if !v.is_cstring do (^string)(p)^ = word
	case runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) do fill_strings(rawptr(uintptr(p) + v.offsets[i]), v.types[i].id, word)
	case runtime.Type_Info_Array:
		if _, is_byte := runtime.type_info_base(v.elem).variant.(runtime.Type_Info_Integer); is_byte do return
		for i in 0 ..< v.count do fill_strings(rawptr(uintptr(p) + uintptr(i * v.elem_size)), v.elem.id, word)
	case runtime.Type_Info_Dynamic_Array:
		mem, _ := runtime.mem_alloc(v.elem_size, max(v.elem.align, 1), context.temp_allocator)
		(^runtime.Raw_Dynamic_Array)(p)^ = {raw_data(mem), 1, 1, context.temp_allocator}
		fill_strings(raw_data(mem), v.elem.id, word)
	}
}

// A late frame in a chat where every string is a secret: neither the log nor a snapshot has it.
@(test)
test_perf_logs_hold_no_private_text :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	tmp, mk_err := os.make_directory_temp("", "diri-perf-private-*", context.temp_allocator)
	if !testing.expect(t, mk_err == nil) do return
	prev_dir, prev_state, prev_has := g_test_data_dir, g_app.client.state, g_app.client.has_state
	g_test_data_dir = fmt.tprintf("%s/.diri-odin", tmp)
	defer {
		perf_io_flush(close_fd = true)
		g_app.client.state, g_app.client.has_state = prev_state, prev_has
		g_test_data_dir = prev_dir
		_ = os.remove_all(tmp)
	}

	word :: "Zebraquartz"
	st: Store_State
	fill_strings(&st, Store_State, word)
	th := st.threads[0]
	th.id = "t-zebraquartz-0"
	other: Store_Thread
	fill_strings(&other, Store_Thread, word)
	st.threads = make([dynamic]Store_Thread, 0, 2, context.temp_allocator)
	append(&st.threads, other, th)
	st.prefs.term_font_family, st.prefs.code_font_family = "", "" // fonts stay: they decide every width
	testing.expect(t, len(th.messages) == 1 && th.messages[0].text == word && th.messages[0].steps[0] == word, "the chat is full of it")
	g_app.client.state = st
	g_app.client.has_state = true

	perf_init(false)
	f := Perf_Frame{view = .Chat, msg_count = 1, w = 1280, h = 800, zoom = 1, has_native = true}
	f.thread_len = u8(copy(f.thread_id[:], th.id))
	f.native = {serial = 7, t_start_ms = 20_000, interval_ms = 30, budget_ms = 8.33, cpu_ms = 25, app_ms = 24, missed = 3, continuous = 1}
	perf_evaluate(&f)
	perf_io_flush(close_fd = true)

	seen := 0
	for dir in ([2]string{"perf", "perf/snap"}) {
		files, _ := os.read_all_directory_by_path(fmt.tprintf("%s/%s", g_test_data_dir, dir), context.temp_allocator)
		for fi in files {
			data, err := os.read_entire_file(fi.fullpath, context.temp_allocator)
			if err != nil || fi.type != .Regular do continue
			seen += 1
			low := strings.to_lower(string(data), context.temp_allocator)
			at := strings.index(low, "zebraquartz")
			testing.expectf(t, at < 0, "%s holds private text: %s", fi.name, at < 0 ? "" : string(data)[max(0, at - 40):at + 11])
		}
	}
	testing.expect_value(t, seen, 2) // the log and the snapshot
}

// ~/.diri-odin/perf is this machine's own: a backup file has no use for it.
@(test)
test_perf_logs_stay_out_of_backups :: proc(t: ^testing.T) {
	test_app_wide_lock()
	defer test_app_wide_unlock()
	defer free_all(context.temp_allocator)
	tmp, mk_err := os.make_directory_temp("", "diri-perf-backup-*", context.temp_allocator)
	if !testing.expect(t, mk_err == nil) do return
	defer _ = os.remove_all(tmp)
	data := fmt.tprintf("%s/.diri-odin", tmp)
	_ = os.make_directory_all(fmt.tprintf("%s/perf/snap", data))
	_ = os.write_entire_file(fmt.tprintf("%s/state.json", data), `{"version":1}`)
	_ = os.write_entire_file(fmt.tprintf("%s/perf/frames-2026-12-20.jsonl", data), "{}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/perf/snap/00000000000000aa.json", data), "Zebraquartz")
	res := backup_export(fmt.tprintf("%s/x.diri-backup", tmp), {home = tmp, data_dir = data, no_phone = true, no_transcripts = true, no_worktrees = true}, context.temp_allocator)
	testing.expect_value(t, res.err, "")
	testing.expect_value(t, res.file_count, 1) // state.json
}
