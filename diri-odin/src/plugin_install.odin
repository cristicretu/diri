package diri

// ═════════════════════════════════════════════════════════════════════════════
// PLUGIN INSTALLER, LOCKFILE & CLI (--plugin add <github-url> / audit / list)
//
// Supply-chain security invariants:
//   - GitHub URL parser accepts ONLY https://github.com/<owner>/<repo>[/tree/<ref>[/<subpath>]]
//     or <owner>/<repo>[@<ref>][:<subpath>]. Never passes raw URLs to a shell.
//   - Hardened git clone: core.symlinks=false, core.hooksPath=/dev/null,
//     core.fsmonitor=false, protocol.file.allow=never, --no-recurse-submodules.
//   - Strips .git, rejects ALL symlinks/devices/oversized trees, computes
//     deterministic SHA-256 tree digest + pins exact 40-char commit SHA.
//   - Runs deterministic static analyzer BEFORE staging completes; Blocked plugins
//     are rejected immediately and deleted.
//   - Installed plugins start QUARANTINED (approved=false, enabled=false) until
//     the user explicitly reviews permissions & approves.
//   - Every load re-verifies tree_sha256 against lock.json (catches TOCTOU/tamper).
// ═════════════════════════════════════════════════════════════════════════════

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

Plugin_Github_Source :: struct {
	owner:     string,
	repo:      string,
	ref:       string, // optional branch/tag/commit
	subpath:   string, // optional subdirectory inside repo
	clone_url: string, // canonical https://github.com/<owner>/<repo>.git
}

Plugin_Lock_Entry :: struct {
	id:            string,
	name:          string,
	version:       string,
	source:        string, // "github", "local", "builtin"
	source_url:    string,
	commit_sha:    string,
	tree_sha256:   string,
	install_dir:   string,
	approved:      bool,
	enabled:       bool,
	risk_level:    Plugin_Risk_Level,
	approved_perms:[dynamic]string,
	installed_at:  i64,
}

Plugin_Lockfile :: struct {
	version: int,
	entries: [dynamic]Plugin_Lock_Entry,
}

plugin_github_source_destroy :: proc(s: ^Plugin_Github_Source) {
	delete(s.owner); delete(s.repo); delete(s.ref); delete(s.subpath); delete(s.clone_url)
	s^ = {}
}

plugin_lock_entry_destroy :: proc(e: ^Plugin_Lock_Entry) {
	delete(e.id); delete(e.name); delete(e.version); delete(e.source)
	delete(e.source_url); delete(e.commit_sha); delete(e.tree_sha256); delete(e.install_dir)
	for p in e.approved_perms do delete(p)
	delete(e.approved_perms)
	e^ = {}
}

plugin_lockfile_destroy :: proc(lf: ^Plugin_Lockfile) {
	for &e in lf.entries do plugin_lock_entry_destroy(&e)
	delete(lf.entries)
	lf^ = {}
}

plugins_root_dir :: proc(allocator := context.temp_allocator) -> string {
	return pjoin(diri_ensure_data_dir(), "plugins", allocator = allocator)
}

plugins_lock_path :: proc(allocator := context.temp_allocator) -> string {
	return pjoin(plugins_root_dir(allocator), "lock.json", allocator = allocator)
}

// ── Strict GitHub URL / Spec Parser ──────────────────────────────────────────

@(private = "file")
valid_gh_ident :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 100 do return false
	if s[0] == '-' || s[0] == '.' do return false
	if strings.contains(s, "..") do return false
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		if !ok do return false
	}
	return true
}

@(private = "file")
valid_gh_ref :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 do return false
	if s[0] == '-' || s[0] == '.' || s[0] == '/' do return false
	if strings.contains(s, "..") || strings.contains(s, "@{") || strings.contains(s, "//") do return false
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '/'
		if !ok do return false
	}
	return true
}

