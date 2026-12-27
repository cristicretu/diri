package diri

// Adding plugins, the list of them (~/.diri-odin/plugins/lock.json) and `diri-odin --plugin`.
//
// A plugin from GitHub is copied, and what was approved is that copy, to the byte. One that its author
// is still writing runs from their folder instead: a change to it is picked up, by itself or with ⌘⇧R in its tab, and it is only
// asked about again when it wants more than before. Nothing a new plugin has runs until the person
// allows it in Settings, and only there: an agent can add a plugin, but not approve it.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

PLUGIN_FROM_GITHUB :: "github"
PLUGIN_FROM_FOLDER :: "folder"
PLUGIN_FROM_DIRI   :: "builtin"

Plugin_Github_Source :: struct {
	owner:     string,
	repo:      string,
	ref:       string, // branch, tag or commit; "": the default branch
	subpath:   string, // folder in the repository
	clone_url: string,
}

Plugin_Lock_Entry :: struct {
	id:             string,
	name:           string,
	version:        string,
	icon:           UI_Icon,
	source:         string, // PLUGIN_FROM_*
	source_url:     string,
	spec:           string, // as it was typed, to look for a newer version
	commit_sha:     string,
	tree_sha256:    string, // of the approved files
	install_dir:    string,
	approved:       bool,
	enabled:        bool,
	has_tab:        bool,
	has_skin:       bool,
	risk_level:     Plugin_Risk_Level,
	approved_perms: [dynamic]string,
	installed_at:   i64,
}

Plugin_Lockfile :: struct {
	entries: [dynamic]Plugin_Lock_Entry,
}

plugin_github_source_destroy :: proc(s: ^Plugin_Github_Source) {
	delete(s.owner)
	delete(s.repo)
	delete(s.ref)
	delete(s.subpath)
	delete(s.clone_url)
	s^ = {}
}

plugin_lock_entry_destroy :: proc(e: ^Plugin_Lock_Entry) {
	for s in ([?]string{e.id, e.name, e.version, e.source, e.source_url, e.spec, e.commit_sha, e.tree_sha256, e.install_dir}) do delete(s)
	for p in e.approved_perms do delete(p)
	delete(e.approved_perms)
	e^ = {}
}

clone_lock_entry :: proc(e: ^Plugin_Lock_Entry) -> (out: Plugin_Lock_Entry) {
	out = e^
	for s in ([?]^string{&out.id, &out.name, &out.version, &out.source, &out.source_url, &out.spec, &out.commit_sha, &out.tree_sha256, &out.install_dir}) do s^ = strings.clone(s^)
	out.approved_perms = {}
	for p in e.approved_perms do append(&out.approved_perms, strings.clone(p))
	return
}

plugin_lockfile_destroy :: proc(lf: ^Plugin_Lockfile) {
	for &e in lf.entries do plugin_lock_entry_destroy(&e)
	delete(lf.entries)
	lf^ = {}
}

plugins_root_dir :: proc() -> string {
	return pjoin(diri_ensure_data_dir(), "plugins")
}

