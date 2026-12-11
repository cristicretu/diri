package diri

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// ═════════════════════════════════════════════════════════════════════════════
// DIRI 1.0 NON-DESTRUCTIVE, READ-ONLY SESSION & PROJECT MIGRATION
//
// Reads Diri 1.0's real on-disk persistence layout strictly READ-ONLY:
//   - macOS canonical:  ~/Library/Application Support/Dirijor/state.json
//                       ~/Library/Application Support/Dirijor/sessions/<id>/{recovery,last-activity}.json
//   - Override env:     $DIRIJOR_APP_SUPPORT/state.json
//   - Fallback / home:  ~/.diri/state.json
//
// GUARANTEES:
//   1. 100% read-only on Diri 1.0 directories: NEVER writes, renames, locks,
//      deletes, chmods, or quarantines any file under Diri 1.0's state dir.
//   2. NEVER connects to, signals, revokes leases on, or terminates any Diri 1.0
//      daemon or PTY holder process.
//   3. Spawns independent Diri 2.0 PTYs via safe direct-exec argv (NO shell
//      string concatenation!) with strict resume_id validation.
//   4. What came over is recorded in ~/.diri-odin/diri1_rows.json (diri1_rows.odin).
// ═════════════════════════════════════════════════════════════════════════════

DIRI1_MAX_STATE_FILE_BYTES :: 64 * 1024 * 1024
DIRI1_MAX_CAPSULE_BYTES    :: 256 * 1024
DIRI1_MAX_RESUME_ID_LEN    :: 512

Diri1_Migrated_Project :: struct {
	source_id: string,
	name:      string,
	path:      string,
	pinned:    bool, // shown in 1.0's sidebar even without sessions
}

Diri1_Migrated_Session :: struct {
	source_id:         string,         // Stable Diri 1.0 session ID (for idempotent dedup!)
	project_source_id: string,
	project_name:      string,
	project_path:      string,
	title:             string,
	cwd:               string,
	agent:             Tui_Agent_Kind, // Mapped to Diri 2.0's 22-agent enum!
	resume_id:         string,         // Native CLI resume token/UUID/path if known (Claude/Codex/Pi/OpenCode/Gemini)
	archived:          bool,
	updated_unix:      i64,
	pinned:            bool, // pinned in 1.0's sidebar
	// diri1_rows.odin / diri1_launch.odin
	parent:            string,
	host:              string, // ssh destination, for a session on another machine
	archived_unix:     i64,
	titled:            bool,   // the title is one 1.0 showed, not the agent's name
	launch:            D1_Launch,
	// diri1_earlier.odin
	created_unix:      i64,
	was_closed:        bool, // closed in an earlier Odin that kept no list
	not_run:           bool, // came from Odin and 1.0 hasn't started it since (hand_back.odin)
}

Diri1_Migration_Scan :: struct {
	found_diri1_dir: bool,
	projects:        [dynamic]Diri1_Migrated_Project,
	sessions:        [dynamic]Diri1_Migrated_Session,
	splits:          [dynamic]D1_Split,
	broken:          bool, // state.json didn't parse; this is what could be read
	state_unix:      i64,  // when 1.0 last wrote state.json
	stale:           [dynamic]D1_Stale, // closed in 1.0: not imported (diri1_earlier.odin)
	earlier:         D1_Earlier,
}

// ── Destructors (Zero Memory Leaks) ──────────────────────────────────────────

diri1_project_destroy :: proc(p: ^Diri1_Migrated_Project) {
	if p == nil do return
	delete(p.source_id)
	delete(p.name)
	delete(p.path)
	p^ = {}
}

diri1_session_destroy :: proc(s: ^Diri1_Migrated_Session) {
	if s == nil do return
	delete(s.source_id)
	delete(s.project_source_id)
	delete(s.project_name)
	delete(s.project_path)
	delete(s.title)
	delete(s.cwd)
	delete(s.resume_id)
	delete(s.parent)
	delete(s.host)
	d1_launch_destroy(&s.launch)
	s^ = {}
}

diri1_scan_destroy :: proc(s: ^Diri1_Migration_Scan) {
	if s == nil do return
	for &p in s.projects {
		diri1_project_destroy(&p)
	}
	delete(s.projects)
	for &sess in s.sessions {
		diri1_session_destroy(&sess)
	}
	delete(s.sessions)
	for &sp in s.splits do d1_split_destroy(&sp)
	delete(s.splits)
	d1_earlier_destroy(s)
	s^ = {}
}

// ── Diri 1.0 Agent Kind Mapping (All 22 Canonical Manifests + Legacy Cases) ─

diri1_map_agent_kind :: proc(raw: string) -> (Tui_Agent_Kind, bool) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 do return .Shell, false
	low := strings.to_lower(trimmed, context.temp_allocator)

	switch low {
	case "claude", "claude-code", "claudecode", "claude_code", "cc":
		return .Claude, true
	case "codex", "openai-codex", "openai_codex":
		return .Codex, true
	case "pi", "pi-coding", "pi-agent":
		return .Pi, true
	case "gemini", "gemini-cli", "gemini_cli":
		return .Gemini, true
	case "antigravity", "agy", "antigravity-cli":
		return .Antigravity, true
	case "opencode", "open-code", "open_code":
		return .OpenCode, true
	case "cursor", "cursor-agent", "cursor_agent":
		return .Cursor, true
	case "amp", "sourcegraph-amp", "amp-local":
		return .Amp, true
	case "aider", "aider-chat":
		return .Aider, true
	case "cline", "cline-cli":
		return .Cline, true
	case "copilot", "github-copilot", "ghcs":
		return .Copilot, true
	case "devin", "devin-cli":
		return .Devin, true
	case "droid", "factory-droid", "factory":
		return .Droid, true
	case "grok", "grok-cli", "grok-build":
		return .Grok, true
	case "hermes", "hermes-agent":
		return .Hermes, true
	case "kilo", "kilo-code", "kilocode":
		return .Kilo, true
	case "kimi", "kimi-code", "kimi-cli":
		return .Kimi, true
	case "kiro", "kiro-cli":
		return .Kiro, true
	case "maki":
		return .Maki, true
	case "qoder", "qodercli", "qoder-cli":
		return .Qoder, true
	case "shell", "terminal", "zsh", "bash", "fish", "sh":
		return .Shell, true
	case "generic":
		return .Generic, true
	}

	// Fallback to prefix/basename recognition for custom command strings
	if k, ok := term_identify_agent_from_str(low); ok {
		return k, true
	}
	return .Shell, false
}

diri1_is_note_kind_value :: proc(v: json.Value) -> bool {
	if s, is_s := v.(json.String); is_s {
		return strings.to_lower(strings.trim_space(s), context.temp_allocator) == "note"
	}
	if obj, is_obj := v.(json.Object); is_obj {
		if _, has_note := obj["note"]; has_note do return true
		if av, has_a := obj["agent"]; has_a {
			if aobj, is_ao := av.(json.Object); is_ao {
				id := strings.to_lower(strings.trim_space(json_obj_str(aobj, "id", "")), context.temp_allocator)
				if id == "note" do return true
			}
		}
	}
	return false
}

// Parses Diri 1.0's `AgentKind` wire representation from `diri-proto/src/model.rs`:
//   1. Legacy Swift keyed enum:  {"claudeCode": {}}, {"codex": {}}, {"cursor": {}}, {"gemini": {}}, {"shell": {}}
//   2. Open manifest keyed enum: {"agent": {"id": "opencode"}}
//   3. Generic command enum:     {"generic": {"command": "..."}}
//   4. Direct string:            "claude-code", "pi", etc.
//   5. Future keyed enum:        {"<manifest_id>": {}}
@(private = "file")
diri1_parse_agent_kind_value :: proc(v: json.Value) -> (Tui_Agent_Kind, bool) {
	if s, is_s := v.(json.String); is_s {
		return diri1_map_agent_kind(s)
	}
	obj, is_obj := v.(json.Object)
	if !is_obj || len(obj) == 0 do return .Shell, false

	// Look for exact single-key Swift/Rust keyed enum
	for case_key, payload in obj {
		if case_key == "agent" {
			if pobj, ok := payload.(json.Object); ok {
				id := json_obj_str(pobj, "id", "")
				if len(id) > 0 {
					return diri1_map_agent_kind(id)
				}
			}
			return .Shell, false
		}
		if case_key == "generic" {
			if pobj, ok := payload.(json.Object); ok {
				cmd := strings.trim_space(json_obj_str(pobj, "command", ""))
				if len(cmd) > 0 {
					// Check first token (executable name) in case a known agent was launched via generic
					first_tok := cmd
					if sp := strings.index_any(cmd, " \t"); sp > 0 {
						first_tok = cmd[:sp]
					}
					if slash := strings.last_index_byte(first_tok, '/'); slash >= 0 && slash + 1 < len(first_tok) {
						first_tok = first_tok[slash + 1:]
					}
					if k, ok := diri1_map_agent_kind(first_tok); ok {
						return k, true
					}
				}
			}
			return .Generic, true
		}
		return diri1_map_agent_kind(case_key)
	}
	return .Shell, false
}

