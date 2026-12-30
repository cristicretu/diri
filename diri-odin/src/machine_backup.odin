package diri

// Full-machine export & import for moving Diri to another Mac (or another home folder name).
//
// Archive format (`.diri-backup`, magic `DIRIBACKUP1\n`):
//   [12 B]  "DIRIBACKUP1\n"
//   [1  B]  flags (bit 0 = payload is gzip-compressed)
//   [4  B]  manifest JSON byte length (u32 LE)
//   [N  B]  manifest JSON (UTF-8, readable without decompressing the payload)
//   [32 B]  SHA-256 of the uncompressed payload stream
//   [8  B]  payload byte length on disk (u64 LE)
//   [M  B]  payload (gzip of sequential entries):
//             section u8 | path_len u32 LE | path bytes | mode u32 LE | data_len u64 LE | data
//
// What an export captures:
//   - `~/.diri-odin/` (state.json, journal/, terms/, layout.json, notes/, pasted-images/,
//     diff-comments/, hosts.json, remote-sessions.json, themes.json, keybindings.json,
//     agent-defaults.json, agents.json, accounts.json, events.json, mcp-servers.json,
//     mcp-secrets.json, project-style.json, spaces.json, collapsed.json, ui-state.json, prompt-stash.json, …)
//     excluding runtime sockets, logs, locks, crashes, and rebuildable caches (search.sqlite,
//     model-cache.json, text-widths).
//   - Referenced agent CLI transcripts from `~/.claude/projects/`, `~/.codex/sessions/`, and
//     `~/.gemini/antigravity-cli/` (covering active, archived, terminal, and journal history IDs).
//   - Phone pairing files (`phone-access.token`, `phone-devices.json`) from `phone_auth_dir()`.
//   - Lightweight git packs (`mv.Pack`) for worktrees under `~/.diri-odin/worktrees/` (branch,
//     HEAD, unpushed commits bundle, staged/unstaged patches, non-ignored untracked files) so
//     gigabytes of build artifacts / node_modules never bloat the backup.
//
// Home relocation on import (`source_home` -> `target_home`):
//   - Rewrites path-valued JSON strings and object keys (e.g. project-style.json), double-encoded
//     `meta` strings in `terms/index.json`, and JSONL records without altering remote host `cwd`s
//     or historical chat prose.
//   - Relocates Claude project folder names (`~/.claude/projects/<encoded-cwd>/`) using each
//     transcript's own `cwd` first (immune to ambiguous dashes in usernames), with encoded-prefix
//     fallback, and updates `cwd`/`fullPath`/`projectPath` inside Claude/Codex/Gemini files.
//   - Restores or repairs worktrees against the relocated parent repo, or stashes packs under
//     `~/.diri-odin/pending-worktrees/` until the repo is cloned (`--apply-worktrees`).
//
// Security:
//   - Archives and restored sensitive files are written atomically with 0600 permissions;
//     directories are created 0700. Secrets, tokens, and prompts are never logged.
//   - Every archive entry path is validated against traversal (`..`, absolute paths, NUL).

import "core:compress/deflate"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import mv "../move"

BACKUP_MAGIC          :: "DIRIBACKUP1\n"
BACKUP_VERSION        :: 1
BACKUP_FLAG_GZIP      :: u8(0x01)
BACKUP_MAX_UNPACKED   :: 512 << 20 // 512 MiB cap against corrupt/malicious archives
BACKUP_MAX_ENTRY_FILE :: 64 << 20  // 64 MiB per individual file

Backup_Section :: enum u8 {
	End      = 0,
	DState   = 1, // relative to ~/.diri-odin/
	Claude   = 2, // relative to ~/.claude/ (projects/...)
	Codex    = 3, // relative to ~/.codex/ (sessions/...)
	Gemini   = 4, // relative to ~/.gemini/antigravity-cli/
	Phone    = 5, // relative to phone_auth_dir()
	Worktree = 6, // `<name>.dirimove` encoded with mv.encode
}

Backup_Worktree_Meta :: struct {
	name:       string `json:"name"`,
	repo_path:  string `json:"repo_path"`,
	origin_url: string `json:"origin_url"`,
	branch:     string `json:"branch"`,
	head:       string `json:"head"`,
}

Backup_Manifest :: struct {
	version:          int                    `json:"version"`,
	created_at:       i64                    `json:"created_at"`,
	source_home:      string                 `json:"source_home"`,
	source_os:        string                 `json:"source_os"`,
	app_version:      string                 `json:"app_version"`,
	chat_count:       int                    `json:"chat_count"`,
	term_count:       int                    `json:"term_count"`,
	note_count:       int                    `json:"note_count"`,
	schedule_count:   int                    `json:"schedule_count"`,
	transcript_count: int                    `json:"transcript_count"`,
	worktree_count:   int                    `json:"worktree_count"`,
	phone_included:   bool                   `json:"phone_included"`,
	worktrees:        []Backup_Worktree_Meta `json:"worktrees"`,
}

Backup_Entry :: struct {
	section: Backup_Section,
	path:    string,
	mode:    u32,
	data:    []u8,
}

Backup_Export_Opts :: struct {
	home:           string, // "" = $HOME
	data_dir:       string, // "" = <home>/.diri-odin
	phone_dir:      string, // "" = default phone_auth_dir for home
	sock_path:      string, // "" = skip live flush
	no_transcripts: bool,
	no_worktrees:   bool,
	no_phone:       bool,
}

Backup_Import_Opts :: struct {
	from_home: string, // "" = use manifest.source_home
	to_home:   string, // "" = $HOME
	data_dir:  string, // "" = <to_home>/.diri-odin
	phone_dir: string, // "" = default phone_auth_dir for to_home
	sock_path: string, // "" = don't touch live daemon
	force:     bool,
	dry_run:   bool,
}

Backup_Export_Result :: struct {
	manifest:   Backup_Manifest,
	file_count: int,
	bytes:      int,
	err:        string,
}

Backup_Import_Result :: struct {
	manifest:          Backup_Manifest,
	from_home:         string,
	to_home:           string,
	relocated:         bool,
	files_written:     int,
	transcripts_added: int,
	worktrees_restored: int,
	worktrees_repaired: int,
	worktrees_pending: [dynamic]string,
	backup_aside:      string, // path where pre-existing ~/.diri-odin was moved
	err:               string,
}

backup_os_name :: proc() -> string {
	when ODIN_OS == .Darwin  do return "darwin"
	when ODIN_OS == .Linux   do return "linux"
	when ODIN_OS == .Windows do return "windows"
	return "unknown"
}

backup_norm_home :: proc(p: string, allocator := context.temp_allocator) -> string {
	s := path_own(strings.trim_space(p))
	for len(s) > 1 && strings.has_suffix(s, "/") {
		s = s[:len(s) - 1]
	}
	return strings.clone(s, allocator)
}

backup_default_home :: proc(allocator := context.temp_allocator) -> string {
	h := os.get_env("HOME", context.temp_allocator)
	when ODIN_OS == .Windows {
		if len(h) == 0 do h = os.get_env("USERPROFILE", context.temp_allocator)
	}
	return backup_norm_home(h, allocator)
}

backup_default_phone_dir :: proc(home: string, allocator := context.temp_allocator) -> string {
	when ODIN_OS == .Darwin {
		return fmt.aprintf("%s/Library/Application Support/Dirijor", home, allocator = allocator)
	} else {
		return fmt.aprintf("%s/.diri", home, allocator = allocator)
	}
}

backup_safe_rel :: proc(rel: string) -> bool {
	if len(rel) == 0 || len(rel) > 1024 do return false
	if rel[0] == '/' || rel[0] == '\\' do return false
	for b in transmute([]u8)rel {
		if b == 0 || b == '\\' do return false
	}
	rest := rel
	for seg in strings.split_iterator(&rest, "/") {
		if len(seg) == 0 || seg == "." || seg == ".." do return false
	}
	return true
}

backup_mkdirs_0700 :: proc(dir: string) {
	if len(dir) == 0 do return
	d := backup_norm_home(dir, context.temp_allocator)
	parts := strings.split(d, "/", context.temp_allocator)
	cur := ""
	for p, i in parts {
		if i == 0 && len(p) == 0 do continue
		cur = (i == 0 && len(p) > 0 && strings.index_byte(p, ':') >= 0) ? p : fmt.tprintf("%s/%s", cur, p)
		if !os.exists(cur) do _ = diri_posix_mkdir_0700(strings.clone_to_cstring(cur, context.temp_allocator))
	}
}

backup_write_file_private :: proc(path: string, data: []u8) -> bool {
	if slash := strings.last_index_byte(path, '/'); slash > 0 {
		backup_mkdirs_0700(path[:slash])
	}
	if len(data) == 0 {
		empty: [1]u8
		return diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), &empty[0], 0) == 0
	}
	if len(data) > int(max(i32)) do return false
	return diri_atomic_write_file(strings.clone_to_cstring(path, context.temp_allocator), raw_data(data), i32(len(data))) == 0
}

