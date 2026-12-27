package diri

import "base:runtime"
import "core:os"
import "core:strings"
import "../sysport/darwin"
import "../sysport/posix"
import "core:unicode/utf8"

// ── Terminal row names, icons and plain-program status ──────────────────────
//
// A terminal row says what runs in it: "vim README.md", "npm run dev", "ssh forge", an agent's own
// session title, or the shell's folder at rest. The foreground program is read from the PTY's
// foreground process group (tcgetpgrp) and the kernel's argv (KERN_PROCARGS2): a few syscalls, only
// after output or input and at most once per TERM_FG_DEBOUNCE_SEC, never while the terminal is idle.
// Port of Diri 1's "terminal love" (PR #591): foreground name, cwd basename at rest, agents typed at
// a prompt recognised, and fish's shared-pgid quirk (the shell being the foreground group is not
// proof the program ended: look for a live child in that group).

TERM_FG_DEBOUNCE_SEC :: 0.30
TERM_FG_LONG_RUN_SEC :: 3.0 // a plain command must run this long to leave a "done" dot

Term_Prog_Icon :: enum u8 {
	Terminal,
	Agent,
	Editor,
	Remote,
	Git,
	Node,
	Code,
	Container,
	Monitor,
	Pager,
	Build,
	App,
}

Term_Prog :: struct {
	icon:        Term_Prog_Icon,
	agent:       Tui_Agent_Kind, // .Shell unless the program is a coding-agent CLI
	at_shell:    bool,
	interactive: bool, // editors, pagers, monitors, REPLs, remote shells: never a working dot
	name_buf:    [32]u8,
	name_len:    int,
	label_buf:   [96]u8,
	label_len:   int,
	bundle_buf:  [256]u8, // ".../Foo.app" when the program lives in an app bundle
	bundle_len:  int,
	runs_buf:    [32]u8, // at_shell: what the shell was started to run (term_running.odin)
	runs_len:    int,
}

Term_Fg_State :: struct {
	prog:          Term_Prog,
	valid:         bool,
	pid:           i32,
	jobs:          int, // a remote shell's background jobs, as its host last said (term_running.odin)
	gen:           u32, // bumps when the program, label or cwd changes
	since_sec:     f64, // last check that still saw the previous program (approximate start)
	checked_sec:   f64,
	due_sec:       f64,
	out_seen:      f64,
	input_seq:     u32,
	input_seen:    u32,
	title_set_sec: f64, // output clock of the last OSC 0/2 title change
	cwd_buf:       [256]u8,
	cwd_len:       int,
	failed:        bool, // last command or agent exited non-zero, until the row is seen
	prev_batch:    bool,
	batch_start:   f64,
	synced_gen:    u32,
	synced_title:  f64,
	synced:        bool,
	checks:        u32, // diagnostics: foreground inspections performed
}

term_prog_name :: proc(p: ^Term_Prog) -> string {return string(p.name_buf[:p.name_len])}
term_prog_label :: proc(p: ^Term_Prog) -> string {return string(p.label_buf[:p.label_len])}

// ── Pure classification ─────────────────────────────────────────────────────

@(private = "file")
path_base :: proc(p: string) -> string {
	s := strings.trim_right(p, "/")
	if i := strings.last_index_byte(s, '/'); i >= 0 do return s[i + 1:]
	return s
}

// The program behind a path: on Windows "C:/…/pwsh.exe" is "pwsh".
prog_base :: proc(p: string) -> string {
	b := path_base(p)
	when ODIN_OS == .Windows {
		if len(b) > 4 && strings.equal_fold(b[len(b) - 4:], ".exe") do return b[:len(b) - 4]
	}
	return b
}

@(private = "file")
strip_script_ext :: proc(n: string) -> string {
	for ext in ([]string{".js", ".mjs", ".cjs", ".ts", ".mts", ".py", ".rb", ".pl", ".sh"}) {
		if strings.has_suffix(n, ext) && len(n) > len(ext) do return n[:len(n) - len(ext)]
	}
	return n
}

@(private = "file")
is_one_of :: proc(s: string, set: []string) -> bool {
	for x in set do if s == x do return true
	return false
}