plugin_parse_github_source :: proc(raw: string) -> (src: Plugin_Github_Source, ok: bool, err: string) {
	s := strings.trim_space(raw)
	if len(s) == 0 || len(s) > 512 do return {}, false, "empty or oversized GitHub source"
	for i in 0 ..< len(s) {
		if s[i] <= 0x20 || s[i] == 0x7f do return {}, false, "whitespace or control chars not allowed in GitHub source"
	}

	// Reject non-GitHub schemes explicitly (file://, ssh://, git@, http://, etc.)
	if strings.contains(s, "://") {
		if !strings.has_prefix(s, "https://github.com/") {
			return {}, false, "only https://github.com/<owner>/<repo> URLs are permitted"
		}
		rest := strings.trim_right(s[len("https://github.com/"):], "/")
		parts := strings.split(rest, "/", context.temp_allocator)
		if len(parts) < 2 do return {}, false, "GitHub URL must include owner and repo"
		owner := parts[0]
		repo := strings.trim_suffix(parts[1], ".git")
		if !valid_gh_ident(owner) || !valid_gh_ident(repo) {
			return {}, false, "invalid GitHub owner or repository name"
		}
		ref := ""
		subpath := ""
		if len(parts) > 2 {
			if parts[2] != "tree" || len(parts) < 4 {
				return {}, false, "GitHub URL path must be /tree/<ref>[/<subpath>]"
			}
			ref = parts[3]
			if !valid_gh_ref(ref) do return {}, false, "invalid git ref in GitHub URL"
			if len(parts) > 4 {
				subpath = strings.join(parts[4:], "/", context.temp_allocator)
				if !plugin_validate_rel_path(subpath) do return {}, false, "invalid subpath in GitHub URL"
			}
		}
		src.owner = strings.clone(owner)
		src.repo = strings.clone(repo)
		src.ref = strings.clone(ref)
		src.subpath = strings.clone(subpath)
		src.clone_url = fmt.aprintf("https://github.com/%s/%s.git", owner, repo)
		return src, true, ""
	}

	if strings.has_prefix(s, "git@") || strings.has_prefix(s, "/") || strings.has_prefix(s, ".") || strings.has_prefix(s, "-") {
		return {}, false, "shorthand must be <owner>/<repo>[@<ref>][:<subpath>]"
	}

	// Shorthand: owner/repo[@ref][:subpath]
	main_part := s
	subpath := ""
	if col := strings.index_byte(main_part, ':'); col >= 0 {
		subpath = main_part[col + 1:]
		main_part = main_part[:col]
		if !plugin_validate_rel_path(subpath) do return {}, false, "invalid subpath"
	}
	ref := ""
	if at := strings.index_byte(main_part, '@'); at >= 0 {
		ref = main_part[at + 1:]
		main_part = main_part[:at]
		if !valid_gh_ref(ref) do return {}, false, "invalid git ref"
	}
	slash := strings.index_byte(main_part, '/')
	if slash <= 0 || strings.index_byte(main_part[slash + 1:], '/') >= 0 {
		return {}, false, "expected <owner>/<repo> or https://github.com/<owner>/<repo>"
	}
	owner := main_part[:slash]
	repo := strings.trim_suffix(main_part[slash + 1:], ".git")
	if !valid_gh_ident(owner) || !valid_gh_ident(repo) {
		return {}, false, "invalid GitHub owner or repository name"
	}

	src.owner = strings.clone(owner)
	src.repo = strings.clone(repo)
	src.ref = strings.clone(ref)
	src.subpath = strings.clone(subpath)
	src.clone_url = fmt.aprintf("https://github.com/%s/%s.git", owner, repo)
	return src, true, ""
}

// ── Lockfile Persistence (0600 Atomic Write) ─────────────────────────────────

plugin_lock_load :: proc(path: string = "") -> Plugin_Lockfile {
	lf := Plugin_Lockfile{version = 1}
	p := len(path) > 0 ? path : plugins_lock_path()
	data, err := os.read_entire_file_from_path(p, context.temp_allocator)
	if err != nil do return lf
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return lf
	obj, is_obj := val.(json.Object)
	if !is_obj do return lf
	if v := json_obj_int(obj, "version"); v > 0 do lf.version = v
	arr_v, has := obj["plugins"]
	if !has do return lf
	arr, is_arr := arr_v.(json.Array)
	if !is_arr do return lf
	for item in arr {
		eo, ok := item.(json.Object)
		if !ok do continue
		e := Plugin_Lock_Entry{
			id           = strings.clone(json_obj_str(eo, "id")),
			name         = strings.clone(json_obj_str(eo, "name")),
			version      = strings.clone(json_obj_str(eo, "version")),
			source       = strings.clone(json_obj_str(eo, "source")),
			source_url   = strings.clone(json_obj_str(eo, "source_url")),
			commit_sha   = strings.clone(json_obj_str(eo, "commit_sha")),
			tree_sha256  = strings.clone(json_obj_str(eo, "tree_sha256")),
			install_dir  = strings.clone(json_obj_str(eo, "install_dir")),
			approved     = json_obj_bool(eo, "approved"),
			enabled      = json_obj_bool(eo, "enabled"),
			installed_at = i64(json_obj_int(eo, "installed_at")),
		}
		switch json_obj_str(eo, "risk_level") {
		case "medium":  e.risk_level = .Medium
		case "high":    e.risk_level = .High
		case "blocked": e.risk_level = .Blocked
		case:           e.risk_level = .Low
		}
		if pv, hp := eo["approved_perms"]; hp {
			if pa, is_pa := pv.(json.Array); is_pa {
				for pi in pa {
					if ps, is_s := pi.(json.String); is_s do append(&e.approved_perms, strings.clone(ps))
				}
			}
		}
		if len(e.id) > 0 do append(&lf.entries, e)
		else do plugin_lock_entry_destroy(&e)
	}
	return lf
}

