package diri

// Permission modes and tool approvals for chat agents.
//
// Each chat has a mode (Store_Thread.perm_mode). Unset means "follow the default" and is how a chat
// the person never set is told apart from one they picked: it falls back to its project's default
// (Store_Group.perm_mode), then to Settings > "New chats start in" (Store_State.perm_default), then
// to PERM_MODE_DEFAULT. A picked mode is stored and kept; changing the default moves every Unset
// chat with it (that is the migration from the old Auto-edit default: those chats were Unset).
// The mode becomes each CLI's own flags:
//
//   mode        Claude (-p, stdio prompts)          Codex                               Gemini (agy)
//   Full access --permission-mode bypassPermissions approval never, danger-full-access  --dangerously-skip-permissions
//   Auto        --permission-mode auto              on-request, workspace-write,        = Full access
//                                                   reviewer guardian_subagent
//   Ask first   --permission-mode default           approval untrusted, read-only       ACP mode default (asks)
//   Plan        --permission-mode plan              sandbox read-only                   --mode plan
//   Auto-edit   --permission-mode acceptEdits       on-request, workspace-write         --mode accept-edits
//   (Auto-edit is no longer offered; chats that picked it keep it.)
//
// Auto is Claude's classifier mode: routine actions run, risky ones come back as can_use_tool and
// land on the approval card. For Codex it is "Approve for me": the workspace-write sandbox, and every
// escalation (a command outside it, the network, an MCP call) goes to Codex's own reviewer
// (approvalsReviewer "guardian_subagent", the name every Codex with a reviewer accepts; 0.172 calls it
// auto_review). What the reviewer blocks lands on the approval card (codex_server.odin). agy's ACP
// "auto" is account-dependent (without it the agent falls back to asking), so for Gemini Auto runs as
// Full access, and the control says so. Remote `codex exec` / `agy -p` cannot stop mid-turn, so Ask
// runs read-only there; remote Codex Auto gets the reviewer through `-c` keys an older CLI ignores
// (it then stays in workspace-write), where `--approve-for-me` would make it refuse to start.
//
// Claude asks every permission question as a can_use_tool control request (ask_user.odin). Tools
// other than AskUserQuestion / ExitPlanMode land here: a saved "always" rule for the project allows
// it at once, Plan denies it, anything else queues a Tool_Approval on the thread. The daemon owns
// the queue (state.json), so it survives the app quitting; a daemon handoff keeps the Claude process
// and therefore the queue. A request no one answers within APPROVAL_TIMEOUT_SEC, or whose agent is
// gone, becomes a denial with a reason, recorded in the thread like an answered question.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"

Perm_Mode :: enum u8 {
	Unset,
	Ask,
	Auto_Edit,
	Full,
	Plan,
	Auto,
}

PERM_MODE_DEFAULT :: Perm_Mode.Auto
APPROVAL_TIMEOUT_SEC :: i64(60 * 60)
APPROVAL_MAX_QUEUE :: 32
APPROVAL_PREVIEW_MAX :: 16 * 1024

perm_mode_wire :: proc(m: Perm_Mode) -> string {
	switch m {
	case .Unset:     return ""
	case .Ask:       return "ask"
	case .Auto_Edit: return "auto_edit"
	case .Full:      return "full"
	case .Plan:      return "plan"
	case .Auto:      return "auto"
	}
	return ""
}

perm_mode_parse :: proc(s: string) -> Perm_Mode {
	switch s {
	case "ask":       return .Ask
	case "auto_edit": return .Auto_Edit
	case "full":      return .Full
	case "plan":      return .Plan
	case "auto":      return .Auto
	}
	return .Unset
}

perm_mode_label :: proc(m: Perm_Mode) -> string {
	switch m {
	case .Unset:     return perm_mode_label(PERM_MODE_DEFAULT)
	case .Auto:      return "Auto"
	case .Auto_Edit: return "Auto-accept edits"
	case .Ask:       return "Ask first"
	case .Full:      return "Full access"
	case .Plan:      return "Plan"
	}
	return ""
}

perm_mode_description :: proc(m: Perm_Mode) -> string {
	switch m {
	case .Unset:     return perm_mode_description(PERM_MODE_DEFAULT)
	case .Auto:      return "Asks only before risky actions"
	case .Auto_Edit: return "Edits run, commands ask"
	case .Ask:       return "Asks before edits and commands"
	case .Full:      return "Runs everything without asking"
	case .Plan:      return "Reads and plans, changes nothing"
	}
	return ""
}

// Does the agent honour this mode as named? (See the table above.)
perm_mode_supported :: proc(p: Agent_Provider, m: Perm_Mode) -> bool {
	if m == .Ask do return p == .Claude || p == .Gemini || p == .Codex || p == .Grok // Gemini & Grok Build ask over ACP, Codex over app-server
	if m == .Auto do return p == .Claude || p == .Codex // Codex: its reviewer (see the table above)
	return true
}

// The mode the agent really runs in: Auto without a classifier or reviewer is Full access,
// unsupported Ask falls back to read-only.
perm_mode_effective :: proc(p: Agent_Provider, m: Perm_Mode) -> Perm_Mode {
	mm := m == .Unset ? PERM_MODE_DEFAULT : m
	if mm == .Auto && !perm_mode_supported(p, .Auto) do return .Full
	if !perm_mode_supported(p, mm) do return .Plan
	return mm
}

// Shown under an unsupported mode in the menu.
perm_mode_fallback_note :: proc(p: Agent_Provider) -> string {
	switch p {
	case .Claude: return ""
	case .Codex:  return "" // asks over app-server (codex_server.odin)
	case .Gemini: return "" // asks over ACP (gemini_acp.odin)
	case .Grok:   return "" // asks over ACP (grok_build.odin)
	case .Acp:    return "" // ACP agents ask through session/request_permission
	}
	return ""
}

// The menu's second line for mode `m` with this agent.
perm_mode_menu_note :: proc(p: Agent_Provider, m: Perm_Mode) -> string {
	if perm_mode_supported(p, m) do return perm_mode_description(m)
	if m == .Auto do return "Same as Full access with this agent"
	return perm_mode_fallback_note(p)
}

@(rodata) PM_CLAUDE_ASK := [2]string{"--permission-mode", "default"}
@(rodata) PM_CLAUDE_EDIT := [2]string{"--permission-mode", "acceptEdits"}
@(rodata) PM_CLAUDE_FULL := [2]string{"--permission-mode", "bypassPermissions"}
@(rodata) PM_CLAUDE_PLAN := [2]string{"--permission-mode", "plan"}
@(rodata) PM_CLAUDE_AUTO := [2]string{"--permission-mode", "auto"}
@(rodata) PM_CODEX_READ := [2]string{"-c", `sandbox_mode="read-only"`}
@(rodata) PM_CODEX_EDIT := [2]string{"-c", `sandbox_mode="workspace-write"`}
@(rodata) PM_CODEX_FULL := [2]string{"-c", `sandbox_mode="danger-full-access"`}
@(rodata) PM_CODEX_AUTO := [6]string{"-c", `sandbox_mode="workspace-write"`, "-c", `approval_policy="on-request"`, "-c", `approvals_reviewer="guardian_subagent"`}
@(rodata) PM_AGY_PLAN := [2]string{"--mode", "plan"}
@(rodata) PM_AGY_EDIT := [2]string{"--mode", "accept-edits"}
@(rodata) PM_AGY_FULL := [1]string{"--dangerously-skip-permissions"}

