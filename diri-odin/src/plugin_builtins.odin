package diri

// The plugins that come with Diri. They run like any other: in their own process, with only the
// permissions in their manifest.

import "core:os"
import "core:slice"
import "core:strings"

@(private = "file")
BUILTIN_INBOX_FILES := [?]Plugin_File{
	{"manifest.json", #load("../plugins/github-inbox/manifest.json")},
	{"plugin.js", #load("../plugins/github-inbox/plugin.js")},
}

@(private = "file")
BUILTIN_CREATE_FILES := [?]Plugin_File{
	{"manifest.json", #load("../plugins/create-plugin/manifest.json")},
	{"skills/create-plugin/SKILL.md", #load("../plugins/create-plugin/skills/create-plugin/SKILL.md")},
}

@(private = "file")
BUILTIN_WIN95_SKIN_FILES := [?]Plugin_File{
	{"manifest.json", #load("../plugins/windows-95-classic/manifest.json")},
	{"skin.json", #load("../plugins/windows-95-classic/skin.json")},
}

@(private = "file")
BUILTINS := [?][]Plugin_File{
	BUILTIN_INBOX_FILES[:],
	BUILTIN_CREATE_FILES[:],
	BUILTIN_WIN95_SKIN_FILES[:],
}

// Puts them in place, removes retired built-ins, and restores files if changed. An update of Diri brings its own.
plugins_ensure_builtins :: proc() {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)

	keep := make([dynamic]string, 0, len(BUILTINS), context.temp_allocator)
	for raw_files in BUILTINS {
		files := slice.clone(raw_files, context.temp_allocator)
		slice.sort_by(files, proc(a, b: Plugin_File) -> bool {return a.rel < b.rel})
		m, ok, _ := plugin_files_manifest(files)
		if !ok do continue
		defer plugin_manifest_destroy(&m)
		append(&keep, strings.clone(m.id, context.temp_allocator))
		off := false
		if at := plugin_lock_find(&lf, m.id); at >= 0 {
			e := &lf.entries[at]
			if e.source != PLUGIN_FROM_DIRI do continue // someone's own, added before Diri had one of that name
			have, _ := plugin_files_read(e.install_dir)
			want_digest := plugin_files_digest(files)
			if e.approved && plugin_files_digest(have) == want_digest && e.tree_sha256 == want_digest do continue
			off = e.approved && !e.enabled
		}
		res := plugin_install_files(files, {source = PLUGIN_FROM_DIRI, approved = true})
		plugin_install_result_destroy(&res)
		if off do plugin_set_enabled(m.id, false)
	}

	// Clean up retired built-ins from older Diri versions without touching user-installed plugins.
	lf2 := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf2)
	changed := false
	for i := len(lf2.entries) - 1; i >= 0; i -= 1 {
		e := &lf2.entries[i]
		if e.source != PLUGIN_FROM_DIRI || slice.contains(keep[:], e.id) do continue
		if plugin_valid_id(e.id) do _ = os.remove_all(pjoin(plugins_root_dir(), e.id))
		plugin_storage_wipe_plugin(e.id)
		plugin_lock_entry_destroy(e)
		ordered_remove(&lf2.entries, i)
		changed = true
	}
	if changed do _ = plugin_lock_save(&lf2)
}