@(private = "file")
risk_str :: proc(r: Plugin_Risk_Level) -> string {
	switch r {
	case .Low:     return "low"
	case .Medium:  return "medium"
	case .High:    return "high"
	case .Blocked: return "blocked"
	}
	return "low"
}

plugin_lock_save :: proc(lf: ^Plugin_Lockfile, path: string = "") -> bool {
	p := len(path) > 0 ? path : plugins_lock_path()
	_ = os.make_directory_all(filepath.dir(p))
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\n  \"version\": 1,\n  \"plugins\": [\n")
	for &e, i in lf.entries {
		if i > 0 do strings.write_string(&b, ",\n")
		strings.write_string(&b, "    {")
		strings.write_string(&b, `"id":`); plugin_write_json_str(&b, e.id)
		strings.write_string(&b, `,"name":`); plugin_write_json_str(&b, e.name)
		strings.write_string(&b, `,"version":`); plugin_write_json_str(&b, e.version)
		strings.write_string(&b, `,"source":`); plugin_write_json_str(&b, e.source)
		strings.write_string(&b, `,"source_url":`); plugin_write_json_str(&b, e.source_url)
		strings.write_string(&b, `,"commit_sha":`); plugin_write_json_str(&b, e.commit_sha)
		strings.write_string(&b, `,"tree_sha256":`); plugin_write_json_str(&b, e.tree_sha256)
		strings.write_string(&b, `,"install_dir":`); plugin_write_json_str(&b, e.install_dir)
		fmt.sbprintf(&b, `,"approved":%v,"enabled":%v,"risk_level":`, e.approved, e.enabled)
		plugin_write_json_str(&b, risk_str(e.risk_level))
		fmt.sbprintf(&b, `,"installed_at":%d,"approved_perms":[`, e.installed_at)
		for perm, pi in e.approved_perms {
			if pi > 0 do strings.write_byte(&b, ',')
			plugin_write_json_str(&b, perm)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "\n  ]\n}\n")
	return mcpx_write_private(p, strings.to_string(b))
}

plugin_lock_find :: proc(lf: ^Plugin_Lockfile, id: string) -> int {
	for &e, i in lf.entries {
		if e.id == id do return i
	}
	return -1
}

// ── Safe Clean Copy (Strips .git, Refuses Symlinks & Oversized Trees) ────────

@(private = "file")
plugin_copy_clean_rec :: proc(src_root, dst_root, rel_dir: string, count: ^int, total_bytes: ^i64) -> (ok: bool, err: string) {
	sdir := len(rel_dir) > 0 ? pjoin(src_root, rel_dir) : src_root
	ddir := len(rel_dir) > 0 ? pjoin(dst_root, rel_dir) : dst_root
	_ = os.make_directory_all(ddir)

	entries, rerr := os.read_all_directory_by_path(sdir, context.temp_allocator)
	if rerr != nil do return false, "cannot list source directory"
	for fi in entries {
		name := fi.name
		if name == "." || name == ".." || name == ".git" do continue
		if fi.type == .Symlink {
			return false, fmt.tprintf("symlinks are forbidden in plugins (%s)", name)
		}
		rel := len(rel_dir) > 0 ? fmt.tprintf("%s/%s", rel_dir, name) : name
		if !plugin_validate_rel_path(rel) do return false, fmt.tprintf("invalid file path: %s", rel)
		if fi.type == .Directory {
			if cok, cerr := plugin_copy_clean_rec(src_root, dst_root, rel, count, total_bytes); !cok {
				return false, cerr
			}
			continue
		}
		if fi.type != .Regular do return false, fmt.tprintf("non-regular file forbidden (%s)", rel)
		if count^ >= PLUGIN_MAX_FILES do return false, "exceeds max file count (128)"
		if fi.size > PLUGIN_MAX_FILE_BYTES do return false, fmt.tprintf("file '%s' exceeds 4 MB limit", rel)
		total_bytes^ += fi.size
		if total_bytes^ > PLUGIN_MAX_TREE_BYTES do return false, "exceeds 16 MB total size limit"

		src_f := pjoin(src_root, rel)
		dst_f := pjoin(dst_root, rel)
		data, err_r := os.read_entire_file_from_path(src_f, context.temp_allocator)
		if err_r != nil do return false, fmt.tprintf("failed reading '%s'", rel)
		if err_w := os.write_entire_file_from_bytes(dst_f, data); err_w != nil {
			return false, fmt.tprintf("failed writing '%s'", rel)
		}
		count^ += 1
	}
	return true, ""
}