// CLI flags for a mode; appended by build_provider_argv. Static strings only. Unset means the
// built-in default (callers pass the thread's resolved mode).
perm_mode_args :: proc(p: Agent_Provider, m: Perm_Mode) -> []string {
	switch p {
	case .Claude:
		switch perm_mode_resolved(m) {
		case .Unset:
		case .Ask:       return PM_CLAUDE_ASK[:]
		case .Auto_Edit: return PM_CLAUDE_EDIT[:]
		case .Full:      return PM_CLAUDE_FULL[:]
		case .Plan:      return PM_CLAUDE_PLAN[:]
		case .Auto:      return PM_CLAUDE_AUTO[:]
		}
	case .Codex:
		// -c works for both `exec` and `exec resume` (resume has no --sandbox).
		switch perm_mode_effective(p, m) {
		case .Unset, .Ask, .Plan: return PM_CODEX_READ[:]
		case .Auto_Edit:          return PM_CODEX_EDIT[:]
		case .Auto:               return PM_CODEX_AUTO[:]
		case .Full:               return PM_CODEX_FULL[:]
		}
	case .Gemini:
		switch perm_mode_effective(p, m) {
		case .Unset, .Ask, .Plan: return PM_AGY_PLAN[:]
		case .Auto_Edit:          return PM_AGY_EDIT[:]
		case .Full, .Auto:        return PM_AGY_FULL[:]
		}
	case .Grok: // handled by grok_acp_argv (local ACP) and grok_remote_argv (remote CLI)
	case .Acp: // no CLI flags: ACP agents ask over the protocol (acp_driver.odin)
	}
	return nil
}

// Claude's name for a mode (set_permission_mode on a live turn).
perm_mode_claude_name :: proc(m: Perm_Mode) -> string {
	switch m {
	case .Unset:     return perm_mode_claude_name(PERM_MODE_DEFAULT)
	case .Auto_Edit: return "acceptEdits"
	case .Ask:       return "default"
	case .Full:      return "bypassPermissions"
	case .Plan:      return "plan"
	case .Auto:      return "auto"
	}
	return "auto"
}

// The project a thread belongs to: its group's folder, else its own cwd.
approval_project_for :: proc(s: ^Store_State, th: ^Store_Thread) -> string {
	if th.group_idx >= 0 && th.group_idx < len(s.groups) && len(s.groups[th.group_idx].path) > 0 do return s.groups[th.group_idx].path
	return th.cwd
}

// Thread mode, else project default, else the Settings default, else Unset (= PERM_MODE_DEFAULT).
perm_mode_for_thread :: proc(s: ^Store_State, th: ^Store_Thread) -> Perm_Mode {
	if th.perm_mode != .Unset do return th.perm_mode
	if th.group_idx >= 0 && th.group_idx < len(s.groups) && s.groups[th.group_idx].perm_mode != .Unset do return s.groups[th.group_idx].perm_mode
	return s.perm_default
}

perm_mode_resolved :: proc(m: Perm_Mode) -> Perm_Mode {
	return m == .Unset ? PERM_MODE_DEFAULT : m
}

// ── Data model ───────────────────────────────────────────────────────────────

Tool_Approval :: struct {
	id:           string, // Claude control request_id
	tool_use_id:  string,
	tool:         string, // Claude tool name
	title:        string, // "Run a command", "Edit main.odin"
	detail:       string, // the exact command, or "+3 −1" for an edit
	reason:       string, // the agent's own words, when it gave any
	rule_label:   string, // what "Allow always" would allow; "" = no rule possible
	preview:      string, // bounded unified diff (Edit/Write) or full command/JSON sent to clients
	preview_path: string, // file path for syntax highlighting Edit/Write previews
	input:        string, // raw tool input JSON, echoed back on allow (daemon only, not sent to apps)
	msg_idx:      int,
	created_at:   i64,
	slept:        i64,  // seconds of it the computer slept (sleep_watch.odin)
	seq:          i64,  // never reused, unlike some agents' ids ("codex-1" again after a restart): a phone answer names it
	acp:          bool, // asked by an ACP agent (Gemini, others): answered through approval_hook.odin
}

Approval_Rule :: struct {
	project: string, // folder path
	tool:    string, // Claude tool name; "Edit" covers every edit tool
	pattern: string, // Bash command prefix, WebFetch host, "" = any input
	exact:   bool,   // Bash: the whole command must match
}

tool_approval_destroy :: proc(a: ^Tool_Approval) {
	delete(a.id)
	delete(a.tool_use_id)
	delete(a.tool)
	delete(a.title)
	delete(a.detail)
	delete(a.reason)
	delete(a.rule_label)
	delete(a.preview)
	delete(a.preview_path)
	delete(a.input)
	a^ = {}
}

approval_rule_destroy :: proc(r: ^Approval_Rule) {
	delete(r.project)
	delete(r.tool)
	delete(r.pattern)
	r^ = {}
}

approvals_thread_destroy :: proc(t: ^Store_Thread) {
	for &a in t.tool_approvals do tool_approval_destroy(&a)
	delete(t.tool_approvals)
	t.tool_approvals = nil
}

approvals_state_destroy :: proc(s: ^Store_State) {
	for &r in s.approval_rules do approval_rule_destroy(&r)
	delete(s.approval_rules)
	s.approval_rules = nil
}

thread_has_tool_approval :: proc(t: ^Store_Thread) -> bool {
	return t != nil && len(t.tool_approvals) > 0
}

// ── Describing a request in plain words ──────────────────────────────────────

APPROVAL_EDIT_TOOLS :: [?]string{"Edit", "MultiEdit", "Write", "NotebookEdit"}

approval_is_edit_tool :: proc(tool: string) -> bool {
	for t in APPROVAL_EDIT_TOOLS do if t == tool do return true
	return false
}

@(private = "file")
approval_line_count :: proc(s: string) -> int {
	if len(s) == 0 do return 0
	n := strings.count(s, "\n")
	if !strings.has_suffix(s, "\n") do n += 1
	return n
}

@(private = "file")
approval_base_name :: proc(path: string) -> string {
	p := strings.trim_right(path, "/")
	if i := strings.last_index_byte(p, '/'); i >= 0 do return p[i + 1:]
	return p
}

approval_url_host :: proc(url: string) -> string {
	u := url
	if i := strings.index(u, "://"); i >= 0 do u = u[i + 3:]
	if i := strings.index_any(u, "/?#"); i >= 0 do u = u[:i]
	if i := strings.last_index_byte(u, '@'); i >= 0 do u = u[i + 1:]
	if i := strings.index_byte(u, ':'); i >= 0 do u = u[:i]
	return strings.to_lower(u, context.temp_allocator)
}