term_is_shell_name :: proc(n: string) -> bool {
	s := strings.trim_prefix(n, "-") // login shells: argv[0] "-zsh"
	return is_one_of(s, {"zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "xonsh", "elvish", "pwsh"}) || strings.equal_fold(s, "powershell") || strings.equal_fold(s, "cmd") // the last two also on a Windows host
}

// "python3.12" -> "python", "Python" -> "python", "ruby3.3" -> "ruby".
@(private = "file")
interp_family :: proc(n: string) -> string {
	low := strings.to_lower(n, context.temp_allocator)
	for fam in ([]string{"python", "node", "ruby", "perl", "deno", "bun"}) {
		if strings.has_prefix(low, fam) {
			rest := low[len(fam):]
			ok := true
			for c in transmute([]u8)rest do if !((c >= '0' && c <= '9') || c == '.') do ok = false
			if ok do return fam
		}
	}
	return low
}

// Package / tool name behind a script path run by an interpreter:
// ".../node_modules/@openai/codex/bin/codex.js" -> "codex", ".../npm/bin/npm-cli.js" -> "npm",
// ".../@anthropic-ai/claude-code/cli.js" -> "claude".
term_script_tool_name :: proc(path: string) -> string {
	n := strip_script_ext(path_base(path))
	if is_one_of(n, {"cli", "index", "main", "run", "bin", "entry", "start", "app"}) {
		if i := strings.last_index(path, "node_modules/"); i >= 0 {
			rest := path[i + len("node_modules/"):]
			if strings.has_prefix(rest, "@") {
				if sl := strings.index_byte(rest, '/'); sl >= 0 do rest = rest[sl + 1:]
			}
			if sl := strings.index_byte(rest, '/'); sl >= 0 do rest = rest[:sl]
			if len(rest) > 0 do n = rest
		} else {
			dir := path[:max(0, strings.last_index_byte(path, '/'))]
			if d := path_base(dir); d != "bin" && len(d) > 0 do n = d
		}
	}
	switch n {
	case "npm-cli":     return "npm"
	case "npx-cli":     return "npx"
	case "pnpm", "pnpx": return n
	case "claude-code": return "claude"
	case "gemini-cli":  return "gemini"
	case "codex-cli":   return "codex"
	}
	return n
}

// Agent CLI by exact program name (never substring: "vim claude.md" is vim).
term_agent_from_program :: proc(name: string) -> (Tui_Agent_Kind, bool) {
	if len(name) == 0 do return .Shell, false
	for k in Tui_Agent_Kind {
		if k == .Shell || k == .Generic do continue
		if string(term_manifest_binary(k)) == name do return k, true
	}
	switch name {
	case "claude-code":           return .Claude, true
	case "gemini-cli":            return .Gemini, true
	case "antigravity":           return .Antigravity, true // Homebrew's `agy` links to a program of this name
	case "kiro":                  return .Kiro, true
	case "qoder", "qoder-cli":    return .Qoder, true
	case "aider-chat":            return .Aider, true
	}
	return .Shell, false
}

@(private = "file")
Label_Args :: enum u8 {
	None,
	Sub1, // first word:   "git rebase", "cargo build"
	Sub2, // two words:    "npm run dev", "docker compose up"
	File, // file basename: "vim README.md"
	Host, // ssh host:      "ssh forge"
}

@(private = "file")
Prog_Rule :: struct {
	names:       []string,
	icon:        Term_Prog_Icon,
	interactive: bool,
	args:        Label_Args,
}

@(private = "file")
PROG_RULES := [?]Prog_Rule{
	{{"vim", "nvim", "vi", "view", "nano", "emacs", "hx", "helix", "micro", "kak", "pico", "ne"}, .Editor, true, .File},
	{{"ssh", "mosh", "mosh-client", "et", "autossh", "telnet", "sftp"}, .Remote, true, .Host},
	{{"git"}, .Git, false, .Sub1},
	{{"lazygit", "tig", "gitui", "jj"}, .Git, true, .None},
	{{"gh"}, .Git, false, .Sub2},
	{{"npm", "pnpm", "yarn", "bun", "deno", "npx", "pnpx", "bunx"}, .Node, false, .Sub2},
	{{"tsx", "ts-node", "vite", "next", "turbo", "nx", "nodemon", "node"}, .Node, false, .Sub1},
	{{"ipython", "irb", "pry", "ghci", "iex", "erl", "julia", "R", "lua", "luajit", "sqlite3", "psql", "mysql", "redis-cli", "mongosh"}, .Code, true, .None},
	{{"python", "ruby", "perl"}, .Code, false, .File},
	{{"docker", "podman", "kubectl", "helm", "terraform"}, .Container, false, .Sub2},
	{{"k9s", "lazydocker", "ctop"}, .Container, true, .None},
	{{"htop", "btop", "top", "atop", "glances", "btm", "nvtop", "watch", "iftop", "nethogs", "bandwhich"}, .Monitor, true, .None},
	{{"less", "more", "most", "man", "info"}, .Pager, true, .File},
	{{"make", "gmake", "cargo", "go", "swift", "xcodebuild", "cmake", "ninja", "gradle", "gradlew", "mvn", "just", "odin", "zig", "rustc", "tsc", "bazel", "pytest", "jest", "vitest", "rake", "bundle", "pip", "pip3", "uv", "poetry", "brew"}, .Build, false, .Sub1},
}

@(private = "file")
SSH_VALUE_FLAGS := [?]u8{'b', 'c', 'D', 'E', 'e', 'F', 'I', 'i', 'J', 'L', 'l', 'm', 'O', 'o', 'p', 'Q', 'R', 'S', 'W', 'w', 'B'}

@(private = "file")
label_put :: proc(p: ^Term_Prog, parts: ..string) {
	p.label_len = 0
	for part, i in parts {
		if len(part) == 0 do continue
		if p.label_len > 0 && i > 0 {
			if p.label_len < len(p.label_buf) {
				p.label_buf[p.label_len] = ' '
				p.label_len += 1
			}
		}
		n := min(len(part), len(p.label_buf) - p.label_len)
		copy(p.label_buf[p.label_len:p.label_len + n], part[:n])
		p.label_len += n
	}
	// Never cut a UTF-8 sequence in half.
	for p.label_len > 0 && !utf8.valid_string(string(p.label_buf[:p.label_len])) do p.label_len -= 1
}

// Non-flag words after the program. Skips "-C <dir>"-style value flags for git and ssh.
@(private = "file")
plain_args :: proc(prog: string, args: []string, out: []string) -> int {
	n := 0
	skip_next := false
	for a in args {
		if n >= len(out) do break
		if skip_next {
			skip_next = false
			continue
		}
		if len(a) == 0 do continue
		if a[0] == '-' {
			if prog == "git" && (a == "-C" || a == "-c") do skip_next = true
			if prog == "ssh" && len(a) == 2 {
				for f in SSH_VALUE_FLAGS do if a[1] == f do skip_next = true
			}
			continue
		}
		if a[0] == '+' && (prog == "vim" || prog == "nvim" || prog == "vi") do continue
		if strings.index_byte(a, '=') > 0 && (prog == "env" || prog == "make") do continue
		out[n] = a
		n += 1
	}
	return n
}

@(private = "file")
set_name :: proc(p: ^Term_Prog, name: string) {
	p.name_len = copy(p.name_buf[:], name)
}

// Classifies the foreground program from its executable path and argv. Pure: unit-tested.
term_prog_classify :: proc(exe_path: string, argv: []string) -> (p: Term_Prog) {
	exe := len(exe_path) > 0 ? prog_base(exe_path) : (len(argv) > 0 ? prog_base(argv[0]) : "")
	args := len(argv) > 1 ? argv[1:] : []string{}
	name := interp_family(exe)
	if strings.has_prefix(name, "-") do name = name[1:]

	// `env FOO=1 npm run dev` is npm.
	if name == "env" {
		i := 0
		for i < len(args) && (strings.index_byte(args[i], '=') > 0 || strings.has_prefix(args[i], "-")) do i += 1
		if i < len(args) do return term_prog_classify("", args[i:])
	}

	if term_is_shell_name(name) {
		p.at_shell = true
		p.icon = .Terminal
		set_name(&p, strings.trim_prefix(name, "-"))
		label_put(&p, term_prog_name(&p))
		p.runs_len = copy(p.runs_buf[:], clip_utf8(term_shell_runs(argv), len(p.runs_buf)))
		return
	}

	// Interpreters running a script: name the script's tool (node .../codex.js -> codex).
	is_interp := name == "node" || name == "python" || name == "ruby" || name == "perl"
	if name == "bun" || name == "deno" {
		for a in args {
			if strings.has_prefix(a, "-") do continue
			is_interp = strings.index_byte(a, '/') >= 0 || strip_script_ext(a) != a
			break
		}
	}
	if is_interp {
		script := ""
		rest: []string
		for i := 0; i < len(args); i += 1 {
			a := args[i]
			if a == "-m" && i + 1 < len(args) {
				script = args[i + 1]
				rest = args[i + 2:]
				break
			}
			if a == "-e" || a == "-c" || a == "--eval" || a == "-p" || a == "--print" {
				break // inline code: name the interpreter
			}
			if a == "-r" || a == "--require" || a == "--import" || a == "--loader" || a == "-W" || a == "-X" {
				i += 1
				continue
			}
			if strings.has_prefix(a, "-") do continue
			script = a
			rest = args[i + 1:]
			break
		}
		if len(script) == 0 {
			// Bare `node` / `python`: a REPL.
			p.icon = name == "node" || name == "bun" || name == "deno" ? .Node : .Code
			p.interactive = len(args) == 0
			set_name(&p, name)
			label_put(&p, name)
			return
		}
		tool := term_script_tool_name(script)
		sub := make([]string, len(rest) + 1, context.temp_allocator)
		sub[0] = tool
		copy(sub[1:], rest)
		known := false
		if _, ok := term_agent_from_program(tool); ok do known = true
		for r in PROG_RULES do if is_one_of(tool, r.names) do known = true
		if known && tool != name do return term_prog_classify("", sub)
		p.icon = name == "node" || name == "bun" || name == "deno" ? .Node : .Code
		set_name(&p, name)
		label_put(&p, name, path_base(script))
		return
	}

	if k, ok := term_agent_from_program(name); ok {
		p.agent = k
		p.icon = .Agent
		p.interactive = true
		set_name(&p, name)
		label_put(&p, name)
		return
	}

	set_name(&p, name)
	for r in PROG_RULES {
		if !is_one_of(name, r.names) do continue
		p.icon = r.icon
		p.interactive = r.interactive
		words: [2]string
		n := plain_args(name, args, words[:])
		switch r.args {
		case .None:
			label_put(&p, name)
		case .Sub1:
			label_put(&p, name, n > 0 ? words[0] : "")
		case .Sub2:
			label_put(&p, name, n > 0 ? words[0] : "", n > 1 ? words[1] : "")
		case .File:
			label_put(&p, name, n > 0 ? path_base(words[0]) : "")
		case .Host:
			host := n > 0 ? words[0] : ""
			if at := strings.last_index_byte(host, '@'); at >= 0 do host = host[at + 1:]
			label_put(&p, name, host)
		}
		if name == "git" && n > 0 {
			// Paging / editing git commands wait on the user; transfers and gc are work.
			p.interactive = !is_one_of(words[0], {"clone", "fetch", "pull", "push", "gc", "repack", "fsck", "lfs", "submodule", "checkout", "switch", "merge", "cherry-pick", "status", "stash", "worktree"})
		}
		return
	}

	// Versioned installs (~/.local/share/claude/versions/2.1.339) keep the real name in argv[0].
	if len(exe_path) > 0 && len(argv) > 0 {
		a0 := interp_family(path_base(argv[0]))
		known := false
		if _, ok := term_agent_from_program(a0); ok do known = true
		for r in PROG_RULES do if is_one_of(a0, r.names) do known = true
		if known && a0 != name do return term_prog_classify("", argv)
	}

	// An executable inside an app bundle: its app icon, its app name.
	if i := strings.index(exe_path, ".app/Contents/MacOS/"); i >= 0 {
		bundle := exe_path[:i + 4]
		p.icon = .App
		p.interactive = true
		p.bundle_len = copy(p.bundle_buf[:], bundle)
		app_name := strip_script_ext(path_base(bundle))
		app_name = strings.trim_suffix(app_name, ".app")
		set_name(&p, app_name)
		label_put(&p, app_name)
		return
	}

	p.icon = .Terminal
	label_put(&p, name)
	return
}

// ── Titles ──────────────────────────────────────────────────────────────────

// Status glyphs agents and shells prefix titles with: braille spinners, Claude's ✳/✻/✽/✶/✢, dots,
// geometric shapes, dingbats, misc symbols and emoji. Letters, digits and CJK are kept.
term_is_status_glyph :: proc(r: rune) -> bool {
	switch r {
	case 0x2800 ..= 0x28FF: return true // braille spinners
	case 0x2700 ..= 0x27BF: return true // dingbats: ✳ ✻ ✽ ✶ ✢ ✓ ✗
	case 0x2600 ..= 0x26FF: return true // misc symbols: ☐ ⚡ ⚠
	case 0x25A0 ..= 0x25FF: return true // geometric: ● ○ ◐ ◆ ▶
	case 0x2190 ..= 0x21FF: return true // arrows
	case 0x2022, 0x00B7, 0x2219, 0x22C5, 0x2026: return true // bullets, middle dots, ellipsis
	case 0x1F000 ..= 0x1FAFF: return true // emoji
	case 0xFE0F, 0x200D: return true // emoji presentation / joiner
	case '*', '-', '|', '>':
		return true
	}
	return false
}

// Strips leading status glyphs and whitespace: "✳ Ios-minimum-build rollout" -> "Ios-minimum-build
// rollout". Returns a substring, no allocation.
term_title_clean :: proc(s: string) -> string {
	t := strings.trim_space(s)
	for len(t) > 0 {
		r, w := utf8.decode_rune_in_string(t)
		if r == ' ' || r == '\t' || r == 0xA0 || term_is_status_glyph(r) {
			t = t[w:]
			continue
		}
		break
	}
	return strings.trim_right_space(t)
}

// Titles that only restate the agent ("Claude Code", "codex") say nothing a logo does not.
@(private = "file")
title_is_agent_name :: proc(t: string, k: Tui_Agent_Kind) -> bool {
	low := strings.to_lower(t, context.temp_allocator)
	return low == strings.to_lower(tui_agent_display_name(k), context.temp_allocator) ||
	       low == string(term_manifest_binary(k)) || low == "openai codex" || low == "claude"
}

// "~" for home, else the folder's basename.
term_cwd_short :: proc(cwd, home: string) -> string {
	c := strings.trim_right(cwd, "/")
	if len(c) == 0 do return len(cwd) > 0 ? "/" : ""
	if len(home) > 0 && c == strings.trim_right(home, "/") do return "~"
	return path_base(c)
}

// The row label. `title` must already be known to belong to the current program (fresh).
term_label_compose :: proc(p: ^Term_Prog, title, cwd, home: string) -> string {
	if p.at_shell do return term_cwd_short(cwd, home)
	if p.agent != .Shell {
		t := term_title_clean(title)
		if len(t) > 0 && !title_is_agent_name(t, p.agent) do return t
		d := term_cwd_short(cwd, home)
		if tui_agent_logo_id(p.agent) != .None && len(d) > 0 do return d
		if len(d) == 0 do return term_prog_name(p)
		return strings.concatenate({term_prog_name(p), " · ", d}, context.temp_allocator)
	}
	return term_prog_label(p)
}

// ── Live inspection (libproc / sysctl, main thread, debounced) ─────────────

when ODIN_OS == .Darwin {
	foreign import tn_system "system:System"
	@(default_calling_convention = "c")
	foreign tn_system {
		@(link_name = "tcgetpgrp") tn_tcgetpgrp :: proc(fd: i32) -> i32 ---
		@(link_name = "proc_listchildpids") tn_proc_listchildpids :: proc(ppid: i32, buffer: rawptr, buffersize: i32) -> i32 ---
		@(link_name = "sysctl") tn_sysctl :: proc(name: [^]i32, namelen: u32, oldp: rawptr, oldlenp: ^uint, newp: rawptr, newlen: uint) -> i32 ---
	}
} else when NATIVE_PLATFORM {
	foreign import tn_platform { PLATFORM_LIB }
	@(default_calling_convention = "c")
	foreign tn_platform { // daemon_posix.c (Linux), daemon_win32.c
		@(link_name = "diri_pty_fg_pgid") tn_tcgetpgrp :: proc(fd: i32) -> i32 ---
		@(link_name = "diri_proc_children") tn_proc_listchildpids :: proc(ppid: i32, buffer: rawptr, buffersize: i32) -> i32 ---
		// The arguments of `pid`, each ending in a NUL. Returns their size, 0 when unreadable.
		diri_proc_args :: proc(pid: i32, out: [^]u8, cap: i32) -> i32 ---
	}
}

@(private = "file")
pid_pgid :: proc(pid: i32) -> i32 {
	bi: darwin.proc_bsdinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .BSDINFO, 0, &bi, size_of(bi)) != size_of(bi) do return -1
	return i32(bi.pbi_pgid)
}

pid_exe :: proc(pid: i32, buf: []u8) -> string {
	n := darwin.proc_pidpath(posix.pid_t(pid), raw_data(buf), u32(len(buf)))
	return n > 0 ? string(buf[:n]) : ""
}

term_pid_cwd :: proc(pid: i32, buf: []u8) -> string {
	vi: darwin.proc_vnodepathinfo
	if darwin.proc_pidinfo(posix.pid_t(pid), .VNODEPATHINFO, 0, &vi, size_of(vi)) != size_of(vi) do return ""
	n := 0
	for n < len(vi.pvi_cdir.vip_path) && vi.pvi_cdir.vip_path[n] != 0 do n += 1
	return string(buf[:copy(buf, vi.pvi_cdir.vip_path[:n])])
}

TERM_ARGS_MAX :: 64 * 1024

// argv of `pid` from KERN_PROCARGS2 (layout: int argc, exec path, NUL padding, argv strings, env).
// Strings point into `buf`. Small buffers get the tail of the area, so size it from the kernel first.
term_pid_argv :: proc(pid: i32, buf: []u8, out: []string) -> (exe: string, argc: int) {
	when ODIN_OS != .Darwin {
		n := diri_proc_args(pid, raw_data(buf), i32(len(buf)))
		for at := 0; at < int(n) && argc < len(out); argc += 1 {
			end := at
			for end < int(n) && buf[end] != 0 do end += 1
			out[argc] = string(buf[at:end])
			at = end + 1
		}
		if argc > 0 do exe = out[0]
		return
	} else {
		return term_pid_argv_sysctl(pid, buf, out)
	}
}

when ODIN_OS == .Darwin {
@(private = "file")
term_pid_argv_sysctl :: proc(pid: i32, buf: []u8, out: []string) -> (exe: string, argc: int) {
	mib := [3]i32{1, 49, pid} // CTL_KERN, KERN_PROCARGS2
	need: uint
	if tn_sysctl(&mib[0], 3, nil, &need, nil, 0) != 0 || need == 0 || int(need) > len(buf) do return
	got := need
	if tn_sysctl(&mib[0], 3, raw_data(buf), &got, nil, 0) != 0 || got < 8 do return
	b := buf[:got]
	n := int((^i32)(raw_data(b))^)
	i := 4
	s := i
	for i < len(b) && b[i] != 0 do i += 1
	exe = string(b[s:i])
	for i < len(b) && b[i] == 0 do i += 1
	for argc < n && argc < len(out) && i < len(b) {
		s = i
		for i < len(b) && b[i] != 0 do i += 1
		out[argc] = string(b[s:i])
		argc += 1
		i += 1
	}
	return
}
}

// Foreground program of a PTY, raw: pid, executable, argv (in args_buf) and shell cwd.
term_fg_raw :: proc(master_fd: i32, cwd_buf, args_buf: []u8, argv: []string) -> (pid: i32, exe: string, argc: int, cwd: string, ok: bool) {
	return term_fg_raw_pgid(tn_tcgetpgrp(master_fd), cwd_buf, args_buf, argv)
}

// The same for a PTY someone else holds, given its foreground process group.
term_fg_raw_pgid :: proc(pgid: i32, cwd_buf, args_buf: []u8, argv: []string) -> (pid: i32, exe: string, argc: int, cwd: string, ok: bool) {
	if pgid <= 0 do return
	path_buf: [1024]u8
	leader_exe := pid_exe(pgid, path_buf[:])
	target := pgid
	if term_is_shell_name(prog_base(leader_exe)) {
		cwd = term_pid_cwd(pgid, cwd_buf)
		// fish -c / sh -c run their command in the shell's own group: a live child in the
		// foreground group is the real program.
		kids: [64]i32
		nb := tn_proc_listchildpids(pgid, &kids[0], size_of(kids))
		for k in 0 ..< clamp(int(nb), 0, len(kids)) {
			if kids[k] > 0 && pid_pgid(kids[k]) == pgid do target = kids[k]
		}
	}
	exe, argc = term_pid_argv(target, args_buf, argv)
	if argc == 0 {
		// Another user's process or a zombie: name only (copied into args_buf).
		e := pid_exe(target, path_buf[:])
		if len(e) == 0 || len(e) > len(args_buf) do return
		n := copy(args_buf, e)
		exe = string(args_buf[:n])
		argv[0] = exe
		argc = 1
	}
	pid = target
	ok = true
	return
}

// Foreground program of a PTY. ok=false when the PTY has no foreground group (closed / remote).
term_fg_inspect :: proc(master_fd: i32, cwd_buf: []u8) -> (p: Term_Prog, pid: i32, cwd: string, ok: bool) {
	args_buf := make([]u8, TERM_ARGS_MAX, context.temp_allocator)
	argv: [32]string
	exe: string
	argc: int
	pid, exe, argc, cwd, ok = term_fg_raw(master_fd, cwd_buf, args_buf, argv[:])
	if !ok do return
	p = term_prog_classify(exe, argv[:argc])
	if p.at_shell && len(cwd) == 0 do cwd = term_pid_cwd(pid, cwd_buf)
	return
}

// Marks typing / pasting so the next foreground check runs after the shell has had time to exec.
term_fg_note_input :: proc(ts: ^Term_Session) {
	if ts != nil do ts.tn.input_seq += 1
}

// Called once per term_session_poll. Inspects the foreground program after output or input, at most
// once per debounce window, with a trailing check scheduled by a one-shot render wake.
term_fg_tick :: proc(ts: ^Term_Session, now_sec: f64) -> (changed: bool) {
	if ts == nil do return false
	if ts.remote do return remote_fg_tick(ts, now_sec) // the host reports it (remote_fg.odin)
	if ts.dterm do return dterm_client_fg_tick(ts, now_sec) // the daemon reports it (dterm_client.odin)
	if ts.headless do return false // the daemon's copy: dt_fg_check hands it over (dterm_family.odin)
	fg := &ts.tn
	if ts.master_fd < 0 || ts.exited do return false
	out_act := ts.last_output_sec != fg.out_seen || fg.checks == 0
	in_act := fg.input_seq != fg.input_seen
	if out_act || in_act {
		fg.out_seen = ts.last_output_sec
		fg.input_seen = fg.input_seq
		want := max(fg.checked_sec + TERM_FG_DEBOUNCE_SEC, now_sec)
		if in_act do want = max(want, now_sec + TERM_FG_DEBOUNCE_SEC)
		if fg.checks == 0 do want = now_sec
		if fg.due_sec == 0 || (in_act && want > fg.due_sec) do fg.due_sec = want
	}
	if fg.due_sec == 0 do return false
	if now_sec < fg.due_sec {
		diri_os_request_render_after(f64(fg.due_sec - now_sec) * 1000.0 + 1.0)
		return false
	}
	fg.due_sec = 0
	prev_checked := fg.checked_sec
	fg.checked_sec = now_sec
	fg.checks += 1
	cwd_tmp: [256]u8
	p, pid, cwd, ok := term_fg_inspect(ts.master_fd, cwd_tmp[:])
	if !ok do return false
	same := fg.valid && pid == fg.pid && term_prog_label(&p) == term_prog_label(&fg.prog)
	if !same {
		fg.since_sec = fg.valid ? prev_checked : 0
		fg.gen += 1
		changed = true
	}
	if len(cwd) > 0 && cwd != string(fg.cwd_buf[:fg.cwd_len]) {
		fg.cwd_len = copy(fg.cwd_buf[:], cwd)
		fg.gen += 1
		changed = true
	}
	fg.prog = p
	fg.pid = pid
	fg.valid = true
	return
}

// The program name the agent detector reads (fg_proc_buf): "codex" for node running codex.js.
term_fg_program :: proc(ts: ^Term_Session) -> string {
	if !ts.tn.valid do return ""
	return term_prog_name(&ts.tn.prog)
}

// Agent detection with the live foreground program. Returns ok=false when the foreground is
// unknown, so the caller keeps its title / screen fallbacks.
term_fg_agent :: proc(ts: ^Term_Session) -> (k: Tui_Agent_Kind, ok: bool) {
	if !ts.tn.valid do return .Shell, false
	p := &ts.tn.prog
	if p.agent != .Shell do return p.agent, true
	if p.at_shell do return .Shell, true // back at the prompt: a stale agent title must not linger
	// Remote shells and unknown wrappers may still host an agent: let the title / screen decide.
	if p.icon == .Remote || (p.icon == .Terminal && !p.interactive) do return .Shell, false
	return .Shell, true
}

// Plain-program status for a Shell terminal. Returns true when it decided the status.
term_fg_shell_status :: proc(ts: ^Term_Session, now_sec: f64) -> bool {
	fg := &ts.tn
	if !fg.valid || ts.agent_kind != .Shell do return false
	p := &fg.prog
	if p.at_shell {
		if fg.prev_batch {
			fg.prev_batch = false
			ran := now_sec - fg.batch_start
			if ts.osc133_state == .Done && ts.osc133_exit_code != 0 do fg.failed = true
			if ran >= TERM_FG_LONG_RUN_SEC {
				term_reducer_commit_idle(ts, now_sec)
			} else {
				ts.status = .Idle
				ts.was_working = false
				ts.reducer.turn_in_flight = false
				term_reducer_cancel_idle(&ts.reducer)
			}
		}
		return false
	}
	if p.interactive || ts.use_alt {
		fg.prev_batch = false
		if ts.status == .Working do ts.status = .Idle
		ts.was_working = false
		ts.reducer.turn_in_flight = false
		return true
	}
	if !fg.prev_batch {
		fg.failed = false
		fg.batch_start = fg.since_sec > 0 ? fg.since_sec : now_sec
	}
	fg.prev_batch = true
	term_reducer_go_working(ts, false)
	return true
}

// Remembers a non-zero agent exit before the pane drops back to the login shell.
term_fg_note_exit :: proc(ts: ^Term_Session) {
	if ts == nil do return
	c := ts.exit_code
	// ^C (130) and SIGTERM (143) are the user's own stop, not a failure.
	if c != 0 && c != 130 && c != 143 do ts.tn.failed = true
}

// Title freshness: a title set before the current program started belongs to the previous one.
term_fg_title :: proc(ts: ^Term_Session) -> string {
	if ts.tn.valid && ts.tn.since_sec > 0 && ts.tn.title_set_sec < ts.tn.since_sec do return ""
	return term_osc_title(ts)
}

// ── Row sync (poll_all_terminals) ───────────────────────────────────────────

@(private = "file")
g_tn_home: string

term_home_dir :: proc() -> string {
	if len(g_tn_home) == 0 do g_tn_home = os.get_env("HOME", context.allocator)
	return g_tn_home
}

// Writes the computed label and icon into the sidebar row, only when the program, cwd or title
// changed since the last write.
term_names_sync_row :: proc(app: ^App_State, ai: int, a: ^Agent_Thread, ts: ^Term_Session) {
	fg := &ts.tn
	if fg.failed && is_agent_visible(app, ai) do fg.failed = false
	a.status_failed_at = fg.failed ? max(a.status_failed_at, 1) : 0
	if fg.synced && fg.synced_gen == fg.gen && fg.synced_title == fg.title_set_sec && a.title_len > 0 do return
	fg.synced = true
	fg.synced_gen = fg.gen
	fg.synced_title = fg.title_set_sec

	lbl := term_row_label(a, ts)
	if a.named do return // session_rename.odin: the person's own name stays
	if diri1_title_hold(a) do return // diri1_import_rest.odin: Diri 1.0's title stays
	if len(lbl) == 0 && a.title_len == 0 do lbl = tui_agent_display_name(ts.agent_kind)
	if len(lbl) == 0 do return
	if lbl == string(a.title_buf[:a.title_len]) do return
	tn := min(len(lbl), len(a.title_buf))
	for tn > 0 && !utf8.valid_string(lbl[:tn]) do tn -= 1
	copy(a.title_buf[:tn], lbl[:tn])
	a.title_len = tn
	a.has_key = false
}

// The label the program in the terminal gives its row, "" when there is none yet. Sets the row's icon.
term_row_label :: proc(a: ^Agent_Thread, ts: ^Term_Session) -> (lbl: string) {
	fg := &ts.tn
	if fg.valid {
		cwd := term_osc_cwd(ts)
		if len(cwd) == 0 do cwd = string(fg.cwd_buf[:fg.cwd_len])
		p := fg.prog
		if p.agent == .Shell && ts.agent_kind != .Shell && !p.at_shell {
			// A wrapper the detector resolved by title / screen (e.g. ssh into a host running claude).
			p.agent = ts.agent_kind
		}
		lbl = term_label_compose(&p, term_fg_title(ts), cwd, term_home_dir())
		if td := row_terminal(a); td != nil do td.icon = u8(p.icon)
	} else {
		// Not inspected yet (fresh spawn): agent title if it set one, else keep the restored label.
		lbl = term_title_clean(term_osc_title(ts))
		if ts.agent_kind == .Shell do lbl = ""
	}
	return strings.clone(lbl, context.temp_allocator) // it may point into p
}

// ── Icons ───────────────────────────────────────────────────────────────────

term_prog_ui_icon :: proc(icon: Term_Prog_Icon) -> UI_Icon {
	switch icon {
	case .Terminal, .Agent, .App: return .Terminal_Square
	case .Editor:                 return .Edit_03
	case .Remote:                 return .Server
	case .Git:                    return .Git_Branch_02
	case .Node:                   return .Hexagon
	case .Code:                   return .Code_Brackets
	case .Container, .Build:      return .Package
	case .Monitor:                return .Activity
	case .Pager:                  return .Book_Open
	}
	return .Terminal_Square
}

// App icons of programs that live in .app bundles: Info.plist's CFBundleIconFile resolved off the
// main thread, then decoded into the shared image atlas by diri_os_image_slot.
TERM_APP_ICON_MAX :: 6

@(private = "file")
App_Icon_Entry :: struct {
	bundle:   [256]u8,
	blen:     int,
	icns:     [320]u8, // NUL-terminated
	state:    u8, // 0 empty, 1 resolving, 2 ready, 3 none
}

@(private = "file")
g_app_icons: [TERM_APP_ICON_MAX]App_Icon_Entry

@(private = "file")
app_icon_work :: proc "c" (ctx: rawptr) {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)
	e := (^App_Icon_Entry)(ctx)
	bundle := string(e.bundle[:e.blen])
	res := strings.concatenate({bundle, "/Contents/Resources/"}, context.temp_allocator)
	icon := ""
	if data, err := os.read_entire_file_from_path(strings.concatenate({bundle, "/Contents/Info.plist"}, context.temp_allocator), context.temp_allocator); err == nil {
		s := string(data)
		if k := strings.index(s, "<key>CFBundleIconFile</key>"); k >= 0 {
			rest := s[k:]
			if a := strings.index(rest, "<string>"); a >= 0 {
				rest = rest[a + 8:]
				if b := strings.index(rest, "</string>"); b >= 0 do icon = strings.trim_space(rest[:b])
			}
		}
	}
	cands: [3]string
	nc := 0
	if len(icon) > 0 {
		cands[nc] = strings.has_suffix(icon, ".icns") ? icon : strings.concatenate({icon, ".icns"}, context.temp_allocator)
		nc += 1
	}
	cands[nc] = "AppIcon.icns"; nc += 1
	cands[nc] = "app.icns"; nc += 1
	for c in cands[:nc] {
		full := strings.concatenate({res, c}, context.temp_allocator)
		if os.exists(full) && len(full) < len(e.icns) {
			copy(e.icns[:], full)
			e.icns[len(full)] = 0
			e.state = 2
			return
		}
	}
	e.state = 3
}