// ── Staged Install (Local Dir or GitHub URL) ─────────────────────────────────

Plugin_Install_Result :: struct {
	ok:         bool,
	err:        string,
	entry:      Plugin_Lock_Entry,
	audit:      Plugin_Audit_Report,
	manifest:   Plugin_Manifest,
}

plugin_install_result_destroy :: proc(r: ^Plugin_Install_Result) {
	delete(r.err)
	plugin_lock_entry_destroy(&r.entry)
	plugin_audit_report_destroy(&r.audit)
	plugin_manifest_destroy(&r.manifest)
	r^ = {}
}

plugin_install_from_dir :: proc(
	src_dir: string,
	source_kind: string = "local",
	source_url: string = "",
	commit_sha: string = "",
	auto_approve: bool = false,
) -> (res: Plugin_Install_Result) {
	root := plugins_root_dir(context.temp_allocator)
	_ = os.make_directory_all(root)
	stage := fmt.tprintf("%s/.stage-%d-%d", root, os.get_pid(), time.now()._nsec)
	defer wl_remove_tree(stage)

	cnt := 0
	tot: i64 = 0
	if cok, cerr := plugin_copy_clean_rec(src_dir, stage, "", &cnt, &tot); !cok {
		res.err = strings.clone(cerr)
		return res
	}

	m_path := pjoin(stage, "manifest.json")
	m_bytes, merr := os.read_entire_file_from_path(m_path, context.temp_allocator)
	if merr != nil {
		res.err = strings.clone("plugin is missing manifest.json")
		return res
	}
	m, mok, mstr := plugin_manifest_parse(m_bytes)
	if !mok {
		res.err = strings.clone(mstr)
		return res
	}
	res.manifest = m

	res.audit = plugin_static_audit(stage, &res.manifest)
	if res.audit.level == .Blocked {
		msg := len(res.audit.findings) > 0 ? res.audit.findings[0].message : "blocked by security audit"
		res.err = fmt.aprintf("blocked by security scan: %s", msg)
		return res
	}

	// Guard against plugin ID collision / hijacking another plugin's SQLite namespace!
	lf_check := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf_check)
	if existing_i := plugin_lock_find(&lf_check, res.manifest.id); existing_i >= 0 {
		ex := &lf_check.entries[existing_i]
		same_origin := (ex.source == source_kind && ex.source_url == source_url)
		if ex.source == "builtin" && source_kind != "builtin" {
			res.err = fmt.aprintf("plugin id '%s' is reserved by a built-in Diri plugin", res.manifest.id)
			return res
		}
		if !same_origin {
			res.err = fmt.aprintf("plugin id '%s' is already installed from a different source (%s); remove it first", res.manifest.id, ex.source_url)
			return res
		}
		// Legitimate update of same source: invalidate any cached live VM before replacing files.
		plugin_page_invalidate(res.manifest.id)
	}

	digest, _, hok, herr := plugin_hash_tree(stage)
	if !hok {
		res.err = strings.clone(herr)
		return res
	}

	dest := pjoin(root, res.manifest.id)
	wl_remove_tree(dest)
	if rerr := os.rename(stage, dest); rerr != nil {
		// Cross-device fallback
		cnt2 := 0; tot2: i64 = 0
		if cok2, cerr2 := plugin_copy_clean_rec(stage, dest, "", &cnt2, &tot2); !cok2 {
			delete(digest)
			res.err = strings.clone(cerr2)
			return res
		}
	}

	e := Plugin_Lock_Entry{
		id           = strings.clone(res.manifest.id),
		name         = strings.clone(res.manifest.name),
		version      = strings.clone(res.manifest.version),
		source       = strings.clone(source_kind),
		source_url   = strings.clone(source_url),
		commit_sha   = strings.clone(commit_sha),
		tree_sha256  = digest,
		install_dir  = strings.clone(dest),
		approved     = auto_approve,
		enabled      = auto_approve,
		risk_level   = res.audit.level,
		installed_at = time.now()._nsec / 1_000_000_000,
	}
	if auto_approve {
		for p in res.manifest.perms.raw do append(&e.approved_perms, strings.clone(p))
	}

	// Persist into lock.json
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	if idx := plugin_lock_find(&lf, e.id); idx >= 0 {
		plugin_lock_entry_destroy(&lf.entries[idx])
		lf.entries[idx] = clone_lock_entry(&e)
	} else {
		append(&lf.entries, clone_lock_entry(&e))
	}
	_ = plugin_lock_save(&lf)

	res.entry = e
	res.ok = true
	return res
}