// A command that chains or redirects can only be allowed again word for word.
approval_command_is_compound :: proc(cmd: string) -> bool {
	return strings.contains_any(cmd, ";|&`<>\n") || strings.contains(cmd, "$(")
}

// Read-only or build commands whose "Always" may cover any arguments. Everything else is
// remembered word for word.
@(rodata) APPROVAL_SAFE_PREFIXES := [?]string{
	"git status", "git diff", "git log", "git show", "git branch", "git blame", "git rev-parse", "git ls-files",
	"ls", "cat", "head", "tail", "wc", "pwd", "rg", "grep", "tree", "file", "stat", "which",
	"npm test", "npm run test", "npm run build", "npm run lint", "pnpm test", "pnpm run test", "pnpm build", "pnpm run build", "pnpm lint",
	"yarn test", "bun test", "cargo build", "cargo test", "cargo check", "cargo clippy", "cargo fmt --check",
	"go test", "go build", "go vet", "make test", "make check", "pytest", "swift build", "swift test",
	"odin check", "odin test", "./build.sh",
}

// Words of a command, without leading VAR=value assignments. Temp-allocated.
@(private = "file")
approval_words :: proc(cmd: string) -> []string {
	f := strings.fields(cmd, context.temp_allocator)
	i := 0
	for i < len(f) && strings.contains_rune(f[i], '=') && !strings.has_prefix(f[i], "-") do i += 1
	return f[i:]
}

@(private = "file")
approval_has_word :: proc(words: []string, ws: ..string) -> bool {
	for w in words do for x in ws do if w == x do return true
	return false
}

// Commands that delete, overwrite, escalate or rewrite history: never remembered.
approval_command_is_destructive :: proc(cmd: string) -> bool {
	w := approval_words(cmd)
	if len(w) == 0 do return false
	base := w[0]
	if i := strings.last_index_byte(base, '/'); i >= 0 do base = base[i + 1:]
	switch base {
	case "rm", "rmdir", "mv", "sudo", "doas", "su", "dd", "shred", "truncate", "kill", "killall", "pkill",
	     "reboot", "shutdown", "halt", "launchctl", "diskutil", "xargs", "eval", "exec":
		return true
	case "find":
		return approval_has_word(w[1:], "-delete", "-exec", "-execdir", "-ok", "-okdir")
	case "chmod", "chown", "chgrp":
		return approval_has_word(w[1:], "-R", "-r", "--recursive")
	case "git":
		if len(w) < 2 do return false
		switch w[1] {
		case "push":
			for x in w[2:] do if x == "-f" || strings.has_prefix(x, "--force") || strings.has_prefix(x, "+") || x == "--delete" || x == "-d" do return true
		case "reset":
			return approval_has_word(w[2:], "--hard", "--merge", "--keep")
		case "clean", "filter-branch", "filter-repo", "reflog", "gc", "prune", "update-ref":
			return true
		case "branch":
			return approval_has_word(w[2:], "-D", "-d", "--delete", "-f", "--force")
		case "checkout", "restore", "switch":
			return approval_has_word(w[2:], "--", ".", "-f", "--force", "--discard-changes")
		case "stash":
			return approval_has_word(w[2:], "drop", "clear")
		}
	}
	if strings.has_prefix(base, "mkfs") do return true
	return false
}

// The safe prefix a command starts with ("" = none).
approval_safe_prefix :: proc(cmd: string) -> string {
	w := approval_words(cmd)
	for p in APPROVAL_SAFE_PREFIXES {
		pw := strings.fields(p, context.temp_allocator)
		if len(pw) > len(w) do continue
		match := true
		for x, i in pw {
			if w[i] != x {
				match = false
				break
			}
		}
		if match do return p
	}
	return ""
}

@(private = "file")
approval_is_safe_prefix :: proc(p: string) -> bool {
	for x in APPROVAL_SAFE_PREFIXES do if x == p do return true
	return false
}

// The rule "Allow always" saves for this request. ok=false: no "Always" (destructive or compound
// commands get Allow once and Deny only).
approval_rule_for :: proc(tool: string, input: json.Object) -> (r: Approval_Rule, ok: bool) {
	switch {
	case tool == "Bash":
		cmd := strings.trim_space(json_obj_str(input, "command", ""))
		if len(cmd) == 0 || approval_command_is_compound(cmd) || approval_command_is_destructive(cmd) do return {}, false
		if p := approval_safe_prefix(cmd); len(p) > 0 do return {tool = "Bash", pattern = p}, true
		return {tool = "Bash", pattern = cmd, exact = true}, true
	case approval_is_edit_tool(tool):
		return {tool = "Edit"}, true
	case tool == "WebFetch":
		host := approval_url_host(json_obj_str(input, "url", ""))
		if len(host) == 0 do return {}, false
		return {tool = "WebFetch", pattern = host}, true
	case len(tool) > 0:
		return {tool = tool}, true
	}
	return {}, false
}

// A stored rule still within the rules above. Older over-broad Bash rules fail and are dropped.
approval_rule_valid :: proc(r: ^Approval_Rule) -> bool {
	if r.tool != "Bash" do return true
	if len(r.pattern) == 0 || approval_command_is_compound(r.pattern) || approval_command_is_destructive(r.pattern) do return false
	return r.exact || approval_is_safe_prefix(r.pattern)
}

// The card's button: exactly what will be allowed from now on.
approval_rule_button :: proc(r: Approval_Rule, allocator := context.temp_allocator) -> string {
	switch r.tool {
	case "Bash":
		if r.exact do return fmt.aprintf("Always allow %s", r.pattern, allocator = allocator)
		return fmt.aprintf("Always allow %s …", r.pattern, allocator = allocator)
	case "Edit":
		return strings.clone("Always allow edits", allocator)
	case "WebFetch":
		return fmt.aprintf("Always allow %s", r.pattern, allocator = allocator)
	case "WebSearch":
		return strings.clone("Always allow web search", allocator)
	}
	if srv, tool, ok := mcp_split_claude_name(r.tool); ok do return fmt.aprintf("Always allow %s", mcp_tool_words(srv, tool), allocator = allocator)
	return fmt.aprintf("Always allow %s", r.tool, allocator = allocator)
}

// Plain words for a rule, as Settings lists it and the "Always" button says it.
approval_rule_words :: proc(r: Approval_Rule, allocator := context.temp_allocator) -> string {
	switch r.tool {
	case "Bash":
		if r.exact do return fmt.aprintf("Run %s", r.pattern, allocator = allocator)
		return fmt.aprintf("Run %s …", r.pattern, allocator = allocator)
	case "Edit":
		return strings.clone("Edit files", allocator)
	case "WebFetch":
		return fmt.aprintf("Fetch pages from %s", r.pattern, allocator = allocator)
	case "WebSearch":
		return strings.clone("Search the web", allocator)
	}
	if srv, tool, ok := mcp_split_claude_name(r.tool); ok do return strings.clone(mcp_tool_display(srv, tool), allocator)
	return fmt.aprintf("Use %s", r.tool, allocator = allocator)
}