// ── Read-Only Helpers ────────────────────────────────────────────────────────

@(private = "file")
diri1_is_dir_ro :: proc(path: string) -> bool {
	if len(path) == 0 do return false
	info, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	return info.type == .Directory
}

@(private = "file")
diri1_is_regular_file_ro :: proc(path: string, max_bytes: i64) -> bool {
	if len(path) == 0 do return false
	info, err := os.stat(path, context.temp_allocator)
	if err != nil do return false
	if info.type != .Regular do return false
	if max_bytes > 0 && info.size > max_bytes do return false
	return true
}

@(private = "file")
diri1_path_basename :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/")
	if len(trimmed) == 0 do return ""
	if idx := strings.last_index_byte(trimmed, '/'); idx >= 0 && idx + 1 < len(trimmed) {
		return trimmed[idx + 1:]
	}
	return trimmed
}

@(private = "file")
diri1_is_safe_path_component :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 200 do return false
	if s == "." || s == ".." do return false
	for i := 0; i < len(s); i += 1 {
		b := s[i]
		if b == '/' || b == '\\' || b == 0 || b < 0x20 || b == 0x7F {
			return false
		}
	}
	return true
}

// Normalizes Diri 1.0 DateMillis (milliseconds since 1970 as float or int) -> Unix seconds.
diri1_timestamp_to_unix_sec :: proc(obj: json.Object, keys: []string) -> i64 {
	for key in keys {
		v, ok := obj[key]
		if !ok do continue
		raw: i64 = 0
		if n, is_i := v.(json.Integer); is_i {
			raw = i64(n)
		} else if f, is_f := v.(json.Float); is_f {
			raw = i64(f)
		} else {
			continue
		}
		if raw <= 0 do continue
		// Milliseconds since epoch (>= ~2001-09-09 in ms = 1_000_000_000_000)
		if raw >= 1_000_000_000_000 {
			return raw / 1000
		}
		return raw
	}
	return 0
}

@(private = "file")
diri1_obj_first_str :: proc(obj: json.Object, keys: []string) -> string {
	for key in keys {
		s := json_obj_str(obj, key, "")
		if len(s) > 0 do return s
	}
	return ""
}

// {"status":{"exited":{"_0":{"reason":"external"}}}}: 1.0 writes it for a session it took in from
// Odin, and another status once the session has run there.
d1_ended_outside :: proc(obj: json.Object) -> bool {
	st, _ := obj["status"].(json.Object)
	ex, _ := st["exited"].(json.Object)
	info, _ := ex["_0"].(json.Object)
	return json_obj_str(info, "reason", "") == "external"
}

// Checks whether a Diri 1.0 SessionRecord JSON object represents an archived/deleted session.
diri1_session_is_archived :: proc(obj: json.Object) -> bool {
	if json_obj_bool(obj, "archived", false) || json_obj_bool(obj, "deleted", false) {
		return true
	}
	// Diri 1.0 canonical field: `archivedAt: DateMillis | null`
	for key in ([?]string{"archivedAt", "archived_at"}) {
		if av, ok := obj[key]; ok {
			switch val in av {
			case json.Null:
				// Not archived
			case json.Integer:
				if val > 0 do return true
			case json.Float:
				if val > 0 do return true
			case json.String:
				if len(strings.trim_space(val)) > 0 do return true
			case json.Boolean:
				if val do return true
			case json.Array, json.Object:
				// Ignore unexpected shapes
			}
		}
	}
	// Also check `status: {"exited": {"_0": {"reason": "archived"}}}`
	if sv, ok := obj["status"]; ok {
		if sobj, is_so := sv.(json.Object); is_so {
			if ev, has_ex := sobj["exited"]; has_ex {
				if eobj, is_eo := ev.(json.Object); is_eo {
					if inner, has_0 := eobj["_0"]; has_0 {
						if iobj, is_io := inner.(json.Object); is_io {
							if json_obj_str(iobj, "reason", "") == "archived" {
								return true
							}
						}
					}
					if json_obj_str(eobj, "reason", "") == "archived" {
						return true
					}
				}
			}
		}
	}
	return false
}

// Extracts a resume token from a transcript path when agentSessionID is absent:
//   - Claude: `~/.claude/projects/<slug>/<uuid>.jsonl` -> `<uuid>`
//   - Pi:     `<path>.jsonl` -> `<path>.jsonl` (Pi accepts `--session <path-or-id>`)
@(private = "file")
diri1_resume_id_from_transcript :: proc(agent: Tui_Agent_Kind, transcript_path: string) -> string {
	tp := strings.trim_space(transcript_path)
	if len(tp) == 0 do return ""
	#partial switch agent {
	case .Claude:
		if strings.has_suffix(tp, ".jsonl") {
			base := diri1_path_basename(tp)
			stem := strings.trim_suffix(base, ".jsonl")
			if diri1_is_safe_resume_id(stem, false) {
				return stem
			}
		}
	case .Pi:
		if strings.has_suffix(tp, ".jsonl") && diri1_is_safe_resume_id(tp, true) {
			return tp
		}
	}
	return ""
}

// Sanitize a fallback title (e.g. originatingPrompt) into a single clean line <= 96 bytes.
@(private = "file")
diri1_clean_title :: proc(raw: string, allocator := context.temp_allocator) -> string {
	return d1_one_line(raw, allocator) // diri1_scan_more.odin
}

// Reads `<diri_home>/sessions/<id>/<filename>` strictly read-only to enrich resume_id/transcript_path.
@(private = "file")
diri1_read_capsule_resume_info :: proc(
	diri_home: string,
	session_id: string,
	agent: Tui_Agent_Kind,
	allocator := context.temp_allocator,
) -> (resume_id: string, occurred_sec: i64) {
	if !diri1_is_safe_path_component(session_id) do return "", 0

	// Check `last-activity.json` first (most recent hook report), then `recovery.json`
	files := [2]string{"last-activity.json", "recovery.json"}
	for fname in files {
		fpath := fmt.tprintf("%s/sessions/%s/%s", diri_home, session_id, fname)
		if !diri1_is_regular_file_ro(fpath, DIRI1_MAX_CAPSULE_BYTES) do continue
		data, err := os.read_entire_file_from_path(fpath, context.allocator)
		if err != nil do continue
		val, jerr := json.parse(data)
		delete(data)
		if jerr != .None do continue

		if obj, is_obj := val.(json.Object); is_obj {
			ts := diri1_timestamp_to_unix_sec(obj, {"occurredAtMs", "updatedAt", "createdAt"})
			if ts > occurred_sec do occurred_sec = ts

			if len(resume_id) == 0 {
				sid := diri1_obj_first_str(obj, {"agentSessionID", "agentSessionId", "agent_session_id"})
				if len(sid) > 0 {
					resume_id = strings.clone(sid, allocator)
				} else {
					tp := diri1_obj_first_str(obj, {"transcriptPath", "transcript_path"})
					if derived := diri1_resume_id_from_transcript(agent, tp); len(derived) > 0 {
						resume_id = strings.clone(derived, allocator)
					}
				}
			}
		}
		json.destroy_value(val)
		if len(resume_id) > 0 && occurred_sec > 0 do break
	}
	return resume_id, occurred_sec
}

// ── Main Diri 1.0 Read-Only Scanner ──────────────────────────────────────────

diri1_scan_default :: proc() -> Diri1_Migration_Scan {
	dir := diri1_support_dir_default()
	if len(dir) == 0 do return Diri1_Migration_Scan{}
	agy_db := ""
	if home, hok := os.lookup_env("HOME", context.temp_allocator); hok && len(home) > 0 {
		agy_db = fmt.tprintf("%s/.gemini/antigravity-cli/conversation_summaries.db", strings.trim_right(home, "/"))
	}
	scan := diri1_scan_dir(dir, agy_db)
	p := diri1_prefs_read(os.get_env("HOME", context.temp_allocator), dir)
	d1_scan_pins(&scan, &p) // diri1_scan_more.odin
	d1_earlier_read(&scan, g_d1_earlier, diri_data_dir(context.temp_allocator)) // diri1_earlier.odin
	return scan
}

