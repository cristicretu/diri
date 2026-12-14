package diri

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_claude_folder_question :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Claude 2.1.345, as rendered.
	q := []string{" Accessing workspace:", "", " /w/pfa", "", " Security guide", "", " ❯ No, exit", "   Yes, I trust this folder", "", " enter to confirm · esc to cancel"}
	testing.expect_value(t, term_claude_trust_key(q), Term_Trust_Key.Down)
	q[6], q[7] = "   No, exit", " ❯ Yes, I trust this folder"
	testing.expect_value(t, term_claude_trust_key(q), Term_Trust_Key.Enter)
	testing.expect_value(t, term_claude_trust_key({"❯ 1. Yes, I trust this folder", "  2. No, exit"}), Term_Trust_Key.Enter)
	testing.expect_value(t, term_claude_trust_key({"  1. Yes, I trust this folder", "❯ 2. No, exit"}), Term_Trust_Key.Up)
	// Not the question: another one, the words alone, nothing focused.
	testing.expect_value(t, term_claude_trust_key({"❯ 1. Yes, allow this command", "  2. No"}), Term_Trust_Key.None)
	testing.expect_value(t, term_claude_trust_key({"Yes, I trust this folder"}), Term_Trust_Key.None)
	testing.expect_value(t, term_claude_trust_key({"  Yes, I trust this folder", "  No, exit"}), Term_Trust_Key.None)
	obs, ok := term_evaluate_manifest(.Claude, q, "✳ Claude Code", 0, false, 1)
	testing.expect(t, ok && obs.state == .Blocked_Question, "the row asks for the person")
}

@(test)
test_session_project_by_folder :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	home := "/Users/alex"
	testing.expect(t, project_holds("/Users/alex/w/", "/Users/alex/w/api", home))
	testing.expect(t, !project_holds("/Users/alex/w", "/Users/alex/web", home))
	testing.expect(t, !project_holds(home, "/Users/alex/GitHub/pfa", home))
	testing.expect(t, project_holds(home, "/Users/alex", home))

	root := fmt.tprintf("/var/tmp/diri-project-%d", os.get_pid()) // not under /tmp or a .worktrees folder
	defer wl_remove_tree(root)
	for p in ([]string{"GitHub/pfa/.git", "GitHub/pfa/src", "GitHub/pfa/.worktrees/x", "plain"}) do _ = os.make_directory_all(fmt.tprintf("%s/%s", root, p))
	d: Daemon
	d.listen_fd = -1
	store_state_init(&d.state)
	n0 := len(d.state.groups)
	append(&d.state.groups, Store_Group{name = strings.clone("home"), path = strings.clone(os.get_env("HOME", context.temp_allocator))})
	pfa := session_project_for(&d, fmt.tprintf("%s/GitHub/pfa/src", root))
	if !testing.expect_value(t, pfa, n0 + 1) do return
	testing.expect_value(t, d.state.groups[pfa].name, "pfa")
	testing.expect(t, strings.has_suffix(d.state.groups[pfa].path, "/GitHub/pfa"), "the repo, not the folder inside it")
	testing.expect_value(t, session_project_for(&d, fmt.tprintf("%s/GitHub/pfa/.worktrees/x", root)), pfa)
	testing.expect_value(t, session_project_for(&d, fmt.tprintf("%s/GitHub/pfa/", root)), pfa)
	testing.expect_value(t, len(d.state.groups), n0 + 2)
	testing.expect_value(t, session_project_for(&d, "/tmp"), -1)
	testing.expect_value(t, session_project_for(&d, fmt.tprintf("%s/gone", root)), -1)
	testing.expect_value(t, session_project_for(&d, ""), -1)

	// A chat opened in a folder: its project, and the title it was given.
	daemon_handle_client_line(&d, -1, fmt.tprintf(`{{"op":"open_session","kind":"chat","group_idx":-1,"project_from_cwd":true,"cwd":"%s/GitHub/pfa","title":"pfa-dashboard"}}`, root))
	testing.expect(t, d.state.threads[0].group_idx == pfa && d.state.threads[0].named && d.state.threads[0].title == "pfa-dashboard")
}

@(test)
test_session_project_windows_paths :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		defer free_all(context.temp_allocator)
		context.allocator = context.temp_allocator
		home := "C:/Users/alex"
		testing.expect(t, project_holds("C:/Users/alex/w", `C:\Users\alex\w\api`, home))
		testing.expect(t, project_holds("C://Users//alex//w", "c:/users/alex/w/api", home), "doubled slashes and case")
		testing.expect(t, !project_holds("C:/Users/alex/w", "C:/Users/alex/web", home))
		testing.expect(t, !project_holds(`C:\Users\alex`, "C:/Users/alex/w", home))

		wd, _ := os.get_working_directory(context.temp_allocator)
		root := fmt.tprintf("%s/build/session-project-%d", path_clean(wd), os.get_pid())
		defer wl_remove_tree(root)
		_ = os.make_directory_all(fmt.tprintf("%s/GitHub/pfa/.git", root))
		_ = os.make_directory_all(fmt.tprintf("%s/GitHub/pfa/src", root))
		d: Daemon
		d.listen_fd = -1
		store_state_init(&d.state)
		n0 := len(d.state.groups)
		back, _ := strings.replace_all(fmt.tprintf("%s/GitHub/pfa/src", root), "/", `\`, context.temp_allocator)
		pfa := session_project_for(&d, back)
		if !testing.expect_value(t, pfa, n0) do return
		testing.expect(t, path_same(d.state.groups[pfa].path, fmt.tprintf("%s/GitHub/pfa", root)), "the repo, spelled with forward slashes")
		doubled, _ := strings.replace_all(fmt.tprintf("%s/GitHub/pfa", root), "/", "//", context.temp_allocator)
		testing.expect_value(t, session_project_for(&d, doubled), pfa)
		testing.expect_value(t, len(d.state.groups), n0 + 1)
		if tmp := os.get_env("TEMP", context.temp_allocator); path_abs(tmp) {
			testing.expect_value(t, session_project_for(&d, tmp), -1)
		}
	}
}