@(private = "file")
approval_path_inside :: proc(path, root: string) -> bool {
	if len(root) == 0 do return false
	if len(path) == 0 do return false
	if !path_abs(path) do return !strings.contains(path, "..") // relative paths resolve inside the work tree
	r := strings.trim_right(root, "/")
	return path == r || strings.has_prefix(path, fmt.tprintf("%s/", r))
}

approval_rule_matches :: proc(r: ^Approval_Rule, project, tool: string, input: json.Object) -> bool {
	if len(r.project) == 0 || r.project != project do return false
	switch r.tool {
	case "Bash":
		if tool != "Bash" do return false
		cmd := strings.trim_space(json_obj_str(input, "command", ""))
		if !approval_rule_valid(r) do return false
		if r.exact do return cmd == r.pattern
		if approval_command_is_compound(cmd) || approval_command_is_destructive(cmd) do return false
		return approval_safe_prefix(cmd) == r.pattern
	case "Edit":
		if !approval_is_edit_tool(tool) do return false
		path := json_obj_str(input, "file_path", "")
		if len(path) == 0 do path = json_obj_str(input, "notebook_path", "")
		return approval_path_inside(path, project)
	case "WebFetch":
		return tool == "WebFetch" && approval_url_host(json_obj_str(input, "url", "")) == r.pattern
	}
	return tool == r.tool
}

// Title, detail and reason for the card. Temp-allocated.
approval_describe :: proc(tool: string, input: json.Object, req: json.Object) -> (title, detail, reason: string) {
	reason = strings.trim_space(json_obj_str(req, "decision_reason", ""))
	switch {
	case tool == "Bash":
		title = "Run a command"
		detail = strings.trim_space(json_obj_str(input, "command", ""))
		if d := strings.trim_space(json_obj_str(input, "description", "")); len(d) > 0 do reason = d
	case tool == "Write":
		path := json_obj_str(input, "file_path", "")
		title = fmt.tprintf("Write %s", approval_base_name(path))
		detail = fmt.tprintf("%s  +%d", path, approval_line_count(json_obj_str(input, "content", "")))
	case tool == "Edit":
		path := json_obj_str(input, "file_path", "")
		title = fmt.tprintf("Edit %s", approval_base_name(path))
		detail = fmt.tprintf("%s  +%d −%d", path, approval_line_count(json_obj_str(input, "new_string", "")), approval_line_count(json_obj_str(input, "old_string", "")))
	case tool == "MultiEdit":
		path := json_obj_str(input, "file_path", "")
		add, del := 0, 0
		if ev, ok := input["edits"].(json.Array); ok {
			for e in ev {
				eo := e.(json.Object) or_continue
				add += approval_line_count(json_obj_str(eo, "new_string", ""))
				del += approval_line_count(json_obj_str(eo, "old_string", ""))
			}
		}
		title = fmt.tprintf("Edit %s", approval_base_name(path))
		detail = fmt.tprintf("%s  +%d −%d", path, add, del)
	case tool == "NotebookEdit":
		path := json_obj_str(input, "notebook_path", "")
		title = fmt.tprintf("Edit %s", approval_base_name(path))
		detail = path
	case tool == "WebFetch":
		title = "Fetch a page"
		detail = json_obj_str(input, "url", "")
	case tool == "WebSearch":
		title = "Search the web"
		detail = json_obj_str(input, "query", "")
	case:
		r, _ := approval_rule_for(tool, input)
		title = approval_rule_words(r)
		if _, _, is_mcp := mcp_split_claude_name(tool); is_mcp {
			detail = mcp_args_line(input, 400) // "app: Safari" (mcp_tool_names.odin)
		} else if b, err := json.marshal(input, allocator = context.temp_allocator); err == nil && len(input) > 0 {
			detail = approval_clip(string(b), 400)
		}
	}
	if len(reason) > 300 do reason = approval_clip(reason, 300)
	return
}

// The thread history row for a settled request.
approval_history_label :: proc(a: ^Tool_Approval) -> string {
	if a.tool == "Bash" {
		line := a.detail
		if nl := strings.index_byte(line, '\n'); nl >= 0 do line = line[:nl]
		return fmt.tprintf("Run %s", approval_clip(line, 80))
	}
	return a.title
}

@(private = "file")
approval_clip_bytes :: proc(s: string, cap: int) -> string {
	if len(s) <= cap do return s
	k := cap
	for k > 0 && (s[k] & 0xC0) == 0x80 do k -= 1
	return s[:k]
}

// Builds a bounded client-safe preview payload for rich approval cards:
// unified diff for Edit/MultiEdit/Write, full command for Bash, pretty JSON for MCP/other tools.
approval_build_preview :: proc(tool: string, input: json.Object, allocator := context.temp_allocator) -> (preview, path: string) {
	if input == nil do return "", ""
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	switch tool {
	case "Edit":
		path = json_obj_str(input, "file_path", "")
		old_s := json_obj_str(input, "old_string", "")
		new_s := json_obj_str(input, "new_string", "")
		lines := tool_build_diff_lines(old_s, new_s, "", context.temp_allocator)
		for l, i in lines {
			if i > 0 do strings.write_byte(&sb, '\n')
			switch l.kind {
			case .Hunk:    strings.write_string(&sb, l.text)
			case .Context: strings.write_byte(&sb, ' '); strings.write_string(&sb, l.text)
			case .Del:     strings.write_byte(&sb, '-'); strings.write_string(&sb, l.text)
			case .Add:     strings.write_byte(&sb, '+'); strings.write_string(&sb, l.text)
			}
			if strings.builder_len(sb) >= APPROVAL_PREVIEW_MAX do break
		}
		return approval_clip_bytes(strings.to_string(sb), APPROVAL_PREVIEW_MAX), path
	case "MultiEdit":
		path = json_obj_str(input, "file_path", "")
		if ev, ok := input["edits"].(json.Array); ok {
			first_hunk := true
			for e, ei in ev {
				eo := e.(json.Object) or_continue
				lines := tool_build_diff_lines(json_obj_str(eo, "old_string", ""), json_obj_str(eo, "new_string", ""), "", context.temp_allocator)
				if len(lines) == 0 do continue
				if !first_hunk do strings.write_byte(&sb, '\n')
				first_hunk = false
				if len(ev) > 1 {
					fmt.sbprintf(&sb, "@@ edit %d of %d @@\n", ei + 1, len(ev))
				}
				for l, i in lines {
					if i > 0 do strings.write_byte(&sb, '\n')
					switch l.kind {
					case .Hunk:    strings.write_string(&sb, l.text)
					case .Context: strings.write_byte(&sb, ' '); strings.write_string(&sb, l.text)
					case .Del:     strings.write_byte(&sb, '-'); strings.write_string(&sb, l.text)
					case .Add:     strings.write_byte(&sb, '+'); strings.write_string(&sb, l.text)
					}
					if strings.builder_len(sb) >= APPROVAL_PREVIEW_MAX do break
				}
				if strings.builder_len(sb) >= APPROVAL_PREVIEW_MAX do break
			}
		}
		return approval_clip_bytes(strings.to_string(sb), APPROVAL_PREVIEW_MAX), path
	case "Write":
		path = json_obj_str(input, "file_path", "")
		content := json_obj_str(input, "content", "")
		if len(content) == 0 do return "", path
		ls := strings.split_lines(content, context.temp_allocator)
		fmt.sbprintf(&sb, "@@ -0,0 +1,%d @@", len(ls))
		for ln in ls {
			strings.write_string(&sb, "\n+")
			strings.write_string(&sb, ln)
			if strings.builder_len(sb) >= APPROVAL_PREVIEW_MAX do break
		}
		return approval_clip_bytes(strings.to_string(sb), APPROVAL_PREVIEW_MAX), path
	case "Bash":
		cmd := strings.trim_space(json_obj_str(input, "command", ""))
		return approval_clip_bytes(cmd, APPROVAL_PREVIEW_MAX), ""
	case "WebFetch", "WebSearch":
		return "", ""
	case:
		if len(input) > 0 {
			if b, err := json.marshal(input, {pretty = true, use_spaces = true, spaces = 2}, allocator); err == nil {
				return approval_clip_bytes(string(b), APPROVAL_PREVIEW_MAX), ""
			}
		}
	}
	return "", ""
}