// Scans a Diri 1.0 state directory (e.g. `~/Library/Application Support/Dirijor` or `~/.diri`)
// 100% READ-ONLY. Never writes, locks, renames, or mutates anything inside `diri_home`.
diri1_scan_dir :: proc(diri_home: string, agy_db_path := "") -> Diri1_Migration_Scan {
	scan := Diri1_Migration_Scan{}
	home_trimmed := strings.trim_right(strings.trim_space(diri_home), "/")
	if len(home_trimmed) == 0 || !diri1_is_dir_ro(home_trimmed) {
		return scan
	}
	scan.found_diri1_dir = true

	// Temporary lookup tables (all keys borrowed from scan.projects / scan.sessions, freed before return)
	proj_by_id := make(map[string]int)
	defer delete(proj_by_id)
	proj_by_path := make(map[string]int)
	defer delete(proj_by_path)
	seen_sessions := make(map[string]bool)
	defer delete(seen_sessions)
	orig_prompts := make(map[string]string)
	defer {
		for _, v in orig_prompts {
			delete(v)
		}
		delete(orig_prompts)
	}
	turn_ts_by_sid := make(map[string]i64)
	defer delete(turn_ts_by_sid)

	add_or_find_project :: proc(
		scan: ^Diri1_Migration_Scan,
		proj_by_id: ^map[string]int,
		proj_by_path: ^map[string]int,
		raw_id, raw_name, raw_path: string,
	) -> int {
		clean_path := strings.trim_right(strings.trim_space(raw_path), "/")
		clean_id := strings.trim_space(raw_id)
		if len(clean_id) == 0 do clean_id = clean_path

		if len(clean_id) > 0 {
			if idx, ok := proj_by_id^[clean_id]; ok do return idx
		}
		if len(clean_path) > 0 {
			if idx, ok := proj_by_path^[clean_path]; ok do return idx
		}
		if len(clean_path) == 0 && len(clean_id) == 0 do return -1

		name := strings.trim_space(raw_name)
		if len(name) == 0 {
			name = diri1_path_basename(clean_path)
		}
		if len(name) == 0 do name = clean_id

		idx := len(scan.projects)
		append(&scan.projects, Diri1_Migrated_Project{
			source_id = strings.clone(clean_id),
			name      = strings.clone(name),
			path      = strings.clone(clean_path),
		})
		if len(scan.projects[idx].source_id) > 0 {
			proj_by_id^[scan.projects[idx].source_id] = idx
		}
		if len(scan.projects[idx].path) > 0 {
			proj_by_path^[scan.projects[idx].path] = idx
		}
		return idx
	}

	// 1. Parse authoritative `<diri_home>/state.json` (read-only!)
	cfg := d1_config_read(home_trimmed) // diri1_scan_more.odin
	remote_projects := make(map[string]Diri1_Migrated_Project, 16, context.temp_allocator)
	state_unix: i64
	if fi, ferr := os.stat(fmt.tprintf("%s/state.json", home_trimmed), context.temp_allocator); ferr == nil do state_unix = time.to_unix_seconds(fi.modification_time)
	scan.state_unix = state_unix
	{
		{
			{
				root, is_obj, broken := d1_state_read(home_trimmed)
				scan.broken = broken
				if is_obj {
					d1_splits_read(root, &scan.splits)
					// 1a. Parse `projects`
					if pv, has_p := root["projects"]; has_p {
						if parr, is_arr := pv.(json.Array); is_arr {
							for item in parr {
								pobj, is_po := item.(json.Object)
								if !is_po do continue
								pid := diri1_obj_first_str(pobj, {"id", "projectID", "project_id"})
								proot := diri1_obj_first_str(pobj, {"root", "path", "cwd"})
								pname := json_obj_str(pobj, "name", "")
								// A folder on another machine: only its sessions' rows need it.
								if len(strings.trim_space(json_obj_str(pobj, "host", ""))) > 0 {
									remote_projects[pid] = {source_id = pid, name = pname, path = proot}
									continue
								}
								_ = add_or_find_project(&scan, &proj_by_id, &proj_by_path, pid, pname, proot)
							}
						}
					}

					// 1b. Parse `sessions` (`diri_proto::SessionRecord`)
					if sv, has_s := root["sessions"]; has_s {
						if sarr, is_arr := sv.(json.Array); is_arr {
							for item in sarr {
								sobj, is_so := item.(json.Object)
								if !is_so do continue

								sid := diri1_obj_first_str(sobj, {"id", "sessionID", "sessionId", "session_id"})
								if len(sid) == 0 do continue
								if seen_sessions[sid] do continue

								host_id := strings.trim_space(json_obj_str(sobj, "host", ""))
								host_ssh, bad_host := "", ""
								if len(host_id) > 0 {
									host_ssh = cfg.hosts[host_id] or_else host_id // an id 1.0 no longer lists was usually the destination itself
									if !remote_valid_target(host_ssh) do host_ssh, bad_host = "", d1_one_line(host_ssh) // a row that says so
								}
								// Skip non-TUI note entries
								if kv, has_k := sobj["kind"]; has_k && diri1_is_note_kind_value(kv) {
									continue
								}

								// Resolve effective agent kind (`foregroundAgent` overrides `kind`, matching SessionRecord::effective_kind)
								agent := Tui_Agent_Kind.Shell
								has_agent := false
								if kv, has_k := sobj["kind"]; has_k {
									if k, ok := diri1_parse_agent_kind_value(kv); ok {
										agent = k
										has_agent = true
									}
								}
								if !has_agent {
									mid := diri1_obj_first_str(sobj, {"manifestId", "manifest_id", "agent"})
									if k, ok := diri1_map_agent_kind(mid); ok {
										agent = k
										has_agent = true
									}
								}
								// foregroundAgent only changed 1.0's icon: the session stays the shell it is.
								kind_id, kind_cmd := d1_kind_id(sobj["kind"])
								if len(kind_id) == 0 do kind_id = diri1_obj_first_str(sobj, {"manifestId", "manifest_id", "agent"})
								custom := !has_agent && len(kind_id) > 0
								if custom do agent = .Generic

								cwd := strings.trim_right(diri1_obj_first_str(sobj, {"cwd", "worktreePath", "worktree_path"}), "/")
								if agent == .Shell && len(host_id) == 0 { // where the shell was, if that folder is still there
									if tc := strings.trim_right(json_obj_str(sobj, "terminalCwd", ""), "/"); len(tc) > 0 && diri1_is_dir_ro(tc) do cwd = tc
								}
								proj_id := diri1_obj_first_str(sobj, {"projectID", "projectId", "project_id"})
								rproj := remote_projects[proj_id]

								// Match owning project by projectID, then by cwd, else synthesize from cwd
								pidx := -1
								if len(proj_id) > 0 && len(host_id) == 0 {
									if existing, ok := proj_by_id[proj_id]; ok {
										pidx = existing
									}
								}
								if pidx < 0 && len(cwd) > 0 && len(host_id) == 0 {
									if existing, ok := proj_by_path[cwd]; ok {
										pidx = existing
									}
								}
								if pidx < 0 && len(cwd) > 0 && len(host_id) == 0 {
									pidx = add_or_find_project(&scan, &proj_by_id, &proj_by_path, proj_id, "", cwd)
								}
								if len(cwd) == 0 && pidx >= 0 {
									cwd = scan.projects[pidx].path
								}

								proj_src_id := pidx >= 0 ? scan.projects[pidx].source_id : proj_id
								proj_name := pidx >= 0 ? scan.projects[pidx].name : diri1_path_basename(cwd)
								proj_path := pidx >= 0 ? scan.projects[pidx].path : cwd
								if len(host_id) > 0 {
									if len(rproj.path) > 0 do proj_path = rproj.path
									proj_name = len(rproj.name) > 0 ? rproj.name : diri1_path_basename(proj_path)
									if len(cwd) == 0 do cwd = len(rproj.path) > 0 ? rproj.path : (cfg.host_dirs[host_id] or_else "")
								}

								// Title resolution: explicit title -> originatingPrompt -> agent display name
								title_raw := diri1_obj_first_str(sobj, {"title", "name"})
								title_clean := diri1_clean_title(title_raw, context.temp_allocator)
								if json_obj_int(sobj, "titleSource", 1) == 0 do title_clean = "" // 1.0's placeholder
								orig_raw := diri1_obj_first_str(sobj, {"originatingPrompt", "originating_prompt"})
								if len(title_clean) == 0 {
									title_clean = diri1_clean_title(orig_raw, context.temp_allocator)
								}
								titled := len(title_clean) > 0
								resume_for_launch := diri1_obj_first_str(sobj, {"agentSessionID", "agentSessionId", "agent_session_id"})
								launch := d1_launch_for(&cfg, kind_id, custom, host_id, resume_for_launch)
								launch.sid = sid
								launch.bad_host = bad_host
								launch.was = agent == .Generic && !custom ? kind_cmd : ""
								launch.tp = json_obj_str(sobj, "transcriptPath", "")
								if ap, has_ap := sobj["accountProfile"].(json.Object); has_ap && len(host_id) == 0 && json_obj_str(ap, "agent", kind_id) == kind_id {
									launch.cfg = json_obj_str(ap, "configHome", "")
									launch.store = json_obj_str(ap, "loginStore", "")
								}
								if agent == .Pi && len(host_id) == 0 && diri1_is_safe_path_component(sid) do launch.sdir = fmt.tprintf("%s/sessions/%s/provider", home_trimmed, sid)
								if !titled do title_clean = custom ? launch.name : tui_agent_display_name(agent)

								// Resume ID: `agentSessionID` -> `transcriptPath` -> per-session recovery/last-activity capsule
								resume_id := diri1_obj_first_str(sobj, {
									"agentSessionID", "agentSessionId", "agent_session_id",
									"resumeId", "resume_id", "cliSessionId", "cli_session_id",
								})
								if len(resume_id) == 0 {
									tp := diri1_obj_first_str(sobj, {"transcriptPath", "transcript_path"})
									resume_id = diri1_resume_id_from_transcript(agent, tp)
								}
								updated := diri1_timestamp_to_unix_sec(sobj, {"updatedAt", "updated_at", "createdAt", "created_at"})
								last_turn := diri1_timestamp_to_unix_sec(sobj, {"lastTurnCompletedAt", "last_turn_completed_at"})
								if len(resume_id) == 0 {
									cap_rid, cap_ts := diri1_read_capsule_resume_info(home_trimmed, sid, agent, context.temp_allocator)
									if len(cap_rid) > 0 do resume_id = cap_rid
									if cap_ts > updated do updated = cap_ts
								}

								archived := diri1_session_is_archived(sobj)

								sidx := len(scan.sessions)
								append(&scan.sessions, Diri1_Migrated_Session{
									source_id         = strings.clone(sid),
									project_source_id = strings.clone(proj_src_id),
									project_name      = strings.clone(proj_name),
									project_path      = strings.clone(proj_path),
									title             = strings.clone(title_clean),
									cwd               = strings.clone(cwd),
									agent             = agent,
									resume_id         = strings.clone(resume_id),
									archived          = archived,
									updated_unix      = updated,
									pinned            = json_obj_bool(sobj, "pinned", false),
									parent            = strings.clone(json_obj_str(sobj, "parent", "")),
									host              = strings.clone(host_ssh),
									archived_unix     = diri1_timestamp_to_unix_sec(sobj, {"archivedAt", "archived_at"}),
									titled            = titled,
									launch            = d1_launch_clone(launch),
									created_unix      = diri1_timestamp_to_unix_sec(sobj, {"createdAt", "created_at"}),
									not_run           = d1_ended_outside(sobj),
								})
								sid_key := scan.sessions[sidx].source_id
								seen_sessions[sid_key] = true
								if len(orig_raw) > 0 {
									orig_prompts[sid_key] = strings.clone(orig_raw)
								}
								if last_turn > 0 {
									turn_ts_by_sid[sid_key] = last_turn
								}
							}
						}
					}
				}
			}
		}
	}

	// 2. Also scan `<diri_home>/sessions/<id>/recovery.json` (read-only!) for any
	//    unflushed live sessions not yet in `state.json`.
	sessions_dir := fmt.tprintf("%s/sessions", home_trimmed)
	if diri1_is_dir_ro(sessions_dir) {
		if entries, derr := os.read_all_directory_by_path(sessions_dir, context.temp_allocator); derr == nil {
			for ent in entries {
				if ent.type != .Directory do continue
				if !diri1_is_safe_path_component(ent.name) do continue
				if seen_sessions[ent.name] do continue

				cap_path := fmt.tprintf("%s/recovery.json", ent.fullpath)
				if !diri1_is_regular_file_ro(cap_path, DIRI1_MAX_CAPSULE_BYTES) do continue
				data, rerr := os.read_entire_file_from_path(cap_path, context.allocator)
				if rerr != nil do continue
				val, jerr := json.parse(data)
				delete(data)
				if jerr != .None do continue

				if obj, is_obj := val.(json.Object); is_obj {
					sid := diri1_obj_first_str(obj, {"sessionId", "sessionID", "session_id"})
					if len(sid) == 0 do sid = ent.name
					if !seen_sessions[sid] {
						// state.json is the list. A capsule it doesn't name is a closed session's, unless
						// the session started after the file was written or the file couldn't be read.
						if state_unix > 0 && !scan.broken && diri1_timestamp_to_unix_sec(obj, {"createdAt"}) < state_unix {
							cagent, _ := diri1_map_agent_kind(diri1_obj_first_str(obj, {"manifestId", "manifest_id"}))
							crid := diri1_obj_first_str(obj, {"agentSessionID", "agentSessionId", "agent_session_id"})
							if len(crid) == 0 do crid = diri1_resume_id_from_transcript(cagent, diri1_obj_first_str(obj, {"transcriptPath", "transcript_path"}))
							append(&scan.stale, D1_Stale{strings.clone(sid), strings.clone(crid), diri1_timestamp_to_unix_sec(obj, {"updatedAt", "createdAt"})})
							json.destroy_value(val)
							continue
						}
						mid := diri1_obj_first_str(obj, {"manifestId", "manifest_id"})
						agent, known := diri1_map_agent_kind(mid)
						custom := !known && len(mid) > 0
						if custom do agent = .Generic
						cwd := strings.trim_right(json_obj_str(obj, "cwd", ""), "/")
						pidx := -1
						if len(cwd) > 0 {
							pidx = add_or_find_project(&scan, &proj_by_id, &proj_by_path, "", "", cwd)
						}
						proj_src_id := pidx >= 0 ? scan.projects[pidx].source_id : ""
						proj_name := pidx >= 0 ? scan.projects[pidx].name : diri1_path_basename(cwd)
						proj_path := pidx >= 0 ? scan.projects[pidx].path : cwd

						resume_id := diri1_obj_first_str(obj, {"agentSessionID", "agentSessionId", "agent_session_id"})
						if len(resume_id) == 0 {
							tp := diri1_obj_first_str(obj, {"transcriptPath", "transcript_path"})
							resume_id = diri1_resume_id_from_transcript(agent, tp)
						}
						updated := diri1_timestamp_to_unix_sec(obj, {"updatedAt", "createdAt"})
						if len(resume_id) == 0 {
							cap_rid, cap_ts := diri1_read_capsule_resume_info(home_trimmed, sid, agent, context.temp_allocator)
							if len(cap_rid) > 0 do resume_id = cap_rid
							if cap_ts > updated do updated = cap_ts
						}

						launch := d1_launch_for(&cfg, mid, custom, "", resume_id)
						launch.sid = sid
						launch.tp = json_obj_str(obj, "transcriptPath", "")
						if ap, has_ap := obj["accountProfile"].(json.Object); has_ap {
							launch.cfg = json_obj_str(ap, "configHome", "")
							launch.store = json_obj_str(ap, "loginStore", "")
						}
						if agent == .Pi do launch.sdir = fmt.tprintf("%s/sessions/%s/provider", home_trimmed, sid)
						sidx := len(scan.sessions)
						append(&scan.sessions, Diri1_Migrated_Session{
							launch            = d1_launch_clone(launch),
							source_id         = strings.clone(sid),
							project_source_id = strings.clone(proj_src_id),
							project_name      = strings.clone(proj_name),
							project_path      = strings.clone(proj_path),
							title             = strings.clone(custom ? launch.name : tui_agent_display_name(agent)),
							cwd               = strings.clone(cwd),
							agent             = agent,
							resume_id         = strings.clone(resume_id),
							archived          = false,
							updated_unix      = updated,
						})
						seen_sessions[scan.sessions[sidx].source_id] = true
					}
				}
				json.destroy_value(val)
			}
		}
	}

	// Sort sessions newest-first (deterministic tie-break by source_id)
	if len(scan.sessions) > 1 {
		slice.sort_by(scan.sessions[:], proc(a, b: Diri1_Migrated_Session) -> bool {
			if a.updated_unix != b.updated_unix {
				return a.updated_unix > b.updated_unix
			}
			return a.source_id < b.source_id
		})
	}

	// Enrich Antigravity sessions missing resume_id via read-only conversation_summaries.db lookup!
	if len(agy_db_path) > 0 {
		diri1_resolve_antigravity_resume_ids(scan.sessions[:], agy_db_path, &orig_prompts, &turn_ts_by_sid)
	}

	return scan
}