clone_lock_entry :: proc(e: ^Plugin_Lock_Entry) -> Plugin_Lock_Entry {
	out := Plugin_Lock_Entry{
		id           = strings.clone(e.id),
		name         = strings.clone(e.name),
		version      = strings.clone(e.version),
		source       = strings.clone(e.source),
		source_url   = strings.clone(e.source_url),
		commit_sha   = strings.clone(e.commit_sha),
		tree_sha256  = strings.clone(e.tree_sha256),
		install_dir  = strings.clone(e.install_dir),
		approved     = e.approved,
		enabled      = e.enabled,
		risk_level   = e.risk_level,
		installed_at = e.installed_at,
	}
	for p in e.approved_perms do append(&out.approved_perms, strings.clone(p))
	return out
}

@(private = "file")
is_hex_sha40 :: proc(s: string) -> bool {
	if len(s) != 40 do return false
	for i in 0 ..< 40 {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) do return false
	}
	return true
}

@(private = "file")
plugin_null_dev :: proc() -> string {
	when ODIN_OS == .Windows {
		return "NUL"
	} else {
		return "/dev/null"
	}
}

// Hardened zero-shell GitHub clone + SHA pin + static scan + quarantined install.
plugin_install_from_github :: proc(raw_url: string, auto_approve: bool = false) -> (res: Plugin_Install_Result) {
	gh, gok, gerr := plugin_parse_github_source(raw_url)
	if !gok {
		res.err = strings.clone(gerr)
		return res
	}
	defer plugin_github_source_destroy(&gh)

	root := plugins_root_dir(context.temp_allocator)
	_ = os.make_directory_all(root)
	clone_dir := fmt.tprintf("%s/.clone-%d-%d", root, os.get_pid(), time.now()._nsec)
	defer wl_remove_tree(clone_dir)

	hooks_null := fmt.tprintf("core.hooksPath=%s", plugin_null_dev())
	want_sha := is_hex_sha40(gh.ref)

	// Hardened git clone: disables symlinks, hooks, fsmonitor, file:// protocol, and submodules.
	argv := make([dynamic]string, 0, 20, context.temp_allocator)
	append(&argv,
		"git",
		"-c", "core.symlinks=false",
		"-c", hooks_null,
		"-c", "core.fsmonitor=false",
		"-c", "protocol.file.allow=never",
		"-c", "submodule.recurse=false",
		"clone",
		"--depth", "1",
		"--no-recurse-submodules",
	)
	if len(gh.ref) > 0 && !want_sha {
		append(&argv, "--branch", gh.ref)
	}
	append(&argv, "--", gh.clone_url, clone_dir)

	out, ok := plugin_run_cmd_sanitized(argv[:], root, 20_000)
	if !ok {
		res.err = fmt.aprintf("git clone failed: %s", plugin_redact_secrets(strings.trim_space(out)))
		return res
	}

	// If ref is a 40-hex commit SHA, fetch and checkout that exact commit — fail closed on error!
	if want_sha {
		fargv := [?]string{
			"git", "-C", clone_dir,
			"-c", "core.symlinks=false", "-c", hooks_null, "-c", "core.fsmonitor=false",
			"-c", "protocol.file.allow=never", "-c", "submodule.recurse=false",
			"fetch", "--depth", "1", "origin", "--", gh.ref,
		}
		fout, fok := plugin_run_cmd_sanitized(fargv[:], root, 15_000)
		if !fok {
			res.err = fmt.aprintf("failed to fetch pinned commit %s: %s", gh.ref, plugin_redact_secrets(strings.trim_space(fout)))
			return res
		}
		cargv := [?]string{
			"git", "-C", clone_dir,
			"-c", "core.symlinks=false", "-c", hooks_null, "-c", "core.fsmonitor=false",
			"-c", "submodule.recurse=false",
			"checkout", "--detach", "FETCH_HEAD",
		}
		cout, cok := plugin_run_cmd_sanitized(cargv[:], root, 10_000)
		if !cok {
			res.err = fmt.aprintf("failed to checkout pinned commit %s: %s", gh.ref, plugin_redact_secrets(strings.trim_space(cout)))
			return res
		}
	}

	// Pin exact commit SHA and verify match if user requested a specific SHA
	sargv := [?]string{"git", "-C", clone_dir, "rev-parse", "HEAD"}
	sha_out, sha_ok := plugin_run_cmd_sanitized(sargv[:], root, 5_000)
	commit_sha := sha_ok ? strings.trim_space(sha_out) : ""
	if want_sha && !strings.equal_fold(commit_sha, gh.ref) {
		res.err = fmt.aprintf("pinned commit mismatch: wanted %s, got %s", gh.ref, commit_sha)
		return res
	}

	src_root := len(gh.subpath) > 0 ? pjoin(clone_dir, gh.subpath) : clone_dir
	return plugin_install_from_dir(src_root, "github", gh.clone_url, commit_sha, auto_approve)
}