@(private = "file")
app_icon_done :: proc "c" (_: rawptr) {
	diri_os_request_render()
}

// Atlas UVs of an app bundle's icon once loaded; ok=false until then (draw the glyph meanwhile).
term_app_icon_uv :: proc(bundle: string) -> (uv: [4]f32, ok: bool) {
	if len(bundle) == 0 || len(bundle) > 255 do return
	slot := -1
	for &e, i in g_app_icons {
		if e.state != 0 && string(e.bundle[:e.blen]) == bundle {
			slot = i
			break
		}
		if e.state == 0 && slot < 0 do slot = i
	}
	if slot < 0 do return // table full: glyph
	e := &g_app_icons[slot]
	if e.state == 0 {
		e.blen = copy(e.bundle[:], bundle)
		e.state = 1
		diri_os_dispatch_async_bg(app_icon_work, app_icon_done, e)
		return
	}
	if e.state != 2 do return
	w, h: f32
	if diri_os_image_slot(cstring(&e.icns[0]), &w, &h, &uv[0], &uv[1], &uv[2], &uv[3]) == 1 do ok = true
	return
}

// Sidebar row icon for a terminal: agent logo, app icon, program glyph, else the terminal glyph.
term_row_draw_icon :: proc(dl: ^Draw_List, app: ^App_State, idx: int, cx, cy: f32, col: Color, row_a: f32, th: ^Theme, ink: ^Row_Ink = nil) {
	a := &app.agents[idx]
	td := row_terminal(a)
	if td == nil do return
	if lid := tui_agent_logo_id(td.agent); lid != .None {
		draw_agent_logo(dl, lid, cx, cy, 12.5, row_ink_logo(ink, lid, th, row_a))
		return
	}
	icon := Term_Prog_Icon(td.icon) if int(td.icon) < len(Term_Prog_Icon) else .Terminal
	if icon == .App {
		if ts := app_term_for_agent(app, idx); ts != nil && ts.tn.valid {
			p := &ts.tn.prog
			if uv, ok := term_app_icon_uv(string(p.bundle_buf[:p.bundle_len])); ok {
				s: f32 = 14
				draw_image_rect(dl, Rect{cx - s * 0.5, cy - s * 0.5, s, s}, uv[0], uv[1], uv[2], uv[3], 0, alpha = row_a)
				return
			}
		}
	}
	draw_ui_icon(dl, term_prog_ui_icon(icon), cx, cy, 13.0, row_ink(ink, tn_dim(col, row_a)))
}

@(private = "file")
tn_dim :: proc(c: Color, a: f32) -> Color {
	return Color{c[0], c[1], c[2], c[3] * a}
}