// ── Home-path relocation ─────────────────────────────────────────────────────

// Rewrites `old_home` -> `new_home` only at a path boundary (exact match or followed by `/`),
// plus `file://<old_home>...` and macOS realpath `/private<old_home>...` (returned by proc_pidinfo/git).
// Single-pass, never mangles `/Users/alex` when `old_home` is `/Users/al`.
backup_relocate_path :: proc(s, old_home, new_home: string, allocator := context.temp_allocator) -> (out: string, changed: bool) {
	if len(old_home) == 0 || len(new_home) == 0 || old_home == new_home || len(s) < len(old_home) {
		return s, false
	}
	if s == old_home {
		return strings.clone(new_home, allocator), true
	}
	if strings.has_prefix(s, old_home) && s[len(old_home)] == '/' {
		return strings.concatenate({new_home, s[len(old_home):]}, allocator), true
	}
	if !strings.has_prefix(old_home, "/private/") && strings.has_prefix(s, "/private") {
		rest := s[len("/private"):]
		if rest == old_home {
			return strings.clone(new_home, allocator), true
		}
		if strings.has_prefix(rest, old_home) && rest[len(old_home)] == '/' {
			return strings.concatenate({new_home, rest[len(old_home):]}, allocator), true
		}
	}
	if strings.has_prefix(s, "file://") {
		rest := s[len("file://"):]
		if rest == old_home {
			return strings.concatenate({"file://", new_home}, allocator), true
		}
		if strings.has_prefix(rest, old_home) && rest[len(old_home)] == '/' {
			return strings.concatenate({"file://", new_home, rest[len(old_home):]}, allocator), true
		}
	}
	return s, false
}

Backup_Rewrite_Mode :: enum u8 {
	General,        // standard Diri state JSON/JSONL: rewrites path fields & path object keys
	Remote_Sessions, // remote-sessions.json: rewrites `project` (local Mac), NEVER `cwd` (remote host)
	Terms_Index,    // terms/index.json: also rewrites double-encoded `meta` JSON and resets `boot`
	Transcript,     // Claude/Codex/Gemini JSONL: rewrites `cwd`, `workspace`, `fullPath`, `projectPath`
}

@(private = "file")
backup_is_path_field :: proc(key: string, mode: Backup_Rewrite_Mode) -> bool {
	if mode == .Remote_Sessions {
		return key == "project"
	}
	if mode == .Transcript {
		switch key {
		case "cwd", "workspace", "fullPath", "projectPath", "orig_cwd", "project":
			return true
		}
		return false
	}
	switch key {
	case "path", "cwd", "launch_cwd", "project", "project_path", "folder_path", "g",
	     "store", "workspace", "home", "src", "fullPath", "projectPath",
	     "orig_cwd", "repo", "repo_path", "root", "dir", "command", "file_path", "filePath":
		return true
	}
	return false
}

@(private = "file")
backup_is_path_array_field :: proc(key: string, mode: Backup_Rewrite_Mode) -> bool {
	if mode == .Remote_Sessions || mode == .Transcript do return false
	switch key {
	case "attachments", "atts", "collapsed", "args", "projects":
		return true
	}
	return false
}

@(private = "file")
backup_write_json_val :: proc(sb: ^strings.Builder, v: json.Value, parent_key: string, in_path_arr: bool, in_env: bool, old_home, new_home: string, mode: Backup_Rewrite_Mode) {
	switch x in v {
	case json.Null:
		strings.write_string(sb, "null")
	case json.Boolean:
		strings.write_string(sb, x ? "true" : "false")
	case json.Integer:
		fmt.sbprintf(sb, "%d", x)
	case json.Float:
		fmt.sbprintf(sb, "%g", x)
	case json.String:
		if mode == .Terms_Index && parent_key == "meta" && len(x) > 1 && x[0] == '{' {
			if mv_val, merr := json.parse(transmute([]u8)x, allocator = context.temp_allocator); merr == .None {
				msb := strings.builder_make(context.temp_allocator)
				backup_write_json_val(&msb, mv_val, "", false, false, old_home, new_home, .General)
				json_write_str(sb, strings.to_string(msb))
				return
			}
		}
		if in_path_arr || in_env || backup_is_path_field(parent_key, mode) {
			reloc, _ := backup_relocate_path(x, old_home, new_home, context.temp_allocator)
			json_write_str(sb, reloc)
		} else {
			json_write_str(sb, x)
		}
	case json.Array:
		strings.write_byte(sb, '[')
		pa := backup_is_path_array_field(parent_key, mode)
		for elem, i in x {
			if i > 0 do strings.write_byte(sb, ',')
			backup_write_json_val(sb, elem, "", pa, false, old_home, new_home, mode)
		}
		strings.write_byte(sb, ']')
	case json.Object:
		strings.write_byte(sb, '{')
		first := true
		is_env := parent_key == "env" && mode == .General
		for k, val in x {
			if !first do strings.write_byte(sb, ',')
			first = false
			rk := k
			if mode == .General {
				rk, _ = backup_relocate_path(k, old_home, new_home, context.temp_allocator)
			}
			json_write_str(sb, rk)
			strings.write_byte(sb, ':')
			if mode == .Terms_Index && k == "boot" && len(parent_key) == 0 {
				// Force rebooted=true on the target Mac so restored terminals show the separator
				// and re-spawn with their saved resume ID on first open.
				strings.write_byte(sb, '1')
			} else {
				backup_write_json_val(sb, val, k, false, is_env, old_home, new_home, mode)
			}
		}
		strings.write_byte(sb, '}')
	}
}

// Rewrites a single JSON document. Returns original bytes unchanged if it fails to parse.
backup_rewrite_json_bytes :: proc(data: []u8, old_home, new_home: string, mode: Backup_Rewrite_Mode, allocator := context.temp_allocator) -> []u8 {
	if len(data) == 0 do return data
	need_boot_reset := mode == .Terms_Index
	if !need_boot_reset && (len(old_home) == 0 || len(new_home) == 0 || old_home == new_home) {
		return data
	}
	v, err := json.parse(data, allocator = context.temp_allocator)
	if err != .None do return data
	sb := strings.builder_make(allocator)
	backup_write_json_val(&sb, v, "", false, false, old_home, new_home, mode)
	return transmute([]u8)strings.to_string(sb)
}

// Rewrites a JSONL file line by line (preserving trailing newlines and skipping corrupt torn lines).
backup_rewrite_jsonl_bytes :: proc(data: []u8, old_home, new_home: string, mode: Backup_Rewrite_Mode, allocator := context.temp_allocator) -> []u8 {
	if len(data) == 0 || len(old_home) == 0 || len(new_home) == 0 || old_home == new_home {
		return data
	}
	out := strings.builder_make(allocator)
	rest := string(data)
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line := nl >= 0 ? rest[:nl] : rest
		has_nl := nl >= 0
		rest = nl >= 0 ? rest[nl + 1:] : ""
		trimmed := strings.trim_space(line)
		if len(trimmed) > 0 && trimmed[0] == '{' && strings.contains(trimmed, old_home) {
			if v, err := json.parse(transmute([]u8)trimmed, allocator = context.temp_allocator); err == .None {
				backup_write_json_val(&out, v, "", false, false, old_home, new_home, mode)
			} else {
				strings.write_string(&out, line)
			}
		} else {
			strings.write_string(&out, line)
		}
		if has_nl do strings.write_byte(&out, '\n')
	}
	return transmute([]u8)strings.to_string(out)
}

// Relocates a Claude Code encoded project directory name under `~/.claude/projects/`.
// Prefers deriving the exact target directory from a transcript's own `cwd` (immune to dashes in
// usernames), falling back to replacing the encoded `old_home` prefix at a `-` boundary.
backup_relocate_claude_dir :: proc(enc_dir, sample_cwd, old_home, new_home: string, allocator := context.temp_allocator) -> string {
	if len(old_home) == 0 || len(new_home) == 0 || old_home == new_home {
		return strings.clone(enc_dir, allocator)
	}
	if len(sample_cwd) > 0 {
		if reloc, ok := backup_relocate_path(sample_cwd, old_home, new_home, context.temp_allocator); ok {
			return mv.claude_project_dir(reloc, allocator)
		}
	}
	old_enc := mv.claude_project_dir(old_home, context.temp_allocator)
	new_enc := mv.claude_project_dir(new_home, context.temp_allocator)
	if enc_dir == old_enc {
		return strings.clone(new_enc, allocator)
	}
	if strings.has_prefix(enc_dir, old_enc) && len(enc_dir) > len(old_enc) && enc_dir[len(old_enc)] == '-' {
		return strings.concatenate({new_enc, enc_dir[len(old_enc):]}, allocator)
	}
	return strings.clone(enc_dir, allocator)
}

