package diri

// What the installed Claude Code can do, and what Diri asks of it on every turn.
//
// Facts (~/.diri-odin/claude-cli.json): the model probe (model_refresh.odin) already asks Claude Code
// to introduce itself; its version and output styles are kept from the same answer, with the build
// they came from. The app reads them for Settings, the daemon for the version.
//
// Verified on Claude Code 2.1.353:
//   - An option it doesn't know ends it at once ("error: unknown option"), so newer flags are only
//     passed to a version that has them. A version Diri can't tell gets none of them.
//   - Of several --settings only the last one counts. Everything Diri sets, and a --settings from the
//     person's own CLI arguments, therefore goes into one.
//   - `outputStyle` picks the output style; a name it doesn't know changes nothing.
//   - `sandbox.enabled` runs its shell commands in the system's sandbox. Without `failIfUnavailable`
//     it carries on unprotected where there is none; with `allowUnsandboxedCommands` false it can't
//     ask to run one outside.
//   - `--allow-account-switch` lets --resume continue a chat another account started.
//   - `--forward-subagent-text` adds what subagents write and think to the stream.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "base:runtime"

Claude_Version :: [3]int // {} = not known

CLAUDE_HAS_SUBAGENT_TEXT   :: Claude_Version{2, 1, 211}
CLAUDE_HAS_DROP_TURN       :: Claude_Version{2, 1, 223}
CLAUDE_HAS_ACCOUNT_SWITCH  :: Claude_Version{2, 1, 341}

Claude_Sandbox :: enum u8 {
	Off,
	On,
	Strict, // no command may ask to run outside
}

claude_sandbox_wire :: proc(s: Claude_Sandbox) -> string {
	switch s {
	case .Off:
	case .On:     return "on"
	case .Strict: return "strict"
	}
	return ""
}

claude_sandbox_parse :: proc(s: string) -> Claude_Sandbox {
	switch s {
	case "", "off": return .Off
	case "on":      return .On
	}
	return .Strict // or a value from a newer Diri: never read as no sandbox
}

// Claude Code has no sandbox of its own on Windows.
CLAUDE_HAS_SANDBOX :: ODIN_OS != .Windows

// ── Version ─────────────────────────────────────────────────────────────────

// "2.1.353", "2.1.353 (Claude Code)", "2.1.353@sha…".
claude_version_parse :: proc(s: string) -> (v: Claude_Version, ok: bool) {
	rest := strings.trim_space(s)
	for k in 0 ..< 3 {
		n := 0
		for n < len(rest) && rest[n] >= '0' && rest[n] <= '9' do n += 1
		if n == 0 || n > 6 do return {}, false
		v[k], _ = strconv.parse_int(rest[:n], 10)
		rest = rest[n:]
		if k == 2 do break
		if len(rest) == 0 || rest[0] != '.' do return {}, false
		rest = rest[1:]
	}
	return v, len(rest) == 0 || (rest[0] != '.' && !(rest[0] >= 'a' && rest[0] <= 'z') && !(rest[0] >= 'A' && rest[0] <= 'Z'))
}

claude_version_has :: proc(v, need: Claude_Version) -> bool {
	for k in 0 ..< 3 do if v[k] != need[k] do return v[k] > need[k]
	return true
}

// Installers keep each version in a folder of its own: ".local/share/claude/versions/2.1.353",
// "Caskroom/claude-code/2.1.353/claude". A number under anything else isn't Claude's
// ("installs/node/22.1.0/…").
claude_version_in_path :: proc(real: string) -> (Claude_Version, bool) {
	parts := strings.fields_proc(real, proc(r: rune) -> bool {return r == '/' || r == '\\'}, context.temp_allocator)
	#reverse for p, i in parts {
		v, ok := claude_version_parse(p)
		if !ok do continue
		for back in 1 ..= 2 do if i - back >= 0 && contains_ci(parts[i - back], "claude") do return v, true
	}
	return {}, false
}

@(private = "file")
claude_version_npm :: proc(real: string) -> (Claude_Version, bool) {
	dir := real
	for _ in 0 ..< 3 {
		dir = filepath.dir(dir)
		path := fmt.tprintf("%s/package.json", dir)
		fi, serr := os.stat(path, context.temp_allocator)
		if serr != nil || fi.size > 256 << 10 do continue
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil do continue
		root, perr := json.parse(data, allocator = context.temp_allocator)
		if perr != .None do return {}, false
		o, is_o := root.(json.Object)
		if !is_o || !strings.has_prefix(json_obj_str(o, "name", ""), "@anthropic-ai/claude-code") do return {}, false
		return claude_version_parse(json_obj_str(o, "version", ""))
	}
	return {}, false
}

