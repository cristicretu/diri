package diri

// The plugins that come with Diri. They run like any other: in their own process, with only the
// permissions in their manifest.

import "core:slice"

@(private = "file")
Builtin :: struct { manifest, code: []u8 }

@(private = "file")
BUILTINS := [?]Builtin{
	{#load("../plugins/agenda/manifest.json"), #load("../plugins/agenda/plugin.js")},
	{#load("../plugins/git-graph/manifest.json"), #load("../plugins/git-graph/plugin.js")},
}

// Puts them in place, and back if their files were changed. An update of Diri brings its own.
plugins_ensure_builtins :: proc() {
	lf := plugin_lock_load()
	defer plugin_lockfile_destroy(&lf)
	for b in BUILTINS {
		m, ok, _ := plugin_manifest_parse(b.manifest)
		if !ok do continue
		defer plugin_manifest_destroy(&m)
		files := []Plugin_File{{"manifest.json", b.manifest}, {m.entry, b.code}}
		slice.sort_by(files, proc(a, b: Plugin_File) -> bool {return a.rel < b.rel})
		off := false
		if at := plugin_lock_find(&lf, m.id); at >= 0 {
			e := &lf.entries[at]
			if e.source != PLUGIN_FROM_DIRI do continue // someone's own, added before Diri had one of that name
			have, _ := plugin_files_read(e.install_dir)
			if e.approved && plugin_files_digest(have) == plugin_files_digest(files) && e.tree_sha256 == plugin_files_digest(files) do continue
			off = e.approved && !e.enabled
		}
		res := plugin_install_files(files, {source = PLUGIN_FROM_DIRI, approved = true})
		plugin_install_result_destroy(&res)
		if off do plugin_set_enabled(m.id, false)
	}
}