// Finds the first `"cwd"` string recorded inside a Claude JSONL transcript (for exact dir mapping).
@(private = "file")
backup_extract_first_cwd :: proc(data: []u8, allocator := context.temp_allocator) -> string {
	rest := string(data)
	lines := 0
	for len(rest) > 0 && lines < 32 {
		nl := strings.index_byte(rest, '\n')
		line := strings.trim_space(nl >= 0 ? rest[:nl] : rest)
		rest = nl >= 0 ? rest[nl + 1:] : ""
		lines += 1
		if len(line) == 0 || line[0] != '{' || !strings.contains(line, `"cwd"`) do continue
		if v, err := json.parse(transmute([]u8)line, allocator = context.temp_allocator); err == .None {
			if o, ok := v.(json.Object); ok {
				if c := json_obj_str(o, "cwd", ""); len(c) > 0 do return strings.clone(c, allocator)
			}
		}
	}
	return ""
}

// ── Binary archive encode / decode ───────────────────────────────────────────

@(private = "file")
bk_put_u32 :: proc(out: ^[dynamic]u8, v: u32) {
	append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

@(private = "file")
bk_put_u64 :: proc(out: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 do append(out, u8(v >> (8 * uint(i))))
}

@(private = "file")
bk_get_u32 :: proc(b: []u8, o: int) -> u32 {
	return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24
}

@(private = "file")
bk_get_u64 :: proc(b: []u8, o: int) -> u64 {
	v: u64
	for i in 0 ..< 8 do v |= u64(b[o + i]) << (8 * uint(i))
	return v
}

backup_encode_archive :: proc(manifest: ^Backup_Manifest, entries: []Backup_Entry, allocator := context.allocator) -> (archive: []u8, err: string) {
	raw := make([dynamic]u8, 0, 64 * 1024, context.temp_allocator)
	for e in entries {
		if !backup_safe_rel(e.path) do return nil, fmt.aprintf("Invalid archive path: %s", e.path, allocator = allocator)
		append(&raw, u8(e.section))
		bk_put_u32(&raw, u32(len(e.path)))
		append(&raw, e.path)
		bk_put_u32(&raw, e.mode)
		bk_put_u64(&raw, u64(len(e.data)))
		append(&raw, ..e.data)
	}
	append(&raw, u8(Backup_Section.End))

	digest := hash.hash_bytes(.SHA256, raw[:], context.temp_allocator)
	if len(digest) != 32 do return nil, "Couldn't hash backup payload"

	gz := make([dynamic]u8, 0, len(raw) / 2 + 64, context.temp_allocator)
	if derr := deflate.deflate_gzip_to_dynamic(&gz, raw[:], .Default, context.temp_allocator); derr != nil {
		return nil, "Couldn't compress backup payload"
	}

	mjs, merr := json.marshal(manifest^, allocator = context.temp_allocator)
	if merr != nil do return nil, "Couldn't encode backup manifest"

	out := make([dynamic]u8, 0, len(BACKUP_MAGIC) + 1 + 4 + len(mjs) + 32 + 8 + len(gz), allocator)
	append(&out, BACKUP_MAGIC)
	append(&out, BACKUP_FLAG_GZIP)
	bk_put_u32(&out, u32(len(mjs)))
	append(&out, ..mjs)
	append(&out, ..digest)
	bk_put_u64(&out, u64(len(gz)))
	append(&out, ..gz[:])
	return out[:], ""
}

// Reads only the header and manifest of a `.diri-backup` file (fast preview, no decompression).
backup_inspect_bytes :: proc(data: []u8, allocator := context.allocator) -> (manifest: Backup_Manifest, err: string) {
	if len(data) < len(BACKUP_MAGIC) + 1 + 4 + 32 + 8 || string(data[:len(BACKUP_MAGIC)]) != BACKUP_MAGIC {
		return manifest, "Not a Diri backup file"
	}
	off := len(BACKUP_MAGIC) + 1
	mlen := int(bk_get_u32(data, off))
	off += 4
	if mlen <= 0 || mlen > 4 << 20 || off + mlen + 32 + 8 > len(data) {
		return manifest, "Backup header is truncated or corrupt"
	}
	if json.unmarshal(data[off:off + mlen], &manifest, allocator = allocator) != nil {
		return manifest, "Backup manifest couldn't be read"
	}
	if manifest.version != BACKUP_VERSION {
		return manifest, fmt.aprintf("Unsupported backup version %d", manifest.version, allocator = allocator)
	}
	return manifest, ""
}

backup_inspect_file :: proc(path: string, allocator := context.allocator) -> (manifest: Backup_Manifest, err: string) {
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil do return manifest, "Couldn't read backup file"
	return backup_inspect_bytes(data, allocator)
}

backup_decode_archive :: proc(data: []u8, allocator := context.allocator) -> (manifest: Backup_Manifest, entries: [dynamic]Backup_Entry, err: string) {
	manifest, err = backup_inspect_bytes(data, allocator)
	if len(err) > 0 do return
	flags := data[len(BACKUP_MAGIC)]
	off := len(BACKUP_MAGIC) + 1
	mlen := int(bk_get_u32(data, off))
	off += 4 + mlen
	want_sha := data[off:off + 32]
	off += 32
	plen := bk_get_u64(data, off)
	off += 8
	if plen > u64(len(data) - off) {
		return manifest, nil, "Backup payload is truncated"
	}
	payload_disk := data[off:off + int(plen)]
	raw_buf: [dynamic]u8
	raw: []u8
	if (flags & BACKUP_FLAG_GZIP) != 0 {
		raw_buf = make([dynamic]u8, 0, min(int(plen) * 4, 4 << 20), allocator)
		if ierr := deflate.inflate_gzip_from_bytes(&raw_buf, payload_disk, -1, BACKUP_MAX_UNPACKED, allocator); ierr != nil {
			delete(raw_buf)
			return manifest, nil, "Backup payload is corrupt or too large"
		}
		raw = raw_buf[:]
	} else {
		raw = payload_disk
	}

	got_sha := hash.hash_bytes(.SHA256, raw, context.temp_allocator)
	if len(got_sha) != 32 || !slice.equal(want_sha, got_sha) {
		return manifest, nil, "Backup checksum mismatch — file may be corrupted"
	}

	entries = make([dynamic]Backup_Entry, 0, 64, allocator)
	pos := 0
	for {
		if pos >= len(raw) {
			return manifest, nil, "Backup stream ended unexpectedly"
		}
		sec := Backup_Section(raw[pos])
		pos += 1
		if sec == .End do break
		if pos + 4 > len(raw) do return manifest, nil, "Backup entry header is truncated"
		path_len := int(bk_get_u32(raw, pos))
		pos += 4
		if path_len <= 0 || path_len > 1024 || pos + path_len + 12 > len(raw) {
			return manifest, nil, "Backup entry path is invalid"
		}
		rel := string(raw[pos:pos + path_len])
		pos += path_len
		if !backup_safe_rel(rel) do return manifest, nil, "Backup contains an unsafe path"
		mode := bk_get_u32(raw, pos)
		pos += 4
		dlen := bk_get_u64(raw, pos)
		pos += 8
		if dlen > u64(len(raw) - pos) || dlen > u64(BACKUP_MAX_ENTRY_FILE) {
			return manifest, nil, "Backup entry data is truncated or oversized"
		}
		body := raw[pos:pos + int(dlen)]
		pos += int(dlen)
		append(&entries, Backup_Entry{
			section = sec,
			path    = strings.clone(rel, allocator),
			mode    = mode,
			data    = slice.clone(body, allocator),
		})
	}
	return manifest, entries, ""
}

// ── Export ───────────────────────────────────────────────────────────────────

@(private = "file")
backup_skip_dstate_rel :: proc(rel: string) -> bool {
	// Top-level runtime sockets, logs, caches, crashes, and worktrees (worktrees are packed separately).
	switch rel {
	case "daemon.sock", "daemon.sock.term", "daemon.life", "daemon.log",
	     "worktree-cleanup.log", "mcp-gateway.json", "search.sqlite",
	     "search.sqlite-wal", "search.sqlite-shm", "model-cache.json",
	     "text-widths", "hand-back.json", "analytics.json":
		return true
	}
	if strings.has_prefix(rel, "crashes/") || rel == "crashes" do return true
	if strings.has_prefix(rel, "perf/") || rel == "perf" do return true // this machine's frame logs (perf_recorder.odin)
	if strings.has_prefix(rel, "worktrees/") || rel == "worktrees" do return true
	if strings.has_prefix(rel, "pending-worktrees/") || rel == "pending-worktrees" do return true
	if strings.has_prefix(rel, "go-back/") || rel == "go-back" do return true
	if strings.has_prefix(rel, "desk-verify-") do return true
	if strings.has_suffix(rel, ".sock") || strings.has_suffix(rel, ".lock") || strings.has_suffix(rel, ".pid") do return true
	if strings.contains(rel, ".tmp.") || strings.has_suffix(rel, ".tmp") do return true
	return false
}

@(private = "file")
backup_walk_dir :: proc(root, rel: string, sec: Backup_Section, skip_dstate: bool, out: ^[dynamic]Backup_Entry, depth := 0) {
	if depth > 8 do return
	dir := len(rel) > 0 ? fmt.tprintf("%s/%s", root, rel) : root
	ents, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return
	// Sort names for deterministic archives.
	slice.sort_by(ents, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for e in ents {
		if len(e.name) == 0 || e.name == "." || e.name == ".." || e.name == ".DS_Store" do continue
		r := len(rel) > 0 ? fmt.tprintf("%s/%s", rel, e.name) : e.name
		if skip_dstate && backup_skip_dstate_rel(r) do continue
		full := fmt.tprintf("%s/%s", root, r)
		fi, lerr := os.lstat(full, context.temp_allocator)
		if lerr != nil do continue
		if fi.type == .Symlink do continue // never follow symlinks out of the data dir
		if fi.type == .Directory {
			backup_walk_dir(root, r, sec, skip_dstate, out, depth + 1)
			continue
		}
		if fi.type != .Regular || fi.size > i64(BACKUP_MAX_ENTRY_FILE) do continue
		data, rerr := os.read_entire_file_from_path(full, context.temp_allocator)
		if rerr != nil do continue
		append(out, Backup_Entry{
			section = sec,
			path    = strings.clone(r, context.temp_allocator),
			mode    = 0o600,
			data    = data,
		})
	}
}

@(private = "file")
Backup_Conv_Refs :: struct {
	claude: map[string]string, // sid -> cwd hint
	codex:  map[string]bool,
	gemini: map[string]bool,
	chats:  int,
	terms:  int,
	notes:  int,
	scheds: int,
}

@(private = "file")
backup_collect_refs :: proc(data_dir: string, refs: ^Backup_Conv_Refs) {
	// 1. state.json
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/state.json", data_dir), context.temp_allocator); err == nil {
		if v, perr := json.parse(data, allocator = context.temp_allocator); perr == .None {
			if root, ok := v.(json.Object); ok {
				if arr, aok := root["threads"].(json.Array); aok {
					refs.chats = len(arr)
					for e in arr {
						o := e.(json.Object) or_continue
						cwd := json_obj_str(o, "cwd", "")
						if s := json_obj_str(o, "claude_sid", ""); mv.conv_id_ok(s) do refs.claude[strings.clone(s, context.temp_allocator)] = strings.clone(cwd, context.temp_allocator)
						if s := json_obj_str(o, "codex_sid", ""); mv.conv_id_ok(s) do refs.codex[strings.clone(s, context.temp_allocator)] = true
						if s := json_obj_str(o, "gemini_sid", ""); mv.conv_id_ok(s) do refs.gemini[strings.clone(s, context.temp_allocator)] = true
					}
				}
			}
		}
	}
	// 2. journal/threads.jsonl (includes closed/archived historical conversations!)
	// Tracks per-thread cwd from `u` records so subsequent `s` (sid) records get the cwd hint.
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/journal/threads.jsonl", data_dir), context.temp_allocator); err == nil {
		th_cwd := make(map[string]string, 32, context.temp_allocator)
		rest := string(data)
		for line in strings.split_lines_iterator(&rest) {
			t := strings.trim_space(line)
			if len(t) == 0 || t[0] != '{' do continue
			if v, perr := json.parse(transmute([]u8)t, allocator = context.temp_allocator); perr == .None {
				o := v.(json.Object) or_continue
				th := json_obj_str(o, "th", "")
				cwd := json_obj_str(o, "cwd", "")
				if len(th) > 0 && len(cwd) > 0 do th_cwd[strings.clone(th, context.temp_allocator)] = strings.clone(cwd, context.temp_allocator)
				if len(cwd) == 0 && len(th) > 0 do cwd = th_cwd[th]
				if s := json_obj_str(o, "claude_sid", ""); mv.conv_id_ok(s) {
					if !(s in refs.claude) do refs.claude[strings.clone(s, context.temp_allocator)] = strings.clone(cwd, context.temp_allocator)
				}
				if s := json_obj_str(o, "codex_sid", ""); mv.conv_id_ok(s) do refs.codex[strings.clone(s, context.temp_allocator)] = true
				if s := json_obj_str(o, "gemini_sid", ""); mv.conv_id_ok(s) do refs.gemini[strings.clone(s, context.temp_allocator)] = true
				// Journal `s` records: {"r":"s","th":...,"p":"claude|codex|gemini","sid":"..."}
				p := json_obj_str(o, "p", "")
				if len(p) == 0 do p = json_obj_str(o, "provider", "")
				if len(p) > 0 && (json_obj_str(o, "r", "") == "s" || len(json_obj_str(o, "sid", "")) > 0) {
					sid := json_obj_str(o, "sid", "")
					if mv.conv_id_ok(sid) {
						switch p {
						case "claude":
							if !(sid in refs.claude) do refs.claude[strings.clone(sid, context.temp_allocator)] = strings.clone(cwd, context.temp_allocator)
						case "codex":  refs.codex[strings.clone(sid, context.temp_allocator)] = true
						case "gemini": refs.gemini[strings.clone(sid, context.temp_allocator)] = true
						}
					}
				}
			}
		}
	}
	// 3. terms/index.json
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/terms/index.json", data_dir), context.temp_allocator); err == nil {
		if v, perr := json.parse(data, allocator = context.temp_allocator); perr == .None {
			if root, ok := v.(json.Object); ok {
				if arr, aok := root["terms"].(json.Array); aok {
					for e in arr {
						o := e.(json.Object) or_continue
						if json_obj_bool(o, "closed", false) || json_obj_bool(o, "ended", false) do continue
						refs.terms += 1
						ag := strings.to_lower(json_obj_str(o, "agent", ""), context.temp_allocator)
						res := json_obj_str(o, "resume", "")
						cwd := json_obj_str(o, "cwd", "")
						if !mv.conv_id_ok(res) do continue
						if strings.contains(ag, "claude") {
							refs.claude[strings.clone(res, context.temp_allocator)] = strings.clone(cwd, context.temp_allocator)
						} else if strings.contains(ag, "codex") {
							refs.codex[strings.clone(res, context.temp_allocator)] = true
						} else if strings.contains(ag, "gemini") || strings.contains(ag, "antigravity") {
							refs.gemini[strings.clone(res, context.temp_allocator)] = true
						}
					}
				}
			}
		}
	}
	// 4. layout.json (lazy terminals not yet in terms/index.json)
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/layout.json", data_dir), context.temp_allocator); err == nil {
		if v, perr := json.parse(data, allocator = context.temp_allocator); perr == .None {
			scan_val :: proc(v: json.Value, refs: ^Backup_Conv_Refs) {
				switch x in v {
				case json.Object:
					if json_obj_str(x, "k", "") == "term" {
						ag := strings.to_lower(json_obj_str(x, "agent", ""), context.temp_allocator)
						res := json_obj_str(x, "resume", "")
						cwd := json_obj_str(x, "cwd", "")
						if mv.conv_id_ok(res) {
							if strings.contains(ag, "claude") do refs.claude[strings.clone(res, context.temp_allocator)] = strings.clone(cwd, context.temp_allocator)
							else if strings.contains(ag, "codex") do refs.codex[strings.clone(res, context.temp_allocator)] = true
							else if strings.contains(ag, "gemini") do refs.gemini[strings.clone(res, context.temp_allocator)] = true
						}
					}
					for _, val in x do scan_val(val, refs)
				case json.Array:
					for e in x do scan_val(e, refs)
				case json.Null, json.Boolean, json.Integer, json.Float, json.String:
				}
			}
			scan_val(v, refs)
		}
	}
	// 5. Count notes & schedules for manifest preview
	if ents, err := os.read_all_directory_by_path(fmt.tprintf("%s/notes", data_dir), context.temp_allocator); err == nil {
		for e in ents do if strings.has_suffix(e.name, ".json") do refs.notes += 1
	}
	if data, err := os.read_entire_file_from_path(fmt.tprintf("%s/journal/schedules.jsonl", data_dir), context.temp_allocator); err == nil {
		sids := make(map[string]bool, 16, context.temp_allocator)
		rest := string(data)
		for line in strings.split_lines_iterator(&rest) {
			t := strings.trim_space(line)
			if len(t) == 0 || t[0] != '{' do continue
			if v, perr := json.parse(transmute([]u8)t, allocator = context.temp_allocator); perr == .None {
				o := v.(json.Object) or_continue
				id := json_obj_str(o, "id", "")
				if len(id) == 0 do continue
				if json_obj_str(o, "t", "") == "d" || json_obj_bool(o, "deleted", false) {
					delete_key(&sids, id)
				} else {
					sids[strings.clone(id, context.temp_allocator)] = true
				}
			}
		}
		refs.scheds = len(sids)
	}
}