// Verify an installed plugin against lock.json BEFORE loading (catches tampering / TOCTOU).
plugin_verify_integrity :: proc(entry: ^Plugin_Lock_Entry) -> (ok: bool, err: string) {
	if len(entry.install_dir) == 0 do return false, "missing install_dir"
	digest, _, hok, herr := plugin_hash_tree(entry.install_dir, context.temp_allocator)
	if !hok do return false, herr
	if digest != entry.tree_sha256 {
		return false, "plugin files were modified on disk after approval (SHA-256 mismatch)"
	}
	return true, ""
}

plugin_approve_in_lock :: proc(id: string, enable: bool = true, expected_sha256: string = "") -> (ok: bool, err: string) {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	idx := plugin_lock_find(&lf, id)
	if idx < 0 do return false, "plugin not found"
	e := &lf.entries[idx]

	digest, _, hok, herr := plugin_hash_tree(e.install_dir)
	if !hok do return false, herr
	if len(expected_sha256) > 0 && digest != expected_sha256 {
		delete(digest)
		return false, "plugin files changed on disk while reviewing; reopen review before approving"
	}

	m_bytes, rerr := os.read_entire_file_from_path(pjoin(e.install_dir, "manifest.json"), context.temp_allocator)
	if rerr != nil { delete(digest); return false, "cannot read manifest.json" }
	m, mok, merr := plugin_manifest_parse(m_bytes)
	if !mok { delete(digest); return false, merr }
	defer plugin_manifest_destroy(&m)

	audit := plugin_static_audit(e.install_dir, &m)
	defer plugin_audit_report_destroy(&audit)
	if audit.level == .Blocked { delete(digest); return false, "cannot approve blocked plugin" }

	// Re-hash after audit to guarantee nothing changed between hash and approval write
	digest2, _, hok2, herr2 := plugin_hash_tree(e.install_dir, context.temp_allocator)
	if !hok2 || digest2 != digest {
		delete(digest)
		return false, len(herr2) > 0 ? herr2 : "plugin files changed during approval"
	}

	delete(e.tree_sha256)
	e.tree_sha256 = digest
	for p in e.approved_perms do delete(p)
	clear(&e.approved_perms)
	for p in m.perms.raw do append(&e.approved_perms, strings.clone(p))
	e.risk_level = audit.level
	e.approved = true
	e.enabled = enable
	_ = plugin_lock_save(&lf)
	plugin_page_invalidate(id)
	return true, ""
}

plugin_set_enabled_in_lock :: proc(id: string, enabled: bool) -> (ok: bool, err: string) {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	idx := plugin_lock_find(&lf, id)
	if idx < 0 do return false, "plugin not found"
	if enabled && !lf.entries[idx].approved {
		return false, "plugin must be approved before enabling"
	}
	if enabled {
		if vok, verr := plugin_verify_integrity(&lf.entries[idx]); !vok {
			lf.entries[idx].approved = false
			lf.entries[idx].enabled = false
			_ = plugin_lock_save(&lf)
			return false, verr
		}
	}
	lf.entries[idx].enabled = enabled
	_ = plugin_lock_save(&lf)
	return true, ""
}

plugin_remove_installed :: proc(id: string) -> bool {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	idx := plugin_lock_find(&lf, id)
	if idx < 0 do return false
	if lf.entries[idx].source != "builtin" && len(lf.entries[idx].install_dir) > 0 {
		wl_remove_tree(lf.entries[idx].install_dir)
	}
	plugin_storage_wipe_plugin(id)
	plugin_lock_entry_destroy(&lf.entries[idx])
	ordered_remove(&lf.entries, idx)
	_ = plugin_lock_save(&lf)
	return true
}

// ── Sanitized Zero-Shell Command Runner (Cross-Platform) ─────────────────────