@(private = "file")
cstr_buf_to_string :: proc(buf: []u8) -> string {
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n += 1
	}
	return string(buf[:n])
}

// Pure-Odin 1-to-1 matcher pairing Diri 1.0 Antigravity sessions with their exact
// Antigravity CLI conversation UUID (strict workspace URI + prompt/title + timestamp).
diri1_match_antigravity_sessions :: proc(
	sessions: []Diri1_Migrated_Session,
	convs: []Agy_Conv_Record,
	orig_prompts: ^map[string]string = nil,
	turn_ts_by_sid: ^map[string]i64 = nil,
) -> int {
	if len(sessions) == 0 || len(convs) == 0 do return 0

	Match_Cand :: struct {
		sess_idx: int,
		conv_idx: int,
		score:    int,
		dt_diff:  i64,
	}

	cands := make([dynamic]Match_Cand, 0, len(sessions) * 4, context.temp_allocator)
	for si in 0 ..< len(sessions) {
		s := &sessions[si]
		if s.agent != .Antigravity || len(s.resume_id) > 0 || len(s.host) > 0 do continue
		cwd := strings.trim_right(strings.trim_space(s.cwd), "/")
		if len(cwd) == 0 do continue

		want_uri := fmt.tprintf("\"file://%s\"", cwd)
		title_low := strings.to_lower(strings.trim_space(s.title), context.temp_allocator)
		orig_low := ""
		if orig_prompts != nil {
			if op, ok := orig_prompts^[s.source_id]; ok {
				orig_low = strings.to_lower(strings.trim_space(op), context.temp_allocator)
			}
		}
		target_ts := s.updated_unix
		if turn_ts_by_sid != nil {
			if lts, ok := turn_ts_by_sid^[s.source_id]; ok && lts > 0 {
				target_ts = lts
			}
		}

		// Count how many conversations share this exact workspace URI
		ws_matches := 0
		for ci in 0 ..< len(convs) {
			uris := cstr_buf_to_string(convs[ci].workspace_uris[:])
			if strings.contains(uris, want_uri) {
				ws_matches += 1
			}
		}
		if ws_matches == 0 do continue

		for ci in 0 ..< len(convs) {
			uris := cstr_buf_to_string(convs[ci].workspace_uris[:])
			if !strings.contains(uris, want_uri) do continue

			cid := cstr_buf_to_string(convs[ci].conversation_id[:])
			if !diri1_is_safe_resume_id(cid, false) do continue

			ctitle := strings.to_lower(cstr_buf_to_string(convs[ci].title[:]), context.temp_allocator)
			fuser := strings.to_lower(cstr_buf_to_string(convs[ci].first_user[:]), context.temp_allocator)

			score := 0
			named := false // the first prompt or the title matches, not just a word of it
			if len(orig_low) >= 8 {
				pref := orig_low[:min(len(orig_low), 40)]
				if strings.contains(fuser, pref) {
					named = true
					score += 220
				}
			}
			if len(title_low) >= 8 {
				pref := title_low[:min(len(title_low), 40)]
				if strings.contains(fuser, pref) {
					named = true
					score += 200
				}
			}
			if len(title_low) >= 4 && len(ctitle) > 0 && strings.contains(ctitle, title_low) {
				named = true
				score += 120
			}

			// Word overlap (tokens >= 3 chars) between Diri 1.0 title and agy title / first prompt
			if len(title_low) > 0 {
				i := 0
				for i < len(title_low) {
					for i < len(title_low) && (title_low[i] == ' ' || title_low[i] == '-' || title_low[i] == '_' || title_low[i] == '/') {
						i += 1
					}
					start := i
					for i < len(title_low) && title_low[i] != ' ' && title_low[i] != '-' && title_low[i] != '_' && title_low[i] != '/' {
						i += 1
					}
					tok := title_low[start:i]
					if len(tok) >= 3 && tok != "agy" && tok != "the" && tok != "and" && tok != "for" {
						if len(ctitle) > 0 && strings.contains(ctitle, tok) {
							score += 30
						} else if len(fuser) > 0 && strings.contains(fuser, tok) {
							score += 12
						}
					}
				}
			}

			diff: i64 = 1_000_000_000
			if convs[ci].last_modified_unix > 0 && target_ts > 0 {
				d := convs[ci].last_modified_unix - target_ts
				diff = (d >= 0) ? d : -d
				if diff <= 30 {
					score += 150
				} else if diff <= 300 {
					score += 110
				} else if diff <= 1800 {
					score += 70
				} else if diff <= 7200 {
					score += 35
				} else if diff <= 86400 {
					score += 15
				}
			}

			// Sure or not at all: opening someone else's conversation is worse than a new one.
			if named || diff <= 300 {
				append(&cands, Match_Cand{sess_idx = si, conv_idx = ci, score = score, dt_diff = diff})
			}
		}
	}

	if len(cands) == 0 do return 0

	// Greedy 1-to-1 assignment: highest score first, then smallest timestamp delta!
	slice.sort_by(cands[:], proc(a, b: Match_Cand) -> bool {
		if a.score != b.score do return a.score > b.score
		if a.dt_diff != b.dt_diff do return a.dt_diff < b.dt_diff
		return a.sess_idx < b.sess_idx
	})

	used_sess := make([]bool, len(sessions), context.temp_allocator)
	used_conv := make([]bool, len(convs), context.temp_allocator)
	matched := 0
	for c in cands {
		if used_sess[c.sess_idx] || used_conv[c.conv_idx] do continue
		tie := false // two conversations fit this session equally well: neither
		for o in cands do if o.sess_idx == c.sess_idx && o.conv_idx != c.conv_idx && !used_conv[o.conv_idx] && o.score == c.score do tie = true
		if tie {
			used_sess[c.sess_idx] = true
			continue
		}
		used_sess[c.sess_idx] = true
		used_conv[c.conv_idx] = true
		cid := cstr_buf_to_string(convs[c.conv_idx].conversation_id[:])
		if len(sessions[c.sess_idx].resume_id) > 0 {
			delete(sessions[c.sess_idx].resume_id)
		}
		sessions[c.sess_idx].resume_id = strings.clone(cid)
		matched += 1
	}
	return matched
}