@(private = "file")
backup_collect_transcripts :: proc(home: string, refs: ^Backup_Conv_Refs, entries: ^[dynamic]Backup_Entry) -> int {
	added := 0
	seen := make(map[string]bool, 64, context.temp_allocator)

	// Claude Code transcripts: ~/.claude/projects/<enc-dir>/<sid>.jsonl (+ optional <sid>/subagents/*.jsonl)
	claude_root := fmt.tprintf("%s/.claude/projects", home)
	if len(refs.claude) > 0 && os.exists(claude_root) {
		for sid, cwd in refs.claude {
			full, _ := mv.find_transcript("Claude", sid, cwd, home)
			if len(full) == 0 do continue
			prefix := fmt.tprintf("%s/.claude/", home)
			if !strings.has_prefix(full, prefix) do continue
			rel := full[len(prefix):]
			if rel in seen do continue
			if data, err := os.read_entire_file_from_path(full, context.temp_allocator); err == nil && len(data) <= BACKUP_MAX_ENTRY_FILE {
				seen[strings.clone(rel, context.temp_allocator)] = true
				append(entries, Backup_Entry{section = .Claude, path = strings.clone(rel, context.temp_allocator), mode = 0o600, data = data})
				added += 1
				// Include subagent logs under <project>/<sid>/subagents/ if present
				sub_dir := fmt.tprintf("%s/subagents", strings.trim_suffix(full, ".jsonl"))
				if os.exists(sub_dir) {
					sub_rel := fmt.tprintf("%s/subagents", strings.trim_suffix(rel, ".jsonl"))
					backup_walk_dir(fmt.tprintf("%s/.claude", home), sub_rel, .Claude, false, entries)
				}
			}
		}
	}

	// Codex transcripts: ~/.codex/sessions/<y>/<m>/<d>/rollout-...-<sid>.jsonl
	if len(refs.codex) > 0 {
		for sid in refs.codex {
			full, rel := mv.find_transcript("Codex", sid, "", home)
			if len(full) == 0 || len(rel) == 0 do continue
			entry_rel := fmt.tprintf("sessions/%s", rel)
			if entry_rel in seen do continue
			if data, err := os.read_entire_file_from_path(full, context.temp_allocator); err == nil && len(data) <= BACKUP_MAX_ENTRY_FILE {
				seen[strings.clone(entry_rel, context.temp_allocator)] = true
				append(entries, Backup_Entry{section = .Codex, path = strings.clone(entry_rel, context.temp_allocator), mode = 0o600, data = data})
				added += 1
			}
		}
	}

	// Gemini / Antigravity transcripts: ~/.gemini/antigravity-cli/brain/<sid>/... + matching history.jsonl lines
	if len(refs.gemini) > 0 {
		gem_root := fmt.tprintf("%s/.gemini/antigravity-cli", home)
		for sid in refs.gemini {
			tp := fmt.tprintf("%s/brain/%s/.system_generated/logs/transcript.jsonl", gem_root, sid)
			if !os.exists(tp) do continue
			rel := fmt.tprintf("brain/%s/.system_generated/logs/transcript.jsonl", sid)
			if data, err := os.read_entire_file_from_path(tp, context.temp_allocator); err == nil && len(data) <= BACKUP_MAX_ENTRY_FILE {
				append(entries, Backup_Entry{section = .Gemini, path = strings.clone(rel, context.temp_allocator), mode = 0o600, data = data})
				added += 1
			}
		}
		if hdata, err := os.read_entire_file_from_path(fmt.tprintf("%s/history.jsonl", gem_root), context.temp_allocator); err == nil {
			hb := strings.builder_make(context.temp_allocator)
			rest := string(hdata)
			for line in strings.split_lines_iterator(&rest) {
				t := strings.trim_space(line)
				if len(t) == 0 || t[0] != '{' do continue
				if v, perr := json.parse(transmute([]u8)t, allocator = context.temp_allocator); perr == .None {
					o := v.(json.Object) or_continue
					cid := json_obj_str(o, "conversationId", "")
					if cid in refs.gemini {
						strings.write_string(&hb, t)
						strings.write_byte(&hb, '\n')
					}
				}
			}
			if strings.builder_len(hb) > 0 {
				append(entries, Backup_Entry{
					section = .Gemini,
					path    = "history.jsonl",
					mode    = 0o600,
					data    = transmute([]u8)strings.to_string(hb),
				})
			}
		}
	}
	return added
}