@(private = "file")
plugin_env_key_dangerous :: proc(kv: string) -> bool {
	eq := strings.index_byte(kv, '=')
	k := eq >= 0 ? kv[:eq] : kv
	up := strings.to_upper(k, context.temp_allocator)
	if strings.has_prefix(up, "DYLD_") || strings.has_prefix(up, "LD_") do return true
	if strings.has_prefix(up, "GIT_") do return true
	if up == "BASH_ENV" || up == "ENV" || up == "NODE_OPTIONS" || up == "PYTHONSTARTUP" || up == "PYTHONPATH" || up == "PERL5OPT" || up == "RUBYOPT" do return true
	if strings.contains(up, "TOKEN") || strings.contains(up, "SECRET") || strings.contains(up, "API_KEY") || strings.contains(up, "PASSWORD") || strings.contains(up, "AUTH") || strings.contains(up, "CREDENTIAL") || strings.contains(up, "AWS_") do return true
	return false
}

plugin_run_cmd_sanitized :: proc(argv: []string, cwd: string, timeout_ms: int = 5000, allocator := context.temp_allocator) -> (output: string, ok: bool) {
	if len(argv) == 0 do return "", false
	env := make([dynamic]string, 0, 16, context.temp_allocator)
	// Pass ONLY a strict allowlist of safe environment variables (zero secrets, zero dynamic-linker hijacks!).
	safe_keys := [?]string{
		"PATH", "HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "TEMP", "TMP",
		"SYSTEMROOT", "WINDIR", "USERPROFILE", "HOMEDRIVE", "HOMEPATH",
		"PATHEXT", "COMSPEC", "LOCALAPPDATA", "PROGRAMDATA",
	}
	has_path := false
	for k in safe_keys {
		if v, found := os.lookup_env(k, context.temp_allocator); found && len(v) > 0 {
			if k == "PATH" do has_path = true
			append(&env, fmt.tprintf("%s=%s", k, v))
		}
	}
	if !has_path {
		when ODIN_OS != .Windows {
			append(&env, "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
		}
	}
	append(&env, "GIT_TERMINAL_PROMPT=0")
	append(&env, "GIT_CONFIG_NOSYSTEM=1")
	append(&env, fmt.tprintf("GIT_CONFIG_GLOBAL=%s", plugin_null_dev()))

	// Resolve bare binary name against safe PATH so os.process_exec works even with custom env!
	cmd := make([dynamic]string, len(argv), context.temp_allocator)
	copy(cmd[:], argv)
	if !path_abs(cmd[0]) && !strings.contains_rune(cmd[0], '/') {
		path_val, _ := os.lookup_env("PATH", context.temp_allocator)
		if len(path_val) == 0 {
			when ODIN_OS != .Windows {
				path_val = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
			}
		}
		pit := path_val
		for dir in strings.split_iterator(&pit, PATH_SEP) {
			if found_bin := bin_in_dir(dir, cmd[0]); len(found_bin) > 0 {
				cmd[0] = found_bin
				break
			}
		}
	}

	_ = timeout_ms
	desc := os.Process_Desc{
		working_dir = cwd,
		command     = cmd[:],
		env         = env[:],
	}
	state, stdout, stderr, err := os.process_exec(desc, allocator)
	if err != nil {
		return fmt.tprintf("%v", err), false
	}
	if state.exit_code != 0 {
		msg := len(stderr) > 0 ? string(stderr) : string(stdout)
		if len(msg) > 2048 do msg = msg[:2048]
		return strings.clone(msg, allocator), false
	}
	cap_n := min(len(stdout), 2 * 1024 * 1024)
	return string(stdout[:cap_n]), true
}

// ── CLI Entry Point (`diri-odin --plugin <subcommand> ...`) ──────────────────

plugin_cli_main :: proc(args: []string) -> int {
	if len(args) == 0 || args[0] == "--help" || args[0] == "-h" {
		fmt.println("Usage: diri-odin --plugin <add|add-local|list|audit|approve|enable|disable|remove> [args]")
		fmt.println("  add <owner/repo|https://github.com/owner/repo> [--approve]")
		fmt.println("  add-local <dir> [--approve]")
		fmt.println("  list")
		fmt.println("  audit <id|dir>")
		fmt.println("  approve <id>")
		fmt.println("  enable <id> | disable <id> | remove <id>")
		return 0
	}
	sub := args[0]
	switch sub {
	case "list":
		lf := plugin_lock_load()
		defer plugin_lockfile_destroy(&lf)
		if len(lf.entries) == 0 {
			fmt.println("No plugins installed.")
			return 0
		}
		for &e in lf.entries {
			st := e.enabled ? "enabled" : (e.approved ? "disabled" : "pending approval")
			fmt.printf("%-20s v%-8s %-16s risk=%-6s sha=%s\n", e.id, e.version, st, risk_str(e.risk_level), len(e.tree_sha256) >= 12 ? e.tree_sha256[:12] : e.tree_sha256)
		}
		return 0

	case "add", "add-local":
		if len(args) < 2 {
			fmt.eprintln("error: missing source argument")
			return 2
		}
		auto_approve := false
		for a in args[2:] do if a == "--approve" do auto_approve = true
		res := sub == "add" ? plugin_install_from_github(args[1], auto_approve) : plugin_install_from_dir(args[1], "local", args[1], "", auto_approve)
		defer plugin_install_result_destroy(&res)
		if !res.ok {
			fmt.eprintf("install failed: %s\n", res.err)
			for f in res.audit.findings {
				fmt.eprintf("  [%v] %s: %s\n", f.severity, f.code, f.message)
			}
			return 1
		}
		fmt.printf("Installed %s (%s v%s)\n", res.entry.name, res.entry.id, res.entry.version)
		if len(res.entry.commit_sha) > 0 do fmt.printf("  Commit: %s\n", res.entry.commit_sha)
		fmt.printf("  Tree SHA-256: %s\n", res.entry.tree_sha256)
		fmt.printf("  Security risk: %s\n", risk_str(res.audit.level))
		if len(res.manifest.perms.raw) > 0 {
			fmt.println("  Permissions requested:")
			for p in res.manifest.perms.raw {
				desc, r := plugin_perm_describe(p)
				fmt.printf("    - [%s] %s (%s)\n", risk_str(r), p, desc)
			}
		}
		for f in res.audit.findings {
			fmt.printf("  Warning [%s]: %s\n", risk_str(f.severity), f.message)
		}
		if !res.entry.approved {
			fmt.printf("\nPlugin is quarantined until approved. Run:\n  diri-odin --plugin approve %s\n", res.entry.id)
		}
		return 0

	case "audit":
		if len(args) < 2 {
			fmt.eprintln("error: missing plugin id or directory")
			return 2
		}
		target := args[1]
		lf := plugin_lock_load()
		defer plugin_lockfile_destroy(&lf)
		dir := target
		if idx := plugin_lock_find(&lf, target); idx >= 0 do dir = lf.entries[idx].install_dir
		m_bytes, rerr := os.read_entire_file_from_path(pjoin(dir, "manifest.json"), context.temp_allocator)
		if rerr != nil { fmt.eprintln("error: manifest.json not found"); return 1 }
		m, mok, merr := plugin_manifest_parse(m_bytes)
		if !mok { fmt.eprintf("error: %s\n", merr); return 1 }
		defer plugin_manifest_destroy(&m)
		rep := plugin_static_audit(dir, &m)
		defer plugin_audit_report_destroy(&rep)
		digest, cnt, hok, herr := plugin_hash_tree(dir, context.temp_allocator)
		if !hok { fmt.eprintf("error: %s\n", herr); return 1 }
		fmt.printf("Plugin: %s (%s v%s) | files: %d | risk: %s\n", m.name, m.id, m.version, cnt, risk_str(rep.level))
		fmt.printf("Tree SHA-256: %s\n", digest)
		for f in rep.findings {
			fmt.printf("  [%s] %s (%s): %s\n", risk_str(f.severity), f.code, f.file, f.message)
		}
		return rep.level == .Blocked ? 1 : 0

	case "approve":
		if len(args) < 2 { fmt.eprintln("error: missing plugin id"); return 2 }
		if ok, err := plugin_approve_in_lock(args[1], true); !ok {
			fmt.eprintf("error: %s\n", err); return 1
		}
		fmt.printf("Approved and enabled '%s'.\n", args[1])
		return 0

	case "enable", "disable":
		if len(args) < 2 { fmt.eprintln("error: missing plugin id"); return 2 }
		if ok, err := plugin_set_enabled_in_lock(args[1], sub == "enable"); !ok {
			fmt.eprintf("error: %s\n", err); return 1
		}
		fmt.printf("%s '%s'.\n", sub == "enable" ? "Enabled" : "Disabled", args[1])
		return 0

	case "remove":
		if len(args) < 2 { fmt.eprintln("error: missing plugin id"); return 2 }
		if !plugin_remove_installed(args[1]) { fmt.eprintln("error: plugin not found"); return 1 }
		fmt.printf("Removed '%s'.\n", args[1])
		return 0
	}
	fmt.eprintf("error: unknown --plugin subcommand '%s'\n", sub)
	return 2
}