@(private = "file")
diri1_resolve_antigravity_resume_ids :: proc(
	sessions: []Diri1_Migrated_Session,
	agy_db_path: string,
	orig_prompts: ^map[string]string,
	turn_ts_by_sid: ^map[string]i64,
) {
	need := false
	for &s in sessions {
		if s.agent == .Antigravity && len(s.resume_id) == 0 {
			need = true
			break
		}
	}
	if !need do return
	if !diri1_is_regular_file_ro(agy_db_path, 256 * 1024 * 1024) do return

	when ODIN_OS == .Darwin {
		convs := make([]Agy_Conv_Record, 256)
		defer delete(convs)
		db_c := strings.clone_to_cstring(agy_db_path, context.temp_allocator)
		n := int(diri_os_agy_load_conversations(db_c, raw_data(convs), i32(len(convs))))
		if n > 0 {
			_ = diri1_match_antigravity_sessions(sessions, convs[:n], orig_prompts, turn_ts_by_sid)
		}
	}
}

// ── Safe Resume ID Validation & Direct-Exec Argv Builder ─────────────────────

// Strict validation of a native CLI resume token / UUID / session path.
// Rejects empty values, NUL/control/newline bytes, whitespace, shell metacharacters,
// leading '-' flag injection, and '..' path traversal components.
diri1_is_safe_resume_id :: proc(id: string, allow_path := false) -> bool {
	if len(id) == 0 || len(id) > DIRI1_MAX_RESUME_ID_LEN do return false
	// Reject leading '-' to prevent CLI option/flag injection on positional args!
	if id[0] == '-' do return false

	for i := 0; i < len(id); i += 1 {
		b := id[i]
		is_alnum := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
		is_safe_sym := (b == '-' || b == '_' || b == '.' || b == ':')
		if is_alnum || is_safe_sym {
			continue
		}
		if allow_path && b == '/' {
			continue
		}
		return false
	}

	if allow_path {
		// Reject any `..` path traversal segment
		if id == ".." || strings.has_prefix(id, "../") || strings.has_suffix(id, "/..") || strings.contains(id, "/../") {
			return false
		}
	}
	return true
}