// The version of the claude at `bin`, from where it is installed, else from what that same build said
// when it was last asked. Files only: this runs before every turn.
claude_version_of :: proc(bin: string) -> Claude_Version {
	if len(bin) == 0 do return {}
	real := wtc_realpath(bin)
	if v, ok := claude_version_npm(real); ok do return v
	if v, ok := claude_version_in_path(real); ok do return v
	if f := claude_facts(); f.cli != 0 && f.cli == models_cli_key(bin) {
		v, _ := claude_version_parse(f.version)
		return v
	}
	return {}
}

// ── What it said about itself ───────────────────────────────────────────────

Claude_Facts :: struct {
	cli:     u64, // the build that said it (models_cli_key), 0 = nothing known
	version: string,
	style:   string, // the output style it uses by itself
	styles:  []string,
}

when ODIN_TEST {
	@(private = "file", thread_local) g_claude_facts: Claude_Facts
} else {
	@(private = "file") g_claude_facts: Claude_Facts // strings on the heap; replaced, never freed: readers hold slices
	@(private = "file") g_claude_facts_at: time.Time
}
@(private = "file") g_claude_facts_mu: sync.Mutex

@(private = "file")
claude_facts_path :: proc() -> string {
	return fmt.tprintf("%s/claude-cli.json", diri_ensure_data_dir())
}

// The app and the daemon are two processes: the file's date says when the other one learned more.
claude_facts :: proc() -> Claude_Facts {
	when !ODIN_TEST {
		fi, err := os.stat(claude_facts_path(), context.temp_allocator)
		if err != nil do return {}
		sync.mutex_lock(&g_claude_facts_mu)
		defer sync.mutex_unlock(&g_claude_facts_mu)
		if fi.modification_time != g_claude_facts_at {
			g_claude_facts_at = fi.modification_time
			if data, rerr := os.read_entire_file_from_path(claude_facts_path(), context.temp_allocator); rerr == nil {
				if f, ok := claude_facts_decode(string(data), runtime.heap_allocator()); ok do g_claude_facts = f
			}
		}
	}
	return g_claude_facts
}

claude_facts_set_test :: proc(f: Claude_Facts) {
	when ODIN_TEST do g_claude_facts = f
}

claude_facts_encode :: proc(f: Claude_Facts, allocator := context.temp_allocator) -> string {
	sb := strings.builder_make(allocator)
	fmt.sbprintf(&sb, `{{"version":1,"cli":"%x","claude_version":`, f.cli)
	json_write_str(&sb, f.version)
	strings.write_string(&sb, `,"output_style":`)
	json_write_str(&sb, f.style)
	strings.write_string(&sb, `,"output_styles":[`)
	for s, i in f.styles {
		if i > 0 do strings.write_byte(&sb, ',')
		json_write_str(&sb, s)
	}
	strings.write_string(&sb, "]}\n")
	return strings.to_string(sb)
}

claude_facts_decode :: proc(text: string, allocator := context.temp_allocator) -> (f: Claude_Facts, ok: bool) {
	v, err := json.parse_string(text, allocator = context.temp_allocator)
	if err != .None do return
	o := v.(json.Object) or_return
	f.cli, _ = strconv.parse_u64_of_base(json_obj_str(o, "cli", ""), 16)
	f.version = strings.clone(json_obj_str(o, "claude_version", ""), allocator)
	f.style = strings.clone(json_obj_str(o, "output_style", ""), allocator)
	f.styles = claude_styles_from(o, "output_styles", allocator)
	return f, true
}

@(private = "file")
claude_styles_from :: proc(o: json.Object, key: string, allocator: runtime.Allocator) -> []string {
	arr, _ := o[key].(json.Array)
	out := make([dynamic]string, 0, len(arr), allocator)
	for x in arr do if s, is_s := x.(json.String); is_s && len(s) > 0 do append(&out, strings.clone(string(s), allocator))
	return out[:]
}