// Finds the main git repository root for a linked worktree at `wt_dir`.
@(private = "file")
backup_worktree_parent_repo :: proc(wt_dir, home: string, allocator := context.temp_allocator) -> string {
	st, out, _, err := proc_exec({command = {"git", "-C", wt_dir, "rev-parse", "--git-common-dir"}}, context.temp_allocator)
	if err != nil || !st.exited || st.exit_code != 0 do return ""
	gd := path_own(strings.trim_space(string(out)))
	if len(gd) == 0 do return ""
	if !path_abs(gd) {
		gd = fmt.tprintf("%s/%s", strings.trim_right(wt_dir, "/"), gd)
	}
	gd = strings.trim_right(gd, "/")
	if strings.has_suffix(gd, "/.git") {
		gd = gd[:len(gd) - len("/.git")]
	}
	// On macOS git resolves /var -> /private/var (and /tmp -> /private/tmp); align with `home`
	// so home-path relocation matches cleanly.
	if len(home) > 0 && !strings.has_prefix(home, "/private/") && strings.has_prefix(gd, "/private") {
		trimmed := gd[len("/private"):]
		if trimmed == home || strings.has_prefix(trimmed, strings.concatenate({home, "/"}, context.temp_allocator)) {
			gd = trimmed
		}
	}
	return strings.clone(gd, allocator)
}