// Builds safe, NULL-terminated direct-exec `argv` (NO shell string concatenation!)
// to resume a migrated Diri 1.0 session inside Diri 2.0's own independent PTY
// while leaving Diri 1.0's files, daemon, and live holders completely untouched.
//
// Returns argc (number of populated entries before the trailing nil).
// Dynamic cstrings (resume_id / $SHELL) are allocated via `allocator` (default: temp_allocator).
diri1_build_resume_argv :: proc(
	agent: Tui_Agent_Kind,
	resume_id: string,
	out_argv: ^[6]cstring,
	allocator := context.temp_allocator,
) -> int {
	if out_argv == nil do return 0
	out_argv^ = {}
	if agent == .Shell || agent == .Generic {
		sh, ok := os.lookup_env("SHELL", context.temp_allocator)
		if !ok || len(sh) == 0 || strings.contains_any(sh, "\r\n\x00") {
			sh = "/bin/zsh"
		}
		out_argv[0] = strings.clone_to_cstring(sh, allocator)
		out_argv[1] = "-l"
		return 2
	}
	bin := term_manifest_binary(agent)
	if len(bin) == 0 do return 0
	out_argv[0] = bin
	// diri1_launch.odin: only ever by id. Without one the agent starts fresh.
	args := make([dynamic]string, 0, 4, context.temp_allocator)
	if !d1_resume_args(agent, resume_id, &args) do return 1
	for a, i in args do out_argv[i + 1] = strings.clone_to_cstring(a, allocator)
	return len(args) + 1
}

// ═════════════════════════════════════════════════════════════════════════════
// UNIT TESTS (Isolated Temp Fixtures Only — Zero Memory Leaks!)
// ═════════════════════════════════════════════════════════════════════════════

@(private = "file")
test_diri1_write_fixture :: proc(path: string, content: string) -> bool {
	bytes := transmute([]u8)content
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return diri_atomic_write_file(cpath, raw_data(bytes), i32(len(bytes))) == 0
}

@(private = "file")
test_diri1_mkdir :: proc(path: string) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	_ = diri_posix_mkdir_0700(cpath)
}

@(private = "file")
test_diri1_cleanup_dir :: proc(dir: string) {
	_ = os.remove_all(dir)
}

@(test)
test_diri1_scan_realistic_state_and_capsules :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	root := fmt.tprintf("/tmp/diri1_migrate_test_scan_%d", os.get_pid())
	test_diri1_cleanup_dir(root)
	defer test_diri1_cleanup_dir(root)

	test_diri1_mkdir(root)
	test_diri1_mkdir(fmt.tprintf("%s/sessions", root))
	test_diri1_mkdir(fmt.tprintf("%s/sessions/s_codex_cap", root))
	test_diri1_mkdir(fmt.tprintf("%s/sessions/s_orphan_pi", root))

	// Realistic Diri 1.0 state.json matching `diri-proto/src/model.rs` & `diri-engine/src/registry.rs`
	state_json := `{
  "version": 1,
  "projects": [
    {
      "id": "local:/Users/dev/dirijor",
      "root": "/Users/dev/dirijor",
      "name": "dirijor",
      "pinnedOrder": 0
    },
    {
      "id": "local:/Users/dev/anara",
      "root": "/Users/dev/anara",
      "name": "anara"
    },
    {
      "id": "remote:prod:/srv/app",
      "root": "/srv/app",
      "name": "app",
      "host": "prod"
    }
  ],
  "sessions": [
    {
      "id": "s_claude_1",
      "kind": { "claudeCode": {} },
      "cwd": "/Users/dev/dirijor/.worktrees/v2",
      "projectID": "local:/Users/dev/dirijor",
      "worktreePath": "/Users/dev/dirijor/.worktrees/v2",
      "title": "Metal renderer polish",
      "titleSource": 4,
      "agentSessionID": "550e8400-e29b-41d4-a716-446655440000",
      "status": { "idle": {} },
      "resumability": "resumable",
      "createdAt": 1756218000000.0,
      "updatedAt": 1756218900000.0,
      "pinned": true
    },
    {
      "id": "s_codex_cap",
      "kind": { "codex": {} },
      "cwd": "/Users/dev/anara",
      "projectID": "local:/Users/dev/anara",
      "title": "",
      "originatingPrompt": "Refactor auth middleware\nand add tests",
      "titleSource": 1,
      "status": { "working": {} },
      "resumability": "live",
      "createdAt": 1756217000000.0,
      "updatedAt": 1756218200000.0,
      "pinned": false
    },
    {
      "id": "s_opencode_1",
      "kind": { "agent": { "id": "opencode" } },
      "cwd": "/Users/dev/anara",
      "projectID": "local:/Users/dev/anara",
      "title": "OpenCode session",
      "titleSource": 2,
      "agentSessionID": "ses_9f8e7d6c",
      "status": { "idle": {} },
      "resumability": "resumable",
      "createdAt": 1756216000000.0,
      "updatedAt": 1756218500000.0,
      "pinned": false
    },
    {
      "id": "s_shell_fg_gemini",
      "kind": { "shell": {} },
      "foregroundAgent": { "gemini": {} },
      "cwd": "/Users/dev/dirijor",
      "projectID": "local:/Users/dev/dirijor",
      "title": "Gemini in shell",
      "titleSource": 5,
      "agentSessionID": "gem-session-42",
      "status": { "idle": {} },
      "resumability": "resumable",
      "createdAt": 1756215000000.0,
      "updatedAt": 1756218100000.0,
      "pinned": false
    },
    {
      "id": "s_archived_1",
      "kind": { "claudeCode": {} },
      "cwd": "/Users/dev/dirijor",
      "projectID": "local:/Users/dev/dirijor",
      "title": "Old archived task",
      "titleSource": 2,
      "agentSessionID": "11111111-2222-3333-4444-555555555555",
      "status": { "exited": { "_0": { "reason": "archived" } } },
      "resumability": "resumable",
      "createdAt": 1756200000000.0,
      "updatedAt": 1756200500000.0,
      "archivedAt": 1756200500000.0,
      "pinned": false
    },
    {
      "id": "s_note_skip",
      "kind": { "agent": { "id": "note" } },
      "cwd": "/Users/dev/dirijor",
      "projectID": "local:/Users/dev/dirijor",
      "title": "Scratchpad note",
      "titleSource": 4,
      "status": { "idle": {} },
      "resumability": "notResumable",
      "createdAt": 1756218800000.0,
      "updatedAt": 1756218800000.0,
      "pinned": false
    },
    {
      "id": "s_remote_skip",
      "kind": { "claudeCode": {} },
      "cwd": "/srv/app",
      "projectID": "remote:prod:/srv/app",
      "title": "Remote prod box",
      "titleSource": 2,
      "status": { "idle": {} },
      "resumability": "live",
      "createdAt": 1756219000000.0,
      "updatedAt": 1756219500000.0,
      "pinned": false,
      "host": "prod"
    }
  ]
}`
	testing.expect(t, test_diri1_write_fixture(fmt.tprintf("%s/state.json", root), state_json), "write state.json")

	// Per-session last-activity.json for s_codex_cap (fills in missing agentSessionID!)
	codex_activity := `{"version":1,"kind":"codex-notify","occurredAtMs":1756218600000,"agentSessionID":"codex-thread-9988"}`
	testing.expect(t, test_diri1_write_fixture(fmt.tprintf("%s/sessions/s_codex_cap/last-activity.json", root), codex_activity), "write codex activity")

	// Unflushed recovery capsule for s_orphan_pi (not in state.json yet)
	pi_capsule := `{"version":1,"sessionId":"s_orphan_pi","manifestId":"pi","cwd":"/Users/dev/dirijor","createdAt":4102444800000.0,"transcriptPath":"/Users/dev/.pi/agent/sessions/pi_sess_01.jsonl"}`
	testing.expect(t, test_diri1_write_fixture(fmt.tprintf("%s/sessions/s_orphan_pi/recovery.json", root), pi_capsule), "write pi capsule")

	scan := diri1_scan_dir(root)
	defer diri1_scan_destroy(&scan)

	testing.expect_value(t, scan.found_diri1_dir, true)
	testing.expect_value(t, len(scan.projects), 2) // remote project skipped!
	testing.expect_value(t, scan.projects[0].name, "dirijor")
	testing.expect_value(t, scan.projects[0].path, "/Users/dev/dirijor")
	testing.expect_value(t, scan.projects[1].name, "anara")

	// Everything but the note. A session on another machine keeps its ssh destination.
	testing.expect_value(t, len(scan.sessions), 7)
	testing.expect_value(t, scan.sessions[1].source_id, "s_remote_skip")
	testing.expect_value(t, scan.sessions[1].host, "prod")
	testing.expect_value(t, scan.sessions[1].cwd, "/srv/app")

	// Verify newest-first sorting & exact field extraction
	testing.expect_value(t, scan.sessions[2].source_id, "s_claude_1")
	testing.expect_value(t, scan.sessions[2].agent, Tui_Agent_Kind.Claude)
	testing.expect_value(t, scan.sessions[2].cwd, "/Users/dev/dirijor/.worktrees/v2")
	testing.expect_value(t, scan.sessions[2].project_name, "dirijor")
	testing.expect_value(t, scan.sessions[2].project_path, "/Users/dev/dirijor")
	testing.expect_value(t, scan.sessions[2].title, "Metal renderer polish")
	testing.expect_value(t, scan.sessions[2].resume_id, "550e8400-e29b-41d4-a716-446655440000")
	testing.expect_value(t, scan.sessions[2].archived, false)
	testing.expect_value(t, scan.sessions[2].updated_unix, i64(1756218900))

	// s_codex_cap bumped to 1756218600 via last-activity.json and enriched with codex-thread-9988!
	testing.expect_value(t, scan.sessions[3].source_id, "s_codex_cap")
	testing.expect_value(t, scan.sessions[3].agent, Tui_Agent_Kind.Codex)
	testing.expect_value(t, scan.sessions[3].title, "Refactor auth middleware and add tests")
	testing.expect_value(t, scan.sessions[3].resume_id, "codex-thread-9988")
	testing.expect_value(t, scan.sessions[3].updated_unix, i64(1756218600))

	// s_opencode_1
	testing.expect_value(t, scan.sessions[4].source_id, "s_opencode_1")
	testing.expect_value(t, scan.sessions[4].agent, Tui_Agent_Kind.OpenCode)
	testing.expect_value(t, scan.sessions[4].resume_id, "ses_9f8e7d6c")

	// s_orphan_pi started after state.json was written: from recovery.json, with transcriptPath resume
	testing.expect_value(t, scan.sessions[0].source_id, "s_orphan_pi")
	testing.expect_value(t, scan.sessions[0].agent, Tui_Agent_Kind.Pi)
	testing.expect_value(t, scan.sessions[0].resume_id, "/Users/dev/.pi/agent/sessions/pi_sess_01.jsonl")

	// A shell an agent was typed into is still a shell
	testing.expect_value(t, scan.sessions[5].source_id, "s_shell_fg_gemini")
	testing.expect_value(t, scan.sessions[5].agent, Tui_Agent_Kind.Shell)
	testing.expect_value(t, scan.sessions[5].resume_id, "gem-session-42")

	// s_archived_1 properly flagged archived!
	testing.expect_value(t, scan.sessions[6].source_id, "s_archived_1")
	testing.expect_value(t, scan.sessions[6].archived, true)
}