// From its answer to the probe's `initialize`. An older Claude Code leaves some of it out.
claude_facts_from_init :: proc(text: string, cli: u64, allocator := context.temp_allocator) -> (f: Claude_Facts, ok: bool) {
	body := models_claude_init_response(text) or_return
	f.cli = cli
	f.version = strings.clone(json_obj_str(body, "claude_code_version", ""), allocator)
	f.style = strings.clone(json_obj_str(body, "output_style", ""), allocator)
	f.styles = claude_styles_from(body, "available_output_styles", allocator)
	return f, true
}

claude_facts_save :: proc(f: Claude_Facts) {
	when !ODIN_TEST {
		text := claude_facts_encode(f)
		_ = diri_atomic_write_file(strings.clone_to_cstring(claude_facts_path(), context.temp_allocator), raw_data(text), i32(len(text)))
	}
}

// ── What a turn asks for ────────────────────────────────────────────────────

Claude_Launch :: struct {
	resume_at:      string, // start from this message of the resumed session (undo_send.odin)
	drop_turn:      string, // guard against discarding a different or additional turn
	style:          string, // "" = Claude Code's own setting
	sandbox:        Claude_Sandbox,
	account_switch: bool,
	subagent_text:  bool,
	cwd:            string, // a --settings file in the person's arguments may be relative to it
	remote:         bool,   // and on a host it can't be read from here
	auto_compact:   i64,    // tokens to compact at, 0 = Auto (context_usage.odin)
	modes:          Claude_Modes, // Ultracode and Fast (claude_modes.odin)
	no_bg_compact:  bool,   // background compaction fork: disable nested precomputeCompactionEnabled (bg_compaction.odin)
}

// The style and sandbox a chat's Claude session starts with are Settings' at that moment; the chat
// keeps them, so changing Settings never changes how a conversation under way behaves.
claude_session_begin :: proc(th: ^Store_Thread) {
	if len(th.claude_sid) > 0 || len(th.fork_from_sid) > 0 do return // a branch goes on as its parent began (thread_branch.odin)
	style, sandbox := agent_defaults_claude()
	if style != th.claude_style {
		delete(th.claude_style)
		th.claude_style = strings.clone(style)
	}
	th.claude_sandbox = CLAUDE_HAS_SANDBOX && len(th.host) == 0 ? sandbox : .Off
}

claude_launch_for :: proc(style: string, sandbox: Claude_Sandbox, resume: bool, cwd: string, remote := false) -> (l: Claude_Launch) {
	l.style, l.sandbox, l.cwd, l.remote = style, sandbox, cwd, remote
	if remote || len(g_ask_agent_bin_override[.Claude]) > 0 do return // another machine's Claude Code, or a test's
	v := claude_version_of(claude_bin())
	l.subagent_text = claude_version_has(v, CLAUDE_HAS_SUBAGENT_TEXT)
	l.account_switch = resume && claude_version_has(v, CLAUDE_HAS_ACCOUNT_SWITCH)
	return
}

// A guarded rewind needs both flags. Without them, hand off the kept messages instead of
// letting the CLI resume through the message the person took back.
claude_can_rewind :: proc() -> bool {
	when ODIN_TEST do if len(g_ask_agent_bin_override[.Claude]) > 0 do return true
	return claude_version_has(claude_version_of(claude_bin()), CLAUDE_HAS_DROP_TURN)
}

// The claude a turn runs: the one chosen in Settings, else the one on the PATH.
claude_bin :: proc() -> string {
	if own := agent_defaults_binary_path(.Claude); len(own) > 0 do return agent_defaults_expand_path(own)
	return cli_find_bin("claude")
}

// What tells one standby process from another, next to the CLI arguments (daemon_prewarm.odin).
claude_launch_key :: proc(extra_key, style: string, sandbox: Claude_Sandbox) -> string {
	if len(style) == 0 && sandbox == .Off do return extra_key
	return fmt.tprintf("%s\x1f%s\x1f%s", extra_key, style, claude_sandbox_wire(sandbox))
}

claude_launch_parse_thread_json :: proc(tobj: json.Object, th: ^Store_Thread) {
	th.claude_style = strings.clone(json_obj_str(tobj, "claude_style", ""))
	th.claude_sandbox = claude_sandbox_parse(json_obj_str(tobj, "claude_sandbox", ""))
}

claude_launch_write_thread_json :: proc(sb: ^strings.Builder, th: ^Store_Thread) {
	if len(th.claude_style) > 0 {
		strings.write_string(sb, `,"claude_style":`)
		json_write_str(sb, th.claude_style)
	}
	if th.claude_sandbox != .Off {
		strings.write_string(sb, `,"claude_sandbox":`)
		json_write_str(sb, claude_sandbox_wire(th.claude_sandbox))
	}
}