@(private = "file")
backup_collect_worktrees :: proc(data_dir, home: string, entries: ^[dynamic]Backup_Entry, metas: ^[dynamic]Backup_Worktree_Meta) {
	wt_root := fmt.tprintf("%s/worktrees", data_dir)
	ents, err := os.read_all_directory_by_path(wt_root, context.temp_allocator)
	if err != nil do return
	slice.sort_by(ents, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for e in ents {
		if e.type != .Directory || !backup_safe_rel(e.name) do continue
		wt_dir := fmt.tprintf("%s/%s", wt_root, e.name)
		repo_path := backup_worktree_parent_repo(wt_dir, home, context.temp_allocator)
		p: mv.Pack
		perr: string
		{
			context.allocator = context.temp_allocator
			p, perr = mv.pack(wt_dir, "Shell", "", home)
		}
		if len(perr) > 0 do continue
		buf := make([dynamic]u8, 0, 8192, context.temp_allocator)
		mv.encode(&buf, nil, &p)
		if len(buf) > BACKUP_MAX_ENTRY_FILE do continue
		append(entries, Backup_Entry{
			section = .Worktree,
			path    = fmt.tprintf("%s.dirimove", e.name),
			mode    = 0o600,
			data    = buf[:],
		})
		append(metas, Backup_Worktree_Meta{
			name       = strings.clone(e.name, context.temp_allocator),
			repo_path  = strings.clone(repo_path, context.temp_allocator),
			origin_url = strings.clone(p.meta.origin_url, context.temp_allocator),
			branch     = strings.clone(p.meta.branch, context.temp_allocator),
			head       = strings.clone(p.meta.head, context.temp_allocator),
		})
	}
}

// Flushes a live daemon and its terminal service before archiving so state.json and .snap files are current.
backup_flush_live_daemon :: proc(sock_path: string) {
	if len(sock_path) == 0 do return
	_ = dterm_request(sock_path, `{"op":"flush"}`, context.temp_allocator)
	_ = dterm_request(dterm_sock_path(sock_path, context.temp_allocator), `{"op":"term_flush"}`, context.temp_allocator)
}

backup_export :: proc(dst_path: string, opts := Backup_Export_Opts{}, allocator := context.allocator) -> (res: Backup_Export_Result) {
	if len(dst_path) == 0 {
		res.err = "No destination path provided"
		return
	}
	home := len(opts.home) > 0 ? backup_norm_home(opts.home) : backup_default_home()
	if len(home) == 0 {
		res.err = "Couldn't determine home directory"
		return
	}
	data_dir := len(opts.data_dir) > 0 ? backup_norm_home(opts.data_dir) : fmt.tprintf("%s/.diri-odin", home)
	if !os.exists(data_dir) {
		res.err = fmt.aprintf("No Diri data found at %s", data_dir, allocator = allocator)
		return
	}
	phone_dir := len(opts.phone_dir) > 0 ? backup_norm_home(opts.phone_dir) : backup_default_phone_dir(home)

	if len(opts.sock_path) > 0 {
		backup_flush_live_daemon(opts.sock_path)
	}

	entries := make([dynamic]Backup_Entry, 0, 128, context.temp_allocator)
	backup_walk_dir(data_dir, "", .DState, true, &entries)

	refs: Backup_Conv_Refs
	refs.claude = make(map[string]string, 32, context.temp_allocator)
	refs.codex = make(map[string]bool, 32, context.temp_allocator)
	refs.gemini = make(map[string]bool, 16, context.temp_allocator)
	backup_collect_refs(data_dir, &refs)

	t_count := 0
	if !opts.no_transcripts {
		t_count = backup_collect_transcripts(home, &refs, &entries)
	}

	phone_ok := false
	if !opts.no_phone && len(phone_dir) > 0 && os.exists(phone_dir) {
		for fname in ([2]string{"phone-access.token", "phone-devices.json"}) {
			fp := fmt.tprintf("%s/%s", phone_dir, fname)
			if data, rerr := os.read_entire_file_from_path(fp, context.temp_allocator); rerr == nil && len(data) <= 1 << 20 {
				append(&entries, Backup_Entry{section = .Phone, path = fname, mode = 0o600, data = data})
				phone_ok = true
			}
		}
	}

	wt_metas := make([dynamic]Backup_Worktree_Meta, 0, 8, context.temp_allocator)
	if !opts.no_worktrees {
		backup_collect_worktrees(data_dir, home, &entries, &wt_metas)
	}

	manifest := Backup_Manifest{
		version          = BACKUP_VERSION,
		created_at       = time.to_unix_seconds(time.now()),
		source_home      = home,
		source_os        = backup_os_name(),
		app_version      = DEFAULT_APP_VERSION,
		chat_count       = refs.chats,
		term_count       = refs.terms,
		note_count       = refs.notes,
		schedule_count   = refs.scheds,
		transcript_count = t_count,
		worktree_count   = len(wt_metas),
		phone_included   = phone_ok,
		worktrees        = wt_metas[:],
	}

	archive, aerr := backup_encode_archive(&manifest, entries[:], context.temp_allocator)
	if len(aerr) > 0 {
		res.err = strings.clone(aerr, allocator)
		return
	}
	if !backup_write_file_private(dst_path, archive) {
		res.err = fmt.aprintf("Couldn't write backup file %s", dst_path, allocator = allocator)
		return
	}

	// Copy manifest slices to caller allocator.
	res.manifest = manifest
	res.manifest.source_home = strings.clone(manifest.source_home, allocator)
	res.manifest.source_os = strings.clone(manifest.source_os, allocator)
	res.manifest.app_version = strings.clone(manifest.app_version, allocator)
	if len(wt_metas) > 0 {
		out_wts := make([]Backup_Worktree_Meta, len(wt_metas), allocator)
		for w, i in wt_metas {
			out_wts[i] = Backup_Worktree_Meta{
				name       = strings.clone(w.name, allocator),
				repo_path  = strings.clone(w.repo_path, allocator),
				origin_url = strings.clone(w.origin_url, allocator),
				branch     = strings.clone(w.branch, allocator),
				head       = strings.clone(w.head, allocator),
			}
		}
		res.manifest.worktrees = out_wts
	} else {
		res.manifest.worktrees = nil
	}
	res.file_count = len(entries)
	res.bytes = len(archive)
	return
}

// ── Import ───────────────────────────────────────────────────────────────────

@(private = "file")
backup_dstate_rewrite :: proc(rel: string, data: []u8, old_home, new_home: string) -> []u8 {
	switch rel {
	case "remote-sessions.json":
		return backup_rewrite_json_bytes(data, old_home, new_home, .Remote_Sessions)
	case "terms/index.json":
		return backup_rewrite_json_bytes(data, old_home, new_home, .Terms_Index)
	case "state.json", "layout.json", "project-style.json", "spaces.json", "collapsed.json",
	     "accounts.json", "events.json", "mcp-servers.json", "prompt-stash.json",
	     "diri1_rows.json", "worktree-cleanup.json", "moves.json":
		return backup_rewrite_json_bytes(data, old_home, new_home, .General)
	case "journal/threads.jsonl", "journal/schedules.jsonl":
		return backup_rewrite_jsonl_bytes(data, old_home, new_home, .General)
	}
	if strings.has_prefix(rel, "notes/") && strings.has_suffix(rel, ".json") {
		return backup_rewrite_json_bytes(data, old_home, new_home, .General)
	}
	return data
}

@(private = "file")
backup_git_ok :: proc(dir: string, args: ..string) -> bool {
	cmd := make([dynamic]string, 0, len(args) + 3, context.temp_allocator)
	append(&cmd, "git", "-C", dir)
	append(&cmd, ..args)
	st, _, _, err := proc_exec({command = cmd[:]}, context.temp_allocator)
	return err == nil && st.exited && st.exit_code == 0
}

// Restores a single packed worktree into `<data_dir>/worktrees/<meta.name>` against `repo_dir`.
// Returns: ("restored", "repaired", or "pending").
backup_apply_one_worktree :: proc(meta: Backup_Worktree_Meta, pack_bytes: []u8, data_dir, repo_dir: string) -> string {
	wt_dir := fmt.tprintf("%s/worktrees/%s", data_dir, meta.name)
	repo_valid := len(repo_dir) > 0 && os.exists(repo_dir) && backup_git_ok(repo_dir, "rev-parse", "--git-dir")

	// If the worktree already exists on disk (e.g. user rsynced it), repair its git pointers.
	if os.exists(wt_dir) {
		if repo_valid {
			_ = backup_git_ok(repo_dir, "worktree", "repair", wt_dir)
			return "repaired"
		}
		return "pending"
	}
	if !repo_valid do return "pending"

	p: mv.Pack
	has_pack, ok: bool
	{
		context.allocator = context.temp_allocator
		_, _, p, has_pack, ok = mv.decode(pack_bytes)
	}
	if !ok || !has_pack || len(p.meta.head) == 0 do return "pending"

	// Fetch any unpushed commits from the bundle into the repo's object store.
	if len(p.bundle) > 0 {
		bpath := fmt.tprintf("%s/.diri-wt-bundle-%d.bundle", data_dir, os.get_pid())
		if backup_write_file_private(bpath, p.bundle) {
			defer _ = os.remove(bpath)
			_ = backup_git_ok(repo_dir, "fetch", "-q", "--no-tags", bpath, "HEAD")
		}
	}
	// Verify the commit exists in repo_dir before adding worktree.
	if !backup_git_ok(repo_dir, "cat-file", "-e", strings.concatenate({p.meta.head, "^{commit}"}, context.temp_allocator)) {
		return "pending"
	}

	backup_mkdirs_0700(fmt.tprintf("%s/worktrees", data_dir))
	added := false
	if len(p.meta.branch) > 0 {
		// Create/point the branch only if it isn't checked out in another worktree; else detach at HEAD.
		if !backup_git_ok(repo_dir, "show-ref", "--verify", "--quiet", fmt.tprintf("refs/heads/%s", p.meta.branch)) {
			added = backup_git_ok(repo_dir, "worktree", "add", "-b", p.meta.branch, wt_dir, p.meta.head)
		}
	}
	if !added {
		added = backup_git_ok(repo_dir, "worktree", "add", "--detach", wt_dir, p.meta.head)
	}
	if !added do return "pending"

	// Apply staged patch, unstaged patch, and untracked files.
	if len(p.staged) > 0 {
		pp := fmt.tprintf("%s/.diri-wt-staged-%d.patch", data_dir, os.get_pid())
		if backup_write_file_private(pp, p.staged) {
			defer _ = os.remove(pp)
			_ = backup_git_ok(wt_dir, "apply", "--index", "--binary", "--whitespace=nowarn", pp)
		}
	}
	if len(p.unstaged) > 0 {
		pp := fmt.tprintf("%s/.diri-wt-unstaged-%d.patch", data_dir, os.get_pid())
		if backup_write_file_private(pp, p.unstaged) {
			defer _ = os.remove(pp)
			_ = backup_git_ok(wt_dir, "apply", "--binary", "--whitespace=nowarn", pp)
		}
	}
	for f in p.files {
		if !backup_safe_rel(f.path) do continue
		full := fmt.tprintf("%s/%s", wt_dir, f.path)
		if slash := strings.last_index_byte(full, '/'); slash > 0 do _ = os.make_directory_all(full[:slash])
		_ = os.remove(full)
		if f.mode == mv.SYMLINK {
			// Only restore relative symlinks that don't escape via `..`.
			tgt := string(f.data)
			if len(tgt) > 0 && !path_abs(tgt) && !strings.contains(tgt, "..") {
				_ = os.symlink(tgt, full)
			}
			continue
		}
		_ = os.write_entire_file(full, f.data)
		if f.mode & 0o111 != 0 do _ = os.chmod(full, os.Permissions_Default_File + os.Permissions_Execute_All)
	}
	return "restored"
}

@(private = "file")
backup_stash_pending_worktree :: proc(data_dir: string, meta: Backup_Worktree_Meta, pack_bytes: []u8) {
	pdir := fmt.tprintf("%s/pending-worktrees", data_dir)
	backup_mkdirs_0700(pdir)
	_ = backup_write_file_private(fmt.tprintf("%s/%s.dirimove", pdir, meta.name), pack_bytes)
	if js, err := json.marshal(meta, allocator = context.temp_allocator); err == nil {
		_ = backup_write_file_private(fmt.tprintf("%s/%s.json", pdir, meta.name), js)
	}
}

// Re-attempts restoring any stashed pending worktrees once the user has cloned their repos.
backup_apply_pending_worktrees :: proc(data_dir := "", allocator := context.allocator) -> (restored, still_pending: int, err: string) {
	dd := len(data_dir) > 0 ? backup_norm_home(data_dir) : diri_data_dir(context.temp_allocator)
	pdir := fmt.tprintf("%s/pending-worktrees", dd)
	ents, derr := os.read_all_directory_by_path(pdir, context.temp_allocator)
	if derr != nil do return 0, 0, ""
	for e in ents {
		if !strings.has_suffix(e.name, ".json") do continue
		name := strings.trim_suffix(e.name, ".json")
		if !backup_safe_rel(name) do continue
		mbytes, merr := os.read_entire_file_from_path(fmt.tprintf("%s/%s", pdir, e.name), context.temp_allocator)
		if merr != nil do continue
		meta: Backup_Worktree_Meta
		if json.unmarshal(mbytes, &meta, allocator = context.temp_allocator) != nil do continue
		pbytes, perr := os.read_entire_file_from_path(fmt.tprintf("%s/%s.dirimove", pdir, name), context.temp_allocator)
		if perr != nil do continue
		status := backup_apply_one_worktree(meta, pbytes, dd, meta.repo_path)
		if status == "restored" || status == "repaired" {
			restored += 1
			_ = os.remove(fmt.tprintf("%s/%s.json", pdir, name))
			_ = os.remove(fmt.tprintf("%s/%s.dirimove", pdir, name))
		} else {
			still_pending += 1
		}
	}
	return
}

backup_pending_worktree_count :: proc(data_dir := "") -> int {
	dd := len(data_dir) > 0 ? backup_norm_home(data_dir) : diri_data_dir(context.temp_allocator)
	pdir := fmt.tprintf("%s/pending-worktrees", dd)
	ents, err := os.read_all_directory_by_path(pdir, context.temp_allocator)
	if err != nil do return 0
	n := 0
	for e in ents do if strings.has_suffix(e.name, ".json") do n += 1
	return n
}

// Merges relocated Gemini history.jsonl lines into any existing history.jsonl without duplicates.
@(private = "file")
backup_merge_gemini_history :: proc(dest_path: string, incoming: []u8) -> bool {
	seen := make(map[string]bool, 64, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	add_lines :: proc(sb: ^strings.Builder, seen: ^map[string]bool, src: string) {
		rest := src
		for line in strings.split_lines_iterator(&rest) {
			t := strings.trim_space(line)
			if len(t) == 0 do continue
			if t in seen^ do continue
			seen^[strings.clone(t, context.temp_allocator)] = true
			strings.write_string(sb, t)
			strings.write_byte(sb, '\n')
		}
	}
	if existing, err := os.read_entire_file_from_path(dest_path, context.temp_allocator); err == nil {
		add_lines(&sb, &seen, string(existing))
	}
	add_lines(&sb, &seen, string(incoming))
	return backup_write_file_private(dest_path, transmute([]u8)strings.to_string(sb))
}

backup_import :: proc(src_path: string, opts := Backup_Import_Opts{}, allocator := context.allocator) -> (res: Backup_Import_Result) {
	res.worktrees_pending = make([dynamic]string, 0, 4, allocator)
	if len(src_path) == 0 {
		res.err = "No backup file provided"
		return
	}
	disk_bytes, rerr := os.read_entire_file_from_path(src_path, context.temp_allocator)
	if rerr != nil {
		res.err = fmt.aprintf("Couldn't read backup file %s", src_path, allocator = allocator)
		return
	}

	manifest, entries, derr := backup_decode_archive(disk_bytes, context.temp_allocator)
	if len(derr) > 0 {
		res.err = strings.clone(derr, allocator)
		return
	}

	from_home := len(opts.from_home) > 0 ? backup_norm_home(opts.from_home) : backup_norm_home(manifest.source_home)
	to_home := len(opts.to_home) > 0 ? backup_norm_home(opts.to_home) : backup_default_home()
	if len(to_home) == 0 {
		res.err = "Couldn't determine destination home directory"
		return
	}
	data_dir := len(opts.data_dir) > 0 ? backup_norm_home(opts.data_dir) : fmt.tprintf("%s/.diri-odin", to_home)
	phone_dir := len(opts.phone_dir) > 0 ? backup_norm_home(opts.phone_dir) : backup_default_phone_dir(to_home)

	res.manifest = manifest
	res.manifest.source_home = strings.clone(manifest.source_home, allocator)
	res.manifest.source_os = strings.clone(manifest.source_os, allocator)
	res.manifest.app_version = strings.clone(manifest.app_version, allocator)
	res.from_home = strings.clone(from_home, allocator)
	res.to_home = strings.clone(to_home, allocator)
	res.relocated = len(from_home) > 0 && from_home != to_home

	if opts.dry_run {
		res.files_written = len(entries)
		return
	}

	// Refuse to clobber existing state unless --force is set.
	existing_state := fmt.tprintf("%s/state.json", data_dir)
	if os.exists(existing_state) && !opts.force {
		res.err = fmt.aprintf("Existing Diri data found at %s (pass --force to back it up and replace it)", data_dir, allocator = allocator)
		return
	}

	// Stop live daemon on the destination before swapping state.
	if len(opts.sock_path) > 0 && os.exists(opts.sock_path) {
		_ = daemon_cli_stop(opts.sock_path, true)
	}

	// Stage ~/.diri-odin into a sibling temp folder so a partial failure never leaves half-written state.
	ts := time.to_unix_seconds(time.now())
	stage_dir := fmt.tprintf("%s.import-stage-%d-%d", data_dir, os.get_pid(), ts)
	backup_mkdirs_0700(stage_dir)

	// Map Claude project dirs -> sample cwd extracted from transcripts in the same encoded dir,
	// so subagents/other files under the same project dir relocate identically.
	claude_dir_cwd := make(map[string]string, 16, context.temp_allocator)
	for e in entries {
		if e.section != .Claude || !strings.has_prefix(e.path, "projects/") || !strings.has_suffix(e.path, ".jsonl") do continue
		rest := e.path[len("projects/"):]
		slash := strings.index_byte(rest, '/')
		if slash <= 0 do continue
		enc_dir := rest[:slash]
		if enc_dir in claude_dir_cwd do continue
		if c := backup_extract_first_cwd(e.data); len(c) > 0 {
			claude_dir_cwd[strings.clone(enc_dir, context.temp_allocator)] = c
		}
	}

	// 1. Write DState files into staging dir (with path relocation).
	for e in entries {
		if e.section != .DState do continue
		if backup_skip_dstate_rel(e.path) do continue
		body := backup_dstate_rewrite(e.path, e.data, from_home, to_home)
		dest := fmt.tprintf("%s/%s", stage_dir, e.path)
		if !backup_write_file_private(dest, body) {
			res.err = fmt.aprintf("Couldn't write %s", e.path, allocator = allocator)
			return
		}
		res.files_written += 1
	}

	// Preserve existing worktrees/ directory across the swap if the user copied them separately.
	old_wt_dir := fmt.tprintf("%s/worktrees", data_dir)
	stage_wt_dir := fmt.tprintf("%s/worktrees", stage_dir)

	// Move existing non-empty data_dir aside (never delete user data!) and move stage_dir into place.
	if os.exists(data_dir) {
		has_any := false
		if ents, derr := os.read_all_directory_by_path(data_dir, context.temp_allocator); derr == nil && len(ents) > 0 {
			has_any = true
		}
		if has_any {
			aside := fmt.tprintf("%s.before-import-%d", data_dir, ts)
			if os.rename(data_dir, aside) != nil {
				res.err = fmt.aprintf("Couldn't move existing %s aside", data_dir, allocator = allocator)
				return
			}
			res.backup_aside = strings.clone(aside, allocator)
			aside_wt := fmt.tprintf("%s/worktrees", aside)
			if os.exists(aside_wt) && !os.exists(stage_wt_dir) {
				_ = os.rename(aside_wt, stage_wt_dir)
			}
		} else {
			_ = os.remove_all(data_dir)
		}
	}
	if os.rename(stage_dir, data_dir) != nil {
		// Roll back aside if rename failed.
		if len(res.backup_aside) > 0 do _ = os.rename(res.backup_aside, data_dir)
		res.err = fmt.aprintf("Couldn't activate imported data at %s", data_dir, allocator = allocator)
		return
	}
	_ = old_wt_dir

	// 2. Write relocated Claude / Codex / Gemini transcripts (never deletes unrelated transcripts on target).
	for e in entries {
		#partial switch e.section {
		case .Claude:
			rel := e.path
			if strings.has_prefix(rel, "projects/") {
				rest := rel[len("projects/"):]
				if slash := strings.index_byte(rest, '/'); slash > 0 {
					enc_dir := rest[:slash]
					tail := rest[slash + 1:]
					new_enc := backup_relocate_claude_dir(enc_dir, claude_dir_cwd[enc_dir], from_home, to_home)
					rel = fmt.tprintf("projects/%s/%s", new_enc, tail)
				}
			}
			body := e.data
			if strings.has_suffix(rel, ".jsonl") {
				body = backup_rewrite_jsonl_bytes(e.data, from_home, to_home, .Transcript)
			} else if strings.has_suffix(rel, ".json") {
				body = backup_rewrite_json_bytes(e.data, from_home, to_home, .Transcript)
			}
			dest := fmt.tprintf("%s/.claude/%s", to_home, rel)
			if backup_write_file_private(dest, body) {
				res.transcripts_added += 1
				res.files_written += 1
			}
		case .Codex:
			body := strings.has_suffix(e.path, ".jsonl") ? backup_rewrite_jsonl_bytes(e.data, from_home, to_home, .Transcript) : e.data
			dest := fmt.tprintf("%s/.codex/%s", to_home, e.path)
			if backup_write_file_private(dest, body) {
				res.transcripts_added += 1
				res.files_written += 1
			}
		case .Gemini:
			body := e.data
			if e.path == "history.jsonl" {
				body = backup_rewrite_jsonl_bytes(e.data, from_home, to_home, .Transcript)
				dest := fmt.tprintf("%s/.gemini/antigravity-cli/history.jsonl", to_home)
				if backup_merge_gemini_history(dest, body) do res.files_written += 1
			} else {
				dest := fmt.tprintf("%s/.gemini/antigravity-cli/%s", to_home, e.path)
				if backup_write_file_private(dest, body) {
					res.transcripts_added += 1
					res.files_written += 1
				}
			}
		case .Phone:
			if len(phone_dir) > 0 {
				dest := fmt.tprintf("%s/%s", phone_dir, e.path)
				if backup_write_file_private(dest, e.data) do res.files_written += 1
			}
		}
	}

	// 3. Restore or repair worktrees against relocated parent repos (or stash as pending).
	wt_by_name := make(map[string]Backup_Worktree_Meta, len(manifest.worktrees), context.temp_allocator)
	for w in manifest.worktrees {
		rw := w
		rw.repo_path, _ = backup_relocate_path(w.repo_path, from_home, to_home, context.temp_allocator)
		wt_by_name[w.name] = rw
	}
	for e in entries {
		if e.section != .Worktree || !strings.has_suffix(e.path, ".dirimove") do continue
		name := strings.trim_suffix(e.path, ".dirimove")
		meta, has := wt_by_name[name]
		if !has do continue
		status := backup_apply_one_worktree(meta, e.data, data_dir, meta.repo_path)
		switch status {
		case "restored": res.worktrees_restored += 1
		case "repaired": res.worktrees_repaired += 1
		case:
			backup_stash_pending_worktree(data_dir, meta, e.data)
			append(&res.worktrees_pending, strings.clone(fmt.tprintf("%s (%s)", meta.name, meta.repo_path), allocator))
		}
	}
	return
}

// ── CLI entry points ─────────────────────────────────────────────────────────

backup_default_filename :: proc(allocator := context.temp_allocator) -> string {
	y, m, d := time.date(time.now())
	return fmt.aprintf("diri-backup-%04d-%02d-%02d.diri-backup", y, int(m), d, allocator = allocator)
}

backup_export_cli_main :: proc(args: []string) -> int {
	opts := Backup_Export_Opts{sock_path = fmt.tprintf("%s/daemon.sock", diri_data_dir(context.temp_allocator))}
	out_path := ""
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "-h", "--help":
			fmt.println("Usage: diri-odin --export <file.diri-backup> [--sock <path>] [--no-transcripts] [--no-worktrees] [--no-phone]")
			return 0
		case "--sock":
			if i + 1 >= len(args) { fmt.eprintln("Missing value for --sock"); return 2 }
			i += 1
			opts.sock_path = args[i]
		case "--no-transcripts":
			opts.no_transcripts = true
		case "--no-worktrees":
			opts.no_worktrees = true
		case "--no-phone":
			opts.no_phone = true
		case:
			if strings.has_prefix(a, "-") {
				fmt.eprintf("Unknown flag: %s\n", a)
				return 2
			}
			out_path = a
		}
	}
	if len(out_path) == 0 {
		out_path = backup_default_filename()
	}
	res := backup_export(out_path, opts, context.temp_allocator)
	if len(res.err) > 0 {
		fmt.eprintf("Export failed: %s\n", res.err)
		return 1
	}
	fmt.printf("Exported %s (%d KB): %d chats, %d terminals, %d notes, %d schedules, %d transcripts, %d worktrees\n",
		out_path, max(1, res.bytes / 1024),
		res.manifest.chat_count, res.manifest.term_count, res.manifest.note_count,
		res.manifest.schedule_count, res.manifest.transcript_count, res.manifest.worktree_count)
	return 0
}