@(test)
test_diri1_all_22_agent_mappings :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	Case :: struct {
		input: string,
		want:  Tui_Agent_Kind,
	}
	cases := [?]Case{
		{"claude", .Claude},
		{"claude-code", .Claude},
		{"claudeCode", .Claude},
		{"codex", .Codex},
		{"openai-codex", .Codex},
		{"pi", .Pi},
		{"gemini", .Gemini},
		{"gemini-cli", .Gemini},
		{"antigravity", .Antigravity},
		{"agy", .Antigravity},
		{"opencode", .OpenCode},
		{"open-code", .OpenCode},
		{"cursor", .Cursor},
		{"cursor-agent", .Cursor},
		{"amp", .Amp},
		{"aider", .Aider},
		{"cline", .Cline},
		{"copilot", .Copilot},
		{"devin", .Devin},
		{"droid", .Droid},
		{"grok", .Grok},
		{"hermes", .Hermes},
		{"kilo", .Kilo},
		{"kimi", .Kimi},
		{"kiro", .Kiro},
		{"kiro-cli", .Kiro},
		{"maki", .Maki},
		{"qoder", .Qoder},
		{"qodercli", .Qoder},
		{"shell", .Shell},
		{"terminal", .Shell},
		{"generic", .Generic},
	}

	for c in cases {
		got, ok := diri1_map_agent_kind(c.input)
		testing.expect(t, ok, fmt.tprintf("expected mapping for %s", c.input))
		testing.expect_value(t, got, c.want)
	}
}

@(test)
test_diri1_readonly_non_destructive_guarantee :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	root := fmt.tprintf("/tmp/diri1_migrate_test_ro_%d", os.get_pid())
	test_diri1_cleanup_dir(root)
	defer test_diri1_cleanup_dir(root)

	test_diri1_mkdir(root)
	test_diri1_mkdir(fmt.tprintf("%s/sessions", root))
	test_diri1_mkdir(fmt.tprintf("%s/sessions/s_ro_1", root))

	state_path := fmt.tprintf("%s/state.json", root)
	cap_path := fmt.tprintf("%s/sessions/s_ro_1/recovery.json", root)
	state_body := `{"version":1,"projects":[{"id":"p1","root":"/Users/dev/proj","name":"proj"}],"sessions":[{"id":"s_ro_1","kind":{"claudeCode":{}},"cwd":"/Users/dev/proj","projectID":"p1","title":"Keep untouched","updatedAt":1756219000000}]}`
	cap_body := `{"version":1,"sessionId":"s_ro_1","manifestId":"claude-code","cwd":"/Users/dev/proj","createdAt":1756219000000,"agentSessionID":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}`

	testing.expect(t, test_diri1_write_fixture(state_path, state_body), "write fixture state.json")
	testing.expect(t, test_diri1_write_fixture(cap_path, cap_body), "write fixture recovery.json")

	// Snapshot exact contents, mtimes, and directory entry counts BEFORE scan
	st_before, err1 := os.stat(state_path, context.temp_allocator)
	testing.expect(t, err1 == nil, "stat state before")
	cap_before, err2 := os.stat(cap_path, context.temp_allocator)
	testing.expect(t, err2 == nil, "stat cap before")
	root_entries_before, err3 := os.read_all_directory_by_path(root, context.temp_allocator)
	testing.expect(t, err3 == nil, "readdir root before")

	// Run scan twice
	scan1 := diri1_scan_dir(root)
	testing.expect_value(t, len(scan1.sessions), 1)
	testing.expect_value(t, scan1.sessions[0].resume_id, "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
	diri1_scan_destroy(&scan1)

	scan2 := diri1_scan_dir(root)
	diri1_scan_destroy(&scan2)

	// Verify 100% byte-for-byte & mtime & entry-count invariance (no .lock / .tmp / .corrupt files created!)
	st_after, err4 := os.stat(state_path, context.temp_allocator)
	testing.expect(t, err4 == nil, "stat state after")
	cap_after, err5 := os.stat(cap_path, context.temp_allocator)
	testing.expect(t, err5 == nil, "stat cap after")
	root_entries_after, err6 := os.read_all_directory_by_path(root, context.temp_allocator)
	testing.expect(t, err6 == nil, "readdir root after")

	testing.expect_value(t, time.time_to_unix_nano(st_after.modification_time), time.time_to_unix_nano(st_before.modification_time))
	testing.expect_value(t, time.time_to_unix_nano(cap_after.modification_time), time.time_to_unix_nano(cap_before.modification_time))
	testing.expect_value(t, len(root_entries_after), len(root_entries_before))

	after_bytes, rerr := os.read_entire_file_from_path(state_path, context.temp_allocator)
	testing.expect(t, rerr == nil, "read state after")
	testing.expect_value(t, string(after_bytes), state_body)

	// Corrupt state.json must NEVER be quarantined, renamed, or deleted; recovery capsule still scans cleanly!
	corrupt_root := fmt.tprintf("/tmp/diri1_migrate_test_corrupt_%d", os.get_pid())
	test_diri1_cleanup_dir(corrupt_root)
	defer test_diri1_cleanup_dir(corrupt_root)
	test_diri1_mkdir(corrupt_root)
	test_diri1_mkdir(fmt.tprintf("%s/sessions", corrupt_root))
	test_diri1_mkdir(fmt.tprintf("%s/sessions/s_c1", corrupt_root))
	corrupt_state := fmt.tprintf("%s/state.json", corrupt_root)
	testing.expect(t, test_diri1_write_fixture(corrupt_state, "{ truncated json"), "write corrupt state")
	testing.expect(t, test_diri1_write_fixture(
		fmt.tprintf("%s/sessions/s_c1/recovery.json", corrupt_root),
		`{"version":1,"sessionId":"s_c1","manifestId":"claude-code","cwd":"/Users/dev/proj","createdAt":1756219100000,"transcriptPath":"/Users/dev/.claude/projects/-Users-dev-proj/99999999-8888-7777-6666-555555555555.jsonl"}`,
	), "write capsule")

	cscan := diri1_scan_dir(corrupt_root)
	defer diri1_scan_destroy(&cscan)
	testing.expect_value(t, cscan.found_diri1_dir, true)
	testing.expect_value(t, len(cscan.sessions), 1)
	testing.expect_value(t, cscan.sessions[0].agent, Tui_Agent_Kind.Claude)
	testing.expect_value(t, cscan.sessions[0].resume_id, "99999999-8888-7777-6666-555555555555")
	corrupt_after, cerr := os.read_entire_file_from_path(corrupt_state, context.temp_allocator)
	testing.expect(t, cerr == nil, "corrupt state.json must remain untouched")
	testing.expect_value(t, string(corrupt_after), "{ truncated json")
}