// ── --settings ──────────────────────────────────────────────────────────────

// Diri's part of the settings, "" when it has nothing to say.
claude_settings_own :: proc(l: Claude_Launch, code_mode: bool, allocator := context.temp_allocator) -> string {
	if !code_mode && len(l.style) == 0 && l.sandbox == .Off && l.modes == {} && !l.no_bg_compact do return ""
	if code_mode && len(l.style) == 0 && l.sandbox == .Off && l.modes == {} && !l.no_bg_compact do return CODE_MODE_SETTINGS
	sb := strings.builder_make(allocator)
	strings.write_byte(&sb, '{')
	if code_mode do strings.write_string(&sb, CODE_MODE_SETTINGS[1:len(CODE_MODE_SETTINGS) - 1])
	if len(l.style) > 0 {
		if strings.builder_len(sb) > 1 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"outputStyle":`)
		json_write_str(&sb, l.style)
	}
	if l.sandbox != .Off {
		if strings.builder_len(sb) > 1 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"sandbox":{"enabled":true,"failIfUnavailable":true`)
		if l.sandbox == .Strict do strings.write_string(&sb, `,"allowUnsandboxedCommands":false`)
		strings.write_byte(&sb, '}')
	}
	for m in Claude_Mode do if m in l.modes {
		if strings.builder_len(sb) > 1 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, m == .Ultracode ? `"ultracode":true` : `"fastMode":true`)
	}
	if l.no_bg_compact {
		if strings.builder_len(sb) > 1 do strings.write_byte(&sb, ',')
		strings.write_string(&sb, `"precomputeCompactionEnabled":false`)
	}
	strings.write_byte(&sb, '}')
	return strings.to_string(sb)
}

// The person's --settings: JSON, or a file with it. Not ok: it can't be read here.
@(private = "file")
claude_settings_read :: proc(value: string, l: Claude_Launch) -> (o: json.Object, ok: bool) {
	v := strings.trim_space(value)
	if !strings.has_prefix(v, "{") {
		if l.remote || len(v) == 0 do return
		path := v
		if !path_abs(path) {
			if len(l.cwd) == 0 do return
			path = fmt.tprintf("%s/%s", l.cwd, v)
		}
		fi, serr := os.stat(path, context.temp_allocator)
		if serr != nil || fi.type != .Regular || fi.size > 1 << 20 do return
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil do return
		v = string(data)
	}
	parsed, perr := json.parse_string(v, parse_integers = true, allocator = context.temp_allocator)
	if perr != .None do return
	return parsed.(json.Object)
}

// `over`'s values win; objects in both are merged.
@(private = "file")
claude_settings_merge :: proc(base: ^json.Object, over: json.Object) {
	for k, v in over {
		if vo, is_o := v.(json.Object); is_o {
			if bo, has := base[k].(json.Object); has {
				claude_settings_merge(&bo, vo)
				base[k] = bo
				continue
			}
		}
		base[k] = v
	}
}

// `extra` with Diri's settings in it, as a single --settings.
claude_settings_args :: proc(extra: []string, l: Claude_Launch, code_mode: bool, allocator := context.temp_allocator) -> []string {
	own := claude_settings_own(l, code_mode)
	if len(own) == 0 do return extra
	rest := make([dynamic]string, 0, len(extra) + 2, allocator)
	theirs, has := "", false
	for i := 0; i < len(extra); i += 1 {
		if extra[i] == "--settings" && i + 1 < len(extra) {
			theirs, has = extra[i + 1], true
			i += 1
		} else if strings.has_prefix(extra[i], "--settings=") {
			theirs, has = extra[i][len("--settings="):], true
		} else do append(&rest, extra[i])
	}
	if has {
		o, ok := claude_settings_read(theirs, l)
		if !ok {
			// Only one of the two can be used. Losing a style is nothing; the sandbox and Code Mode
			// are promises.
			if l.sandbox == .Off && !code_mode do return extra
		} else {
			v, _ := json.parse_string(own, allocator = context.temp_allocator)
			base := v.(json.Object)
			context.allocator = context.temp_allocator
			claude_settings_merge(&base, o)
			sb := strings.builder_make(allocator)
			phone_write_value(&sb, base)
			own = strings.to_string(sb)
		}
	}
	append(&rest, "--settings", own)
	return rest[:]
}
