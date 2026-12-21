package diri

// The notes Claude Code keeps for itself about a project: ~/.claude/projects/<repo>/memory, one folder
// for the repository and all its worktrees. The header's popover opens them in the Files pane.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Claude Code's own folder: where its environment in Settings says, else Diri's, else ~/.claude.
claude_config_dir :: proc() -> string {
	for p in agent_defaults_parse_env_vars(agent_defaults_env_vars(.Claude)) {
		if p.key == "CLAUDE_CONFIG_DIR" && len(p.value) > 0 do return agent_defaults_expand_path(p.value)
	}
	if d := strings.trim_space(os.get_env("CLAUDE_CONFIG_DIR", context.temp_allocator)); len(d) > 0 do return d
	return fmt.tprintf("%s/.claude", os.get_env("HOME", context.temp_allocator))
}

// Where the memory for `cwd` would be. `common_dir` is the repository's shared git folder ("" outside
// git): Claude names the memory after the main checkout, whichever worktree it runs in.
claude_memory_dir :: proc(config_dir, cwd, common_dir: string) -> string {
	if data, err := os.read_entire_file(fmt.tprintf("%s/settings.json", config_dir), context.temp_allocator); err == nil {
		if val, jerr := json.parse(data, allocator = context.temp_allocator); jerr == .None {
			if obj, is_o := val.(json.Object); is_o {
				if own := strings.trim_space(json_obj_str(obj, "autoMemoryDirectory", "")); len(own) > 0 {
					return strings.trim_right(agent_defaults_expand_path(own), "/")
				}
			}
		}
	}
	root := strings.trim_right(cwd, "/")
	common := strings.trim_right(common_dir, "/")
	if strings.has_suffix(common, "/.git") do root = common[:len(common) - len("/.git")]
	if len(root) == 0 do return ""
	return fmt.tprintf("%s/projects/%s/memory", strings.trim_right(config_dir, "/"), dup_claude_project_dir(root))
}

// The note to open first: the index Claude reads at the start of every session, else the first note by
// name. "" = no notes yet.
claude_memory_first :: proc(dir: string) -> string {
	if len(dir) == 0 || !os.is_dir(dir) do return ""
	ents, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return ""
	first := ""
	for e in ents {
		if e.type == .Directory || filepath.ext(e.name) != ".md" do continue
		if e.name == "MEMORY.md" do return e.name
		if len(first) == 0 || e.name < first do first = e.name
	}
	return first
}

// Off the main thread, with the rest of what the popover shows (workspace_panel.odin).
claude_memory_inspect_bg :: proc(cwd, common_dir: string, out: ^Workspace_Inspect_State) {
	out.memory_len, out.memory_note_len = 0, 0
	dir := claude_memory_dir(claude_config_dir(), cwd, common_dir)
	note := claude_memory_first(dir)
	if len(note) == 0 || len(dir) > len(out.memory_buf) || len(note) > len(out.memory_note_buf) do return
	out.memory_len = copy(out.memory_buf[:], dir)
	out.memory_note_len = copy(out.memory_note_buf[:], note)
}

claude_memory_open :: proc(app: ^App_State) -> bool {
	wi := &app.ws_inspect
	if wi.memory_len == 0 do return false
	dir := strings.clone(string(wi.memory_buf[:wi.memory_len]), context.temp_allocator)
	note := fmt.tprintf("%s/%s", dir, string(wi.memory_note_buf[:wi.memory_note_len]))
	// The Files pane names files from the top of their repository, and ~/.claude can be in one (dotfiles).
	root := dir
	if top, ok := cp_git(dir, {"rev-parse", "--show-toplevel"}); ok && len(top) > 0 {
		root = top
		if !strings.has_prefix(note, top) do note = wtc_realpath(note) // through a link, as dotfiles often are
	}
	return diff_view_open_file(app, root, note, 0, 0)
}