@(test)
test_diri1_build_resume_argv_and_injection_safety :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	argv: [6]cstring

	// 1. Claude with & without resume_id
	n := diri1_build_resume_argv(.Claude, "550e8400-e29b-41d4-a716-446655440000", &argv)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(argv[0]), "claude")
	testing.expect_value(t, string(argv[1]), "--resume")
	testing.expect_value(t, string(argv[2]), "550e8400-e29b-41d4-a716-446655440000")
	testing.expect(t, argv[3] == nil, "argv must be nil-terminated")

	n = diri1_build_resume_argv(.Claude, "", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "claude")
	testing.expect(t, argv[1] == nil, "bare claude nil-terminated")

	// 2. Codex with & without resume_id
	n = diri1_build_resume_argv(.Codex, "codex-thread-9988", &argv)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(argv[0]), "codex")
	testing.expect_value(t, string(argv[1]), "resume")
	testing.expect_value(t, string(argv[2]), "codex-thread-9988")

	n = diri1_build_resume_argv(.Codex, "", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "codex")

	// 3. Pi with UUID, with .jsonl path, and without resume_id
	n = diri1_build_resume_argv(.Pi, "/Users/dev/.pi/agent/sessions/abc.jsonl", &argv)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(argv[0]), "pi")
	testing.expect_value(t, string(argv[1]), "--session")
	testing.expect_value(t, string(argv[2]), "/Users/dev/.pi/agent/sessions/abc.jsonl")

	n = diri1_build_resume_argv(.Pi, "", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "pi")

	// 4. OpenCode with & without resume_id
	n = diri1_build_resume_argv(.OpenCode, "ses_3a9f8c21", &argv)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(argv[0]), "opencode")
	testing.expect_value(t, string(argv[1]), "-s")
	testing.expect_value(t, string(argv[2]), "ses_3a9f8c21")

	n = diri1_build_resume_argv(.OpenCode, "", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "opencode")

	// 5. Gemini with & without resume_id
	n = diri1_build_resume_argv(.Gemini, "gem-uuid-77", &argv)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(argv[0]), "gemini")
	testing.expect_value(t, string(argv[1]), "--resume")
	testing.expect_value(t, string(argv[2]), "gem-uuid-77")

	n = diri1_build_resume_argv(.Gemini, "", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "gemini")

	// 6. Other TUI agents use canonical manifest binary
	n = diri1_build_resume_argv(.Cursor, "cursor-chat-1", &argv)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, string(argv[1]), "--resume")
	testing.expect_value(t, string(argv[0]), "cursor-agent")

	n = diri1_build_resume_argv(.Antigravity, "", &argv) // never "the last one"
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "agy")

	n = diri1_build_resume_argv(.Kiro, "", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "kiro-cli")

	// 7. Shell uses login shell ($SHELL -l)
	n = diri1_build_resume_argv(.Shell, "", &argv)
	testing.expect_value(t, n, 2)
	testing.expect(t, len(argv[0]) > 0, "shell binary must be non-empty")
	testing.expect_value(t, string(argv[1]), "-l")
	testing.expect(t, argv[2] == nil, "shell argv nil-terminated")

	// 8. Injection & unsafe resume_id rejection (MUST fall back to bare binary!)
	unsafe_ids := [?]string{
		"--dangerously-skip-permissions",
		"-e",
		"abc\n--flag",
		"abc\rdef",
		"abc\x00def",
		"abc; rm -rf /",
		"abc $(whoami)",
		"foo/bar",
	}
	for bad in unsafe_ids {
		n = diri1_build_resume_argv(.Claude, bad, &argv)
		testing.expect_value(t, n, 1)
		testing.expect_value(t, string(argv[0]), "claude")
		testing.expect(t, argv[1] == nil, "unsafe claude resume_id must be rejected")

		n = diri1_build_resume_argv(.Codex, bad, &argv)
		testing.expect_value(t, n, 1)
		testing.expect_value(t, string(argv[0]), "codex")
	}

	// Pi path traversal rejection
	n = diri1_build_resume_argv(.Pi, "/tmp/../etc/passwd", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "pi")

	n = diri1_build_resume_argv(.Pi, "--eval=bad", &argv)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, string(argv[0]), "pi")
}

@(test)
test_diri1_antigravity_conversation_matching_and_resume_argv :: proc(t: ^testing.T) {
	sessions := [3]Diri1_Migrated_Session{
		{
			source_id    = strings.clone("s_a"),
			title        = strings.clone("we have our own custom fork of cua"),
			cwd          = strings.clone("/Users/giga/fun/dirijor"),
			agent        = .Antigravity,
			updated_unix = 1796217851,
		},
		{
			source_id    = strings.clone("s_b"),
			title        = strings.clone("agy --dangerously-sk ~/f/dirijor"),
			cwd          = strings.clone("/Users/giga/fun/dirijor"),
			agent        = .Antigravity,
			updated_unix = 1796232497,
		},
		{
			source_id    = strings.clone("s_other"),
			title        = strings.clone("usage"),
			cwd          = strings.clone("/Users/giga/fun/dirijor"),
			agent        = .Antigravity,
			updated_unix = 1796000000,
		},
	}
	defer {
		for &s in sessions {
			diri1_session_destroy(&s)
		}
	}

	make_conv :: proc(id, title, uris, first_user: string, lmt: i64) -> Agy_Conv_Record {
		r: Agy_Conv_Record
		copy(r.conversation_id[:len(r.conversation_id) - 1], id)
		copy(r.title[:len(r.title) - 1], title)
		copy(r.workspace_uris[:len(r.workspace_uris) - 1], uris)
		copy(r.first_user[:len(r.first_user) - 1], first_user)
		r.last_modified_unix = lmt
		return r
	}

	convs := [3]Agy_Conv_Record{
		make_conv("db2625bd-c3aa-4d4a-a9be-3bea00201228", "Comparing Custom CUA", `["file:///Users/giga/fun/dirijor"]`, "we have our own custom fork of cua and vercel", 1796217851),
		make_conv("3a893e87-ef26-43cf-b555-4de089aefe6d", "Diri 2.0 Redesign", `["file:///Users/giga/fun/dirijor"]`, "lets build diri 2.0", 1796232497),
		make_conv("3bb4a68e-8035-4023-9655-8944878d9be1", "Usage in Huggy", `["file:///Users/giga/fun/huggy"]`, "usage tracking in huggy", 1796000000),
	}

	matched := diri1_match_antigravity_sessions(sessions[:], convs[:])
	testing.expect_value(t, matched, 2)
	testing.expect_value(t, sessions[0].resume_id, "db2625bd-c3aa-4d4a-a9be-3bea00201228")
	testing.expect_value(t, sessions[1].resume_id, "3a893e87-ef26-43cf-b555-4de089aefe6d")
	// Strict workspace isolation: dirijor session MUST NOT match huggy conversation!
	testing.expect_value(t, sessions[2].resume_id, "")

	// Resume argv with matched UUID -> `agy --conversation <uuid>`
	argv: [6]cstring
	argc := diri1_build_resume_argv(.Antigravity, sessions[0].resume_id, &argv)
	testing.expect_value(t, argc, 3)
	testing.expect_value(t, string(argv[0]), "agy")
	testing.expect_value(t, string(argv[1]), "--conversation")
	testing.expect_value(t, string(argv[2]), "db2625bd-c3aa-4d4a-a9be-3bea00201228")

	// Without one: a new conversation, never `--continue`
	argc2 := diri1_build_resume_argv(.Antigravity, "", &argv)
	testing.expect_value(t, argc2, 1)
	testing.expect_value(t, string(argv[0]), "agy")
}