@(private = "file")
approval_step_kind :: proc(tool: string) -> Step_Kind {
	switch {
	case tool == "Bash":            return .Command
	case approval_is_edit_tool(tool): return .Edit
	case tool == "WebFetch" || tool == "WebSearch": return .Web
	}
	return .Other
}

// ── JSON (state_store.odin hooks) ────────────────────────────────────────────

approvals_write_thread_json :: proc(sb: ^strings.Builder, t: ^Store_Thread, for_clients: bool) {
	if t.perm_mode != .Unset {
		strings.write_string(sb, ",\"perm_mode\":")
		json_write_str(sb, perm_mode_wire(t.perm_mode))
	}
	if len(t.tool_approvals) == 0 do return
	strings.write_string(sb, ",\"tool_approvals\":[")
	for &a, i in t.tool_approvals {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"id\":")
		json_write_str(sb, a.id)
		strings.write_string(sb, ",\"tool_use_id\":")
		json_write_str(sb, a.tool_use_id)
		strings.write_string(sb, ",\"tool\":")
		json_write_str(sb, a.tool)
		strings.write_string(sb, ",\"title\":")
		json_write_str(sb, a.title)
		strings.write_string(sb, ",\"detail\":")
		json_write_str(sb, a.detail)
		if len(a.reason) > 0 {
			strings.write_string(sb, ",\"reason\":")
			json_write_str(sb, a.reason)
		}
		if len(a.rule_label) > 0 {
			strings.write_string(sb, ",\"rule\":")
			json_write_str(sb, a.rule_label)
		}
		if len(a.preview) > 0 {
			strings.write_string(sb, ",\"preview\":")
			json_write_str(sb, a.preview)
		}
		if len(a.preview_path) > 0 {
			strings.write_string(sb, ",\"preview_path\":")
			json_write_str(sb, a.preview_path)
		}
		if !for_clients && len(a.input) > 0 {
			strings.write_string(sb, ",\"input\":")
			json_write_str(sb, a.input)
		}
		if a.acp do strings.write_string(sb, ",\"acp\":true")
		if !for_clients && a.slept > 0 do fmt.sbprintf(sb, ",\"slept\":%d", a.slept)
		fmt.sbprintf(sb, ",\"msg_idx\":%d,\"at\":%d,\"seq\":%d}", a.msg_idx, a.created_at, a.seq)
	}
	strings.write_byte(sb, ']')
}

approvals_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	th.perm_mode = perm_mode_parse(json_obj_str(tobj, "perm_mode", ""))
	arr, ok := tobj["tool_approvals"].(json.Array)
	if !ok do return
	for v in arr {
		o := v.(json.Object) or_continue
		id := json_obj_str(o, "id", "")
		if len(id) == 0 do continue
		append(&th.tool_approvals, Tool_Approval{
			id           = strings.clone(id),
			tool_use_id  = strings.clone(json_obj_str(o, "tool_use_id", "")),
			tool         = strings.clone(json_obj_str(o, "tool", "")),
			title        = strings.clone(json_obj_str(o, "title", "")),
			detail       = strings.clone(json_obj_str(o, "detail", "")),
			reason       = strings.clone(json_obj_str(o, "reason", "")),
			rule_label   = strings.clone(json_obj_str(o, "rule", "")),
			preview      = strings.clone(json_obj_str(o, "preview", "")),
			preview_path = strings.clone(json_obj_str(o, "preview_path", "")),
			input        = strings.clone(json_obj_str(o, "input", "")),
			msg_idx      = json_obj_int(o, "msg_idx", -1),
			created_at   = json_obj_i64(o, "at", 0),
			slept        = json_obj_i64(o, "slept", 0),
			seq          = json_obj_i64(o, "seq", 0),
			acp          = json_obj_bool(o, "acp", false),
		})
	}
}

approvals_write_group_json :: proc(sb: ^strings.Builder, g: ^Store_Group) {
	if g.perm_mode == .Unset do return
	strings.write_string(sb, ",\"perm_mode\":")
	json_write_str(sb, perm_mode_wire(g.perm_mode))
}

approvals_write_state_json :: proc(sb: ^strings.Builder, s: ^Store_State) {
	if s.perm_default != .Unset {
		strings.write_string(sb, ",\"perm_default\":")
		json_write_str(sb, perm_mode_wire(s.perm_default))
	}
	if len(s.approval_rules) == 0 do return
	strings.write_string(sb, ",\"approval_rules\":[")
	for &r, i in s.approval_rules {
		if i > 0 do strings.write_byte(sb, ',')
		strings.write_string(sb, "{\"project\":")
		json_write_str(sb, r.project)
		strings.write_string(sb, ",\"tool\":")
		json_write_str(sb, r.tool)
		strings.write_string(sb, ",\"pattern\":")
		json_write_str(sb, r.pattern)
		if r.exact do strings.write_string(sb, ",\"exact\":true")
		strings.write_byte(sb, '}')
	}
	strings.write_byte(sb, ']')
}

approvals_parse_state_json :: proc(root: json.Object, s: ^Store_State) {
	s.perm_default = perm_mode_parse(json_obj_str(root, "perm_default", ""))
	if garr, ok := root["groups"].(json.Array); ok {
		for v, i in garr {
			if i >= len(s.groups) do break
			o := v.(json.Object) or_continue
			s.groups[i].perm_mode = perm_mode_parse(json_obj_str(o, "perm_mode", ""))
		}
	}
	arr, ok := root["approval_rules"].(json.Array)
	if !ok do return
	for v in arr {
		o := v.(json.Object) or_continue
		project := json_obj_str(o, "project", "")
		tool := json_obj_str(o, "tool", "")
		if len(project) == 0 || len(tool) == 0 do continue
		r := Approval_Rule{project = project, tool = tool, pattern = json_obj_str(o, "pattern", ""), exact = json_obj_bool(o, "exact", false)}
		if !approval_rule_valid(&r) do continue // over-broad rule from an older build: dropped
		append(&s.approval_rules, Approval_Rule{
			project = strings.clone(project),
			tool    = strings.clone(tool),
			pattern = strings.clone(r.pattern),
			exact   = r.exact,
		})
	}
}