backup_import_cli_main :: proc(args: []string) -> int {
	opts := Backup_Import_Opts{sock_path = fmt.tprintf("%s/daemon.sock", diri_data_dir(context.temp_allocator))}
	src_path := ""
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "-h", "--help":
			fmt.println("Usage: diri-odin --import <file.diri-backup> [--from-home <old>] [--to-home <new>] [--force] [--dry-run] [--sock <path>]")
			return 0
		case "--from-home":
			if i + 1 >= len(args) { fmt.eprintln("Missing value for --from-home"); return 2 }
			i += 1
			opts.from_home = args[i]
		case "--to-home":
			if i + 1 >= len(args) { fmt.eprintln("Missing value for --to-home"); return 2 }
			i += 1
			opts.to_home = args[i]
		case "--sock":
			if i + 1 >= len(args) { fmt.eprintln("Missing value for --sock"); return 2 }
			i += 1
			opts.sock_path = args[i]
		case "--force":
			opts.force = true
		case "--dry-run":
			opts.dry_run = true
		case:
			if strings.has_prefix(a, "-") {
				fmt.eprintf("Unknown flag: %s\n", a)
				return 2
			}
			src_path = a
		}
	}
	if len(src_path) == 0 {
		fmt.eprintln("Usage: diri-odin --import <file.diri-backup> [--from-home <old>] [--to-home <new>] [--force] [--dry-run]")
		return 2
	}
	res := backup_import(src_path, opts, context.temp_allocator)
	if len(res.err) > 0 {
		fmt.eprintf("Import failed: %s\n", res.err)
		return 1
	}
	if opts.dry_run {
		fmt.printf("Backup from %s (%s): %d chats, %d terminals, %d notes, %d schedules, %d transcripts, %d worktrees\n",
			res.from_home, res.manifest.source_os,
			res.manifest.chat_count, res.manifest.term_count, res.manifest.note_count,
			res.manifest.schedule_count, res.manifest.transcript_count, res.manifest.worktree_count)
		if res.relocated {
			fmt.printf("Home paths will be rewritten: %s -> %s\n", res.from_home, res.to_home)
		}
		return 0
	}
	fmt.printf("Imported %d files (%d transcripts, %d worktrees restored, %d repaired)\n",
		res.files_written, res.transcripts_added, res.worktrees_restored, res.worktrees_repaired)
	if res.relocated {
		fmt.printf("Relocated paths: %s -> %s\n", res.from_home, res.to_home)
	}
	if len(res.backup_aside) > 0 {
		fmt.printf("Previous state saved at: %s\n", res.backup_aside)
	}
	if len(res.worktrees_pending) > 0 {
		fmt.printf("%d worktree(s) waiting for repos to be cloned (run --apply-worktrees after cloning):\n", len(res.worktrees_pending))
		for pw in res.worktrees_pending do fmt.printf("  - %s\n", pw)
	}
	return 0
}