// ── Where it comes from ──────────────────────────────────────────────────────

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
	if len(s) == 0 || len(s) > 512 do return {}, false, "write owner/repo or a github.com address"
	for i in 0 ..< len(s) {
		if s[i] <= 0x20 || s[i] == 0x7f do return {}, false, "the address has a space in it"
	}

	if strings.contains(s, "://") {
		if !strings.has_prefix(s, "https://github.com/") {
			return {}, false, "plugins come from github.com or a folder on this computer"
		}
		rest := strings.trim_right(s[len("https://github.com/"):], "/")
		parts := strings.split(rest, "/", context.temp_allocator)
		if len(parts) < 2 do return {}, false, "the address needs an owner and a repository"
		owner := parts[0]
		repo := strings.trim_suffix(parts[1], ".git")
		if !valid_gh_ident(owner) || !valid_gh_ident(repo) {
			return {}, false, "that is not a GitHub repository's name"
		}
		ref := ""
		subpath := ""
		if len(parts) > 2 {
			if parts[2] != "tree" || len(parts) < 4 {
				return {}, false, "the address must be of a repository or a folder in it"
			}
			ref = parts[3]
			if !valid_gh_ref(ref) do return {}, false, "that is not a branch, tag or commit"
			if len(parts) > 4 {
				subpath = strings.join(parts[4:], "/", context.temp_allocator)
				if !plugin_validate_rel_path(subpath) do return {}, false, "that is not a folder in the repository"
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
		return {}, false, "write owner/repo or a github.com address"
	}

	// Shorthand: owner/repo[@ref][:subpath]
	main_part := s
	subpath := ""
	if col := strings.index_byte(main_part, ':'); col >= 0 {
		subpath = main_part[col + 1:]
		main_part = main_part[:col]
		if !plugin_validate_rel_path(subpath) do return {}, false, "that is not a folder in the repository"
	}
	ref := ""
	if at := strings.index_byte(main_part, '@'); at >= 0 {
		ref = main_part[at + 1:]
		main_part = main_part[:at]
		if !valid_gh_ref(ref) do return {}, false, "that is not a branch, tag or commit"
	}
	slash := strings.index_byte(main_part, '/')
	if slash <= 0 || strings.index_byte(main_part[slash + 1:], '/') >= 0 {
		return {}, false, "write owner/repo or a github.com address"
	}
	owner := main_part[:slash]
	repo := strings.trim_suffix(main_part[slash + 1:], ".git")
	if !valid_gh_ident(owner) || !valid_gh_ident(repo) {
		return {}, false, "that is not a GitHub repository's name"
	}

	src.owner = strings.clone(owner)
	src.repo = strings.clone(repo)
	src.ref = strings.clone(ref)
	src.subpath = strings.clone(subpath)
	src.clone_url = fmt.aprintf("https://github.com/%s/%s.git", owner, repo)
	return src, true, ""
}

// ── The list ─────────────────────────────────────────────────────────────────

// Held from reading the list to writing it back: adding one happens on its own thread.
@(private = "file") lock_mu: sync.Recursive_Mutex

@(private = "file")
lock_path :: proc() -> string {
	return pjoin(plugins_root_dir(), "lock.json")
}

// Tells one list from the next. The time alone doesn't: Linux gives two that are written within some
// milliseconds the same. Each is a new file, though.
Plugin_Lock_Stamp :: struct {
	at:    time.Time,
	inode: u128,
	size:  i64,
}

plugin_lock_stamp :: proc() -> Plugin_Lock_Stamp {
	fi, err := os.stat(lock_path(), context.temp_allocator)
	return err == nil ? {fi.modification_time, fi.inode, fi.size} : {}
}

plugin_lock_load :: proc() -> (lf: Plugin_Lockfile) {
	data, err := os.read_entire_file_from_path(lock_path(), context.temp_allocator)
	if err != nil do return
	val, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	obj, _ := val.(json.Object)
	if perr != .None do return
	arr, _ := obj["plugins"].(json.Array)
	for item in arr {
		o, ok := item.(json.Object)
		if !ok || len(json_obj_str(o, "id")) == 0 do continue
		e := Plugin_Lock_Entry{
			id           = strings.clone(json_obj_str(o, "id")),
			name         = strings.clone(json_obj_str(o, "name")),
			version      = strings.clone(json_obj_str(o, "version")),
			icon         = UI_Icon(max(plugin_icon_by_name(json_obj_str(o, "icon")), 0)),
			source       = strings.clone(json_obj_str(o, "source")),
			source_url   = strings.clone(json_obj_str(o, "source_url")),
			spec         = strings.clone(json_obj_str(o, "spec")),
			commit_sha   = strings.clone(json_obj_str(o, "commit_sha")),
			tree_sha256  = strings.clone(json_obj_str(o, "tree_sha256")),
			install_dir  = strings.clone(json_obj_str(o, "install_dir")),
			approved     = json_obj_bool(o, "approved"),
			enabled      = json_obj_bool(o, "enabled"),
			has_tab      = json_obj_bool(o, "has_tab", true),
			has_skin     = json_obj_bool(o, "has_skin", false),
			installed_at = json_obj_i64(o, "installed_at"),
		}
		if len(json_obj_str(o, "icon")) == 0 do e.icon = .Puzzle
		if !e.approved do e.enabled = false // unapproved plugins can never be enabled
		for name, r in RISK_NAMES do if name == json_obj_str(o, "risk_level") do e.risk_level = r
		perms, _ := o["approved_perms"].(json.Array)
		for p in perms do if s, is_str := p.(json.String); is_str do append(&e.approved_perms, strings.clone(s))
		append(&lf.entries, e)
	}
	return
}

@(rodata, private = "file")
RISK_NAMES := [Plugin_Risk_Level]string{.Low = "low", .Medium = "medium", .High = "high", .Blocked = "blocked"}

plugin_lock_save :: proc(lf: ^Plugin_Lockfile) -> bool {
	_ = os.make_directory_all(plugins_root_dir())
	b := strings.builder_make(context.temp_allocator)
	put :: proc(b: ^strings.Builder, key, v: string) {
		fmt.sbprintf(b, `,"%s":`, key)
		json_write_str(b, v)
	}
	strings.write_string(&b, `{"version":1,"plugins":[`)
	for &e, i in lf.entries {
		strings.write_string(&b, i > 0 ? ",\n" : "\n")
		strings.write_string(&b, `{"id":`)
		json_write_str(&b, e.id)
		put(&b, "name", e.name)
		put(&b, "version", e.version)
		put(&b, "icon", plugin_icon_name(e.icon))
		put(&b, "source", e.source)
		put(&b, "source_url", e.source_url)
		put(&b, "spec", e.spec)
		put(&b, "commit_sha", e.commit_sha)
		put(&b, "tree_sha256", e.tree_sha256)
		put(&b, "install_dir", e.install_dir)
		put(&b, "risk_level", RISK_NAMES[e.risk_level])
		fmt.sbprintf(&b, `,"approved":%v,"enabled":%v,"has_tab":%v`, e.approved, e.enabled, e.has_tab)
		if e.has_skin do strings.write_string(&b, `,"has_skin":true`)
		fmt.sbprintf(&b, `,"installed_at":%d,"approved_perms":[`, e.installed_at)
		for perm, pi in e.approved_perms {
			if pi > 0 do strings.write_byte(&b, ',')
			json_write_str(&b, perm)
		}
		strings.write_string(&b, "]}")
	}
	strings.write_string(&b, "\n]}\n")
	return mcpx_write_private(lock_path(), strings.to_string(b))
}

plugin_lock_find :: proc(lf: ^Plugin_Lockfile, id: string) -> int {
	for &e, i in lf.entries do if e.id == id do return i
	return -1
}

// ── Adding ───────────────────────────────────────────────────────────────────

Plugin_Install_Result :: struct {
	ok:       bool,
	err:      string,
	entry:    Plugin_Lock_Entry,
	manifest: Plugin_Manifest,
	audit:    Plugin_Audit_Report,
}

plugin_install_result_destroy :: proc(r: ^Plugin_Install_Result) {
	delete(r.err)
	plugin_lock_entry_destroy(&r.entry)
	plugin_manifest_destroy(&r.manifest)
	plugin_audit_report_destroy(&r.audit)
	r^ = {}
}

// "owner/repo", a github.com address, or a folder on this computer. Background threads.
plugin_install :: proc(spec: string) -> (res: Plugin_Install_Result) {
	s := strings.trim_space(spec)
	if strings.has_prefix(s, "~/") do s = pjoin(os.get_env("HOME", context.temp_allocator), s[2:])
	if path_abs(s) || strings.has_prefix(s, "./") || strings.has_prefix(s, "../") || s == "." do return plugin_install_folder(s)
	return plugin_install_github(s)
}

@(private = "file")
plugin_install_folder :: proc(dir: string) -> (res: Plugin_Install_Result) {
	full, aerr := os.get_absolute_path(dir, context.temp_allocator)
	if aerr != nil || !os.is_dir(full) {
		res.err = fmt.aprintf("There is no folder at %s.", dir)
		return
	}
	files, err := plugin_files_read(full)
	if len(err) > 0 {
		res.err = strings.clone(err)
		return
	}
	return plugin_install_files(files, {source = PLUGIN_FROM_FOLDER, source_url = full, spec = full, install_dir = full})
}

// Puts a plugin in the list, not approved unless it was with the very same files. The files are copied
// unless `as.install_dir` says where they stay. `as.approved`: it came with Diri.
plugin_install_files :: proc(files: []Plugin_File, as: Plugin_Lock_Entry) -> (res: Plugin_Install_Result) {
	ok: bool
	err: string
	if res.manifest, ok, err = plugin_files_manifest(files); !ok {
		res.err = strings.clone(err)
		return
	}
	m := &res.manifest
	res.audit = plugin_audit(files, m)
	if res.audit.level == .Blocked {
		for f in res.audit.findings do if f.risk == .Blocked {
			res.err = strings.clone(plugin_finding_say(.EN, f))
			break
		}
		return
	}

	sync.guard(&lock_mu)
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	at := plugin_lock_find(&lf, m.id)
	if at >= 0 {
		// Another plugin of the same name would take over this one's tab, storage and place.
		have := &lf.entries[at]
		if have.source == PLUGIN_FROM_DIRI && as.source != PLUGIN_FROM_DIRI {
			res.err = fmt.aprintf("\"%s\" is the id of a plugin that comes with Diri.", m.id)
			return
		}
		if have.source != as.source || have.source_url != as.source_url {
			res.err = fmt.aprintf("A plugin with the id \"%s\" is already here, from %s. Remove it first.", m.id, have.source_url)
			return
		}
	}

	dir := as.install_dir
	if len(dir) == 0 {
		dir = pjoin(plugins_root_dir(), m.id)
		if !plugin_files_write(files, dir) {
			res.err = strings.clone("The plugin's files couldn't be saved.")
			return
		}
	}
	entry := as
	entry.id, entry.name, entry.version, entry.icon = m.id, m.name, m.version, m.icon
	entry.install_dir, entry.tree_sha256 = dir, plugin_files_digest(files)
	entry.enabled, entry.has_tab, entry.has_skin, entry.risk_level = as.approved, len(m.entry) > 0, len(m.skin) > 0, res.audit.level
	entry.installed_at = diri_now_unix()
	if as.approved {
		entry.approved_perms = m.perms.raw
	} else if at >= 0 && lf.entries[at].approved && lf.entries[at].tree_sha256 == entry.tree_sha256 {
		have := &lf.entries[at]
		entry.approved, entry.enabled, entry.approved_perms = true, have.enabled, have.approved_perms
	}
	res.entry = clone_lock_entry(&entry)
	if at >= 0 {
		next := clone_lock_entry(&entry) // before what it was goes: some of it is still that
		plugin_lock_entry_destroy(&lf.entries[at])
		lf.entries[at] = next
	} else {
		append(&lf.entries, clone_lock_entry(&entry))
	}
	res.ok = plugin_lock_save(&lf)
	if !res.ok do res.err = strings.clone("The list of plugins couldn't be saved.")
	return
}

// Whole or not at all: written beside the old copy, then put in its place.
plugin_files_write :: proc(files: []Plugin_File, dir: string) -> bool {
	stage := fmt.tprintf("%s/.new-%d-%d", filepath.dir(dir), os.get_pid(), time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(stage)
	if os.make_directory_all(stage) != nil do return false
	for f in files {
		path := pjoin(stage, f.rel)
		if strings.index_byte(f.rel, '/') >= 0 do _ = os.make_directory_all(filepath.dir(path))
		if os.write_entire_file_from_bytes(path, f.data) != nil do return false
	}
	_ = os.remove_all(dir)
	return os.rename(stage, dir) == nil
}

@(private = "file")
plugin_install_github :: proc(spec: string) -> (res: Plugin_Install_Result) {
	gh, ok, err := plugin_parse_github_source(spec)
	if !ok {
		res.err = strings.clone(err)
		return
	}
	defer plugin_github_source_destroy(&gh)
	name := fmt.tprintf("%s/%s", gh.owner, gh.repo)
	root := plugins_root_dir()
	_ = os.make_directory_all(root)
	dir := fmt.tprintf("%s/.clone-%d-%d", root, os.get_pid(), time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(dir)

	pinned := plugin_is_commit(gh.ref)
	clone := make([dynamic]string, 0, 10, context.temp_allocator)
	append(&clone, "clone", "--depth", "1", "--no-recurse-submodules")
	if len(gh.ref) > 0 && !pinned do append(&clone, "--branch", gh.ref)
	append(&clone, "--", gh.clone_url, dir)
	if why := plugin_git_step(clone[:], root, name, gh.ref); len(why) > 0 {
		res.err = why
		return
	}
	if pinned {
		for step in ([?][]string{{"fetch", "--depth", "1", "origin", gh.ref}, {"checkout", "--detach", "FETCH_HEAD"}}) {
			if why := plugin_git_step(step, dir, name, gh.ref); len(why) > 0 {
				res.err = why
				return
			}
		}
	}
	head, _, code, ran := plugin_git({"rev-parse", "HEAD"}, dir)
	head = strings.trim_space(head)
	if !ran || code != 0 || (pinned && !strings.equal_fold(head, gh.ref)) {
		res.err = fmt.aprintf("%s has no commit %s.", name, gh.ref)
		return
	}
	src := len(gh.subpath) > 0 ? pjoin(dir, gh.subpath) : dir
	if !os.is_dir(src) {
		res.err = fmt.aprintf("%s has no folder %s.", name, gh.subpath)
		return
	}
	files, ferr := plugin_files_read(src)
	if len(ferr) > 0 {
		res.err = strings.clone(ferr)
		return
	}
	return plugin_install_files(files, {source = PLUGIN_FROM_GITHUB, source_url = gh.clone_url, spec = spec, commit_sha = head})
}

@(private = "file")
plugin_is_commit :: proc(s: string) -> bool {
	if len(s) != 40 do return false
	for c in transmute([]u8)s do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) do return false
	return true
}

// "" when it worked, else what to tell the person.
@(private = "file")
plugin_git_step :: proc(args: []string, cwd, name, ref: string) -> string {
	_, errs, code, ok := plugin_git(args, cwd, PLUGIN_CLONE_TIMEOUT)
	switch {
	case ok && code == 0: return ""
	case !ok && len(cli_find_bin("git")) == 0: return strings.clone("Diri needs git to add plugins from GitHub.")
	case !ok: return strings.clone("GitHub took too long to answer.")
	case strings.contains(errs, "Could not resolve host") || strings.contains(errs, "Failed to connect"): return strings.clone("GitHub can't be reached.")
	case strings.contains(errs, "Remote branch") || (args[0] != "clone" && len(ref) > 0): return fmt.aprintf("%s has no branch, tag or commit named %s.", name, ref)
	case strings.contains(errs, "Username") || strings.contains(errs, "not found"): return fmt.aprintf("There is no public repository at github.com/%s.", name)
	}
	last := strings.trim_space(plugin_redact_secrets(errs))
	if nl := strings.last_index_byte(last, '\n'); nl >= 0 do last = last[nl + 1:]
	return fmt.aprintf("git: %s", strings.trim_prefix(last, "fatal: "))
}

// ── Approving, turning on and off, removing ──────────────────────────────────

// `reviewed`: the digest of the files the person was shown. Anything else now is not approved.
plugin_approve :: proc(id, reviewed: string) -> (ok: bool, err: string) {
	sync.guard(&lock_mu)
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	at := plugin_lock_find(&lf, id)
	if at < 0 do return false, "This plugin was removed."
	e := &lf.entries[at]
	files, ferr := plugin_files_read(e.install_dir)
	digest := plugin_files_digest(files)
	if len(ferr) > 0 || len(reviewed) == 0 || digest != reviewed do return false, "Its files changed since you opened this page. Look at it again first."
	m, mok, merr := plugin_files_manifest(files)
	if !mok do return false, merr
	defer plugin_manifest_destroy(&m)
	audit := plugin_audit(files, &m)
	defer plugin_audit_report_destroy(&audit)
	if m.id != id || audit.level == .Blocked do return false, "This plugin can't be turned on."

	replace_str(&e.tree_sha256, digest)
	replace_str(&e.name, m.name)
	replace_str(&e.version, m.version)
	for p in e.approved_perms do delete(p)
	clear(&e.approved_perms)
	for p in m.perms.raw do append(&e.approved_perms, strings.clone(p))
	e.icon, e.has_tab, e.has_skin, e.risk_level = m.icon, len(m.entry) > 0, len(m.skin) > 0, audit.level
	e.approved, e.enabled = true, true
	return plugin_lock_save(&lf), "The list of plugins couldn't be saved."
}

plugin_set_enabled :: proc(id: string, on: bool) -> bool {
	sync.guard(&lock_mu)
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	at := plugin_lock_find(&lf, id)
	if at < 0 || (on && !lf.entries[at].approved) do return false
	e := &lf.entries[at]
	e.enabled = on
	if on {
		_, m, why := plugin_files_verified(e)
		plugin_manifest_destroy(&m)
		if len(why) > 0 do e.approved, e.enabled = false, false // asked about again
	}
	return plugin_lock_save(&lf) && e.enabled == on
}

plugin_remove :: proc(id: string) -> bool {
	sync.guard(&lock_mu)
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	at := plugin_lock_find(&lf, id)
	if at < 0 || lf.entries[at].source == PLUGIN_FROM_DIRI do return false
	// Only the copy Diri made. A folder the plugin was added from is its author's.
	if lf.entries[at].source == PLUGIN_FROM_GITHUB && plugin_valid_id(id) do _ = os.remove_all(pjoin(plugins_root_dir(), id))
	plugin_storage_wipe_plugin(id)
	plugin_lock_entry_destroy(&lf.entries[at])
	ordered_remove(&lf.entries, at)
	return plugin_lock_save(&lf)
}

// ── Running programs for plugins ─────────────────────────────────────────────

PLUGIN_CLONE_TIMEOUT :: 60 * time.Second

// Runs `argv[0]`, looked up where the person's own shell would find it, with none of the keys that are
// in Diri's environment. ok=false: it didn't start, or was ended after `timeout`. Background threads.
plugin_run :: proc(argv: []string, cwd: string, timeout: time.Duration) -> (out, err: string, code: int, ok: bool) {
	bin := cli_find_bin(argv[0])
	if len(bin) == 0 do return
	env := make([dynamic]string, 0, 24, context.temp_allocator)
	for k in ([?]string{
		"HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR", "TEMP", "TMP", "XDG_CONFIG_HOME", "SYSTEMROOT", "WINDIR", "USERPROFILE",
		"HOMEDRIVE", "HOMEPATH", "PATHEXT", "COMSPEC", "APPDATA", "LOCALAPPDATA", "PROGRAMDATA", "SYSTEMDRIVE", "PROGRAMFILES",
		// The desktop a program opens its windows on, and finds its own running app through.
		"DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "DBUS_SESSION_BUS_ADDRESS", "XDG_RUNTIME_DIR", "XDG_CURRENT_DESKTOP",
		"XDG_SESSION_TYPE", "XDG_DATA_DIRS", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
	}) {
		if v, has := os.lookup_env(k, context.temp_allocator); has && len(v) > 0 do append(&env, fmt.tprintf("%s=%s", k, v))
	}
	null_dev := ODIN_OS == .Windows ? "NUL" : "/dev/null"
	append(&env, fmt.tprintf("PATH=%s", cli_composed_path(filepath.dir(bin))))
	append(&env, "GIT_TERMINAL_PROMPT=0", "GIT_CONFIG_NOSYSTEM=1", fmt.tprintf("GIT_CONFIG_GLOBAL=%s", null_dev))
	cmd := make([]string, len(argv), context.temp_allocator)
	copy(cmd, argv)
	cmd[0] = bin
	out, code, ok = run_capture_timed(cmd, "", len(cwd) > 0 ? cwd : diri_ensure_data_dir(), env[:], timeout, err_out = &err, max_out = 2 << 20, max_err = 64 << 10)
	return
}

// git with nothing from the repository's own settings that could run a program.
plugin_git :: proc(args: []string, cwd: string, timeout := PLUGIN_GIT_TIMEOUT) -> (out, err: string, code: int, ok: bool) {
	null_dev := ODIN_OS == .Windows ? "NUL" : "/dev/null"
	argv := make([dynamic]string, 0, len(args) + 24, context.temp_allocator)
	append(&argv, "git", "--no-optional-locks", "--no-pager",
		"-c", "core.fsmonitor=false", "-c", fmt.tprintf("core.hooksPath=%s", null_dev), "-c", "diff.external=",
		"-c", "protocol.file.allow=never", "-c", "protocol.ext.allow=never", "-c", "core.sshCommand=false",
		"-c", "credential.helper=", "-c", "gpg.program=false", "-c", "core.symlinks=false", "-c", "submodule.recurse=false")
	append(&argv, ..args)
	return plugin_run(argv[:], cwd, timeout)
}

// ── diri-odin --plugin ───────────────────────────────────────────────────────

plugin_cli_main :: proc(args: []string) -> int {
	sub := len(args) > 0 ? args[0] : ""
	arg := len(args) > 1 ? args[1] : ""
	switch sub {
	case "list":
		lf := plugin_lock_load()
		defer plugin_lockfile_destroy(&lf)
		for &e in lf.entries {
			fmt.printfln("%-20s %-10s %-16s %s", e.id, e.version, e.enabled ? "on" : e.approved ? "off" : "needs approval", e.source_url)
		}
		return 0
	case "new":
		if len(arg) == 0 do break
		if why := plugin_start_new(arg); len(why) > 0 do return cli_fail(why)
		fmt.printfln("Made a plugin in %s. To see it in Diri:\n\n  diri-odin --plugin add %s\n\nthen allow it in Settings > Plugins. It reloads when an agent's turn ends, or with %s.", arg, arg, ODIN_OS == .Darwin ? "⌘⇧R" : "Ctrl+Shift+R")
		return 0
	case "check":
		files, ferr := plugin_files_read(len(arg) > 0 ? arg : ".")
		if len(ferr) > 0 do return cli_fail(ferr)
		m, ok, err := plugin_files_manifest(files)
		if !ok do return cli_fail(err)
		defer plugin_manifest_destroy(&m)
		r := plugin_audit(files, &m)
		defer plugin_audit_report_destroy(&r)
		cli_describe(&m, &r)
		return r.level == .Blocked ? 1 : 0
	case "add":
		if len(arg) == 0 do break
		res := plugin_install(arg)
		defer plugin_install_result_destroy(&res)
		if !res.ok do return cli_fail(res.err)
		cli_describe(&res.manifest, &res.audit)
		if res.entry.approved do fmt.printfln("\n%s is up to date.", res.entry.name)
		else do fmt.println("\nAdded. It runs once you allow it in Diri, in Settings > Plugins.")
		return 0
	case "log":
		if !plugin_valid_id(arg) do break
		data, err := os.read_entire_file_from_path(plugin_log_path(arg), context.temp_allocator)
		if err != nil do return cli_fail("there is no log: only plugins added from a folder keep one, once they have run")
		fmt.print(string(data))
		return 0
	case "remove":
		if len(arg) == 0 do break
		if !plugin_remove(arg) do return cli_fail("there is no such plugin, or it comes with Diri")
		return 0
	}
	fmt.println("diri-odin --plugin add <owner/repo or folder>   add a plugin, to allow in Settings > Plugins")
	fmt.println("diri-odin --plugin new <folder>                 start a plugin of your own")
	fmt.println("diri-odin --plugin check [folder]               what it asks for, and mistakes in it")
	fmt.println("diri-odin --plugin log <id>                     what a plugin added from a folder printed")
	fmt.println("diri-odin --plugin list")
	fmt.println("diri-odin --plugin remove <id>")
	return len(sub) == 0 || sub == "--help" || sub == "help" ? 0 : 2
}

// A small plugin that works, in a folder named after it, with the types of all it can use.
plugin_start_new :: proc(dir: string) -> (why: string) {
	full := pjoin(dir)
	if !path_abs(full) {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		full = pjoin(cwd, dir)
	}
	id := filepath.base(full)
	if !plugin_valid_id(id) do return "the folder's name is the plugin's id: 2 to 48 lowercase letters, digits, - or _"
	if there, _ := os.read_all_directory_by_path(full, context.temp_allocator); len(there) > 0 do return fmt.tprintf("%s has files in it already", dir)
	name, _ := strings.replace_all(id, "-", " ", context.temp_allocator)
	name = strings.concatenate({strings.to_upper(name[:1], context.temp_allocator), name[1:]}, context.temp_allocator)
	_ = os.make_directory_all(full)
	files := [?]Plugin_File{
		{"manifest.json", transmute([]u8)fmt.tprintf(#load("../plugins/starter.json", string), id, name)},
		{"plugin.js", #load("../plugins/starter.js")},
		{"diri.d.ts", #load("../plugins/diri.d.ts")},
		{"jsconfig.json", transmute([]u8)string(`{"compilerOptions": {"target": "es2023", "lib": ["es2023"], "types": [], "checkJs": true, "strict": false}, "include": ["*.js", "diri.d.ts"]}` + "\n")},
	}
	for f in files do if os.write_entire_file_from_bytes(pjoin(full, f.rel), f.data) != nil do return fmt.tprintf("%s couldn't be written", f.rel)
	return ""
}

@(private = "file")
cli_fail :: proc(why: string) -> int {
	fmt.eprintln(why)
	return 1
}

@(private = "file")
cli_describe :: proc(m: ^Plugin_Manifest, r: ^Plugin_Audit_Report) {
	fmt.printfln("%s %s (%s)", m.name, m.version, m.id)
	for perm in m.perms.raw do fmt.printfln("  %s", plugin_perm_say(.EN, perm))
	for f in r.findings do fmt.printfln("  ! %s", plugin_finding_say(.EN, f))
	if len(m.unknown) > 0 do fmt.printfln("  ! manifest.json: this Diri does nothing with \"%s\"", m.unknown)
}