// ── Claude wire ──────────────────────────────────────────────────────────────

approval_claude_allow :: proc(request_id, tool_use_id, input_json: string, allocator := context.temp_allocator) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	strings.write_string(&sb, `{"type":"control_response","response":{"subtype":"success","request_id":`)
	json_write_str(&sb, request_id)
	strings.write_string(&sb, `,"response":{"behavior":"allow","updatedInput":`)
	strings.write_string(&sb, len(input_json) > 0 ? input_json : "{}")
	if len(tool_use_id) > 0 {
		strings.write_string(&sb, `,"toolUseID":`)
		json_write_str(&sb, tool_use_id)
	}
	strings.write_string(&sb, `}}}`)
	return strings.to_string(sb)
}

approval_claude_set_mode :: proc(seq: int, m: Perm_Mode, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(`{{"type":"control_request","request_id":"diri-mode-%d","request":{{"subtype":"set_permission_mode","mode":"%s"}}}}`, seq, perm_mode_claude_name(m), allocator = allocator)
}

// ── Daemon side ──────────────────────────────────────────────────────────────

Approval_Decision :: enum u8 {
	Allow,
	Always,
	Deny,
	Timeout,
	Gone,
}

approval_decision_wire :: proc(d: Approval_Decision) -> string {
	switch d {
	case .Allow:  return "allow"
	case .Always: return "always"
	case .Deny, .Timeout, .Gone: // the last two are the daemon's own, never a person's answer
	}
	return "deny"
}

// Anything that isn't plainly a yes is a no.
approval_decision_parse :: proc(s: string) -> Approval_Decision {
	switch s {
	case "allow":  return .Allow
	case "always": return .Always
	}
	return .Deny
}

@(private = "file")
approval_settle_words :: proc(dec: Approval_Decision, note: string) -> (answer: string, to_agent: string, denied: bool) {
	switch dec {
	case .Allow:
		return "Allowed", "", false
	case .Always:
		return "Always allowed here", "", false
	case .Deny:
		if len(note) > 0 do return fmt.tprintf("Denied: %s", note), fmt.tprintf("The user denied this. Their note: %s", note), true
		return "Denied", "The user denied this.", true
	case .Timeout:
		return "Denied: no answer within an hour", "No one answered this permission request within an hour, so it was denied. Continue without it or ask again later.", true
	case .Gone:
		return "Not answered: the agent stopped", "", true
	}
	return "", "", true
}

// Writes the answer to the agent (when it is still there), records the history row, drops the request.
approvals_settle :: proc(d: ^Daemon, th: ^Store_Thread, qi: int, dec: Approval_Decision, note := "") {
	if qi < 0 || qi >= len(th.tool_approvals) do return
	a := &th.tool_approvals[qi]
	answer, to_agent, denied := approval_settle_words(dec, strings.trim_space(note))
	if cua_ask_is(a.tool) {
		cua_ask_answer(d, th.id, a.id, !denied) // cua_ask.odin
	} else if a.acp {
		if dec != .Gone do approvals_acp_answer(d, th.id, a.id, dec, denied, strings.trim_space(note)) // approvals_acp.odin
	} else if dec != .Gone {
		if ji := daemon_find_job(d, th.id); ji >= 0 {
			job := &d.jobs[ji]
			line := denied ? ask_claude_deny(a.id, a.tool_use_id, to_agent) : approval_claude_allow(a.id, a.tool_use_id, a.input)
			_ = ask_job_write(job, line)
		}
	}
	if a.msg_idx >= 0 && a.msg_idx < len(th.messages) {
		msg := &th.messages[a.msg_idx]
		append(&msg.asked, Message_Ask_Answer{
			header   = strings.clone(approval_history_label(a)),
			question = strings.clone(a.detail),
			answer   = strings.clone(answer),
			denied   = denied,
			approval = true,
		})
		// Record an inspectable denied timeline step + Tool_Detail for Claude denials so the
		// blocked diff/command and user note stay visible in the work log.
		if denied && dec != .Gone && !a.acp && !cua_ask_is(a.tool) {
			found_existing := false
			if len(a.tool_use_id) > 0 {
				for sidx := len(msg.steps) - 1; sidx >= 0; sidx -= 1 {
					if existing, ok := tool_detail_get(th.id, a.msg_idx, sidx); ok && existing.tool_id == a.tool_use_id {
						existing.status = .Denied
						existing.output = answer
						sm := step_meta_at(msg.steps[:], msg.step_meta[:], sidx)
						sm.status = .Denied
						msg_step_meta_set(msg, sidx, sm)
						tool_detail_upsert(th.id, existing, true)
						daemon_broadcast_tool_detail(d, th.id, existing)
						found_existing = true
						break
					}
				}
			}
			if !found_existing {
				lbl := fmt.tprintf("Denied: %s", approval_history_label(a))
				kind := approval_step_kind(a.tool)
				if msg_step_append(msg, lbl, Step_Meta{kind = kind, status = .Denied}) {
					sidx := len(msg.steps) - 1
					td := Tool_Detail{
						msg_idx   = a.msg_idx,
						step_idx  = sidx,
						tool_id   = a.tool_use_id,
						tool_name = a.tool,
						kind      = kind,
						status    = .Denied,
						file_path = a.preview_path,
						output    = answer,
					}
					if kind == .Edit {
						td.diff_text = a.preview
					} else if kind == .Command {
						td.command = len(a.preview) > 0 ? a.preview : a.detail
					} else {
						td.command = a.preview
					}
					tool_detail_upsert(th.id, td, true)
					daemon_broadcast_tool_detail(d, th.id, td)
				}
			}
		}
	}
	tool_approval_destroy(a)
	ordered_remove(&th.tool_approvals, qi)
	turn_resume_on_waiting_changed(d, th)
}

approval_find :: proc(th: ^Store_Thread, id: string) -> int {
	for &a, i in th.tool_approvals do if a.id == id do return i
	return -1
}

g_approval_seq: i64

// Starts at the clock in ms, so a restarted daemon never hands out a number it used before.
approval_next_seq :: proc() -> i64 {
	for {
		cur := sync.atomic_load(&g_approval_seq)
		next := max(cur + 1, now_unix_ms())
		if _, ok := sync.atomic_compare_exchange_strong(&g_approval_seq, cur, next); ok do return next
	}
}