backup_inspect_cli_main :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		fmt.println("Usage: diri-odin --inspect-backup <file.diri-backup>")
		return len(args) == 0 ? 2 : 0
	}
	m, err := backup_inspect_file(args[0], context.temp_allocator)
	if len(err) > 0 {
		fmt.eprintf("Inspect failed: %s\n", err)
		return 1
	}
	fmt.printf("Diri backup v%d (%s, app %s)\n", m.version, m.source_os, m.app_version)
	fmt.printf("Source home: %s\n", m.source_home)
	fmt.printf("Contents:    %d chats, %d terminals, %d notes, %d schedules, %d transcripts, %d worktrees%s\n",
		m.chat_count, m.term_count, m.note_count, m.schedule_count, m.transcript_count, m.worktree_count,
		m.phone_included ? ", phone pairing" : "")
	for w in m.worktrees {
		fmt.printf("  worktree %s -> %s (%s)\n", w.name, w.repo_path, len(w.branch) > 0 ? w.branch : w.head)
	}
	return 0
}

backup_apply_worktrees_cli_main :: proc(args: []string) -> int {
	for a in args {
		if a == "-h" || a == "--help" {
			fmt.println("Usage: diri-odin --apply-worktrees")
			return 0
		}
	}
	restored, pending, err := backup_apply_pending_worktrees("", context.temp_allocator)
	if len(err) > 0 {
		fmt.eprintf("Failed: %s\n", err)
		return 1
	}
	fmt.printf("Restored %d worktree(s); %d still waiting for their repo\n", restored, pending)
	return 0
}