// What a phone notification names: "<id>@<seq>", or the bare id for a request saved before seq existed.
approval_ref :: proc(a: ^Tool_Approval, allocator := context.temp_allocator) -> string {
	if a.seq <= 0 do return strings.clone(a.id, allocator)
	return fmt.aprintf("%s@%d", a.id, a.seq, allocator = allocator)
}

// A bare id (the Mac's own cards, older phones) or "<id>@<seq>", which must name the request waiting now.
approval_find_ref :: proc(th: ^Store_Thread, ref: string) -> int {
	if i := approval_find(th, ref); i >= 0 do return i
	at := strings.last_index_byte(ref, '@')
	if at <= 0 || at == len(ref) - 1 do return -1
	seq: i64 = 0
	for c in transmute([]u8)(ref[at + 1:]) {
		if c < '0' || c > '9' || seq > (max(i64) - 9) / 10 do return -1
		seq = seq * 10 + i64(c - '0')
	}
	i := approval_find(th, ref[:at])
	if i < 0 || th.tool_approvals[i].seq != seq do return -1
	return i
}

// Allows every queued request a rule (or the mode) now covers. Returns how many settled.
@(private = "file")
approvals_resettle :: proc(d: ^Daemon, th: ^Store_Thread) -> int {
	project := approval_project_for(&d.state, th)
	mode := perm_mode_resolved(perm_mode_for_thread(&d.state, th))
	n := 0
	i := 0
	for i < len(th.tool_approvals) {
		a := &th.tool_approvals[i]
		input: json.Object
		if v, err := json.parse(transmute([]u8)a.input, allocator = context.temp_allocator); err == .None {
			if o, ok := v.(json.Object); ok do input = o
		}
		dec := approval_auto_decision(&d.state, project, mode, a.tool, input)
		switch dec {
		case .Allow:
			approvals_settle(d, th, i, .Allow)
			n += 1
		case .Deny:
			approvals_settle(d, th, i, .Deny, "Plan mode is read-only")
			n += 1
		case .Ask:
			i += 1
		}
	}
	return n
}

Approval_Auto :: enum u8 {
	Ask,
	Allow,
	Deny,
}

// What the daemon does with a request before asking: a saved rule allows it, Plan denies it,
// Full access and Auto-edit allow what they promise (Claude still asks for those when its own
// settings say so).
approval_auto_decision :: proc(s: ^Store_State, project: string, mode: Perm_Mode, tool: string, input: json.Object) -> Approval_Auto {
	if cua_ask_is(tool) do return .Ask // the person's browser is always their call (cua_ask.odin)
	for &r in s.approval_rules do if approval_rule_matches(&r, project, tool, input) do return .Allow
	#partial switch mode {
	case .Plan:
		return .Deny
	case .Full:
		return .Allow
	case .Auto_Edit:
		if approval_is_edit_tool(tool) do return .Allow
	}
	return .Ask
}

// A can_use_tool request for an ordinary tool (ask_user.odin). Always answers or queues.
approvals_daemon_request :: proc(d: ^Daemon, job: ^Daemon_Job, rid, tool, tuid: string, req: json.Object) {
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 {
		_ = ask_job_write(job, ask_claude_deny(rid, tuid, fmt.tprintf("Permission to use %s was not granted.", tool)))
		return
	}
	th := &d.state.threads[tidx]
	input: json.Object
	if io, ok := req["input"].(json.Object); ok do input = io
	project := approval_project_for(&d.state, th)
	mode := perm_mode_resolved(perm_mode_for_thread(&d.state, th))
	switch approval_auto_decision(&d.state, project, mode, tool, input) {
	case .Allow:
		raw := "{}"
		if b, err := json.marshal(input, allocator = context.temp_allocator); err == nil && len(input) > 0 do raw = string(b)
		_ = ask_job_write(job, approval_claude_allow(rid, tuid, raw))
		return
	case .Deny:
		_ = ask_job_write(job, ask_claude_deny(rid, tuid, "This chat is in plan mode, which is read-only. Describe the change instead of making it."))
		return
	case .Ask:
	}
	if len(th.tool_approvals) >= APPROVAL_MAX_QUEUE {
		_ = ask_job_write(job, ask_claude_deny(rid, tuid, "Too many permission requests are waiting. Wait for the user to answer the earlier ones."))
		return
	}
	title, detail, reason := approval_describe(tool, input, req)
	preview, preview_path := approval_build_preview(tool, input)
	rule_label := ""
	if r, ok := approval_rule_for(tool, input); ok && len(project) > 0 do rule_label = approval_rule_button(r)
	raw := ""
	if b, err := json.marshal(input, allocator = context.temp_allocator); err == nil do raw = string(b)
	append(&th.tool_approvals, Tool_Approval{
		id           = strings.clone(rid),
		tool_use_id  = strings.clone(tuid),
		tool         = strings.clone(tool),
		title        = strings.clone(title),
		detail       = strings.clone(detail),
		reason       = strings.clone(reason),
		rule_label   = strings.clone(rule_label),
		preview      = strings.clone(preview),
		preview_path = strings.clone(preview_path),
		input        = strings.clone(raw),
		msg_idx      = job.msg_idx,
		created_at   = diri_now_unix(),
		seq          = approval_next_seq(),
	})
	turn_resume_on_waiting_changed(d, th)
	daemon_save_state(d)
	daemon_broadcast_state(d)
}

// Claude withdrew a request (control_cancel_request).
approvals_daemon_cancel :: proc(d: ^Daemon, job: ^Daemon_Job, rid: string) -> bool {
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return false
	th := &d.state.threads[tidx]
	qi := approval_find(th, rid)
	if qi < 0 do return false
	tool_approval_destroy(&th.tool_approvals[qi])
	ordered_remove(&th.tool_approvals, qi)
	daemon_save_state(d)
	daemon_broadcast_state(d)
	return true
}

@(private = "file")
approvals_add_rule :: proc(s: ^Store_State, r: Approval_Rule) {
	for &x in s.approval_rules {
		if x.project == r.project && x.tool == r.tool && x.pattern == r.pattern && x.exact == r.exact do return
	}
	append(&s.approval_rules, Approval_Rule{project = strings.clone(r.project), tool = strings.clone(r.tool), pattern = strings.clone(r.pattern), exact = r.exact})
}

@(private = "file")
approvals_send_mode_to_job :: proc(d: ^Daemon, th: ^Store_Thread) {
	ji := daemon_find_job(d, th.id)
	if ji < 0 || d.jobs[ji].provider != .Claude do return
	@(static) seq := 0
	seq += 1
	_ = ask_job_write(&d.jobs[ji], approval_claude_set_mode(seq, perm_mode_resolved(perm_mode_for_thread(&d.state, th))))
	// Codex and Gemini take the mode at session start: the next turn picks it up.
}

// Client ops:
//   {"op":"approval_decide","thread_id","id","decision":"allow"|"always"|"deny","note"}
//   {"op":"set_perm_mode","thread_id","mode"}            ("" clears back to the project default)
//   {"op":"set_project_perm_mode","group_idx","mode"}
//   {"op":"set_default_perm_mode","mode"}               (Settings > New chats start in)
//   {"op":"approval_rule_remove","project","tool","pattern","exact"}
approvals_daemon_handle_op :: proc(d: ^Daemon, op: string, obj: json.Object) -> bool {
	switch op {
	case "approval_decide":
		tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
		if tidx < 0 do return true
		th := &d.state.threads[tidx]
		qi := approval_find(th, json_obj_str(obj, "id", ""))
		if qi < 0 do return true // already settled
		dec := approval_decision_parse(json_obj_str(obj, "decision", ""))
		if dec == .Always {
			project := approval_project_for(&d.state, th)
			input: json.Object
			if v, err := json.parse(transmute([]u8)th.tool_approvals[qi].input, allocator = context.temp_allocator); err == .None {
				if o, ok := v.(json.Object); ok do input = o
			}
			if r, ok := approval_rule_for(th.tool_approvals[qi].tool, input); ok && len(project) > 0 {
				r.project = project
				approvals_add_rule(&d.state, r)
			} else {
				dec = .Allow
			}
		}
		approvals_settle(d, th, qi, dec, json_obj_str(obj, "note", ""))
		if dec == .Always do _ = approvals_resettle(d, th)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return true

	case "set_perm_mode":
		tidx := store_find_thread(&d.state, json_obj_str(obj, "thread_id", ""))
		if tidx < 0 do return true
		th := &d.state.threads[tidx]
		th.perm_mode = perm_mode_parse(json_obj_str(obj, "mode", ""))
		approvals_send_mode_to_job(d, th)
		_ = approvals_resettle(d, th)
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return true

	case "set_default_perm_mode":
		d.state.perm_default = perm_mode_parse(json_obj_str(obj, "mode", ""))
		for &th in d.state.threads do if th.perm_mode == .Unset {
			approvals_send_mode_to_job(d, &th)
			_ = approvals_resettle(d, &th)
		}
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return true

	case "set_project_perm_mode":
		gi := json_obj_int(obj, "group_idx", -1)
		if gi < 0 || gi >= len(d.state.groups) do return true
		d.state.groups[gi].perm_mode = perm_mode_parse(json_obj_str(obj, "mode", ""))
		daemon_save_state(d)
		daemon_broadcast_state(d)
		return true

	case "approval_rule_remove":
		project := json_obj_str(obj, "project", "")
		tool := json_obj_str(obj, "tool", "")
		pattern := json_obj_str(obj, "pattern", "")
		exact := json_obj_bool(obj, "exact", false)
		for &r, i in d.state.approval_rules {
			if r.project == project && r.tool == tool && r.pattern == pattern && r.exact == exact {
				approval_rule_destroy(&r)
				ordered_remove(&d.state.approval_rules, i)
				daemon_save_state(d)
				daemon_broadcast_state(d)
				break
			}
		}
		return true
	}
	return false
}

// New thread from a send: the mode the composer showed.
approvals_daemon_new_thread :: proc(th: ^Store_Thread, obj: json.Object) {
	th.perm_mode = perm_mode_parse(json_obj_str(obj, "perm_mode", ""))
}

// The job is gone (finished, stopped, steered): its requests can no longer be answered.
approvals_on_job_gone :: proc(d: ^Daemon, job: ^Daemon_Job) {
	tidx := store_find_thread(&d.state, job.thread_id)
	if tidx < 0 do return
	th := &d.state.threads[tidx]
	for len(th.tool_approvals) > 0 do approvals_settle(d, th, 0, .Gone)
}

// Boot: requests whose agent did not come across (plain restart) are settled; a handoff keeps them.
approvals_daemon_boot :: proc(d: ^Daemon) -> bool {
	changed := false
	for &th in d.state.threads {
		if len(th.tool_approvals) == 0 || daemon_find_job(d, th.id) >= 0 do continue
		for len(th.tool_approvals) > 0 do approvals_settle(d, &th, 0, .Gone)
		changed = true
	}
	if changed do daemon_save_state(d)
	return changed
}

// Once a second while jobs run: a request older than APPROVAL_TIMEOUT_SEC is denied with a reason.
approvals_daemon_tick :: proc(d: ^Daemon, now: i64 = 0) {
	@(static) last: i64
	t := now != 0 ? now : diri_now_unix()
	if now == 0 && t == last do return
	last = t
	changed := false
	for &job in d.jobs {
		tidx := store_find_thread(&d.state, job.thread_id)
		if tidx < 0 do continue
		th := &d.state.threads[tidx]
		i := 0
		for i < len(th.tool_approvals) {
			if th.tool_approvals[i].created_at > 0 && t - th.tool_approvals[i].created_at - th.tool_approvals[i].slept >= APPROVAL_TIMEOUT_SEC {
				approvals_settle(d, th, i, .Timeout)
				changed = true
			} else {
				i += 1
			}
		}
	}
	if changed {
		daemon_save_state(d)
		daemon_broadcast_state(d)
	}
}

// ── App side: client ops ─────────────────────────────────────────────────────

daemon_client_approval_decide :: proc(c: ^Daemon_Client, thread_id, id: string, decision: Approval_Decision, note: string) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"approval_decide","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"id":`)
	json_write_str(&sb, id)
	strings.write_string(&sb, `,"decision":`)
	json_write_str(&sb, approval_decision_wire(decision))
	if len(note) > 0 {
		strings.write_string(&sb, `,"note":`)
		json_write_str(&sb, note)
	}
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_set_perm_mode :: proc(c: ^Daemon_Client, thread_id: string, m: Perm_Mode) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"set_perm_mode","thread_id":`)
	json_write_str(&sb, thread_id)
	strings.write_string(&sb, `,"mode":`)
	json_write_str(&sb, perm_mode_wire(m))
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

daemon_client_set_project_perm_mode :: proc(c: ^Daemon_Client, group_idx: int, m: Perm_Mode) -> bool {
	line := fmt.tprintf(`{{"op":"set_project_perm_mode","group_idx":%d,"mode":"%s"}}`, group_idx, perm_mode_wire(m))
	return daemon_client_write_line(c, line)
}

daemon_client_approval_rule_remove :: proc(c: ^Daemon_Client, r: ^Approval_Rule) -> bool {
	sb: strings.Builder
	strings.builder_init(&sb, context.temp_allocator)
	strings.write_string(&sb, `{"op":"approval_rule_remove","project":`)
	json_write_str(&sb, r.project)
	strings.write_string(&sb, `,"tool":`)
	json_write_str(&sb, r.tool)
	strings.write_string(&sb, `,"pattern":`)
	json_write_str(&sb, r.pattern)
	if r.exact do strings.write_string(&sb, `,"exact":true`)
	strings.write_byte(&sb, '}')
	return daemon_client_write_line(c, strings.to_string(sb))
}

@(private = "file")
approval_clip :: proc(s: string, max_bytes: int) -> string {
	if len(s) <= max_bytes do return s
	cut := max_bytes
	for cut > 0 && (s[cut] & 0xC0) == 0x80 do cut -= 1
	return s[:cut]
}
